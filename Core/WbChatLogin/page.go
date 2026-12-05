// SPDX-License-Identifier: Apache-2.0

package main

import (
	"net/url"
	"strings"
)

const (
	wbOrigin      = "https://chat.wb.ru"
	wbTokenPath   = "/oauth-bff/api/v1/token"
	wbPrivacyPath = "/profile/privacySettings"
)

// isPrivacyPage reports whether raw is the account privacy settings page. It is
// the only address on which a session is captured, on every platform.
func isPrivacyPage(raw string) bool {
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil || u.Scheme != "https" || u.Host != "chat.wb.ru" || u.User != nil {
		return false
	}
	return strings.TrimRight(u.Path, "/") == wbPrivacyPath
}

// responsePath returns the path of a chat.wb.ru response, or "" for any other
// origin. Query strings and fragments are ignored on purpose: they may carry
// application data and never identify the endpoint.
func responsePath(raw string) string {
	u, err := url.Parse(raw)
	if err != nil || u.Scheme != "https" || u.Host != "chat.wb.ru" || u.User != nil {
		return ""
	}
	return u.Path
}
