package main

import (
	"context"
	"fmt"

	"github.com/mxschmitt/playwright-go"
)

const wbChatURL = "https://chat.wb.ru/"

func openWbChat(ctx context.Context, pw *playwright.Playwright, profile string) error {
	if err := ensureDir(profile); err != nil {
		return err
	}
	browser, err := pw.Chromium.LaunchPersistentContext(profile, playwright.BrowserTypeLaunchPersistentContextOptions{
		ChromiumSandbox: playwright.Bool(true),
		Headless:        playwright.Bool(false),
		Locale:          playwright.String("ru-RU"),
	})
	if err != nil {
		return fmt.Errorf("запуск Chromium: %w", err)
	}
	defer browser.Close()

	closed := make(chan struct{})
	browser.OnClose(func(playwright.BrowserContext) { close(closed) })
	pages := browser.Pages()
	var page playwright.Page
	if len(pages) > 0 {
		page = pages[0]
	} else {
		page, err = browser.NewPage()
		if err != nil {
			return fmt.Errorf("создание вкладки Chromium: %w", err)
		}
	}
	_, err = page.Goto(wbChatURL, playwright.PageGotoOptions{
		WaitUntil: playwright.WaitUntilStateDomcontentloaded,
	})
	if err != nil && !page.IsClosed() {
		return fmt.Errorf("страница ВБ Чата не загрузилась")
	}

	select {
	case <-ctx.Done():
	case <-closed:
	}
	return nil
}
