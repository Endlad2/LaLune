// SPDX-License-Identifier: Apache-2.0

package main

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/mxschmitt/playwright-go"
)

var errSessionNotReceived = errors.New("вход в ВБ Чат не завершён")

const (
	// The session file never carried more than a few hundred bytes; the limit
	// is kept so a hostile page cannot fill the disk.
	wbSessionLimit = 32 * 1024
	wbPollInterval = 3 * time.Second
)

var (
	wbAccountPath = regexp.MustCompile(`^/api/platform/v2/users/([A-Za-z0-9_.:-]{1,256})(?:/|$)`)
	wbAccountID   = regexp.MustCompile(`^[A-Za-z0-9_.:-]{1,256}$`)
	wbGraphic     = regexp.MustCompile(`^[!-~]+$`)
)

// wbSession is the file ToTS reads (`session.wb-session`).
type wbSession struct {
	Version       int    `json:"version"`
	UserID        string `json:"user_id"`
	AccessToken   string `json:"access_token"`
	ValidationKey string `json:"validation_key,omitempty"`
}

func validAccount(id string) bool {
	return wbAccountID.MatchString(id) && id != "." && id != ".."
}

func (s wbSession) valid() bool {
	if s.Version != 1 || !validAccount(s.UserID) || !wbGraphic.MatchString(s.AccessToken) {
		return false
	}
	return s.ValidationKey == "" || wbGraphic.MatchString(s.ValidationKey)
}

// parsePageSession validates the JSON the in-page script sends through the
// bridge. The page is untrusted input even though LaLune installed the script.
func parsePageSession(raw string) (wbSession, error) {
	if raw == "" || len(raw) > wbSessionLimit {
		return wbSession{}, errors.New("сессия ВБ Чата пуста или слишком велика")
	}
	var session wbSession
	if err := json.Unmarshal([]byte(raw), &session); err != nil {
		return wbSession{}, fmt.Errorf("сессия ВБ Чата не разобрана: %w", err)
	}
	if !session.valid() {
		return wbSession{}, errors.New("сессия ВБ Чата не подходит")
	}
	return session, nil
}

// sessionCollector holds what the running page has shown so far and hands the
// finished session to the caller exactly once.
//
// Two independent sources feed it:
//   - the in-page script, which posts the session itself (primary);
//   - the browser's own request log, used when a document loaded before the
//     script could run (fallback).
//
// A session is only accepted while the tab is on the privacy settings page,
// which is what makes "open the settings once" enough to save it.
type sessionCollector struct {
	mu            sync.Mutex
	account       string
	token         string
	validationKey string
	keyToken      string
	onPrivacy     bool

	found chan wbSession
	once  sync.Once
	done  chan struct{}
}

func newSessionCollector() *sessionCollector {
	return &sessionCollector{
		found: make(chan wbSession, 1),
		done:  make(chan struct{}),
	}
}

// accept publishes the first valid session and reports whether this call was
// the one that delivered it.
func (c *sessionCollector) accept(session wbSession) bool {
	if !session.valid() {
		return false
	}
	delivered := false
	c.once.Do(func() {
		c.found <- session
		close(c.done)
		delivered = true
	})
	return delivered
}

// acceptPageSession is the binding handler: the page passes the session it
// captured through `window.laluneWbSession`.
func (c *sessionCollector) acceptPageSession(args ...any) bool {
	if len(args) == 0 {
		return false
	}
	raw, ok := args[len(args)-1].(string)
	if !ok {
		return false
	}
	session, err := parsePageSession(raw)
	if err != nil {
		return false
	}
	return c.accept(session)
}

// learnTokenBody remembers the account token the site fetched for itself.
func (c *sessionCollector) learnTokenBody(body []byte) {
	if len(body) == 0 || len(body) > wbSessionLimit {
		return
	}
	var payload struct {
		AccessToken   string `json:"accessToken"`
		ValidationKey string `json:"validationKey"`
	}
	if json.Unmarshal(body, &payload) != nil || !wbGraphic.MatchString(payload.AccessToken) {
		// Older deployments answered in snake_case.
		var legacy struct {
			AccessToken   string `json:"access_token"`
			ValidationKey string `json:"validation_key"`
		}
		if json.Unmarshal(body, &legacy) != nil || !wbGraphic.MatchString(legacy.AccessToken) {
			return
		}
		payload.AccessToken, payload.ValidationKey = legacy.AccessToken, legacy.ValidationKey
	}
	c.mu.Lock()
	c.token = payload.AccessToken
	if wbGraphic.MatchString(payload.ValidationKey) {
		c.validationKey = payload.ValidationKey
		c.keyToken = payload.AccessToken
	}
	c.mu.Unlock()
}

