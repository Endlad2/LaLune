package main

import (
	"fmt"
	"io"
	"os"
	"runtime"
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
