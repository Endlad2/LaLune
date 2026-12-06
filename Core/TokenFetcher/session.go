package main

import (
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
)

// displayProblem explains why the display named by DISPLAY cannot be used.
//
// Returns "" when nothing is obviously wrong.
//
// Playwright reports every launch failure as the same opaque
//
//	playwright: target closed: Target page, context or browser has been closed
//
// which is what the user sees in the window — no cause, no next step. The two
// things that actually break a headed browser on Linux are checkable without
// any X library: the socket for the display must exist, and the profile
// directory must be writable by the user the browser runs as. Checking them
// first turns the opaque message into a sentence.
func displayProblem() string {
	if runtime.GOOS != "linux" {
		return ""
	}
	display := os.Getenv("DISPLAY")
	if display == "" {
		return "не задан DISPLAY: окно открыть некуда"
	}
	// DISPLAY is "host:number.screen"; only a local display has a socket, and
	// only local displays matter here.
	host, rest, found := strings.Cut(display, ":")
	if !found {
		return fmt.Sprintf("некорректный DISPLAY=%q", display)
	}
	if host != "" && host != "unix" {
		return "" // удалённый дисплей: сокет не проверить, не мешаем
	}
	number := rest
	if dot := strings.IndexByte(number, '.'); dot >= 0 {
		number = number[:dot]
	}
	if _, err := strconv.Atoi(number); err != nil {
		return fmt.Sprintf("некорректный DISPLAY=%q", display)
	}
	socket := filepath.Join("/tmp/.X11-unix", "X"+number)
	if _, err := os.Stat(socket); err != nil {
		return fmt.Sprintf(
			"дисплей %s недоступен (нет %s): графическая сессия не найдена или принадлежит другому пользователю",
			display, socket,
		)
	}
	return ""
}

// profileProblem explains why the browser profile cannot be used.
//
// A profile directory left behind by an elevated run belongs to root, and the
// browser — now running as the desktop user — cannot create its files there.
// Chromium then exits immediately and Playwright reports "target closed".
func profileProblem(dir string) string {
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return fmt.Sprintf("профиль %s недоступен: %v", dir, err)
	}
	probe := filepath.Join(dir, ".lalune-write-probe")
	file, err := os.OpenFile(probe, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
	if err != nil {
		return fmt.Sprintf(
			"в профиль %s нельзя писать (%v) — вероятно, он создан под root; "+
				"удалите каталог и попробуйте снова",
			dir, err,
		)
	}
	_ = file.Close()
	_ = os.Remove(probe)
	return ""
}

// condenseLaunchError turns Playwright's launch failure into one useful line.
//
// The raw error is a fixed prefix plus a multi-page dump of the browser's own
// log. The cause is always in that dump — "Missing X server or $DISPLAY", a
// permission error on the profile, a missing shared library — and the window
// only has room for a sentence, so the dump used to be cut off before reaching
// it. Pick the lines that name a cause; fall back to the first meaningful line.
func condenseLaunchError(err error) string {
	if err == nil {
		return ""
	}
	text := err.Error()
	// Everything after the browser log marker is the dump.
	if index := strings.Index(text, "Browser logs:"); index >= 0 {
		text = text[index:]
	}
	// Phrases that identify a cause, in the order worth reporting.
	markers := []string{
		"Missing X server",
		"XServer running",
		"permission denied",
		"Permission denied",
		"cannot open display",
		"cannot connect to X",
		"No such file or directory",
		"error while loading shared libraries",
		"SingletonLock",
		"Failed to create",
		"not supported",
	}
	var found []string
	for _, line := range strings.Split(text, "\n") {
		clean := strings.TrimSpace(strings.Trim(line, "║╔╗╚╝═ "))
		if clean == "" {
			continue
		}
		for _, marker := range markers {
			if strings.Contains(clean, marker) {
				found = append(found, clean)
				break
			}
		}
		if len(found) >= 2 {
			break
		}
	}
	if len(found) > 0 {
		return strings.Join(found, " | ")
	}
	// No recognised cause: keep the first line, which at least names the stage.
	first, _, _ := strings.Cut(text, "\n")
	return strings.TrimSpace(strings.TrimPrefix(first, "Browser logs:"))
}
