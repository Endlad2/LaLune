// SPDX-License-Identifier: Apache-2.0

package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"strings"
	"time"
)

var (
	// errInterrupted means SIGINT/SIGTERM: the run ends without an error.
	errInterrupted = errors.New("остановлено")
	// errBrowserGone means the page or the whole browser disappeared, so
	// retrying is pointless.
	errBrowserGone = errors.New("браузер MAX закрыт")
)

// Timings are variables so tests can shorten them; production keeps these
// values.
var (
	// shimReadyTimeout bounds one wait for the page socket. The MAX bundle is
	// heavy and the profile may need to restore a session.
	shimReadyTimeout = 60 * time.Second
	shimPollInterval = 500 * time.Millisecond
	// retryDelay is how long a transient failure waits before the next try. A
	// long refresh interval must not delay recovery after a page reload.
	retryDelay = 5 * time.Second
)

// maxPage is the slice of playwright.Page the helper needs. It keeps the loops
// testable without a browser.
type maxPage interface {
	Evaluate(expression string, arg ...any) (any, error)
	IsClosed() bool
	URL() string
}

// readyExpression reports whether the shim holds an open application socket.
const readyExpression = "!!(window.__totsMax && window.__totsMax.ready())"

// refreshEvent is the single stdout line printed after every successful
// refresh. It never carries credentials.
type refreshEvent struct {
	Type      string `json:"type"`
	OK        bool   `json:"ok"`
	ExpiresAt int64  `json:"expires_at"`
}

// serve is the production entry point behind run.
func serve(ctx context.Context, opts options, stdout, stderr io.Writer) error {
	if opts.installBrowser {
		driver, err := startPlaywright(stderr)
		if err != nil {
			return err
		}
		driver.stop()
		fmt.Fprintln(stderr, "Chromium для MAX готов.")
		return nil
	}

	if opts.pick {
		// The pick mode never needs the TURN shim and always shows the window:
		// the user has to open a group chat themselves.
		return openBrowser(browserSession{
			profile:  opts.profile,
			target:   maxGroupURL,
			headless: false,
		}, stderr, func(page maxPage, closed, navs <-chan struct{}) error {
			return pickGroup(ctx, page, closed, navs, stdout)
		})
	}

	group, err := readBinding(opts.binding)
	if err != nil {
		return err
	}
	return openBrowser(browserSession{
		profile:  opts.profile,
		target:   maxGroupURL + group,
		headless: opts.headless,
		shim:     true,
	}, stderr, func(page maxPage, closed, _ <-chan struct{}) error {
		return refreshLoop(ctx, page, closed, group, opts, stdout, stderr)
	})
}

// refreshLoop writes one assignment per refresh period. Transient failures are
// logged and retried; only a closed page/browser stops the loop.
func refreshLoop(ctx context.Context, page maxPage, closed <-chan struct{}, group string, opts options, stdout, stderr io.Writer) error {
	ready := false
	for {
		file, err := refreshOnce(ctx, page, closed, group)
		if err != nil {
			if errors.Is(err, errInterrupted) || errors.Is(err, errBrowserGone) {
				return err
			}
			if opts.once {
				// run reports the failure once, with the exit code.
				return err
			}
			fmt.Fprintf(stderr, "MAX TURN: %v\n", err)
			if err := waitFor(ctx, closed, retryDelay); err != nil {
				return err
			}
			continue
		}
		if err := writeAssignmentFile(opts.output, file); err != nil {
			if opts.once {
				return err
			}
			fmt.Fprintf(stderr, "MAX TURN: %v\n", err)
			if err := waitFor(ctx, closed, retryDelay); err != nil {
				return err
			}
			continue
		}

		if !ready {
			fmt.Fprintln(stdout, readyMarker)
			ready = true
		}
		event, err := json.Marshal(refreshEvent{Type: "max_turn", OK: true, ExpiresAt: file.ExpiresAt})
		if err != nil {
			return err
		}
		fmt.Fprintf(stdout, "%s\n", event)

		if opts.once {
			return nil
		}
		if err := waitFor(ctx, closed, opts.interval); err != nil {
			return err
		}
	}
}

// refreshOnce waits for the shim socket, runs the TURN script and validates
// its answer.
func refreshOnce(ctx context.Context, page maxPage, closed <-chan struct{}, group string) (assignmentFile, error) {
	if err := waitForShim(ctx, page, closed); err != nil {
		return assignmentFile{}, err
	}
	value, err := page.Evaluate(turnScript(group))
	if err != nil {
		if browserGone(page, closed) {
			return assignmentFile{}, errBrowserGone
		}
		return assignmentFile{}, fmt.Errorf("страница MAX: %w", err)
	}
	result, err := parseAssignment(value, time.Now())
	if err != nil {
		return assignmentFile{}, err
	}
	return result.file(group), nil
}

// waitForShim polls until the shim reports an open application socket. A
// navigation in flight makes Evaluate fail; that is expected and retried.
func waitForShim(ctx context.Context, page maxPage, closed <-chan struct{}) error {
	deadline := time.Now().Add(shimReadyTimeout)
	for {
		if ready, err := shimReady(page); err == nil && ready {
			return nil
		}
		if browserGone(page, closed) {
			return errBrowserGone
		}
		if !time.Now().Before(deadline) {
			return errors.New("страница MAX не открыла сокет приложения (проверьте вход в профиль)")
		}
		if err := waitFor(ctx, closed, shimPollInterval); err != nil {
			return err
		}
	}
}

func shimReady(page maxPage) (bool, error) {
	value, err := page.Evaluate(readyExpression)
	if err != nil {
		return false, err
	}
	ready, _ := value.(bool)
	return ready, nil
}

// waitFor sleeps until the duration elapses, the caller is interrupted or the
// browser closes.
func waitFor(ctx context.Context, closed <-chan struct{}, duration time.Duration) error {
	timer := time.NewTimer(duration)
	defer timer.Stop()
	select {
	case <-ctx.Done():
		return errInterrupted
	case <-closed:
		return errBrowserGone
	case <-timer.C:
		return nil
	}
}

// browserGone reports whether the page or its context is already closed.
func browserGone(page maxPage, closed <-chan struct{}) bool {
	select {
	case <-closed:
		return true
	default:
	}
	return page == nil || page.IsClosed()
}

// turnScript injects the bound group into the embedded page script.
func turnScript(group string) string {
	encoded, err := json.Marshal(group)
	if err != nil {
		return ""
	}
	return strings.ReplaceAll(maxTurnScript, "__GROUP__", string(encoded))
}
