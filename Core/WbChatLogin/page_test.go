// SPDX-License-Identifier: Apache-2.0

package main

import "testing"

func TestIsPrivacyPage(t *testing.T) {
	for _, tc := range []struct {
		name string
		url  string
		want bool
	}{
		{name: "privacy settings", url: "https://chat.wb.ru/profile/privacySettings", want: true},
		{name: "trailing slash", url: "https://chat.wb.ru/profile/privacySettings/", want: true},
		{name: "query", url: "https://chat.wb.ru/profile/privacySettings?tab=account", want: true},
		{name: "fragment", url: "https://chat.wb.ru/profile/privacySettings#top", want: true},
		{name: "chat list", url: "https://chat.wb.ru/", want: false},
		{name: "other profile page", url: "https://chat.wb.ru/profile", want: false},
		{name: "prefix only", url: "https://chat.wb.ru/profile/privacySettingsExtra", want: false},
		{name: "HTTP", url: "http://chat.wb.ru/profile/privacySettings", want: false},
		{name: "foreign host", url: "https://chat.wb.ru.example.org/profile/privacySettings", want: false},
		{name: "userinfo", url: "https://user@chat.wb.ru/profile/privacySettings", want: false},
		{name: "empty", url: "", want: false},
		{name: "garbage", url: "://", want: false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if got := isPrivacyPage(tc.url); got != tc.want {
				t.Fatalf("isPrivacyPage(%q) = %t, want %t", tc.url, got, tc.want)
			}
		})
	}
}

func TestResponsePath(t *testing.T) {
	for _, tc := range []struct {
		url  string
		want string
	}{
		{url: "https://chat.wb.ru/oauth-bff/api/v1/token", want: wbTokenPath},
		{url: "https://chat.wb.ru/api/platform/v2/users/42/privacySettings", want: "/api/platform/v2/users/42/privacySettings"},
		{url: "https://chat.wb.ru.example.org/oauth-bff/api/v1/token", want: ""},
		{url: "https://user@chat.wb.ru/oauth-bff/api/v1/token", want: ""},
		{url: "http://chat.wb.ru/oauth-bff/api/v1/token", want: ""},
	} {
		if got := responsePath(tc.url); got != tc.want {
			t.Fatalf("responsePath(%q) = %q, want %q", tc.url, got, tc.want)
		}
	}
}
