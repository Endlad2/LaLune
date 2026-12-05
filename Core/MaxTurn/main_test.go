// SPDX-License-Identifier: Apache-2.0

package main

import (
	"bytes"
	"context"
	"errors"
	"flag"
	"io"
	"strings"
	"testing"
	"time"
)

func TestParseOptions(t *testing.T) {
	required := []string{"-binding", "b.json", "-profile", "profile", "-output", "out.json"}
	tests := []struct {
		name     string
		args     []string
		want     options
		wantHelp bool
		wantErr  bool
	}{
		{name: "defaults", args: required, want: options{
			binding: "b.json", profile: "profile", output: "out.json",
			interval: 45 * time.Second, headless: true,
		}},
		{name: "minimum interval", args: append([]string{"-interval", "15"}, required...), want: options{
			binding: "b.json", profile: "profile", output: "out.json",
			interval: 15 * time.Second, headless: true,
		}},
		{name: "once and windowed", args: append([]string{"-once", "-headless=false", "-interval", "90"}, required...), want: options{
			binding: "b.json", profile: "profile", output: "out.json",
			interval: 90 * time.Second, headless: false, once: true,
		}},
		{name: "interval below minimum", args: append([]string{"-interval", "14"}, required...), wantErr: true},
		{name: "missing binding", args: []string{"-profile", "profile", "-output", "out.json"}, wantErr: true},
		{name: "missing profile", args: []string{"-binding", "b.json", "-output", "out.json"}, wantErr: true},
		{name: "missing output", args: []string{"-binding", "b.json", "-profile", "profile"}, wantErr: true},
		{name: "unexpected argument", args: append([]string{"extra"}, required...), wantErr: true},
		{name: "install browser", args: []string{"-install-browser"}, want: options{
			interval: 45 * time.Second, headless: true, installBrowser: true,
		}},
		{name: "help", args: []string{"-h"}, wantHelp: true},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			var stderr bytes.Buffer
			got, err := parseOptions(tt.args, &stderr)
			if tt.wantHelp {
				if !errors.Is(err, flag.ErrHelp) {
					t.Fatalf("parseOptions(%v) error = %v, want flag.ErrHelp", tt.args, err)
				}
				return
			}
			if tt.wantErr {
				if err == nil {
					t.Fatalf("parseOptions(%v) = %+v, want an error", tt.args, got)
				}
				return
			}
			if err != nil {
				t.Fatalf("parseOptions(%v): %v (%s)", tt.args, err, &stderr)
			}
			if got != tt.want {
				t.Fatalf("parseOptions(%v) = %+v, want %+v", tt.args, got, tt.want)
			}
		})
	}
}

func TestRunExitCodes(t *testing.T) {
	args := []string{"-binding", "b.json", "-profile", "profile", "-output", "out.json"}
	tests := []struct {
		name     string
		args     []string
		serveErr error
		wantCode int
	}{
		{name: "success", args: args, wantCode: 0},
		{name: "serve error", args: args, serveErr: errors.New("boom"), wantCode: 1},
		{name: "once error", args: append([]string{"-once"}, args...), serveErr: errors.New("boom"), wantCode: 3},
		{name: "interrupted", args: args, serveErr: errInterrupted, wantCode: 0},
		{name: "usage error", args: nil, wantCode: 2},
		{name: "help", args: []string{"-h"}, wantCode: 0},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			var stdout, stderr bytes.Buffer
			code := run(tt.args, &stdout, &stderr, func(context.Context, options, io.Writer, io.Writer) error {
				return tt.serveErr
			})
			if code != tt.wantCode {
				t.Fatalf("run(%v) = %d, want %d (stderr %s)", tt.args, code, tt.wantCode, &stderr)
			}
			if tt.serveErr != nil && !errors.Is(tt.serveErr, errInterrupted) &&
				!strings.Contains(stderr.String(), "MAX TURN:") {
				t.Fatalf("stderr does not report the failure: %s", &stderr)
			}
			if tt.serveErr == nil && !errors.Is(tt.serveErr, errInterrupted) && stdout.Len() != 0 {
				t.Fatalf("run wrote to stdout on its own: %s", &stdout)
			}
		})
	}
}

func TestRunPassesOptions(t *testing.T) {
	var stdout, stderr bytes.Buffer
	got := options{}
	code := run([]string{"-binding", "b.json", "-profile", "profile", "-output", "out.json", "-once", "-headless=false"},
		&stdout, &stderr,
		func(_ context.Context, opts options, out, _ io.Writer) error {
			got = opts
			_, err := io.WriteString(out, "served\n")
			return err
		})
	if code != 0 {
		t.Fatalf("run = %d, want 0 (%s)", code, &stderr)
	}
	if got.binding != "b.json" || got.profile != "profile" || got.output != "out.json" || !got.once || got.headless {
		t.Fatalf("run passed %+v", got)
	}
	if stdout.String() != "served\n" {
		t.Fatalf("stdout = %q", &stdout)
	}
}
