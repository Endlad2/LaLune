// SPDX-License-Identifier: Apache-2.0

package main

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

const (
	testToken = "access-token"
	testKey   = "validation-key"
	testUser  = "123456789"
)

func privacyRequestHeaders(token, key string) map[string]string {
	headers := map[string]string{"authorization": "Bearer " + token}
	if key != "" {
		headers["x-wbid-sdk-validation-key"] = key
	}
	return headers
}

func TestParsePageSession(t *testing.T) {
	valid := `{"version":1,"user_id":"` + testUser + `","access_token":"` + testToken + `","validation_key":"` + testKey + `"}`
	session, err := parsePageSession(valid)
	if err != nil || session.UserID != testUser || session.AccessToken != testToken || session.ValidationKey != testKey {
		t.Fatalf("parsePageSession(valid) = (%+v, %v)", session, err)
	}

	// The validation key is optional: an account API response may not carry one.
	session, err = parsePageSession(`{"version":1,"user_id":"1","access_token":"t"}`)
	if err != nil || session.ValidationKey != "" {
		t.Fatalf("optional validation key = (%+v, %v)", session, err)
	}

	for _, tc := range []struct{ name, raw string }{
		{name: "empty", raw: ""},
		{name: "not JSON", raw: "<html>"},
		{name: "wrong version", raw: `{"version":2,"user_id":"1","access_token":"t"}`},
		{name: "missing user", raw: `{"version":1,"access_token":"t"}`},
		{name: "dot user", raw: `{"version":1,"user_id":".","access_token":"t"}`},
		{name: "bad user", raw: `{"version":1,"user_id":"a b","access_token":"t"}`},
		{name: "empty token", raw: `{"version":1,"user_id":"1","access_token":""}`},
		{name: "multiline token", raw: "{\"version\":1,\"user_id\":\"1\",\"access_token\":\"a\\nb\"}"},
		{name: "bad key", raw: "{\"version\":1,\"user_id\":\"1\",\"access_token\":\"t\",\"validation_key\":\"a\\nb\"}"},
		{name: "oversized", raw: `{"version":1,"user_id":"1","access_token":"` + strings.Repeat("t", wbSessionLimit) + `"}`},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if _, err := parsePageSession(tc.raw); err == nil {
				t.Fatalf("parsePageSession(%q) accepted an invalid session", tc.raw)
			}
		})
	}
}

func TestCollectorSavesOnlyOnPrivacyPage(t *testing.T) {
	collector := newSessionCollector()
	collector.learnRequest("/api/platform/v2/users/"+testUser+"/privacySettings", privacyRequestHeaders(testToken, ""))

	// The chat list is not the privacy page: nothing may be delivered yet.
	if collector.privacyPage("https://chat.wb.ru/") {
		t.Fatal("session was saved outside the privacy settings page")
	}
	select {
	case session := <-collector.found:
		t.Fatalf("unexpected session %+v", session)
	default:
	}

	// The token response carries the key that the account request did not.
	collector.learnTokenBody([]byte(`{"accessToken":"` + testToken + `","validationKey":"` + testKey + `"}`))
	if !collector.privacyPage("https://chat.wb.ru/profile/privacySettings") {
		t.Fatal("session was not saved on the privacy settings page")
	}
	session, err := collector.await(context.Background(), nil)
	if err != nil {
		t.Fatalf("await: %v", err)
	}
	if session.UserID != testUser || session.AccessToken != testToken || session.ValidationKey != testKey {
		t.Fatalf("saved session = %+v", session)
	}
	// Delivered exactly once.
	if collector.privacyPage("https://chat.wb.ru/profile/privacySettings") {
		t.Fatal("the same session was delivered twice")
	}
}

func TestCollectorRecoversTheAccountFromTheToken(t *testing.T) {
	// A session restored from cookies: no account request is ever made, but the
	// token is a JWT that names the account.
	payload, err := json.Marshal(map[string]any{"sub": testUser, "exp": 9999999999})
	if err != nil {
		t.Fatal(err)
	}
	jwt := "header." + base64.RawURLEncoding.EncodeToString(payload) + ".signature"

	collector := newSessionCollector()
	collector.learnTokenBody([]byte(`{"accessToken":"` + jwt + `","validationKey":"` + testKey + `"}`))
	if !collector.privacyPage("https://chat.wb.ru/profile/privacySettings") {
		t.Fatal("session was not saved on the privacy settings page")
	}
	session, err := collector.await(context.Background(), nil)
	if err != nil {
		t.Fatalf("await: %v", err)
	}
	if session.UserID != testUser || session.AccessToken != jwt || session.ValidationKey != testKey {
		t.Fatalf("saved session = %+v", session)
	}
}

func TestAccountFromTokenIgnoresForeignClaims(t *testing.T) {
	payload, err := json.Marshal(map[string]any{"sub": "user@example.org", "uid": 42})
	if err != nil {
		t.Fatal(err)
	}
	jwt := "header." + base64.RawURLEncoding.EncodeToString(payload) + ".signature"
	if got := accountFromToken(jwt); got != "42" {
		t.Fatalf("accountFromToken = %q, want 42", got)
	}
	for _, raw := range []string{"", "opaque-token", "a.b", "header.!!!.sig"} {
		if got := accountFromToken(raw); got != "" {
			t.Fatalf("accountFromToken(%q) = %q, want empty", raw, got)
		}
	}
}

