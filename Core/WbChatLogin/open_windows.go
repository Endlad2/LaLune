// SPDX-License-Identifier: Apache-2.0
package main

import (
	"fmt"
	"runtime"
	"syscall"
	"unsafe"
)

func openBrowser(target string) error {
	verb, err := syscall.UTF16PtrFromString("open")
	if err != nil {
		return err
	}
	link, err := syscall.UTF16PtrFromString(target)
	if err != nil {
		return err
	}
	// ShellExecute dispatches the HTTPS URL through the default browser's
	// association, without sending a URL through cmd.exe or PowerShell.
	open := syscall.NewLazyDLL("shell32.dll").NewProc("ShellExecuteW")
	result, _, _ := open.Call(0, uintptr(unsafe.Pointer(verb)), uintptr(unsafe.Pointer(link)), 0, 0, 1)
	runtime.KeepAlive(verb)
	runtime.KeepAlive(link)
	if result <= 32 {
		return fmt.Errorf("ShellExecuteW: код %d", result)
	}
	return nil
}
