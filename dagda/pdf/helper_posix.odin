#+build linux, darwin
package pdf

import "core:c"
import "core:io"
import "core:os"
import "core:sync"
import "core:sys/posix"
import "core:time"
import "dagda:dagda/pdf/proto"
import "dagda:dagda/sdlhost"

@(private = "file")
DARWIN_F_SETNOSIGPIPE :: 73

@(private = "package")
Helper_Proc :: struct {
	running:   bool,
	gen:       u64,
	proc_h:    os.Process,
	stdin_w:   ^os.File,
	stdout_r:  ^os.File,
	stdin_fd:  posix.FD,
	stdout_fd: posix.FD,
}

@(private = "package")
Helper_IO :: struct {
	stdin_fd:   posix.FD,
	stdout_fd:  posix.FD,
	deadline:   time.Tick,
	abort_flag: ^bool,
	cancel:     ^sdlhost.Task_Cancel,
	timed_out:  bool,
	aborted:    bool,
}

@(private = "package")
helper_default_exe_name :: proc() -> string {
	return "dagda-pdf-render"
}

@(private = "package")
helper_is_running :: proc(h: ^Helper_Proc) -> bool {
	return h != nil && h.running
}

@(private = "package")
helper_kill_externally_for_test :: proc(h: ^Helper_Proc) {
	if h != nil && h.running {
		_ = os.process_kill(h.proc_h)
		// Wait briefly for the kernel to mark the process terminated (without reaping via h).
		time.sleep(30 * time.Millisecond)
	}
}

// helper_is_alive checks whether a previously spawned helper process is still
// running via non-blocking os.process_wait(h.proc_h, 0), which closes the
// Linux pidfd once reaped. ECHILD (e.g. an app ignoring SIGCHLD) is treated as
// unknown rather than dead so we don't respawn on every request.
@(private = "package")
helper_is_alive :: proc(h: ^Helper_Proc) -> bool {
	if h == nil || !h.running {
		return false
	}
	_, err := os.process_wait(h.proc_h, 0)
	if err == .Timeout {
		return true
	}
	if err == os.Platform_Error(posix.Errno.ECHILD) {
		return true
	}
	// err == nil means the child exited and os.process_wait reaped it and
	// closed its pidfd. Any other error (e.g. ESRCH) also means it is gone.
	h.running = false
	if h.stdin_w != nil {
		_ = os.close(h.stdin_w)
		h.stdin_w = nil
	}
	if h.stdout_r != nil {
		_ = os.close(h.stdout_r)
		h.stdout_r = nil
	}
	h.stdin_fd = -1
	h.stdout_fd = -1
	h.proc_h = {}
	return false
}

@(private = "package")
helper_spawn :: proc(exe_path: string) -> (h: Helper_Proc, ok: bool) {
	stdin_r, stdin_w, err1 := os.pipe()
	if err1 != nil {
		return {}, false
	}
	stdout_r, stdout_w, err2 := os.pipe()
	if err2 != nil {
		_ = os.close(stdin_r)
		_ = os.close(stdin_w)
		return {}, false
	}

	when ODIN_OS == .Darwin {
		// Suppress SIGPIPE strictly on this pipe fd without touching the
		// process-wide SIGPIPE disposition (which child processes inherit).
		_ = posix.fcntl(posix.FD(os.fd(stdin_w)), posix.FCNTL_Cmd(DARWIN_F_SETNOSIGPIPE), c.int(1))
	}

	p, perr := os.process_start({
		command = {exe_path},
		stdin   = stdin_r,
		stdout  = stdout_w,
		// stderr = nil redirects the child's stderr to /dev/null.
	})
	_ = os.close(stdin_r)
	_ = os.close(stdout_w)
	if perr != nil {
		_ = os.close(stdin_w)
		_ = os.close(stdout_r)
		return {}, false
	}

	h = Helper_Proc{
		running   = true,
		proc_h    = p,
		stdin_w   = stdin_w,
		stdout_r  = stdout_r,
		stdin_fd  = posix.FD(os.fd(stdin_w)),
		stdout_fd = posix.FD(os.fd(stdout_r)),
	}
	return h, true
}

@(private = "package")
helper_kill_and_reap :: proc(h: ^Helper_Proc) {
	if h == nil || !h.running {
		return
	}
	h.running = false
	_ = os.process_kill(h.proc_h)
	if h.stdin_w != nil {
		_ = os.close(h.stdin_w)
		h.stdin_w = nil
	}
	if h.stdout_r != nil {
		_ = os.close(h.stdout_r)
		h.stdout_r = nil
	}
	h.stdin_fd = -1
	h.stdout_fd = -1
	_, _ = os.process_wait(h.proc_h, 2 * time.Second)
	h.proc_h = {}
}

@(private = "package")
helper_graceful_stop :: proc(h: ^Helper_Proc, timeout_ms: u64) {
	if h == nil || !h.running {
		return
	}
	// Best-effort Req_Quit with a short deadline.
	deadline := time.tick_add(time.tick_now(), time.Duration(timeout_ms) * time.Millisecond)
	io_ctx := helper_io_begin(h, deadline, nil, nil)
	_ = proto.write_request(helper_io_writer(&io_ctx), proto.Req_Quit{})

	if h.stdin_w != nil {
		_ = os.close(h.stdin_w)
		h.stdin_w = nil
	}
	if h.stdout_r != nil {
		_ = os.close(h.stdout_r)
		h.stdout_r = nil
	}
	h.stdin_fd = -1
	h.stdout_fd = -1

	_, werr := os.process_wait(h.proc_h, time.Duration(timeout_ms) * time.Millisecond)
	if werr != nil {
		_ = os.process_kill(h.proc_h)
		_, _ = os.process_wait(h.proc_h, 2 * time.Second)
	}
	h.running = false
	h.proc_h = {}
}

