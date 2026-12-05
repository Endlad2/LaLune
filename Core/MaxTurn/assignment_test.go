// SPDX-License-Identifier: Apache-2.0

package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"
)

// now is the fixed clock used by the validation tests. The username stamp in
// goodValue is 1893456000, one thousand seconds later.
var now = time.Unix(1893455000, 0)

func goodValue() map[string]any {
	return map[string]any{
		"ok":              true,
		"conversation_id": "0f8fad5b-d9cb-469f-a165-70867728950e",
		"username":        "1893456000:lalune",
		"password":        "s3cret",
		"urls": []any{
			"turn:turn.example.com:3478?transport=udp",
			"turn:turn2.example.com:3478",
			"stun:stun.example.com:3478",
		},
		"stun": []any{"stun:stun.example.com:3478"},
	}
}

func TestParseAssignment(t *testing.T) {
	result, err := parseAssignment(goodValue(), now)
	if err != nil {
		t.Fatalf("parseAssignment: %v", err)
	}
	if result.Username != "1893456000:lalune" || result.Password != "s3cret" {
		t.Fatalf("credentials not copied: %+v", result)
	}
	if result.ConversationID != "0f8fad5b-d9cb-469f-a165-70867728950e" {
		t.Fatalf("conversation_id = %q", result.ConversationID)
	}
	if result.ExpiresAt != 1893456000 {
		t.Fatalf("expires_at = %d, want 1893456000", result.ExpiresAt)
	}
	if len(result.URLs) != 2 || result.URLs[0] != "turn:turn.example.com:3478?transport=udp" {
		t.Fatalf("urls = %v, want the two TURN entries", result.URLs)
	}
	if len(result.STUN) != 1 || result.STUN[0] != "stun:stun.example.com:3478" {
		t.Fatalf("stun = %v", result.STUN)
	}
}

func TestParseAssignmentAcceptsTURNSAndJSONString(t *testing.T) {
	value := goodValue()
	value["urls"] = []any{"turns:turn.example.com:443?transport=tcp", "TURN:upper.example.com:3478"}
	result, err := parseAssignment(value, now)
	if err != nil {
		t.Fatalf("parseAssignment: %v", err)
	}
	if len(result.URLs) != 2 {
		t.Fatalf("urls = %v, want both turns:/TURN: entries", result.URLs)
	}

	encoded, err := json.Marshal(goodValue())
	if err != nil {
		t.Fatal(err)
	}
	if _, err := parseAssignment(string(encoded), now); err != nil {
		t.Fatalf("parseAssignment(JSON string): %v", err)
	}
}

func TestParseAssignmentRejects(t *testing.T) {
	tests := []struct {
		name    string
		mutate  func(map[string]any)
		wantSub string
	}{
		{name: "ok false", mutate: func(v map[string]any) {
			v["ok"] = false
			v["stage"] = "turn"
		}, wantSub: "turn"},
		{name: "ok missing", mutate: func(v map[string]any) { delete(v, "ok") }, wantSub: "unknown"},
		{name: "no username", mutate: func(v map[string]any) { v["username"] = "" }, wantSub: "креденшелы"},
		{name: "no password", mutate: func(v map[string]any) { v["password"] = "" }, wantSub: "креденшелы"},
		{name: "no urls", mutate: func(v map[string]any) { v["urls"] = []any{} }, wantSub: "TURN-адрес"},
		{name: "only stun urls", mutate: func(v map[string]any) {
			v["urls"] = []any{"stun:stun.example.com:3478"}
		}, wantSub: "TURN-адрес"},
		{name: "expired", mutate: func(v map[string]any) {
			v["username"] = "1893454000:lalune"
		}, wantSub: "истекли"},
		{name: "no timestamp", mutate: func(v map[string]any) {
			v["username"] = "lalune"
		}, wantSub: "метки времени"},
		{name: "bad timestamp", mutate: func(v map[string]any) {
			v["username"] = "soon:lalune"
		}, wantSub: "метки времени"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			value := goodValue()
			tt.mutate(value)
			result, err := parseAssignment(value, now)
			if err == nil {
				t.Fatalf("parseAssignment(%v) = %+v, want an error", value, result)
			}
			if !strings.Contains(err.Error(), tt.wantSub) {
				t.Fatalf("error %q does not mention %q", err, tt.wantSub)
			}
		})
	}
}