func TestCollectorUsesRequestKey(t *testing.T) {
	collector := newSessionCollector()
	collector.learnRequest("/api/platform/v2/users/"+testUser+"/privacySettings", privacyRequestHeaders(testToken, testKey))
	if !collector.privacyPage("https://chat.wb.ru/profile/privacySettings") {
		t.Fatal("session with the request's validation key was not saved")
	}
	session, err := collector.await(context.Background(), nil)
	if err != nil || session.ValidationKey != testKey {
		t.Fatalf("await = (%+v, %v)", session, err)
	}
}

func TestCollectorDropsKeyOfAnotherToken(t *testing.T) {
	collector := newSessionCollector()
	collector.learnTokenBody([]byte(`{"accessToken":"` + testToken + `","validationKey":"` + testKey + `"}`))
	// A different token must not inherit the key of the first one.
	collector.learnRequest("/api/platform/v2/users/"+testUser+"/privacySettings", privacyRequestHeaders("other-token", ""))
	if !collector.privacyPage("https://chat.wb.ru/profile/privacySettings") {
		t.Fatal("session was not saved")
	}
	session, err := collector.await(context.Background(), nil)
	if err != nil || session.AccessToken != "other-token" || session.ValidationKey != "" {
		t.Fatalf("await = (%+v, %v)", session, err)
	}
}

func TestCollectorAcceptsPageSession(t *testing.T) {
	collector := newSessionCollector()
	raw, err := json.Marshal(wbSession{1, testUser, testToken, testKey})
	if err != nil {
		t.Fatal(err)
	}
	if !collector.acceptPageSession("ignored", string(raw)) {
		t.Fatal("a valid page session was rejected")
	}
	if collector.acceptPageSession(string(raw)) {
		t.Fatal("the same page session was accepted twice")
	}
	session, err := collector.await(context.Background(), nil)
	if err != nil || session.UserID != testUser {
		t.Fatalf("await = (%+v, %v)", session, err)
	}
}

func TestCollectorRejectsMalformedPageSession(t *testing.T) {
	collector := newSessionCollector()
	for _, args := range [][]any{nil, {42}, {""}, {`{"version":1}`}} {
		if collector.acceptPageSession(args...) {
			t.Fatalf("acceptPageSession(%v) accepted a malformed payload", args)
		}
	}
}

func TestAwaitStopsWithTheWindow(t *testing.T) {
	collector := newSessionCollector()
	closed := make(chan struct{})
	close(closed)
	if _, err := collector.await(context.Background(), closed); !errors.Is(err, errSessionNotReceived) {
		t.Fatalf("await closed = %v, want errSessionNotReceived", err)
	}

	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err := collector.await(ctx, make(chan struct{})); !errors.Is(err, errSessionNotReceived) {
		t.Fatalf("await cancelled = %v, want errSessionNotReceived", err)
	}
}

func TestWriteSessionFile(t *testing.T) {
	directory := t.TempDir()
	path := filepath.Join(directory, "nested", "session.wb-session")
	if err := writeSessionFile(path, []byte(`{"version":1}`)); err != nil {
		t.Fatalf("writeSessionFile: %v", err)
	}
	info, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode().Perm() != 0o600 {
		t.Fatalf("permissions = %o, want 600", info.Mode().Perm())
	}
	// A second write replaces the file instead of appending to it.
	if err := writeSessionFile(path, []byte(`{"version":1,"user_id":"1"}`)); err != nil {
		t.Fatalf("second writeSessionFile: %v", err)
	}
	data, err := os.ReadFile(path)
	if err != nil || !strings.Contains(string(data), `"user_id":"1"`) {
		t.Fatalf("contents = %q (%v)", data, err)
	}
	entries, err := os.ReadDir(filepath.Dir(path))
	if err != nil {
		t.Fatal(err)
	}
	if len(entries) != 1 {
		t.Fatalf("temporary files left behind: %v", entries)
	}
}

func TestPollURLChecksEveryTick(t *testing.T) {
	collector := newSessionCollector()
	collector.learnRequest("/api/platform/v2/users/"+testUser+"/privacySettings", privacyRequestHeaders(testToken, testKey))
	stop := make(chan struct{})
	var seen int
	go collector.pollURL(time.Millisecond, func() string {
		seen++
		return "https://chat.wb.ru/profile/privacySettings"
	}, stop)
	defer close(stop)
	select {
	case session := <-collector.found:
		if session.UserID != testUser {
			t.Fatalf("session = %+v", session)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("the address poll never saved the session")
	}
}

// The desktop helper embeds the script, the phone WebViews load the Flutter
// asset: both must stay one implementation.
func TestScriptMatchesFlutterAsset(t *testing.T) {
	asset := filepath.Join("..", "..", "Frontend", "auth", "wb_chat_session.js")
	data, err := os.ReadFile(asset)
	if err != nil {
		t.Fatalf("read %s: %v", asset, err)
	}
	if string(data) != wbChatSessionScript {
		t.Fatalf("%s differs from the embedded helper script: copy it over after editing one of them", asset)
	}
	for _, marker := range []string{"'/profile/privacySettings'", "setInterval(tick", "3000"} {
		if !strings.Contains(wbChatSessionScript, marker) {
			t.Fatalf("the page script no longer contains %q", marker)
		}
	}
}
