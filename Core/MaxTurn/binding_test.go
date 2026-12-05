// SPDX-License-Identifier: Apache-2.0

package main

import (
	"os"
	"path/filepath"
	"testing"
)

func TestParseBinding(t *testing.T) {
	tests := []struct {
		name    string
		body    string
		want    string
		wantErr bool
	}{
		{name: "group id", body: `{"group_id":"-80425095163241"}`, want: "-80425095163241"},
		{name: "group url", body: `{"group_url":"https://web.max.ru/-80425095163241"}`, want: "-80425095163241"},
		{name: "group url trailing slash", body: `{"group_url":"https://web.max.ru/-80425095163241/"}`, want: "-80425095163241"},
		{name: "group id wins", body: `{"group_url":"https://web.max.ru/-1","group_id":"-2"}`, want: "-2"},
		{name: "url when id invalid", body: `{"group_id":"123","group_url":"https://web.max.ru/-7"}`, want: "-7"},
		{name: "short group", body: `{"group_id":"-1"}`, want: "-1"},
		{name: "19 digits", body: `{"group_id":"-1234567890123456789"}`, want: "-1234567890123456789"},
		{name: "empty", body: `{}`, wantErr: true},
		{name: "positive id", body: `{"group_id":"123"}`, wantErr: true},
		{name: "missing minus", body: `{"group_id":"80425095163241"}`, wantErr: true},
		{name: "20 digits", body: `{"group_id":"-12345678901234567890"}`, wantErr: true},
		{name: "letters", body: `{"group_id":"-abc"}`, wantErr: true},
		{name: "spaces inside", body: `{"group_id":"-1 2"}`, wantErr: true},
		{name: "wrong host", body: `{"group_url":"https://example.com/-7"}`, wantErr: true},
		{name: "no path", body: `{"group_url":"https://web.max.ru/"}`, wantErr: true},
		{name: "broken json", body: `{`, wantErr: true},
		{name: "number field", body: `{"group_id":-7}`, wantErr: true},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got, err := parseBinding([]byte(tt.body))
			if tt.wantErr {
				if err == nil {
					t.Fatalf("parseBinding(%s) = %q, want an error", tt.body, got)
				}
				return
			}
			if err != nil {
				t.Fatalf("parseBinding(%s): %v", tt.body, err)
			}
			if got != tt.want {
				t.Fatalf("parseBinding(%s) = %q, want %q", tt.body, got, tt.want)
			}
		})
	}
}

func TestGroupFromValue(t *testing.T) {
	tests := []struct {
		raw  string
		want string
	}{
		{"-123", "-123"},
		{" -123 ", "-123"},
		{"https://web.max.ru/-123", "-123"},
		{"https://web.max.ru/-123/", "-123"},
		{"HTTPS://WEB.MAX.RU/-123", "-123"},
		{"http://web.max.ru/-123", "-123"},
		{"web.max.ru/-123", "-123"},
		{"https://web.max.ru/-123?foo=bar", "-123"},
		{"https://web.max.ru/-123/extra", ""},
		{"https://max.ru/-123", ""},
		{"https://web.max.ru/123", ""},
		{"-", ""},
		{"", ""},
	}
	for _, tt := range tests {
		if got := groupFromValue(tt.raw); got != tt.want {
			t.Fatalf("groupFromValue(%q) = %q, want %q", tt.raw, got, tt.want)
		}
	}
}

func TestReadBinding(t *testing.T) {
	directory := t.TempDir()
	path := filepath.Join(directory, "max-binding.json")
	if err := os.WriteFile(path, []byte(`{"group_url":"https://web.max.ru/-80425095163241","group_id":"-80425095163241"}`), 0o600); err != nil {
		t.Fatal(err)
	}
	group, err := readBinding(path)
	if err != nil {
		t.Fatalf("readBinding: %v", err)
	}
	if group != "-80425095163241" {
		t.Fatalf("readBinding = %q", group)
	}

	if _, err := readBinding(filepath.Join(directory, "missing.json")); err == nil {
		t.Fatal("readBinding(missing) succeeded, want an error")
	}
	if err := os.WriteFile(path, []byte(`{"group_id":"123"}`), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := readBinding(path); err == nil {
		t.Fatal("readBinding(invalid group) succeeded, want an error")
	}
}
