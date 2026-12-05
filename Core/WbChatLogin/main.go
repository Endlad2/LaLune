// SPDX-License-Identifier: Apache-2.0

package main

import (
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
)

const wbChatURL = "https://chat.wb.ru/"
const readyMarker = "LALUNE_WB_CHAT_READY"

func main() {
	os.Exit(run(os.Args[1:], os.Stderr, launchPlaywright))
}

// run opens the WB Chat window and waits until the page itself reports the
// session. There is no token input: the running page supplies everything.
func run(args []string, out io.Writer, open func(string, bool, string) error) int {
	flags := flag.NewFlagSet("lalune-wb-chat-login", flag.ContinueOnError)
	flags.SetOutput(out)
	installOnly := flags.Bool("install-browser", false, "проверить и при необходимости установить Chromium без открытия окна")
	session := flags.String("session-path", "", "куда записать session.wb-session после входа")
	if err := flags.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return 0
		}
		return 2
	}
	if flags.NArg() != 0 || (*installOnly && *session != "") {
		fmt.Fprintln(out, "Несовместимые или неожиданные аргументы.")
		return 2
	}
	if err := open(wbChatURL, *installOnly, *session); err != nil {
		if errors.Is(err, errSessionNotReceived) {
			return 3
		}
		fmt.Fprintf(out, "Playwright для ВБ Чата: %v\n", err)
		return 1
	}
	return 0
}
