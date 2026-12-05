// SPDX-License-Identifier: Apache-2.0

package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/signal"
	"syscall"
	"time"
)

// Exit codes shared with the launcher and the desktop backend.
const (
	exitOK      = 0
	exitError   = 1
	exitUsage   = 2
	exitNoValue = 3
)

// readyMarker is printed once, right after the first max-turn.json has been
// written. The launcher greps for it to release its busy state.
const readyMarker = "LALUNE_MAX_TURN_READY"

// Refresh period limits from the launcher contract.
const (
	defaultIntervalSeconds = 45
	minimumIntervalSeconds = 15
)

// errUsage marks a command line this helper rejected itself; the message has
// already been printed to stderr.
var errUsage = errors.New("некорректные аргументы")

// options holds the parsed command line.
type options struct {
	binding        string
	profile        string
	output         string
	interval       time.Duration
	headless       bool
	installBrowser bool
	once           bool
	pick           bool
}

func main() {
	os.Exit(run(os.Args[1:], os.Stdout, os.Stderr, serve))
}

// run parses the command line and runs serve until it returns. The signal
// context is created here so Ctrl+C is a normal, zero exit.
func run(args []string, stdout, stderr io.Writer, serveFunc func(context.Context, options, io.Writer, io.Writer) error) int {
	opts, err := parseOptions(args, stderr)
	if err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return exitOK
		}
		// Either errUsage (already reported) or a flag package error.
		return exitUsage
	}

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	if err := serveFunc(ctx, opts, stdout, stderr); err != nil {
		if errors.Is(err, errInterrupted) {
			return exitOK
		}
		fmt.Fprintf(stderr, "MAX TURN: %v\n", err)
		if opts.once || opts.pick {
			// -once produced no assignment, -pick produced no binding.
			return exitNoValue
		}
		return exitError
	}
	return exitOK
}

// parseOptions validates the flags. -binding, -profile and -output are only
// required when the helper is going to drive a page: -install-browser is a
// standalone action, like in the WB Chat login helper.
func parseOptions(args []string, stderr io.Writer) (options, error) {
	flags := flag.NewFlagSet("lalune-max-turn", flag.ContinueOnError)
	flags.SetOutput(stderr)
	binding := flags.String("binding", "", "путь к max-binding.json с группой MAX")
	profile := flags.String("profile", "", "постоянный каталог профиля Chromium")
	output := flags.String("output", "", "куда писать max-turn.json")
	interval := flags.Int("interval", defaultIntervalSeconds, "период обновления в секундах, не меньше 15")
	headless := flags.Bool("headless", true, "не показывать окно Chromium (окно не забирает фокус)")
	installOnly := flags.Bool("install-browser", false, "установить Chromium через Playwright и выйти")
	once := flags.Bool("once", false, "получить одно назначение, записать его и выйти")
	pick := flags.Bool("pick", false, "выбрать группу в открытом окне MAX и напечатать привязку")
	if err := flags.Parse(args); err != nil {
		return options{}, err
	}

	reject := func(format string, values ...any) (options, error) {
		fmt.Fprintf(stderr, format+"\n", values...)
		return options{}, errUsage
	}
	if flags.NArg() != 0 {
		return reject("Лишние аргументы: %v", flags.Args())
	}
	if *installOnly {
		if *pick {
			return reject("-install-browser и -pick несовместимы")
		}
		return options{
			binding:        *binding,
			profile:        *profile,
			output:         *output,
			interval:       time.Duration(*interval) * time.Second,
			headless:       *headless,
			installBrowser: true,
			once:           *once,
		}, nil
	}
	if *pick {
		if *binding != "" {
			return reject("-pick и -binding несовместимы")
		}
		if *once {
			return reject("-pick и -once несовместимы")
		}
		if *profile == "" {
			return reject("-pick требует -profile")
		}
		// The window is the point of the mode: the user opens the group in it.
		return options{
			profile:  *profile,
			interval: time.Duration(*interval) * time.Second,
			headless: false,
			pick:     true,
		}, nil
	}
	if *binding == "" || *profile == "" || *output == "" {
		return reject("-binding, -profile и -output обязательны")
	}
	if *interval < minimumIntervalSeconds {
		return reject("-interval должен быть не меньше %d секунд", minimumIntervalSeconds)
	}
	return options{
		binding:  *binding,
		profile:  *profile,
		output:   *output,
		interval: time.Duration(*interval) * time.Second,
		headless: *headless,
		once:     *once,
	}, nil
}
