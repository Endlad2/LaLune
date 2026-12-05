// SPDX-License-Identifier: Apache-2.0

package main

import (
	"bytes"
	"errors"
	"testing"
)

func TestRun(t *testing.T) {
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
		{name: "cancel session", args: []string{"--session-path", "test.wb-session"}, openErr: errSessionNotReceived, wantURL: wbChatURL, wantSession: "test.wb-session", wantCode: 3},
		{name: "install browser", args: []string{"--install-browser"}, wantURL: wbChatURL, wantInstall: true},
		{name: "install and session", args: []string{"--install-browser", "--session-path", "test"}, wantCode: 2},
		{name: "unexpected argument", args: []string{"privacy-url"}, wantCode: 2},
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
				t.Fatalf("run() launched %q (install %t, session %q) and returned %d, want %q (%t, %q) and %d (%s)",
					gotURL, gotInstall, gotSession, code, tt.wantURL, tt.wantInstall, tt.wantSession, tt.wantCode, &output)
			}
		})
	}
}
