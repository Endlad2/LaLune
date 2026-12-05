// SPDX-License-Identifier: Apache-2.0

package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestGroupFromURL(t *testing.T) {
	tests := []struct {
		url  string
		want string
	}{
		{url: "https://web.max.ru/-123", want: "-123"},
		{url: "https://web.max.ru/-123/", want: "-123"},
		{url: "https://web.max.ru/-123?x=1", want: "-123"},
		{url: "https://web.max.ru/-123#fragment", want: "-123"},
		{url: "https://web.max.ru/-80425095163241", want: "-80425095163241"},
		{url: "  https://web.max.ru/-123  ", want: "-123"},
		{url: "https://WEB.MAX.RU/-123", want: "-123"},
		{url: "https://web.max.ru/", want: ""},
		{url: "https://web.max.ru", want: ""},
		{url: "https://web.max.ru/chats", want: ""},
		{url: "https://web.max.ru/-123/chats", want: ""},
		{url: "https://evil.example/-123", want: ""},
		{url: "https://web.max.ru.evil.example/-123", want: ""},
		{url: "https://web.max.ru/-abc", want: ""},
		{url: "https://web.max.ru/-", want: ""},
		{url: "https://web.max.ru/-12345678901234567890", want: ""},
		{url: "http://web.max.ru/-123", want: ""},
		{url: "about:blank", want: ""},
		{url: "", want: ""},
	}
	for _, tt := range tests {
		if got := groupFromURL(tt.url); got != tt.want {
			t.Fatalf("groupFromURL(%q) = %q, want %q", tt.url, got, tt.want)
		}
	}
}

func TestPickGroupPrintsBinding(t *testing.T) {
	oldPoll := pickPollInterval
	pickPollInterval = time.Millisecond
	t.Cleanup(func() { pickPollInterval = oldPoll })

	page := &fakePage{url: "https://web.max.ru/chats"}
	go func() {
		time.Sleep(5 * time.Millisecond)
		page.url = "https://web.max.ru/-123"
	}()
	var stdout bytes.Buffer
	if err := pickGroup(context.Background(), page, make(chan struct{}), make(chan struct{}), &stdout); err != nil {
		t.Fatalf("pickGroup: %v", err)
	}
	line := strings.TrimSuffix(stdout.String(), "\n")
	if strings.Contains(line, "\n") {
		t.Fatalf("pick wrote more than one line: %q", &stdout)
	}
	var result pickResult
	if err := json.Unmarshal([]byte(line), &result); err != nil {
		t.Fatalf("pick line %q: %v", line, err)
	}
	if result.GroupURL != "https://web.max.ru/-123" || result.GroupID != "-123" {
		t.Fatalf("pick result = %+v", result)
	}
}

func TestPickGroupWakesOnNavigation(t *testing.T) {
	oldPoll := pickPollInterval
	pickPollInterval = time.Hour
	t.Cleanup(func() { pickPollInterval = oldPoll })

	page := &fakePage{url: "https://web.max.ru/"}
	navs := make(chan struct{}, 1)
	go func() {
		time.Sleep(5 * time.Millisecond)
		page.url = "https://web.max.ru/-7"
		navs <- struct{}{}
	}()
	var stdout bytes.Buffer
	if err := pickGroup(context.Background(), page, make(chan struct{}), navs, &stdout); err != nil {
		t.Fatalf("pickGroup: %v", err)
	}
	if !strings.Contains(stdout.String(), `"group_id":"-7"`) {
		t.Fatalf("pick output = %q", &stdout)
	}
}

func TestPickGroupClosedWindow(t *testing.T) {
	oldPoll := pickPollInterval
	pickPollInterval = time.Millisecond
	t.Cleanup(func() { pickPollInterval = oldPoll })

	closed := make(chan struct{})
	close(closed)
	var stdout bytes.Buffer
	err := pickGroup(context.Background(), &fakePage{url: "https://web.max.ru/"}, closed, make(chan struct{}), &stdout)
	if !errors.Is(err, errPickClosed) {
		t.Fatalf("pickGroup = %v, want errPickClosed", err)
	}
	if stdout.Len() != 0 {
		t.Fatalf("pick printed %q after a closed window", &stdout)
	}
}

