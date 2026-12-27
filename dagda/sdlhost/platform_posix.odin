#+build !windows
package sdlhost

import "core:c"
import "core:sync"
import "core:sys/posix"
import "core:thread"

// The write end of the signal pipe, or -1. on_signal writes one byte to it
// (write is async-signal-safe; SDL_PushEvent is not) and signal_wake_main
// turns the byte into a host wake, so a SIGTERM or SIGINT ends an idle
// wait at once instead of at the next poll (#487).
@(private = "file")
signal_wake_fd: posix.FD = -1

@(private = "file")
on_signal :: proc "c" (_: posix.Signal) {
	signal_mark_stopped()
	fd := posix.FD(sync.atomic_load(cast(^i32)&signal_wake_fd))
	if fd >= 0 {
		saved := posix.errno()
		b := [1]byte{1}
		_ = posix.write(fd, raw_data(b[:]), 1)
		posix.errno(saved)
	}
}

// Set at uninstall before its byte, so the thread ends even if a child
// process still holds a copy of the write end and it never reads 0.
@(private = "file")
signal_wake_stop: bool

@(private = "file")
signal_wake_main :: proc(t: ^thread.Thread) {
	fd := posix.FD(uintptr(t.data))
	buf: [16]byte
	for {
		n := posix.read(fd, raw_data(buf[:]), len(buf))
		if sync.atomic_load(&signal_wake_stop) {
			return
		}
		if n > 0 {
			host_wake()
		} else if n == 0 || posix.errno() != .EINTR {
			return
		}
	}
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
	pipe:    [2]posix.FD,
	waker:   ^thread.Thread,
}

@(private = "file")
signal_order := [3]posix.Signal{.SIGINT, .SIGTERM, .SIGPIPE}

platform_install_signals :: proc() -> Signal_Install_State {
	state: Signal_Install_State
	state.pipe = {-1, -1}
	if posix.pipe(&state.pipe) == .OK {
		// Close-on-exec: an updater or other child must not inherit them.
		_ = posix.fcntl(state.pipe[0], .SETFD, c.int(posix.FD_CLOEXEC))
		_ = posix.fcntl(state.pipe[1], .SETFD, c.int(posix.FD_CLOEXEC))
		flags := posix.fcntl(state.pipe[1], .GETFL)
		_ = posix.fcntl(state.pipe[1], .SETFL, flags | c.int(posix.O_NONBLOCK))
		sync.atomic_store(&signal_wake_stop, false)
		state.waker = thread.create(signal_wake_main)
		if state.waker != nil {
			state.waker.data = rawptr(uintptr(state.pipe[0]))
			thread.start(state.waker)
			sync.atomic_store(cast(^i32)&signal_wake_fd, i32(state.pipe[1]))
		} else {
			_ = posix.close(state.pipe[0])
			_ = posix.close(state.pipe[1])
			state.pipe = {-1, -1}
		}
	}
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
	if state.waker != nil {
		sync.atomic_store(cast(^i32)&signal_wake_fd, -1)
		sync.atomic_store(&signal_wake_stop, true)
		b := [1]byte{0}
		_ = posix.write(state.pipe[1], raw_data(b[:]), 1)
		_ = posix.close(state.pipe[1])
		thread.join(state.waker)
		thread.destroy(state.waker)
		_ = posix.close(state.pipe[0])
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
