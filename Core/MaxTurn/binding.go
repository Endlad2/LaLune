// SPDX-License-Identifier: Apache-2.0

package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"os"
	"regexp"
	"strings"
)

// maxGroupURL is the MAX web application address; the bound group is appended
// to it. It matches what the Android bridge and the ToTS provider open.
const maxGroupURL = "https://web.max.ru/"

// groupPattern is the only group form LaLune accepts: a negative MAX chat id.
var groupPattern = regexp.MustCompile(`^-[0-9]{1,19}$`)

// bindingFile mirrors max-binding.json written by the «Привязать» screen.
// Both fields carry the same group; older files may have only one of them.
type bindingFile struct {
	GroupURL string `json:"group_url"`
	GroupID  string `json:"group_id"`
}

// readBinding loads max-binding.json and returns the bound group ("-123").
func readBinding(path string) (string, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return "", fmt.Errorf("max-binding.json: %w", err)
	}
	return parseBinding(data)
}

// parseBinding accepts either field of the binding and rejects everything that
// is not a group id: a URL of another host, a positive id, too many digits.
func parseBinding(data []byte) (string, error) {
	var binding bindingFile
	if err := json.Unmarshal(data, &binding); err != nil {
		return "", fmt.Errorf("max-binding.json: %w", err)
	}
	for _, candidate := range []string{binding.GroupID, binding.GroupURL} {
		if group := groupFromValue(candidate); group != "" {
			return group, nil
		}
	}
	return "", errors.New("max-binding.json: нет группы вида -[0-9]{1,19} в group_id или group_url")
}

// groupFromValue normalises either a bare group id ("-123") or a MAX address
// ("https://web.max.ru/-123", with or without a trailing slash) and returns ""
// when the value is not a group.
func groupFromValue(raw string) string {
	value := strings.TrimSpace(raw)
	if value == "" {
		return ""
	}
	lower := strings.ToLower(value)
	switch {
	case strings.HasPrefix(lower, "https://"), strings.HasPrefix(lower, "http://"):
		if group := groupFromURL(value); group != "" {
			return group
		}
		// A stored binding may still carry a plain-http address.
		if strings.HasPrefix(lower, "http://") {
			return groupFromURL("https://" + value[len("http://"):])
		}
		return ""
	case strings.HasPrefix(lower, "web.max.ru/"):
		return groupFromPath(value[len("web.max.ru/"):])
	}
	return groupFromPath(value)
}

// groupFromURL extracts the group from a MAX address, as seen in the page
// address bar. Only https on web.max.ru counts, and only a path that is exactly
// one group: "/chats", "/-abc", other hosts and deeper paths are ignored. A
// query string or a fragment is allowed and ignored.
func groupFromURL(raw string) string {
	parsed, err := url.Parse(strings.TrimSpace(raw))
	if err != nil {
		return ""
	}
	if !strings.EqualFold(parsed.Scheme, "https") {
		return ""
	}
	if !strings.EqualFold(parsed.Hostname(), "web.max.ru") {
		return ""
	}
	return groupFromPath(parsed.Path)
}

// groupFromPath accepts "/-123", "-123", "/-123/" and rejects everything else.
func groupFromPath(path string) string {
	group := strings.Trim(strings.TrimSpace(path), "/")
	if !groupPattern.MatchString(group) {
		return ""
	}
	return group
}
