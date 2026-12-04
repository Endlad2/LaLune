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

func main() {
	os.Exit(run(os.Args[1:], os.Stderr, openBrowser))
}

func run(args []string, out io.Writer, open func(string) error) int {
	flags := flag.NewFlagSet("lalune-wb-chat-login", flag.ContinueOnError)
	flags.SetOutput(out)
	privacy := flags.String("privacy-url", "", "подтверждённая HTTPS-ссылка на настройки ВБ Чата")
	if err := flags.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return 0
		}
		return 2
	}
	if flags.NArg() != 0 {
		fmt.Fprintln(out, "Неожиданные позиционные аргументы.")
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
	if err := open(target); err != nil {
		fmt.Fprintf(out, "Не удалось открыть ВБ Чат в браузере: %v\n", err)
		return 1
	}
	return 0
}
