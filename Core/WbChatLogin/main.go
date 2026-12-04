// SPDX-License-Identifier: Apache-2.0

package main

import (
	"errors"
	"flag"
	"fmt"
	"io"
	"net/url"
	"os"
)

const wbChatURL = "https://chat.wb.ru/"
const readyMarker = "LALUNE_WB_CHAT_READY"

func main() {
	os.Exit(run(os.Args[1:], os.Stderr, launchPlaywright))
}

func run(args []string, out io.Writer, open func(string, bool, string) error) int {
	flags := flag.NewFlagSet("lalune-wb-chat-login", flag.ContinueOnError)
	flags.SetOutput(out)
	installOnly := flags.Bool("install-browser", false, "проверить и при необходимости установить Chromium без открытия окна")
	privacy := flags.String("privacy-url", "", "подтверждённая HTTPS-ссылка на настройки ВБ Чата")
	session := flags.String("session-path", "", "куда записать session.wb-session после входа")
	if err := flags.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return 0
		}
		return 2
	}
	if flags.NArg() != 0 || (*installOnly && (*privacy != "" || *session != "")) {
		fmt.Fprintln(out, "Несовместимые или неожиданные аргументы.")
		return 2
	}
	target := wbChatURL
	if *privacy != "" {
		u, err := url.Parse(*privacy)
		if err != nil || u.Scheme != "https" || u.Host != "chat.wb.ru" || u.User != nil ||
			u.Opaque != "" || u.RawQuery != "" || u.ForceQuery || (u.Path == "" && u.Fragment == "") {
			fmt.Fprintln(out, "Нужна HTTPS-ссылка на настройки на chat.wb.ru без параметров запроса.")
			return 2
		}
		target = u.String()
	}
	if err := open(target, *installOnly, *session); err != nil {
		if errors.Is(err, errSessionNotReceived) {
			return 3
		}
		fmt.Fprintf(out, "Playwright для ВБ Чата: %v\n", err)
		return 1
	}
	return 0
}
