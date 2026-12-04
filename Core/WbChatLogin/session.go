// SPDX-License-Identifier: Apache-2.0

package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strings"

	"github.com/mxschmitt/playwright-go"
)

var errSessionNotReceived = errors.New("вход в ВБ Чат не завершён")

const wbTokenPath = "/oauth-bff/api/v1/token"
const wbSessionLimit = 32 * 1024

var wbPrivacyPath = regexp.MustCompile(`^/api/platform/v2/users/([A-Za-z0-9_.:-]{1,256})/privacySettings$`)
var wbSecret = regexp.MustCompile(`^[!-~]+$`)

type wbSession struct {
	Version       int    `json:"version"`
	UserID        string `json:"user_id"`
	AccessToken   string `json:"access_token"`
	ValidationKey string `json:"validation_key"`
}

func wbResponsePath(raw string) string {
	u, err := url.Parse(raw)
	if err != nil || u.Scheme != "https" || u.Host != "chat.wb.ru" || u.User != nil {
		return ""
	}
	return u.Path
}

func watchSession(browser playwright.BrowserContext) <-chan playwright.Request {
	requests := make(chan playwright.Request, 32)
	browser.OnRequestFinished(func(request playwright.Request) {
		path := wbResponsePath(request.URL())
		if path == wbTokenPath || (request.Method() == "GET" && wbPrivacyPath.MatchString(path)) {
			select {
			case requests <- request:
			default:
			}
		}
	})
	return requests
}

func saveSessionAfterLogin(ctx context.Context, closed <-chan struct{}, requests <-chan playwright.Request, sessionPath string) error {
	var candidate wbSession
	var lastToken, lastKey string
	for {
		select {
		case <-ctx.Done():
			return errSessionNotReceived
		case <-closed:
			return errSessionNotReceived
		case request := <-requests:
			response, err := request.Response()
			if err != nil || response == nil || response.Status() != 200 {
				continue
			}
			path := wbResponsePath(request.URL())
			if path == wbTokenPath {
				var auth struct {
					AccessToken   string `json:"accessToken"`
					ValidationKey string `json:"validationKey"`
				}
				if body, err := response.Body(); err == nil && len(body) <= wbSessionLimit &&
					json.Unmarshal(body, &auth) == nil && wbSecret.MatchString(auth.AccessToken) &&
					wbSecret.MatchString(auth.ValidationKey) {
					lastToken, lastKey = auth.AccessToken, auth.ValidationKey
				}
			} else {
				user := wbPrivacyPath.FindStringSubmatch(path)[1]
				if user == "." || user == ".." {
					continue
				}
				headers, err := request.AllHeaders()
				token, bearer := strings.CutPrefix(headers["authorization"], "Bearer ")
				if err != nil || !bearer || !wbSecret.MatchString(token) {
					continue
				}
				candidate = wbSession{1, user, token, headers["x-wbid-sdk-validation-key"]}
			}
			if candidate.AccessToken != "" && candidate.AccessToken == lastToken && candidate.ValidationKey == "" {
				candidate.ValidationKey = lastKey
			}
			if !wbSecret.MatchString(candidate.ValidationKey) {
				continue
			}
			data, err := json.Marshal(candidate)
			if err != nil || len(data) > wbSessionLimit {
				return fmt.Errorf("некорректная сессия ВБ Чата")
			}
			return writeSessionFile(sessionPath, data)
		}
	}
}

func writeSessionFile(path string, data []byte) error {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return fmt.Errorf("создание каталога %s: %w", dir, err)
	}

	tmp, err := os.CreateTemp(dir, ".lalune-auth-*")
	if err != nil {
		return fmt.Errorf("создание временного файла в %s: %w", dir, err)
	}
	tmpName := tmp.Name()
	// Remove the temporary file on every failure path; after a successful
	// rename this is a no-op.
	defer func() { _ = os.Remove(tmpName) }()

	if err := tmp.Chmod(0o600); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("установка прав 0600: %w", err)
	}
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("запись временного файла: %w", err)
	}
	if err := tmp.Close(); err != nil {
		return fmt.Errorf("закрытие временного файла: %w", err)
	}
	if err := os.Rename(tmpName, path); err != nil {
		return fmt.Errorf("перемещение временного файла в %s: %w", path, err)
	}
	return nil
}
