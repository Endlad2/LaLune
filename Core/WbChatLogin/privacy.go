// SPDX-License-Identifier: Apache-2.0

package main

import "net/url"

const privacyPath = "/profile/privacySettings"
const wbPrivacyURL = "https://chat.wb.ru" + privacyPath

// Only navigate after the web app exposes its signed-in navigation. Leave
// links to other origins untouched (including login and verification pages).
func openPrivacyAfterLogin(waitForSignedIn func() error, currentURL func() string, navigate func(string)) {
	if waitForSignedIn() != nil {
		return
	}
	current, err := url.Parse(currentURL())
	if err != nil || current.Scheme != "https" || current.Host != "chat.wb.ru" ||
		current.User != nil || current.Path == privacyPath {
		return
	}
	navigate(wbPrivacyURL)
}