func TestPickGroupClosedPage(t *testing.T) {
	var stdout bytes.Buffer
	err := pickGroup(context.Background(), &fakePage{closed: true}, make(chan struct{}), make(chan struct{}), &stdout)
	if !errors.Is(err, errPickClosed) {
		t.Fatalf("pickGroup = %v, want errPickClosed", err)
	}
}

func TestPickGroupInterrupted(t *testing.T) {
	oldPoll := pickPollInterval
	pickPollInterval = time.Millisecond
	t.Cleanup(func() { pickPollInterval = oldPoll })

	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	var stdout bytes.Buffer
	err := pickGroup(ctx, &fakePage{url: "https://web.max.ru/"}, make(chan struct{}), make(chan struct{}), &stdout)
	if !errors.Is(err, errInterrupted) {
		t.Fatalf("pickGroup = %v, want errInterrupted", err)
	}
}

// The pick mode must not write anything: LaLune creates max-binding.json itself
// after the user confirms.
func TestPickGroupWritesNoFiles(t *testing.T) {
	directory := t.TempDir()
	previous, err := os.Getwd()
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Chdir(directory); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chdir(previous) })
	oldPoll := pickPollInterval
	pickPollInterval = time.Millisecond
	t.Cleanup(func() { pickPollInterval = oldPoll })

	var stdout bytes.Buffer
	page := &fakePage{url: "https://web.max.ru/-123"}
	if err := pickGroup(context.Background(), page, make(chan struct{}), make(chan struct{}), &stdout); err != nil {
		t.Fatalf("pickGroup: %v", err)
	}
	entries, err := os.ReadDir(directory)
	if err != nil {
		t.Fatal(err)
	}
	if len(entries) != 0 {
		t.Fatalf("pick mode created files: %v", entries)
	}
	for _, name := range []string{"max-turn.json", "max-binding.json"} {
		if _, err := os.Stat(filepath.Join(directory, name)); !os.IsNotExist(err) {
			t.Fatalf("pick mode created %s", name)
		}
	}
}

func TestParseOptionsPick(t *testing.T) {
	tests := []struct {
		name    string
		args    []string
		want    options
		wantErr bool
	}{
		{name: "pick", args: []string{"-pick", "-profile", "profile"}, want: options{
			profile: "profile", interval: 45 * time.Second, headless: false, pick: true,
		}},
		{name: "pick ignores headless flag", args: []string{"-pick", "-profile", "profile", "-headless=true"}, want: options{
			profile: "profile", interval: 45 * time.Second, headless: false, pick: true,
		}},
		{name: "pick without profile", args: []string{"-pick"}, wantErr: true},
		{name: "pick with binding", args: []string{"-pick", "-profile", "profile", "-binding", "b.json"}, wantErr: true},
		{name: "pick with once", args: []string{"-pick", "-profile", "profile", "-once"}, wantErr: true},
		{name: "pick with install", args: []string{"-pick", "-install-browser"}, wantErr: true},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			var stderr bytes.Buffer
			got, err := parseOptions(tt.args, &stderr)
			if tt.wantErr {
				if err == nil {
					t.Fatalf("parseOptions(%v) = %+v, want an error", tt.args, got)
				}
				return
			}
			if err != nil {
				t.Fatalf("parseOptions(%v): %v (%s)", tt.args, err, &stderr)
			}
			if got != tt.want {
				t.Fatalf("parseOptions(%v) = %+v, want %+v", tt.args, got, tt.want)
			}
		})
	}
}

func TestRunPickExitCode(t *testing.T) {
	var stdout, stderr bytes.Buffer
	code := run([]string{"-pick", "-profile", "profile"}, &stdout, &stderr, func(context.Context, options, io.Writer, io.Writer) error {
		return errPickTimeout
	})
	if code != 3 {
		t.Fatalf("run(-pick) = %d, want 3 (%s)", code, &stderr)
	}
	if !strings.Contains(stderr.String(), "привязка не создана") {
		t.Fatalf("stderr = %q", &stderr)
	}
}

func TestRunPickInterrupted(t *testing.T) {
	var stdout, stderr bytes.Buffer
	code := run([]string{"-pick", "-profile", "profile"}, &stdout, &stderr, func(context.Context, options, io.Writer, io.Writer) error {
		return errInterrupted
	})
	if code != 0 {
		t.Fatalf("run(-pick, interrupt) = %d, want 0 (%s)", code, &stderr)
	}
}
