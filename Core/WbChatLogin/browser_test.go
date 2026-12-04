// SPDX-License-Identifier: Apache-2.0

package main

import (
	"errors"
	"strings"
	"testing"
)

type fakeDriver struct {
	browser bool
	stopped bool
}

func (driver *fakeDriver) hasChromium() bool { return driver.browser }
func (driver *fakeDriver) stop()             { driver.stopped = true }

func TestEnsureChromium(t *testing.T) {
	setupError := errors.New("test error")
	for _, tc := range []struct {
		name         string
		first        *fakeDriver
		after        *fakeDriver
		installError error
		wantInstalls int
		wantError    string
	}{
		{name: "warm cache", first: &fakeDriver{browser: true}},
		{name: "driver missing", after: &fakeDriver{browser: true}, wantInstalls: 1},
		{name: "browser missing", first: &fakeDriver{}, after: &fakeDriver{browser: true}, wantInstalls: 1},
		{name: "download failed", installError: setupError, wantInstalls: 1, wantError: "не удалось установить Chromium"},
		{name: "driver still missing", wantInstalls: 1, wantError: "не удалось запустить Playwright"},
		{name: "browser still missing", first: &fakeDriver{}, after: &fakeDriver{}, wantInstalls: 1, wantError: "Chromium не найден"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			starts, installs := 0, 0
			got, err := ensureChromium(func() (chromiumDriver, error) {
				starts++
				pick := tc.first
				if starts > 1 {
					pick = tc.after
				}
				if pick == nil {
					return nil, setupError
				}
				return pick, nil
			}, func() error {
				installs++
				return tc.installError
			})
			if installs != tc.wantInstalls {
				t.Fatalf("installed %d times, want %d", installs, tc.wantInstalls)
			}
			if tc.first != nil && tc.first.stopped != (tc.wantInstalls > 0) {
				t.Fatalf("unexpected stop of first driver: %v", tc.first.stopped)
			}
			if tc.wantError != "" {
				if err == nil || !strings.Contains(err.Error(), tc.wantError) || got != nil {
					t.Fatalf("got (%v, %v), expected %q error", got, err, tc.wantError)
				}
				if tc.after != nil && !tc.after.stopped {
					t.Fatal("broken driver not stopped")
				}
				return
			}
			want := tc.first
			if installs > 0 {
				want = tc.after
			}
			if err != nil || got != want {
				t.Fatalf("got (%v, %v), expected driver %v", got, err, want)
			}
		})
	}
}
