package main

import (
	"bytes"
	"strings"
	"testing"
)

// The backend parses these lines to drive the login window, so the format is a
// contract between two programs that share no code.
func TestReporterEmitsOneLinePerStage(t *testing.T) {
	var out bytes.Buffer
	reporter := newReporter(&out)

	reporter.report(20, stageDownloading, "Скачиваю браузер (~120 МиБ), это займёт несколько минут…")
	reporter.report(60, stageDownloading, "Браузер скачан")
	reporter.fail("нет DISPLAY")

	lines := strings.Split(strings.TrimSpace(out.String()), "\n")
	if len(lines) != 3 {
		t.Fatalf("got %d lines, want 3: %q", len(lines), out.String())
	}
	// Percent, stage and message are separated by single spaces; the message
	// itself may contain spaces and is taken as the remainder.
	if !strings.HasPrefix(lines[0], progressPrefix+" 20 "+stageDownloading+" ") {
		t.Fatalf("unexpected first line: %q", lines[0])
	}
	if !strings.HasSuffix(lines[0], "минут…") {
		t.Fatalf("message was cut: %q", lines[0])
	}
	if !strings.HasPrefix(lines[2], progressPrefix+" 100 "+stageError+" ") {
		t.Fatalf("a failure must end the flow at 100%%: %q", lines[2])
	}
}

func TestReporterDoesNotRepeatItself(t *testing.T) {
	var out bytes.Buffer
	reporter := newReporter(&out)

	// The application polls this stream; identical lines must not pile up.
	for i := 0; i < 5; i++ {
		reporter.report(10, stageChecking, "Проверяю браузер…")
	}

	if got := strings.Count(out.String(), "\n"); got != 1 {
		t.Fatalf("got %d lines, want 1: %q", got, out.String())
	}
}

func TestReporterClampsPercent(t *testing.T) {
	var out bytes.Buffer
	reporter := newReporter(&out)

	reporter.report(-5, stageStarting, "начало")
	reporter.report(150, stageDone, "конец")

	lines := strings.Split(strings.TrimSpace(out.String()), "\n")
	if !strings.HasPrefix(lines[0], progressPrefix+" 0 ") {
		t.Fatalf("negative percent was not clamped: %q", lines[0])
	}
	if !strings.HasPrefix(lines[1], progressPrefix+" 100 ") {
		t.Fatalf("percent above 100 was not clamped: %q", lines[1])
	}
}
