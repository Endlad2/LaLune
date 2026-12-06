package main

import (
	"fmt"
	"io"
	"os"
	"runtime"
	"strings"
	"sync"
)

// Progress stages reported to the parent application.
//
// The desktop backend runs this fetcher detached and shows nothing until a
// browser window appears — which on a fresh machine is several minutes of a
// silent 120 MiB download. These stages let the application show a window
// immediately and say what is happening, including "downloading browsers".
const (
	stageStarting    = "starting"
	stageChecking    = "checking"
	stageDownloading = "downloading"
	stageOpening     = "opening"
	stageWaiting     = "waiting"
	stageDone        = "done"
	stageError       = "error"
)

// progressPrefix marks a machine-readable status line. Everything else this
// program prints is human-readable log text.
const progressPrefix = "LALUNE_PROGRESS"

// reporter writes status lines the parent parses.
//
// It is safe for concurrent use: the download progress and the browser launch
// report from different goroutines.
type reporter struct {
	mu     sync.Mutex
	out    io.Writer
	last   string
	closed bool
}

func newReporter(out io.Writer) *reporter {
	return &reporter{out: out}
}

// report emits one status line. Repeating the same stage and message is
// suppressed so a polling caller does not see identical lines pile up.
func (r *reporter) report(percent int, stage, message string) {
	if r == nil {
		return
	}
	if percent < 0 {
		percent = 0
	}
	if percent > 100 {
		percent = 100
	}
	line := fmt.Sprintf("%s %d %s %s", progressPrefix, percent, stage, message)
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.closed || line == r.last {
		return
	}
	r.last = line
	fmt.Fprintln(r.out, line)
}

// fail reports the terminal error state. It is reported once: after this the
// process exits and the parent stops polling.
func (r *reporter) fail(message string) {
	r.report(100, stageError, message)
}

// noGraphicalSession explains why a headed browser cannot start here.
//
// Chromium needs a display server. Under pkexec/sudo — how the desktop app
// elevates its backend on Linux — DISPLAY and WAYLAND_DISPLAY are usually not
// inherited, so the browser dies with "Missing X server or $DISPLAY" and the
// user sees nothing at all. Detecting it here turns that silence into a
// sentence the application can show.
func noGraphicalSession() bool {
	if runtime.GOOS != "linux" {
		return false
	}
	return displayEnv() == ""
}

// describeSession reports the facts that decide whether a browser window can
// appear at all: which user this process runs as, which display it was told to
// use, and whether the X cookie is actually readable.
//
// This is deliberately verbose. "The window did not appear" has several very
// different causes — no DISPLAY, a DISPLAY that points at another user's
// session, an unreadable ~/.Xauthority, a different uid than the session owner
// — and every one of them looks identical from the outside. Printing them turns
// a guess into a fact in the log.
func describeSession() string {
	parts := []string{
		fmt.Sprintf("uid=%d gid=%d", os.Getuid(), os.Getgid()),
	}
	if display := os.Getenv("DISPLAY"); display != "" {
		parts = append(parts, "DISPLAY="+display)
	} else {
		parts = append(parts, "DISPLAY=(не задан)")
	}
	if wayland := os.Getenv("WAYLAND_DISPLAY"); wayland != "" {
		parts = append(parts, "WAYLAND_DISPLAY="+wayland)
	}
	if authority := os.Getenv("XAUTHORITY"); authority != "" {
		parts = append(parts, "XAUTHORITY="+authority+authorityState(authority))
	} else {
		parts = append(parts, "XAUTHORITY=(не задан)")
	}
	if runtime := os.Getenv("XDG_RUNTIME_DIR"); runtime != "" {
		parts = append(parts, "XDG_RUNTIME_DIR="+runtime)
	} else {
		parts = append(parts, "XDG_RUNTIME_DIR=(не задан)")
	}
	if bus := os.Getenv("DBUS_SESSION_BUS_ADDRESS"); bus != "" {
		parts = append(parts, "DBUS=(задан)")
	} else {
		parts = append(parts, "DBUS=(не задан)")
	}
	return strings.Join(parts, " ")
}

// authorityState tells whether the X cookie file can be opened, because a
// DISPLAY that resolves but a cookie that cannot be read produces a browser
// that starts and never shows a window.
func authorityState(path string) string {
	file, err := os.Open(path)
	if err != nil {
		return "(недоступен)"
	}
	_ = file.Close()
	return "(читается)"
}

// displayEnv returns the display variables that are set, for the message.
func displayEnv() string {
	if value := os.Getenv("WAYLAND_DISPLAY"); value != "" {
		return "WAYLAND_DISPLAY=" + value
	}
	if value := os.Getenv("DISPLAY"); value != "" {
		return "DISPLAY=" + value
	}
	return ""
}
