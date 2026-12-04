// SPDX-License-Identifier: Apache-2.0

package main

import (
	"bytes"
	"errors"
	"testing"
)

func TestRun(t *testing.T) {
	const settings = "https://chat.wb.ru/test-settings"
	tests := []struct {
		name        string
		args        []string
		openErr     error
		wantURL     string
		wantInstall bool
		wantSession string
		wantCode    int
	}{
		{name: "login", wantURL: wbChatURL},
		{name: "save session", args: []string{"--session-path", "test.wb-session"}, wantURL: wbChatURL, wantSession: "test.wb-session"},
		{name: "cancel session", openErr: errSessionNotReceived, wantURL: wbChatURL, wantCode: 3},
		{name: "install browser", args: []string{"--install-browser"}, wantURL: wbChatURL, wantInstall: true},
		{name: "confirmed target fixture", args: []string{"--privacy-url", settings}, wantURL: settings},
		{name: "foreign site", args: []string{"--privacy-url", "https://chat.wb.ru.example.org/privacy"}, wantCode: 2},
		{name: "HTTP", args: []string{"--privacy-url", "http://chat.wb.ru/privacy"}, wantCode: 2},
		{name: "userinfo", args: []string{"--privacy-url", "https://name@chat.wb.ru/privacy"}, wantCode: 2},
		{name: "query data", args: []string{"--privacy-url", "https://chat.wb.ru/privacy?some=thing"}, wantCode: 2},
		{name: "launch error", openErr: errors.New("test error"), wantURL: wbChatURL, wantCode: 1},
		{name: "help", args: []string{"--help"}},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			var output bytes.Buffer
			var gotURL string
			var gotInstall bool
			var gotSession string
			code := run(tt.args, &output, func(target string, installOnly bool, sessionPath string) error {
				gotURL = target
				gotInstall = installOnly
				gotSession = sessionPath
				return tt.openErr
			})
			if code != tt.wantCode || gotURL != tt.wantURL || gotInstall != tt.wantInstall || gotSession != tt.wantSession {
				t.Fatalf("run() launched %q (install %t) and returned %d, want %q (%t) and %d (%s)", gotURL, gotInstall, code, tt.wantURL, tt.wantInstall, tt.wantCode, &output)
			}
		})
	}
}
