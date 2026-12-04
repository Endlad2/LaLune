// SPDX-License-Identifier: Apache-2.0

package main

import (
	"context"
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
	var requests <-chan playwright.Request
	if sessionPath != "" {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, 15*time.Minute)
		defer cancel()
		requests = watchSession(window)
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

	if target == wbChatURL {
		go openPrivacyAfterLogin(
			func() error {
				// This is an ordinary signed-in navigation label, not account data.
				return page.GetByText("Все чаты", playwright.PageGetByTextOptions{
					Exact: playwright.Bool(true),
				}).First().WaitFor(playwright.LocatorWaitForOptions{
					State:   playwright.WaitForSelectorStateVisible,
					Timeout: playwright.Float(15 * 60 * 1000),
				})
			},
			page.URL,
			func(url string) {
				if ctx.Err() != nil || page.IsClosed() {
					return
				}
				if _, err := page.Goto(url, playwright.PageGotoOptions{
					Timeout:   playwright.Float(30000),
					WaitUntil: playwright.WaitUntilStateCommit,
				}); err != nil && !page.IsClosed() {
					fmt.Fprintln(os.Stderr, "Не удалось открыть настройки конфиденциальности ВБ Чата")
				}
			},
		)
	}

	if sessionPath != "" {
		return saveSessionAfterLogin(ctx, closed, requests, sessionPath)
	}
	select {
	case <-closed:
	case <-ctx.Done():
	}
	return nil
}
