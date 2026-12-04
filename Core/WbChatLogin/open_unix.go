// SPDX-License-Identifier: Apache-2.0

//go:build !windows

package main

import (
	"fmt"
	"os/exec"
	"runtime"
	"time"
)

func openBrowser(target string) error {
	var launcher string
	switch runtime.GOOS {
	case "linux":
		launcher = "xdg-open"
	case "darwin":
		launcher = "open"
	default:
		return fmt.Errorf("неподдерживаемая платформа: %s", runtime.GOOS)
	}
	cmd := exec.Command(launcher, target)
	if err := cmd.Start(); err != nil {
		return err
	}

	// Some launchers wait for a newly started browser to close. Report immediate
	// errors when possible, but never make the UI wait for the user to finish.
	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()
	timer := time.NewTimer(350 * time.Millisecond)
	defer timer.Stop()
	select {
	case err := <-done:
		return err
	case <-timer.C:
		return nil
	}
}