// learnRequest remembers the account and token from an account API request.
func (c *sessionCollector) learnRequest(path string, headers map[string]string) {
	match := wbAccountPath.FindStringSubmatch(path)
	if match == nil {
		return
	}
	token, bearer := cutBearer(header(headers, "authorization"))
	if !bearer || !wbGraphic.MatchString(token) || !validAccount(match[1]) {
		return
	}
	key := header(headers, "x-wbid-sdk-validation-key")
	c.mu.Lock()
	c.account = match[1]
	c.token = token
	switch {
	case wbGraphic.MatchString(key):
		c.validationKey = key
		c.keyToken = token
	case c.keyToken != token:
		// A key that arrived with a different token must not be reused.
		c.validationKey = ""
	}
	c.mu.Unlock()
}

func header(headers map[string]string, name string) string {
	for key, value := range headers {
		if strings.EqualFold(key, name) {
			return value
		}
	}
	return ""
}

func cutBearer(raw string) (string, bool) {
	const prefix = "bearer "
	if len(raw) <= len(prefix) || !strings.EqualFold(raw[:len(prefix)], prefix) {
		return "", false
	}
	return strings.TrimSpace(raw[len(prefix):]), true
}

// accountFromToken recovers the account id from the token itself.
//
// The WB Chat token is a JWT, so a session restored from cookies can name its
// account even when the page never issues an account request of its own.
func accountFromToken(token string) string {
	parts := strings.Split(token, ".")
	if len(parts) < 2 {
		return ""
	}
	raw, err := base64.RawURLEncoding.DecodeString(strings.TrimRight(parts[1], "="))
	if err != nil {
		return ""
	}
	var claims map[string]any
	if json.Unmarshal(raw, &claims) != nil {
		return ""
	}
	for _, key := range []string{"sub", "uid", "userId", "user_id", "wbid", "wbUserId", "accountId", "account_id"} {
		switch value := claims[key].(type) {
		case string:
			if validAccount(value) {
				return value
			}
		case float64:
			if value > 0 && value == float64(int64(value)) {
				if id := strconv.FormatInt(int64(value), 10); validAccount(id) {
					return id
				}
			}
		}
	}
	return ""
}

// pending composes a session from the learned parts.
func (c *sessionCollector) pending() (wbSession, bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.account == "" {
		c.account = accountFromToken(c.token)
	}
	session := wbSession{1, c.account, c.token, ""}
	if c.keyToken == c.token {
		session.ValidationKey = c.validationKey
	}
	if !session.valid() {
		return wbSession{}, false
	}
	return session, true
}

// privacyPage records the current address and saves the session as soon as the
// privacy settings page is open.
func (c *sessionCollector) privacyPage(raw string) bool {
	open := isPrivacyPage(raw)
	c.mu.Lock()
	c.onPrivacy = open
	c.mu.Unlock()
	if !open {
		return false
	}
	session, ok := c.pending()
	if !ok {
		return false
	}
	return c.accept(session)
}

// pollURL checks the address every interval until stop is closed. The page
// script polls too; this covers a document where the script could not run.
func (c *sessionCollector) pollURL(interval time.Duration, current func() string, stop <-chan struct{}) {
	ticker := time.NewTicker(interval)
	defer ticker.Stop()
	for {
		select {
		case <-stop:
			return
		case <-c.done:
			return
		case <-ticker.C:
			c.privacyPage(current())
		}
	}
}

// await blocks until a session is saved or the browser/window goes away.
func (c *sessionCollector) await(ctx context.Context, closed <-chan struct{}) (wbSession, error) {
	select {
	case session := <-c.found:
		return session, nil
	case <-ctx.Done():
		return wbSession{}, errSessionNotReceived
	case <-closed:
		return wbSession{}, errSessionNotReceived
	}
}

// watchSession feeds the collector from the browser's request log: the token
// response and the account requests that carry the bearer token.
func (c *sessionCollector) watchSession(window playwright.BrowserContext) {
	window.OnRequestFinished(func(request playwright.Request) {
		path := responsePath(request.URL())
		if path == wbTokenPath {
			response, err := request.Response()
			if err != nil || response == nil || response.Status() != 200 {
				return
			}
			body, err := response.Body()
			if err != nil {
				return
			}
			c.learnTokenBody(body)
			return
		}
		if !wbAccountPath.MatchString(path) {
			return
		}
		headers, err := request.AllHeaders()
		if err != nil {
			return
		}
		c.learnRequest(path, headers)
	})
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
