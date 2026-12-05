// SPDX-License-Identifier: Apache-2.0

package main

import (
	"context"
	_ "embed"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/signal"
	"path/filepath"
	"runtime"
	"sync"
	"syscall"
	"time"

	"github.com/mxschmitt/playwright-go"
)

// The script installed into every chat.wb.ru document before the site bundle
// runs. It captures the session from the running page and posts it back; the
// same file is shipped as a Flutter asset for the phone WebViews.
//
//go:embed wb_chat_session.js
var wbChatSessionScript string

// wbSessionTimeout bounds one interactive login attempt.
const wbSessionTimeout = 15 * time.Minute

type chromiumDriver interface {
	hasChromium() bool
	stop()
}

type playwrightDriver struct {
	*playwright.Playwright
}

func (driver playwrightDriver) hasChromium() (present bool) {
	// ExecutablePath can panic if the driver cannot resolve the browser.
	defer func() { _ = recover() }()
	path := driver.Chromium.ExecutablePath()
	if path == "" {
		return false
	}
	info, err := os.Stat(path)
	return err == nil && info.Mode().IsRegular()
}

func (driver playwrightDriver) stop() {
	_ = driver.Stop()
}

func ensureChromium(start func() (chromiumDriver, error), install func() error) (chromiumDriver, error) {
	driver, err := start()
	if err == nil {
		if driver.hasChromium() {
			return driver, nil
		}
		driver.stop()
	}

	if err := install(); err != nil {
		return nil, fmt.Errorf("не удалось установить Chromium: %w", err)
	}
	driver, err = start()
	if err != nil {
		return nil, fmt.Errorf("не удалось запустить Playwright после установки: %w", err)
	}
	if !driver.hasChromium() {
		driver.stop()
		return nil, errors.New("Chromium не найден после установки")
	}
	return driver, nil
}

func launchPlaywright(target string, installOnly bool, sessionPath string) error {
	opts := &playwright.RunOptions{
		Browsers:       []string{"chromium"},
		NoInstallShell: true,
		// Stdout is reserved for the ready signal to LaLune.
		Stdout: os.Stderr,
		Stderr: os.Stderr,
	}
	var pw *playwright.Playwright
	driver, err := ensureChromium(func() (chromiumDriver, error) {
		var startErr error
		pw, startErr = playwright.Run(opts)
		if startErr != nil {
			return nil, startErr
		}
		return playwrightDriver{pw}, nil
	}, func() error {
		fmt.Fprintln(os.Stderr, "Устанавливаю Chromium для ВБ Чата…")
		return playwright.Install(opts)
	})
	if err != nil {
		return err
	}
	defer driver.stop()
	if installOnly {
		return nil
	}

	dataDir, err := os.UserHomeDir()
	if runtime.GOOS == "windows" {
		dataDir, err = os.UserConfigDir()
	}
	if err != nil {
		return fmt.Errorf("каталог профиля: %w", err)
	}
	profile := filepath.Join(dataDir, ".la-lune", "wb-chat-login", "userdata")
	if err := os.MkdirAll(profile, 0o700); err != nil {
		return fmt.Errorf("каталог профиля: %w", err)
	}

	window, err := pw.Chromium.LaunchPersistentContext(profile, playwright.BrowserTypeLaunchPersistentContextOptions{
		Headless:        playwright.Bool(false),
		ChromiumSandbox: playwright.Bool(true),
		Locale:          playwright.String("ru-RU"),
	})
	if err != nil {
		return fmt.Errorf("не удалось открыть отдельное окно Chromium: %w", err)
	}
	defer func() { _ = window.Close() }()

	closed := make(chan struct{})
	var once sync.Once
	window.OnClose(func(playwright.BrowserContext) { once.Do(func() { close(closed) }) })
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	collector := newSessionCollector()
	if sessionPath != "" {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, wbSessionTimeout)
		defer cancel()
		if err := installSessionCapture(window, collector); err != nil {
			return err
		}
		collector.watchSession(window)
	}

	var page playwright.Page
	if pages := window.Pages(); len(pages) > 0 {
		page = pages[0]
	} else if page, err = window.NewPage(); err != nil {
		return err
	}
	// Release the app's busy state as soon as the browser window is ready.
	fmt.Fprintln(os.Stdout, readyMarker)
	if _, err := page.Goto(target, playwright.PageGotoOptions{
		Timeout:   playwright.Float(30000),
		WaitUntil: playwright.WaitUntilStateCommit,
	}); err != nil && !page.IsClosed() {
		// Keep the window open so the user can retry navigation or close it.
		fmt.Fprintln(os.Stderr, "ВБ Чат не загрузился:", err)
	}

	if sessionPath == "" {
		select {
		case <-closed:
		case <-ctx.Done():
		}
		return nil
	}

	// The address is checked every three seconds on both sides: the page script
	// does it for its own document, this loop covers a document that loaded
	// before the script was registered.
	go collector.pollURL(wbPollInterval, func() string {
		if page.IsClosed() {
			return ""
		}
		return page.URL()
	}, closed)

	session, err := collector.await(ctx, closed)
	if err != nil {
		return err
	}
	data, err := json.Marshal(session)
	if err != nil {
		return fmt.Errorf("некорректная сессия ВБ Чата")
	}
	return writeSessionFile(sessionPath, data)
}

// installSessionCapture puts the page script into every document of the window
// and exposes the bridge it posts the session to.
//
// The page script only sends the session while the privacy settings page is
// open, and this handler checks the address again on its own: the answer tells
// the page whether to retry, so a save from any other page is not mistaken for
// a success.
func installSessionCapture(window playwright.BrowserContext, collector *sessionCollector) error {
	if wbChatSessionScript == "" {
		return errors.New("скрипт сессии ВБ Чата не встроен в сборку")
	}
	if err := window.AddInitScript(playwright.Script{Content: playwright.String(wbChatSessionScript)}); err != nil {
		return fmt.Errorf("не удалось установить скрипт сессии ВБ Чата: %w", err)
	}
	if err := window.ExposeBinding("laluneWbSession", func(source *playwright.BindingSource, args ...any) any {
		if source == nil || source.Page == nil || !isPrivacyPage(source.Page.URL()) {
			return false
		}
		return collector.acceptPageSession(args...)
	}); err != nil {
		return fmt.Errorf("не удалось открыть канал сессии ВБ Чата: %w", err)
	}
	return nil
}