func TestParseAssignmentRejectsNonObject(t *testing.T) {
	for _, value := range []any{nil, 42, []any{}, map[string]any{"ok": "true"}} {
		if _, err := parseAssignment(value, now); err == nil {
			t.Fatalf("parseAssignment(%v) succeeded, want an error", value)
		}
	}
}

func TestAssignmentFileSchema(t *testing.T) {
	result, err := parseAssignment(goodValue(), now)
	if err != nil {
		t.Fatalf("parseAssignment: %v", err)
	}
	data, err := json.Marshal(result.file("-80425095163241"))
	if err != nil {
		t.Fatal(err)
	}
	want := `{"ok":true,"group_id":"-80425095163241","conversation_id":"0f8fad5b-d9cb-469f-a165-70867728950e",` +
		`"username":"1893456000:lalune","password":"s3cret",` +
		`"urls":["turn:turn.example.com:3478?transport=udp","turn:turn2.example.com:3478"],` +
		`"stun":["stun:stun.example.com:3478"],"expires_at":1893456000}`
	if string(data) != want {
		t.Fatalf("schema mismatch:\n got %s\nwant %s", data, want)
	}

	var decoded map[string]any
	if err := json.Unmarshal(data, &decoded); err != nil {
		t.Fatalf("max-turn.json is not valid JSON: %v", err)
	}
	for _, key := range []string{"ok", "group_id", "conversation_id", "username", "password", "urls", "stun", "expires_at"} {
		if _, ok := decoded[key]; !ok {
			t.Fatalf("max-turn.json lacks %q: %s", key, data)
		}
	}
}

func TestAssignmentFileEmptyLists(t *testing.T) {
	data, err := json.Marshal(assignment{Username: "1:u", Password: "p", ExpiresAt: 1}.file("-1"))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(data), `"urls":[]`) || !strings.Contains(string(data), `"stun":[]`) {
		t.Fatalf("empty lists are not []: %s", data)
	}
}

func TestWriteAssignmentFile(t *testing.T) {
	directory := t.TempDir()
	path := filepath.Join(directory, "nested", "max-turn.json")
	file := assignmentFile{
		OK:             true,
		GroupID:        "-123",
		ConversationID: "conv",
		Username:       "1893456000:u",
		Password:       "pass",
		URLs:           []string{"turn:turn.example.com:3478"},
		STUN:           []string{},
		ExpiresAt:      1893456000,
	}
	if err := writeAssignmentFile(path, file); err != nil {
		t.Fatalf("writeAssignmentFile: %v", err)
	}

	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("read max-turn.json: %v", err)
	}
	want := `{"ok":true,"group_id":"-123","conversation_id":"conv","username":"1893456000:u",` +
		`"password":"pass","urls":["turn:turn.example.com:3478"],"stun":[],"expires_at":1893456000}`
	if string(data) != want {
		t.Fatalf("max-turn.json = %s, want %s", data, want)
	}

	entries, err := os.ReadDir(filepath.Dir(path))
	if err != nil {
		t.Fatal(err)
	}
	if len(entries) != 1 || entries[0].Name() != "max-turn.json" {
		t.Fatalf("staging files left behind: %v", entries)
	}

	if runtime.GOOS != "windows" {
		info, err := os.Stat(path)
		if err != nil {
			t.Fatal(err)
		}
		if mode := info.Mode().Perm(); mode != 0o600 {
			t.Fatalf("max-turn.json mode = %o, want 600", mode)
		}
	}
}

func TestWriteAssignmentFileOverwrites(t *testing.T) {
	path := filepath.Join(t.TempDir(), "max-turn.json")
	first := assignmentFile{OK: true, GroupID: "-1", Username: "1:a", Password: "first", ExpiresAt: 1}
	second := assignmentFile{OK: true, GroupID: "-1", Username: "2:b", Password: "second", ExpiresAt: 2}
	if err := writeAssignmentFile(path, first); err != nil {
		t.Fatal(err)
	}
	if err := writeAssignmentFile(path, second); err != nil {
		t.Fatal(err)
	}
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var decoded assignmentFile
	if err := json.Unmarshal(data, &decoded); err != nil {
		t.Fatalf("max-turn.json is not valid JSON: %v", err)
	}
	if decoded.Password != "second" || decoded.ExpiresAt != 2 {
		t.Fatalf("overwrite kept the old assignment: %+v", decoded)
	}
}
