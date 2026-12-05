#+build !windows
package main

import "core:fmt"
import "core:os"
import "core:sys/posix"
import "core:time"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

// Isolated child for the POSIX signal-lifecycle regression.
// It installs recognizable prior dispositions (distinct
// handlers, masks, and flags per signal), calls
// sdlhost.run, then verifies the complete previous
// dispositions are back, and finally proves one restored
// custom handler actually receives its signal.

got_sigint: bool

prior_int :: proc "c" (_: posix.Signal) {
	got_sigint = true
}

prior_term :: proc "c" (_: posix.Signal) {
}

install_prior :: proc() -> bool {
	int_act: posix.sigaction_t
	int_act.sa_handler = prior_int
	_ = posix.sigemptyset(&int_act.sa_mask)
	_ = posix.sigaddset(&int_act.sa_mask, .SIGPIPE)
	int_act.sa_flags = {.RESTART}
	if posix.sigaction(.SIGINT, &int_act, nil) != .OK {
		return false
	}
	term_act: posix.sigaction_t
	term_act.sa_handler = prior_term
	_ = posix.sigemptyset(&term_act.sa_mask)
	if posix.sigaction(.SIGTERM, &term_act, nil) != .OK {
		return false
	}
	pipe_act: posix.sigaction_t
	pipe_act.sa_handler = transmute(proc "c" (posix.Signal))posix.SIG_IGN
	_ = posix.sigemptyset(&pipe_act.sa_mask)
	_ = posix.sigaddset(&pipe_act.sa_mask, .SIGINT)
	pipe_act.sa_flags = {.RESTART}
	return posix.sigaction(.SIGPIPE, &pipe_act, nil) == .OK
}

handler_is :: proc(cur: posix.sigaction_t, fn: proc "c" (posix.Signal)) -> bool {
	return transmute(uintptr)cur.sa_handler == transmute(uintptr)fn
}

is_ign :: proc(cur: posix.sigaction_t) -> bool {
	return transmute(uintptr)cur.sa_handler == transmute(uintptr)posix.SIG_IGN
}

check_restored :: proc() -> bool {
	ok := true
	cur: posix.sigaction_t
	fmt.eprintln("stage: check SIGINT")
	if posix.sigaction(.SIGINT, nil, &cur) != .OK || !handler_is(cur, prior_int) ||
		posix.sigismember(&cur.sa_mask, .SIGPIPE) != 1 || .RESTART not_in cur.sa_flags {
		fmt.eprintln("SIGINT disposition not restored")
		ok = false
	}
	fmt.eprintln("stage: check SIGTERM")
	if posix.sigaction(.SIGTERM, nil, &cur) != .OK || !handler_is(cur, prior_term) ||
		.RESTART in cur.sa_flags {
		fmt.eprintln("SIGTERM disposition not restored")
		ok = false
	}
	fmt.eprintln("stage: check SIGPIPE")
	if posix.sigaction(.SIGPIPE, nil, &cur) != .OK || !is_ign(cur) ||
		posix.sigismember(&cur.sa_mask, .SIGINT) != 1 || .RESTART not_in cur.sa_flags {
		fmt.eprintln("SIGPIPE disposition not restored")
		ok = false
	}
	return ok
}

view :: proc(_: rawptr) -> dagda.View {
	fmt.eprintln("stage: view built")
	return {elements = {{info = {id = 1, role = "counter.value"}, kind = .Label, text = "0"}}}
}

main :: proc() {
	if !install_prior() {
		fmt.eprintln("could not install prior dispositions")
		os.exit(2)
	}
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: signal-child [--socket PATH] [--control-stdin]")
		os.exit(2)
	}
	fmt.eprintln("stage: calling run")
	code := sdlhost.run(sdlhost.App{title = "Signal Child", width = 360, height = 180, view = view}, opts)
	fmt.eprintln("stage: run returned")
	fmt.printf("HOST_EXITED code=%d\n", code)
	_ = os.flush(os.stdout)
	if !check_restored() {
		fmt.println("PRIOR_NOT_RESTORED")
		_ = os.flush(os.stdout)
		os.exit(4)
	}
	fmt.println("PRIOR_RESTORED")
	_ = os.flush(os.stdout)
	for _ in 0 ..< 150 {
		if got_sigint {
			fmt.println("PRIOR_HANDLER_RECEIVED")
			_ = os.flush(os.stdout)
			os.exit(0)
		}
		time.sleep(100 * time.Millisecond)
	}
	fmt.println("PRIOR_HANDLER_NOT_RECEIVED")
	_ = os.flush(os.stdout)
	os.exit(3)
}
