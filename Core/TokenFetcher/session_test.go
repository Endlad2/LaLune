package main

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestDisplayProblemNamesAMissingDisplay(t *testing.T) {
	t.Setenv("DISPLAY", "")
	if problem := displayProblem(); !strings.Contains(problem, "DISPLAY") {
		t.Fatalf("empty DISPLAY was not reported: %q", problem)
	}
}

// A DISPLAY that names a socket which does not exist is the case that makes the
// browser start and immediately exit, so it must be caught before launching.
func TestDisplayProblemNamesADeadDisplay(t *testing.T) {
	t.Setenv("DISPLAY", ":987")
	problem := displayProblem()
	if !strings.Contains(problem, "недоступен") {
		t.Fatalf("a display without a socket was accepted: %q", problem)
	}
	if !strings.Contains(problem, "/tmp/.X11-unix/X987") {
		t.Fatalf("the message does not say what is missing: %q", problem)
	}
}

func TestDisplayProblemAcceptsARemoteDisplay(t *testing.T) {
	// Remote displays have no local socket; refusing them would break a
	// perfectly valid setup.
	t.Setenv("DISPLAY", "somehost:10.0")
	if problem := displayProblem(); problem != "" {
		t.Fatalf("remote display was rejected: %q", problem)
	}
}

func TestDisplayProblemAcceptsAnExistingSocket(t *testing.T) {
	// The live session on this machine, if any.
	if _, err := os.Stat("/tmp/.X11-unix/X0"); err != nil {
		t.Skip("no local X display to check against")
	}
	t.Setenv("DISPLAY", ":0")
	if problem := displayProblem(); problem != "" {
		t.Fatalf("a live display was rejected: %q", problem)
	}
}

func TestProfileProblemDetectsAnUnwritableProfile(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root can write anywhere, so the check cannot fail")
	}
	dir := filepath.Join(t.TempDir(), "profile")
	if err := os.MkdirAll(dir, 0o500); err != nil {
		t.Fatalf("cannot prepare the directory: %v", err)
	}
	t.Cleanup(func() { _ = os.Chmod(dir, 0o700) })

	if problem := profileProblem(dir); problem == "" {
		t.Fatal("an unwritable profile was accepted; Chromium would exit with " +
			"'target closed' instead of a clear reason")
	}
}

func TestProfileProblemAcceptsAWritableProfile(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "profile")
	if problem := profileProblem(dir); problem != "" {
		t.Fatalf("a fresh profile was rejected: %q", problem)
	}
	// The probe file must not be left behind in the profile.
	if _, err := os.Stat(filepath.Join(dir, ".lalune-write-probe")); err == nil {
		t.Fatal("the write probe was left in the profile directory")
	}
}

// The window has room for a sentence, and Playwright's dump hides the cause at
// the bottom of it.
func TestCondenseLaunchErrorFindsTheCause(t *testing.T) {
	raw := errors.New(`запуск Chromium с профилем /p: playwright: target closed: Target page, context or browser has been closed
Browser logs:

<launching> /usr/bin/chrome --headless
<launched> pid=1
╔════════════════════════════════════════════════════════════════════════╗
║ Looks like you launched a headed browser without having a XServer running. ║
║ Set either 'headless: true' or use 'xvfb-run <your-playwright-app>'.        ║
╚════════════════════════════════════════════════════════════════════════╝`)

	got := condenseLaunchError(raw)
	if !strings.Contains(got, "XServer") {
		t.Fatalf("the cause was not extracted: %q", got)
	}
	if strings.Contains(got, "<launching>") {
		t.Fatalf("the dump leaked into the message: %q", got)
	}
	if len(got) > 400 {
		t.Fatalf("the message is still too long for the window: %d chars", len(got))
	}
}

func TestCondenseLaunchErrorKeepsSomethingForUnknownCauses(t *testing.T) {
	got := condenseLaunchError(errors.New("something entirely unexpected happened"))
	if got == "" {
		t.Fatal("an unrecognised error produced an empty message")
	}
}

func TestCondenseLaunchErrorToleratesNil(t *testing.T) {
	if got := condenseLaunchError(nil); got != "" {
		t.Fatalf("nil error produced %q", got)
	}
}
