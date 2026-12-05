// SPDX-License-Identifier: Apache-2.0

package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"
)

// fakePage is the smallest maxPage: Evaluate dispatches on the expression and
// IsClosed is a field.
type fakePage struct {
	evaluate func(expression string) (any, error)
	url      string
	closed   bool
}

func (page *fakePage) URL() string {
	return page.url
}

func (page *fakePage) Evaluate(expression string, _ ...any) (any, error) {
	return page.evaluate(expression)
}

func (page *fakePage) IsClosed() bool {
	return page.closed
}

func futureAssignment() map[string]any {
	stamp := time.Now().Add(time.Hour).Unix()
	return map[string]any{
		"ok":              true,
		"conversation_id": "conv",
		"username":        strconv.FormatInt(stamp, 10) + ":lalune",
		"password":        "s3cret",
		"urls":            []any{"turn:turn.example.com:3478"},
		"stun":            []any{"stun:stun.example.com:3478"},
	}
}

func readyPage(result func() (any, error)) *fakePage {
	return &fakePage{evaluate: func(expression string) (any, error) {
		if expression == readyExpression {
			return true, nil
		}
		return result()
	}}
}

func TestRefreshLoopOnce(t *testing.T) {
	output := filepath.Join(t.TempDir(), "max-turn.json")
	value := futureAssignment()
	page := readyPage(func() (any, error) { return value, nil })
	var stdout, stderr bytes.Buffer
	opts := options{output: output, interval: time.Hour, once: true}

	if err := refreshLoop(context.Background(), page, make(chan struct{}), "-123", opts, &stdout, &stderr); err != nil {
		t.Fatalf("refreshLoop: %v (%s)", err, &stderr)
	}
	lines := strings.Split(strings.TrimSuffix(stdout.String(), "\n"), "\n")
	if len(lines) != 2 || lines[0] != readyMarker {
		t.Fatalf("stdout = %q, want the ready marker and one event", &stdout)
	}
	var event refreshEvent
	if err := json.Unmarshal([]byte(lines[1]), &event); err != nil {
		t.Fatalf("event line %q: %v", lines[1], err)
	}
	if event.Type != "max_turn" || !event.OK || event.ExpiresAt == 0 {
		t.Fatalf("event = %+v", event)
	}
	if strings.Contains(stdout.String(), "lalune") || strings.Contains(stdout.String(), "s3cret") {
		t.Fatalf("stdout leaks credentials: %s", &stdout)
	}

	data, err := os.ReadFile(output)
	if err != nil {
		t.Fatalf("max-turn.json: %v", err)
	}
	var stored assignmentFile
	if err := json.Unmarshal(data, &stored); err != nil {
		t.Fatalf("max-turn.json is not valid JSON: %v", err)
	}
	if !stored.OK || stored.GroupID != "-123" || stored.ExpiresAt != event.ExpiresAt {
		t.Fatalf("stored assignment = %+v, event %+v", stored, event)
	}
	if stored.Username != value["username"] || stored.Password != "s3cret" {
		t.Fatalf("credentials are not stored: %+v", stored)
	}
	if stderr.Len() != 0 {
		t.Fatalf("stderr = %q, want empty", &stderr)
	}
}

func TestRefreshLoopOnceFailure(t *testing.T) {
	output := filepath.Join(t.TempDir(), "max-turn.json")
	page := readyPage(func() (any, error) {
		return map[string]any{"ok": false, "stage": "turn"}, nil
	})
	var stdout, stderr bytes.Buffer
	opts := options{output: output, interval: time.Hour, once: true}

	err := refreshLoop(context.Background(), page, make(chan struct{}), "-123", opts, &stdout, &stderr)
	if err == nil {
		t.Fatal("refreshLoop succeeded, want an error")
	}
	if !strings.Contains(err.Error(), "turn") {
		t.Fatalf("error %q does not mention the stage", err)
	}
	if stdout.Len() != 0 {
		t.Fatalf("stdout = %q, want empty", &stdout)
	}
	if _, statErr := os.Stat(output); !os.IsNotExist(statErr) {
		t.Fatalf("max-turn.json was written on failure: %v", statErr)
	}
	// -once leaves the reporting to run(), which also sets the exit code.
	if stderr.Len() != 0 {
		t.Fatalf("stderr = %q, want empty", &stderr)
	}
}

