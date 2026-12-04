// SPDX-License-Identifier: Apache-2.0

package main

import (
	"errors"
	"testing"
)

func TestOpenPrivacyAfterLogin(t *testing.T) {
	for _, tt := range []struct {
		name, current, want string
		waitErr             error
	}{
		{name: "signed in", current: wbChatURL, want: "https://chat.wb.ru/profile/privacySettings"},
		{name: "already there", current: wbPrivacyURL},
		{name: "sign-in not confirmed", current: wbChatURL, waitErr: errors.New("page closed")},
		{name: "external sign-in", current: "https://id.wb.ru/"},
		{name: "unrelated site", current: "https://chat.wb.ru.example.org/"},
		{name: "non-HTTPS", current: "http://chat.wb.ru/"},
	} {
		t.Run(tt.name, func(t *testing.T) {
			got := ""
			openPrivacyAfterLogin(func() error { return tt.waitErr }, func() string { return tt.current },
				func(target string) { got = target })
			if got != tt.want {
				t.Fatalf("navigation = %q, want %q", got, tt.want)
			}
		})
	}
}
