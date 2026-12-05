// SPDX-License-Identifier: Apache-2.0

package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"time"
)

// pickTimeout bounds one binding pick. The user may have to sign in to MAX
// first, so this is much longer than the refresh timings.
const pickTimeout = 15 * time.Minute

// pickPollInterval is how often the page address is read. A navigation event
// wakes the loop earlier.
var pickPollInterval = time.Second

var (
	// errPickTimeout means no group was opened in time.
	errPickTimeout = errors.New("MAX не открыл группу за 15 минут: привязка не создана")
	// errPickClosed means the user closed the window before choosing a group.
	errPickClosed = errors.New("окно MAX закрыто до выбора группы: привязка не создана")
)

// pickResult is the single stdout line of the pick mode. It has the same shape
// as max-binding.json, but LaLune writes the file itself after the user
// confirms, so this helper never touches it.
type pickResult struct {
	GroupURL string `json:"group_url"`
	GroupID  string `json:"group_id"`
}

// pickGroup watches the MAX page until the user opens a group chat and prints
// its binding. The window is shown (pick mode always runs windowed) because the
// user has to navigate.
func pickGroup(ctx context.Context, page maxPage, closed <-chan struct{}, navs <-chan struct{}, stdout io.Writer) error {
	deadline := time.Now().Add(pickTimeout)
	for {
		if browserGone(page, closed) {
			return errPickClosed
		}
		if group := groupFromURL(page.URL()); group != "" {
			line, err := json.Marshal(pickResult{GroupURL: maxGroupURL + group, GroupID: group})
			if err != nil {
				return err
			}
			fmt.Fprintf(stdout, "%s\n", line)
			return nil
		}
		if !time.Now().Before(deadline) {
			return errPickTimeout
		}
		if err := waitForPick(ctx, closed, navs, time.Until(deadline)); err != nil {
			return err
		}
	}
}

// waitForPick waits for the poll tick, a navigation, an interrupt or a closed
// window, whichever comes first.
func waitForPick(ctx context.Context, closed, navs <-chan struct{}, remaining time.Duration) error {
	delay := pickPollInterval
	if remaining < delay {
		delay = remaining
	}
	timer := time.NewTimer(delay)
	defer timer.Stop()
	select {
	case <-ctx.Done():
		return errInterrupted
	case <-closed:
		return errPickClosed
	case <-navs:
		return nil
	case <-timer.C:
		return nil
	}
}
