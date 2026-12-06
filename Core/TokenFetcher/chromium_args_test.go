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

	for _, want := range []string{
		" --disable-gpu ",
		" --disable-gpu-compositing ",
		" --disable-accelerated-2d-canvas ",
	} {
		if !strings.Contains(joined, want) {
			t.Fatalf("missing %q in %v", strings.TrimSpace(want), args)
		}
	}
}

func TestChromiumArgsSizeOnlyTheHeadedWindow(t *testing.T) {
	headed := strings.Join(chromiumArgs(false), " ")
	if !strings.Contains(headed, "--window-size=") {
		t.Fatal("headed window has no explicit size: the OAuth form opens with " +
			"the submit button below the fold")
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
