// SPDX-License-Identifier: Apache-2.0

package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

// assignment is a validated TURN assignment produced by the MAX page. The
// password and the username are credentials: they are written to max-turn.json
// and never printed.
type assignment struct {
	ConversationID string
	Username       string
	Password       string
	URLs           []string
	STUN           []string
	ExpiresAt      int64
}

// assignmentFile is the on-disk schema shared with the Android bridge
// (MaxTurnBridge.writeAssignment) and the ToTS core, which reads max-turn.json.
// Field order is fixed by the struct so the file stays byte-stable.
type assignmentFile struct {
	OK             bool     `json:"ok"`
	GroupID        string   `json:"group_id"`
	ConversationID string   `json:"conversation_id"`
	Username       string   `json:"username"`
	Password       string   `json:"password"`
	URLs           []string `json:"urls"`
	STUN           []string `json:"stun"`
	ExpiresAt      int64    `json:"expires_at"`
}

// file renders the assignment for the given bound group. Empty lists are
// written as [] rather than null, matching the Android bridge.
func (a assignment) file(group string) assignmentFile {
	return assignmentFile{
		OK:             true,
		GroupID:        group,
		ConversationID: a.ConversationID,
		Username:       a.Username,
		Password:       a.Password,
		URLs:           nonNil(a.URLs),
		STUN:           nonNil(a.STUN),
		ExpiresAt:      a.ExpiresAt,
	}
}

func nonNil(items []string) []string {
	if items == nil {
		return []string{}
	}
	return items
}

// parseAssignment turns the value returned by max_turn.js into a usable
// assignment. `now` is a parameter so the expiry rule is testable.
func parseAssignment(value any, now time.Time) (assignment, error) {
	object, err := assignmentObject(value)
	if err != nil {
		return assignment{}, err
	}
	if ok, _ := object["ok"].(bool); !ok {
		stage := stringValue(object, "stage")
		if stage == "" {
			stage = "unknown"
		}
		return assignment{}, fmt.Errorf("MAX не выдал назначение на шаге %s", stage)
	}

	result := assignment{
		ConversationID: stringValue(object, "conversation_id"),
		Username:       stringValue(object, "username"),
		Password:       stringValue(object, "password"),
		STUN:           stunList(object["stun"]),
	}
	if result.Username == "" || result.Password == "" {
		return assignment{}, errors.New("MAX вернул пустые TURN-креденшелы")
	}
	result.URLs = turnList(object["urls"])
	if len(result.URLs) == 0 {
		return assignment{}, errors.New("MAX не вернул ни одного TURN-адреса")
	}
	expiresAt, err := usernameExpiry(result.Username)
	if err != nil {
		return assignment{}, err
	}
	if expiresAt <= now.Unix() {
		return assignment{}, errors.New("TURN-креденшелы MAX уже истекли")
	}
	result.ExpiresAt = expiresAt
	return result, nil
}

// assignmentObject accepts the object Playwright decodes from the page and,
// defensively, the JSON string older shim builds returned.
func assignmentObject(value any) (map[string]any, error) {
	switch typed := value.(type) {
	case map[string]any:
		return typed, nil
	case string:
		var object map[string]any
		if err := json.Unmarshal([]byte(typed), &object); err != nil {
			return nil, fmt.Errorf("ответ MAX не разобран: %w", err)
		}
		return object, nil
	default:
		return nil, errors.New("ответ MAX не является объектом")
	}
}

func stringValue(object map[string]any, key string) string {
	text, _ := object[key].(string)
	return strings.TrimSpace(text)
}

func stringList(value any) []string {
	var items []any
	switch typed := value.(type) {
	case []any:
		items = typed
	case []string:
		items = make([]any, 0, len(typed))
		for _, item := range typed {
			items = append(items, item)
		}
	default:
		return nil
	}
	out := make([]string, 0, len(items))
	for _, item := range items {
		if text, ok := item.(string); ok {
			out = append(out, strings.TrimSpace(text))
		}
	}
	return out
}

// turnList keeps only TURN URIs. A MAX answer may carry STUN, TCP or empty
// entries next to the UDP relays; consumers expect TURN only.
func turnList(value any) []string {
	items := stringList(value)
	out := make([]string, 0, len(items))
	for _, item := range items {
		if isTurnURL(item) {
			out = append(out, item)
		}
	}
	return out
}

// stunList keeps only STUN URIs; the list may be empty.
func stunList(value any) []string {
	items := stringList(value)
	out := make([]string, 0, len(items))
	for _, item := range items {
		if isSTUNURL(item) {
			out = append(out, item)
		}
	}
	return out
}

func isTurnURL(url string) bool {
	lower := strings.ToLower(url)
	return strings.HasPrefix(lower, "turn:") || strings.HasPrefix(lower, "turns:")
}

func isSTUNURL(url string) bool {
	lower := strings.ToLower(url)
	return strings.HasPrefix(lower, "stun:") || strings.HasPrefix(lower, "stuns:")
}

// usernameExpiry reads the UNIX timestamp okcdn prefixes TURN usernames with:
// "<expires_at>:<login>". Credentials without it cannot be scheduled, so they
// are rejected instead of being written with a bogus expiry.
func usernameExpiry(username string) (int64, error) {
	prefix, _, _ := strings.Cut(username, ":")
	stamp, err := strconv.ParseInt(strings.TrimSpace(prefix), 10, 64)
	if err != nil {
		return 0, errors.New("TURN username MAX без метки времени")
	}
	return stamp, nil
}

// writeAssignmentFile stores the assignment atomically: a staging file in the
// same directory is renamed over the target, so a reader never sees a partial
// JSON document. The file holds credentials, hence 0600.
func writeAssignmentFile(path string, file assignmentFile) error {
	data, err := json.Marshal(file)
	if err != nil {
		return fmt.Errorf("max-turn.json: %w", err)
	}
	directory := filepath.Dir(path)
	if err := os.MkdirAll(directory, 0o700); err != nil {
		return fmt.Errorf("каталог max-turn.json: %w", err)
	}
	staging, err := os.CreateTemp(directory, ".max-turn.*.json")
	if err != nil {
		return fmt.Errorf("временный max-turn.json: %w", err)
	}
	name := staging.Name()
	defer func() { _ = os.Remove(name) }()
	if _, err := staging.Write(data); err != nil {
		_ = staging.Close()
		return fmt.Errorf("запись max-turn.json: %w", err)
	}
	if err := staging.Sync(); err != nil {
		_ = staging.Close()
		return fmt.Errorf("запись max-turn.json: %w", err)
	}
	if err := staging.Chmod(0o600); err != nil {
		_ = staging.Close()
		return fmt.Errorf("права max-turn.json: %w", err)
	}
	if err := staging.Close(); err != nil {
		return fmt.Errorf("закрытие max-turn.json: %w", err)
	}
	if err := os.Rename(name, path); err != nil {
		return fmt.Errorf("публикация max-turn.json: %w", err)
	}
	return nil
}
