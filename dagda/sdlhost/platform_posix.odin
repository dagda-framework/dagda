#+build !windows
package sdlhost

import "core:c"
import "core:sys/posix"

@(private = "file")
on_signal :: proc "c" (_: posix.Signal) {
	signal_mark_stopped()
}

// Signal_Install_State carries the complete previous
// disposition of every signal Dagda actually changed, so
// teardown restores exactly those — and only those — on
// every exit from sdlhost.run, ordinary or startup failure.
// A signal whose sigaction call failed was never changed
// and is never "restored" over whatever is current then.
Signal_Install_State :: struct {
	saved:   [3]posix.sigaction_t,
	changed: [3]bool,
}

@(private = "file")
signal_order := [3]posix.Signal{.SIGINT, .SIGTERM, .SIGPIPE}

platform_install_signals :: proc() -> Signal_Install_State {
	state: Signal_Install_State
	for sig, i in signal_order {
		act: posix.sigaction_t
		if sig == .SIGPIPE {
			act.sa_handler = transmute(proc "c" (posix.Signal))posix.SIG_IGN
		} else {
			act.sa_handler = on_signal
		}
		if posix.sigaction(sig, &act, &state.saved[i]) == .OK {
			state.changed[i] = true
		}
	}
	return state
}

platform_uninstall_signals :: proc(state: Signal_Install_State) {
	// Restore in reverse installation order.
	for i := len(signal_order) - 1; i >= 0; i -= 1 {
		if state.changed[i] {
			saved := state.saved[i]
			_ = posix.sigaction(signal_order[i], &saved, nil)
		}
	}
}

platform_read_stdin_nonblocking :: proc(buf: []u8) -> int {
	pfd := posix.pollfd{fd = posix.STDIN_FILENO, events = {.IN}}
	if posix.poll(&pfd, 1, 0) <= 0 || .IN not_in pfd.revents {
		return 0
	}
	n := posix.read(posix.STDIN_FILENO, raw_data(buf), c.size_t(len(buf)))
	if n <= 0 {
		return 0
	}
	return int(n)
}