func TestRefreshLoopRetriesTransientError(t *testing.T) {
	oldRetry, oldPoll := retryDelay, shimPollInterval
	retryDelay, shimPollInterval = time.Millisecond, time.Millisecond
	t.Cleanup(func() { retryDelay, shimPollInterval = oldRetry, oldPoll })

	output := filepath.Join(t.TempDir(), "max-turn.json")
	closed := make(chan struct{})
	calls := 0
	page := readyPage(func() (any, error) {
		calls++
		if calls == 1 {
			return nil, errors.New("Execution context was destroyed")
		}
		// The successful refresh ends the loop on the next wait.
		close(closed)
		return futureAssignment(), nil
	})
	var stdout, stderr bytes.Buffer
	opts := options{output: output, interval: time.Hour}

	err := refreshLoop(context.Background(), page, closed, "-123", opts, &stdout, &stderr)
	if !errors.Is(err, errBrowserGone) {
		t.Fatalf("refreshLoop = %v, want errBrowserGone", err)
	}
	if calls != 2 {
		t.Fatalf("script ran %d times, want 2", calls)
	}
	lines := strings.Split(strings.TrimSuffix(stdout.String(), "\n"), "\n")
	if len(lines) != 2 || lines[0] != readyMarker {
		t.Fatalf("stdout = %q, want exactly one refresh", &stdout)
	}
	if !strings.Contains(stderr.String(), "Execution context was destroyed") {
		t.Fatalf("stderr does not log the transient error: %q", &stderr)
	}
}

func TestRefreshLoopInterrupted(t *testing.T) {
	oldPoll := shimPollInterval
	shimPollInterval = time.Millisecond
	t.Cleanup(func() { shimPollInterval = oldPoll })

	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	page := &fakePage{evaluate: func(string) (any, error) { return false, nil }}
	var stdout, stderr bytes.Buffer

	err := refreshLoop(ctx, page, make(chan struct{}), "-123", options{output: "out.json"}, &stdout, &stderr)
	if !errors.Is(err, errInterrupted) {
		t.Fatalf("refreshLoop = %v, want errInterrupted", err)
	}
}

func TestRefreshLoopReadyTimeout(t *testing.T) {
	oldTimeout, oldPoll := shimReadyTimeout, shimPollInterval
	shimReadyTimeout, shimPollInterval = 2*time.Millisecond, time.Millisecond
	t.Cleanup(func() { shimReadyTimeout, shimPollInterval = oldTimeout, oldPoll })

	page := &fakePage{evaluate: func(string) (any, error) { return false, nil }}
	var stdout, stderr bytes.Buffer

	err := refreshLoop(context.Background(), page, make(chan struct{}), "-123", options{output: "out.json", once: true}, &stdout, &stderr)
	if err == nil || !strings.Contains(err.Error(), "сокет") {
		t.Fatalf("refreshLoop = %v, want a socket timeout", err)
	}
}

func TestRefreshLoopBrowserGone(t *testing.T) {
	page := &fakePage{closed: true, evaluate: func(string) (any, error) { return false, nil }}
	var stdout, stderr bytes.Buffer

	err := refreshLoop(context.Background(), page, make(chan struct{}), "-123", options{output: "out.json", once: true}, &stdout, &stderr)
	if !errors.Is(err, errBrowserGone) {
		t.Fatalf("refreshLoop = %v, want errBrowserGone", err)
	}
}

func TestTurnScriptInjectsGroup(t *testing.T) {
	script := turnScript("-80425095163241")
	if !strings.Contains(script, `const group = "-80425095163241";`) {
		t.Fatalf("turn script does not carry the group: %s", script[:200])
	}
	if strings.Contains(script, "__GROUP__") {
		t.Fatal("turn script still contains the placeholder")
	}
	if !strings.Contains(maxTurnScript, "__GROUP__") {
		t.Fatal("embedded max_turn.js lost its __GROUP__ placeholder")
	}
}

func TestEmbeddedScripts(t *testing.T) {
	if !strings.Contains(maxShimScript, "__totsMax") || !strings.Contains(maxShimScript, "ready:") {
		t.Fatal("embedded max_shim.js does not look like the MAX shim")
	}
	for _, marker := range []string{
		"window.__totsMax.request(158, {})",
		"https://calls.okcdn.ru/fb.do",
		"auth.anonymLogin",
		"vchat.startConversation",
		"vchat.getConversationParams",
	} {
		if !strings.Contains(maxTurnScript, marker) {
			t.Fatalf("embedded max_turn.js lacks %q", marker)
		}
	}
}

// The shim is a copy of the Android asset and must stay byte-identical.
func TestShimMatchesAndroidAsset(t *testing.T) {
	asset := filepath.Join("..", "..", "Frontend", "android", "app", "src", "main", "assets", "max_shim.js")
	data, err := os.ReadFile(asset)
	if errors.Is(err, os.ErrNotExist) {
		t.Skipf("%s is not present", asset)
	}
	if err != nil {
		t.Fatal(err)
	}
	if string(data) != maxShimScript {
		t.Fatal("max_shim.js differs from Frontend/android/app/src/main/assets/max_shim.js")
	}
}
