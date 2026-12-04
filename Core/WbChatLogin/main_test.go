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
		name     string
		args     []string
		openErr  error
		wantURL  string
		wantCode int
	}{
		{name: "login", wantURL: wbChatURL},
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
			code := run(tt.args, &output, func(target string) error {
				gotURL = target
				return tt.openErr
			})
			if code != tt.wantCode || gotURL != tt.wantURL {
				t.Fatalf("run() launched %q and returned %d, want %q and %d (%s)", gotURL, code, tt.wantURL, tt.wantCode, &output)
			}
		})
	}
}
