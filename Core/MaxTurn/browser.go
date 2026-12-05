// SPDX-License-Identifier: Apache-2.0

package main

import (
	_ "embed"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sync"

	"github.com/mxschmitt/playwright-go"
)

// The MAX page script, installed into every document before the site bundle
// runs. It is the same file the Android WebView ships as an asset
// (Frontend/android/app/src/main/assets/max_shim.js) and the ToTS provider
// embeds; it is not modified here.
//
//go:embed max_shim.js
var maxShimScript string

// The TURN script evaluated in the page once the shim has opened the socket.
//
//go:embed max_turn.js
var maxTurnScript string

// chromiumDriver abstracts the Playwright handle so ensureChromium can be
// exercised without a browser in tests.
type chromiumDriver interface {
	hasChromium() bool
	stop()
	playwright() *playwright.Playwright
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

func (driver playwrightDriver) playwright() *playwright.Playwright {
	return driver.Playwright
}

// ensureChromium starts Playwright and makes sure Chromium is really present,
// installing the driver and the browser when needed. It is the same approach
// as Core/WbChatLogin/browser.go: only the playwright-go API is used, no npm
// or node commands are invoked.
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

// startPlaywright brings up the driver and Chromium. All Playwright chatter
// goes to stderr: stdout carries only the ready marker and refresh events.
func startPlaywright(stderr io.Writer) (chromiumDriver, error) {
	runOptions := &playwright.RunOptions{
		Browsers:       []string{"chromium"},
		NoInstallShell: true,
		Stdout:         stderr,
		Stderr:         stderr,
	}
	return ensureChromium(func() (chromiumDriver, error) {
		pw, err := playwright.Run(runOptions)
		if err != nil {
			return nil, err
		}
		return playwrightDriver{pw}, nil
	}, func() error {
		fmt.Fprintln(stderr, "Устанавливаю Chromium для MAX…")
		return playwright.Install(runOptions)
	})
}

// browserSession describes one browser run: which profile to open, which MAX
// address to load, whether the window is shown and whether the TURN shim is
// needed. The pick mode does not need the shim: it only watches the address.
type browserSession struct {
	profile  string
	target   string
	headless bool
	shim     bool
}

// openBrowser opens the persistent profile, optionally installs the shim into
// every document and hands the MAX page to body. Closing the page or the
// profile makes body return with errBrowserGone.
//
// `navs` fires on committed navigations so callers can react before their next
// poll; the channel is buffered and never blocks the event handler.
func openBrowser(session browserSession, stderr io.Writer, body func(maxPage, <-chan struct{}, <-chan struct{}) error) error {
	driver, err := startPlaywright(stderr)
	if err != nil {
		return err
	}
	defer driver.stop()

	profile, err := filepath.Abs(session.profile)
	if err != nil {
		return fmt.Errorf("каталог профиля: %w", err)
	}
	if err := os.MkdirAll(profile, 0o700); err != nil {
		return fmt.Errorf("каталог профиля: %w", err)
	}
	window, err := driver.playwright().Chromium.LaunchPersistentContext(profile, playwright.BrowserTypeLaunchPersistentContextOptions{
		Headless: playwright.Bool(session.headless),
		// The "chromium" channel runs the full browser build in the new headless
		// mode. Without it Playwright wants the separate headless-shell
		// download, which `playwright.Install(Browsers: ["chromium"])` does not
		// always place next to the browser; ensureChromium only verifies the
		// full build.
		Channel:         playwright.String("chromium"),
		ChromiumSandbox: playwright.Bool(true),
		Locale:          playwright.String("ru-RU"),
	})
	if err != nil {
		return fmt.Errorf("не удалось открыть Chromium: %w", err)
	}
	defer func() { _ = window.Close() }()

	if session.shim {
		if maxShimScript == "" {
			return errors.New("шим MAX не встроен в сборку")
		}
		if err := window.AddInitScript(playwright.Script{Content: playwright.String(maxShimScript)}); err != nil {
			return fmt.Errorf("не удалось установить шим MAX: %w", err)
		}
	}

	closed := make(chan struct{})
	var once sync.Once
	window.OnClose(func(playwright.BrowserContext) { once.Do(func() { close(closed) }) })

	page, err := mainPage(window)
	if err != nil {
		return err
	}
	navs := make(chan struct{}, 1)
	page.OnFrameNavigated(func(frame playwright.Frame) {
		if frame == nil {
			return
		}
		select {
		case navs <- struct{}{}:
		default:
		}
	})

	if _, err := page.Goto(session.target, playwright.PageGotoOptions{
		Timeout:   playwright.Float(60000),
		WaitUntil: playwright.WaitUntilStateCommit,
	}); err != nil && !page.IsClosed() {
		// The page may still finish loading: both modes wait for their own
		// condition and retry, so this is only a diagnostic.
		fmt.Fprintf(stderr, "MAX не загрузился: %v\n", err)
	}
	return body(page, closed, navs)
}

// mainPage picks the page the helper drives. A restored profile can reopen
// several tabs, and MAX allows one application socket per account, so the
// extra tabs are closed before the group is opened.
func mainPage(window playwright.BrowserContext) (playwright.Page, error) {
	pages := window.Pages()
	if len(pages) == 0 {
		page, err := window.NewPage()
		if err != nil {
			return nil, fmt.Errorf("не удалось открыть страницу MAX: %w", err)
		}
		return page, nil
	}
	for _, extra := range pages[1:] {
		_ = extra.Close()
	}
	return pages[0], nil
}
