package main

import (
	"strings"
	"testing"
)

// The login window has to show the VK page, not fragments of the desktop. That
// regression looks like a broken application to the user, so the flags that
// prevent it are asserted rather than left to chance.
func TestChromiumArgsDisableGpuCompositing(t *testing.T) {
	args := chromiumArgs(false)
	joined := " " + strings.Join(args, " ") + " "

	if !strings.Contains(joined, " --disable-gpu ") {
		t.Fatalf("--disable-gpu missing: the window paints desktop fragments: %v", args)
	}

	// Более широкий набор флагов ломал показ окна целиком: проверяем, что
	// список не разросся обратно.
	for _, unwanted := range []string{"--disable-gpu-compositing", "--disable-accelerated-2d-canvas"} {
		if strings.Contains(joined, unwanted) {
			t.Fatalf("%s broke window display before; keep the list minimal: %v", unwanted, args)
		}
	}
}

func TestChromiumArgsSizeOnlyTheHeadedWindow(t *testing.T) {
	headed := strings.Join(chromiumArgs(false), " ")
	if !strings.Contains(headed, "--window-size=") {
		t.Fatal("headed window has no explicit size: the OAuth form opens with " +
			"the submit button below the fold")
	}
	// Позицию не задаём: на нескольких мониторах фиксированная позиция
	// уводит окно за край экрана, и это выглядит как «окно не открылось».
	if strings.Contains(headed, "--window-position") {
		t.Fatalf("fixed window position can place the window off-screen: %v", headed)
	}

	// Headless has no window, and passing a size there is noise.
	headless := strings.Join(chromiumArgs(true), " ")
	if strings.Contains(headless, "--window-size=") {
		t.Fatalf("headless launch was given a window size: %v", headless)
	}
}

// A second --disable-features would replace Playwright's own list, silently
// re-enabling features it turns off.
func TestChromiumArgsDoNotOverridePlaywrightFeatureList(t *testing.T) {
	for _, arg := range chromiumArgs(false) {
		if strings.HasPrefix(arg, "--disable-features") {
			t.Fatalf("argument %q would clobber Playwright's feature list", arg)
		}
	}
}