@(private = "package")
helper_io_begin :: proc(
	h:          ^Helper_Proc,
	deadline:   time.Tick,
	abort_flag: ^bool,
	cancel:     ^sdlhost.Task_Cancel,
) -> Helper_IO {
	return Helper_IO{
		stdin_fd   = h.stdin_fd,
		stdout_fd  = h.stdout_fd,
		deadline   = deadline,
		abort_flag = abort_flag,
		cancel     = cancel,
	}
}

@(private = "file")
io_check_abort :: proc(ctx: ^Helper_IO) -> bool {
	if (ctx.abort_flag != nil && sync.atomic_load_explicit(ctx.abort_flag, .Acquire)) ||
	   (ctx.cancel != nil && sdlhost.task_is_canceled(ctx.cancel)) {
		ctx.aborted = true
		return true
	}
	return false
}

@(private = "file")
poll_fd_until :: proc(ctx: ^Helper_IO, fd: posix.FD, events: posix.Poll_Event) -> (ready: bool, err: io.Error) {
	for {
		if io_check_abort(ctx) {
			return false, .Closed
		}
		rem := time.tick_diff(time.tick_now(), ctx.deadline)
		if rem <= 0 {
			ctx.timed_out = true
			return false, .Unexpected_EOF
		}
		wait_ms := i64(rem / time.Millisecond)
		if wait_ms <= 0 {
			wait_ms = 1
		}
		if wait_ms > 20 {
			wait_ms = 20
		}
		pfd := posix.pollfd{
			fd     = fd,
			events = events,
		}
		rc := posix.poll(&pfd, 1, c.int(wait_ms))
		if rc < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			return false, .Unknown
		}
		if rc == 0 {
			continue
		}
		if .NVAL in pfd.revents {
			return false, .Closed
		}
		return true, .None
	}
}

// write_nosigpipe writes to a pipe fd without modifying the process-wide
// SIGPIPE disposition. On macOS, F_SETNOSIGPIPE is set on stdin_w at spawn.
// On Linux (and as defense-in-depth), SIGPIPE is blocked strictly on the
// calling worker thread for the duration of the write, any thread-pending
// SIGPIPE generated by EPIPE is drained, and the original thread mask is
// restored.
@(private = "file")
write_nosigpipe :: proc(fd: posix.FD, p: []byte) -> (wrote: int, err_no: posix.Errno) {
	when ODIN_OS == .Darwin {
		n := posix.write(fd, raw_data(p), len(p))
		if n < 0 {
			return -1, posix.errno()
		}
		return int(n), .NONE
	} else {
		pipe_set, old_set: posix.sigset_t
		_ = posix.sigemptyset(&pipe_set)
		_ = posix.sigaddset(&pipe_set, .SIGPIPE)
		masked := posix.pthread_sigmask(.BLOCK, &pipe_set, &old_set) == .NONE
		was_blocked := masked && posix.sigismember(&old_set, .SIGPIPE) == 1

		n := posix.write(fd, raw_data(p), len(p))
		saved_errno: posix.Errno = .NONE
		if n < 0 {
			saved_errno = posix.errno()
		}

		if masked {
			if n < 0 && saved_errno == .EPIPE && !was_blocked {
				pending: posix.sigset_t
				if posix.sigpending(&pending) == .OK && posix.sigismember(&pending, .SIGPIPE) == 1 {
					got_sig: posix.Signal
					_ = posix.sigwait(&pipe_set, &got_sig)
				}
			}
			_ = posix.pthread_sigmask(.SETMASK, &old_set, nil)
		}

		if n < 0 {
			return -1, saved_errno
		}
		return int(n), .NONE
	}
}

@(private = "file")
posix_stream_proc :: proc(
	stream_data: rawptr,
	mode:        io.Stream_Mode,
	p:           []byte,
	offset:      i64,
	whence:      io.Seek_From,
) -> (n: i64, err: io.Error) {
	_ = offset
	_ = whence
	ctx := (^Helper_IO)(stream_data)
	#partial switch mode {
	case .Read:
		if len(p) == 0 {
			return 0, .None
		}
		if _, perr := poll_fd_until(ctx, ctx.stdout_fd, {.IN}); perr != .None {
			return 0, perr
		}
		for {
			got := posix.read(ctx.stdout_fd, raw_data(p), len(p))
			if got < 0 {
				e := posix.errno()
				if e == .EINTR {
					if io_check_abort(ctx) {
						return 0, .Closed
					}
					continue
				}
				return 0, .Unknown
			}
			if got == 0 {
				return 0, .EOF
			}
			return i64(got), .None
		}

	case .Write:
		if len(p) == 0 {
			return 0, .None
		}
		if _, perr := poll_fd_until(ctx, ctx.stdin_fd, {.OUT}); perr != .None {
			return 0, perr
		}
		for {
			wrote, e := write_nosigpipe(ctx.stdin_fd, p)
			if wrote < 0 {
				if e == .EINTR {
					if io_check_abort(ctx) {
						return 0, .Closed
					}
					continue
				}
				if e == .EPIPE {
					return 0, .Closed
				}
				return 0, .Unknown
			}
			if wrote == 0 {
				return 0, .Short_Write
			}
			return i64(wrote), .None
		}

	case .Query:
		return io.query_utility({.Read, .Write, .Query})
	}
	return 0, .Empty
}

@(private = "package")
helper_io_reader :: proc(ctx: ^Helper_IO) -> io.Reader {
	return io.Stream{procedure = posix_stream_proc, data = ctx}
}

@(private = "package")
helper_io_writer :: proc(ctx: ^Helper_IO) -> io.Writer {
	return io.Stream{procedure = posix_stream_proc, data = ctx}
}
