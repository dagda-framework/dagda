#+build windows
package pdf

import "core:io"
import "core:strings"
import "core:sync"
import win32 "core:sys/windows"
import "core:time"
import "dagda:dagda/pdf/proto"

@(private = "package")
Helper_Proc :: struct {
	running:  bool,
	gen:      u64,
	process:  win32.HANDLE,
	stdin_w:  win32.HANDLE,
	stdout_r: win32.HANDLE,
}

@(private = "package")
Helper_IO :: struct {
	process:    win32.HANDLE,
	stdin_w:    win32.HANDLE,
	stdout_r:   win32.HANDLE,
	deadline:   time.Tick,
	abort_flag: ^bool,
	timed_out:  bool,
	aborted:    bool,
}

@(private = "package")
helper_default_exe_name :: proc() -> string {
	return "dagda-pdf-render.exe"
}

@(private = "package")
helper_is_running :: proc(h: ^Helper_Proc) -> bool {
	return h != nil && h.running
}

@(private = "file")
quote_win_arg :: proc(arg: string, allocator := context.temp_allocator) -> string {
	b: strings.Builder
	strings.builder_init(&b, allocator)
	strings.write_byte(&b, '"')
	backslashes := 0
	for i := 0; i < len(arg); i += 1 {
		ch := arg[i]
		if ch == '\\' {
			backslashes += 1
		} else if ch == '"' {
			for _ in 0 ..< backslashes * 2 + 1 {
				strings.write_byte(&b, '\\')
			}
			strings.write_byte(&b, '"')
			backslashes = 0
		} else {
			for _ in 0 ..< backslashes {
				strings.write_byte(&b, '\\')
			}
			backslashes = 0
			strings.write_byte(&b, ch)
		}
	}
	for _ in 0 ..< backslashes * 2 {
		strings.write_byte(&b, '\\')
	}
	strings.write_byte(&b, '"')
	return strings.to_string(b)
}

@(private = "package")
helper_spawn :: proc(exe_path: string) -> (h: Helper_Proc, ok: bool) {
	sa := win32.SECURITY_ATTRIBUTES{
		nLength        = size_of(win32.SECURITY_ATTRIBUTES),
		bInheritHandle = true,
	}

	stdin_r, stdin_w: win32.HANDLE
	if !win32.CreatePipe(&stdin_r, &stdin_w, &sa, 0) {
		return {}, false
	}
	// Parent's write end must NOT be inherited by the child.
	if !win32.SetHandleInformation(stdin_w, win32.HANDLE_FLAG_INHERIT, 0) {
		win32.CloseHandle(stdin_r)
		win32.CloseHandle(stdin_w)
		return {}, false
	}

	stdout_r, stdout_w: win32.HANDLE
	if !win32.CreatePipe(&stdout_r, &stdout_w, &sa, 0) {
		win32.CloseHandle(stdin_r)
		win32.CloseHandle(stdin_w)
		return {}, false
	}
	// Parent's read end must NOT be inherited by the child.
	if !win32.SetHandleInformation(stdout_r, win32.HANDLE_FLAG_INHERIT, 0) {
		win32.CloseHandle(stdin_r)
		win32.CloseHandle(stdin_w)
		win32.CloseHandle(stdout_r)
		win32.CloseHandle(stdout_w)
		return {}, false
	}

	nul := win32.CreateFileW(
		win32.L("NUL"),
		win32.GENERIC_READ | win32.GENERIC_WRITE,
		win32.FILE_SHARE_READ | win32.FILE_SHARE_WRITE,
		&sa,
		win32.OPEN_EXISTING,
		win32.FILE_ATTRIBUTE_NORMAL,
		nil,
	)

	cmd_utf8 := quote_win_arg(exe_path, context.temp_allocator)
	cmd_w := win32.utf8_to_utf16(cmd_utf8, context.temp_allocator)

	si := win32.STARTUPINFOW{
		cb         = size_of(win32.STARTUPINFOW),
		hStdInput  = stdin_r,
		hStdOutput = stdout_w,
		hStdError  = nul != win32.INVALID_HANDLE_VALUE ? nul : nil,
		dwFlags    = win32.STARTF_USESTDHANDLES,
	}
	pi: win32.PROCESS_INFORMATION
	created := win32.CreateProcessW(
		nil,
		cstring16(raw_data(cmd_w)),
		nil,
		nil,
		true,
		win32.CREATE_NO_WINDOW | win32.CREATE_UNICODE_ENVIRONMENT,
		nil,
		nil,
		&si,
		&pi,
	)

	// Always close child ends in the parent immediately.
	win32.CloseHandle(stdin_r)
	win32.CloseHandle(stdout_w)
	if nul != nil && nul != win32.INVALID_HANDLE_VALUE {
		win32.CloseHandle(nul)
	}
	if !created {
		win32.CloseHandle(stdin_w)
		win32.CloseHandle(stdout_r)
		return {}, false
	}
	win32.CloseHandle(pi.hThread)

	h = Helper_Proc{
		running  = true,
		process  = pi.hProcess,
		stdin_w  = stdin_w,
		stdout_r = stdout_r,
	}
	return h, true
}

@(private = "package")
helper_kill_and_reap :: proc(h: ^Helper_Proc) {
	if h == nil || !h.running {
		return
	}
	h.running = false
	if h.process != nil {
		_ = win32.TerminateProcess(h.process, 9)
	}
	if h.stdin_w != nil {
		win32.CloseHandle(h.stdin_w)
		h.stdin_w = nil
	}
	if h.stdout_r != nil {
		win32.CloseHandle(h.stdout_r)
		h.stdout_r = nil
	}
	if h.process != nil {
		_ = win32.WaitForSingleObject(h.process, 2000)
		win32.CloseHandle(h.process)
		h.process = nil
	}
}

@(private = "package")
helper_graceful_stop :: proc(h: ^Helper_Proc, timeout_ms: u64) {
	if h == nil || !h.running {
		return
	}
	deadline := time.tick_add(time.tick_now(), time.Duration(timeout_ms) * time.Millisecond)
	io_ctx := helper_io_begin(h, deadline, nil)
	_ = proto.write_request(helper_io_writer(&io_ctx), proto.Req_Quit{})

	if h.stdin_w != nil {
		win32.CloseHandle(h.stdin_w)
		h.stdin_w = nil
	}
	if h.stdout_r != nil {
		win32.CloseHandle(h.stdout_r)
		h.stdout_r = nil
	}
	if h.process != nil {
		w := win32.WaitForSingleObject(h.process, win32.DWORD(min(timeout_ms, u64(max(u32)))))
		if w != win32.WAIT_OBJECT_0 {
			_ = win32.TerminateProcess(h.process, 9)
			_ = win32.WaitForSingleObject(h.process, 2000)
		}
		win32.CloseHandle(h.process)
		h.process = nil
	}
	h.running = false
}

@(private = "package")
helper_io_begin :: proc(h: ^Helper_Proc, deadline: time.Tick, abort_flag: ^bool) -> Helper_IO {
	return Helper_IO{
		process    = h.process,
		stdin_w    = h.stdin_w,
		stdout_r   = h.stdout_r,
		deadline   = deadline,
		abort_flag = abort_flag,
	}
}

@(private = "file")
io_check_abort :: proc(ctx: ^Helper_IO) -> bool {
	if ctx.abort_flag != nil && sync.atomic_load_explicit(ctx.abort_flag, .Acquire) {
		ctx.aborted = true
		return true
	}
	return false
}

@(private = "file")
win_stream_proc :: proc(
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
		for {
			if io_check_abort(ctx) {
				return 0, .Closed
			}
			avail: win32.DWORD
			if !win32.PeekNamedPipe(ctx.stdout_r, nil, 0, nil, &avail, nil) {
				last := win32.GetLastError()
				if last == win32.ERROR_BROKEN_PIPE || last == 233 /* ERROR_PIPE_NOT_CONNECTED */ {
					return 0, .EOF
				}
				return 0, .Unknown
			}
			if avail > 0 {
				want := win32.DWORD(min(len(p), int(avail)))
				got: win32.DWORD
				if !win32.ReadFile(ctx.stdout_r, raw_data(p), want, &got, nil) {
					last := win32.GetLastError()
					if last == win32.ERROR_BROKEN_PIPE {
						return 0, .EOF
					}
					return 0, .Unknown
				}
				if got == 0 {
					return 0, .EOF
				}
				return i64(got), .None
			}
			rem := time.tick_diff(time.tick_now(), ctx.deadline)
			if rem <= 0 {
				ctx.timed_out = true
				return 0, .Unexpected_EOF
			}
			wait_ms := win32.DWORD(min(max(i64(rem / time.Millisecond), 1), 5))
			w := win32.WaitForSingleObject(ctx.process, wait_ms)
			if w == win32.WAIT_OBJECT_0 {
				// Process exited: check once more for buffered bytes before reporting EOF.
				avail2: win32.DWORD
				if win32.PeekNamedPipe(ctx.stdout_r, nil, 0, nil, &avail2, nil) && avail2 > 0 {
					continue
				}
				return 0, .EOF
			}
		}

	case .Write:
		if len(p) == 0 {
			return 0, .None
		}
		if io_check_abort(ctx) {
			return 0, .Closed
		}
		if time.tick_diff(time.tick_now(), ctx.deadline) <= 0 {
			ctx.timed_out = true
			return 0, .Unexpected_EOF
		}
		want := win32.DWORD(min(len(p), 64 * 1024))
		wrote: win32.DWORD
		if !win32.WriteFile(ctx.stdin_w, raw_data(p), want, &wrote, nil) {
			return 0, .Closed
		}
		if wrote == 0 {
			return 0, .Short_Write
		}
		return i64(wrote), .None

	case .Query:
		return io.query_utility({.Read, .Write, .Query})
	}
	return 0, .Empty
}

@(private = "package")
helper_io_reader :: proc(ctx: ^Helper_IO) -> io.Reader {
	return io.Stream{procedure = win_stream_proc, data = ctx}
}

@(private = "package")
helper_io_writer :: proc(ctx: ^Helper_IO) -> io.Writer {
	return io.Stream{procedure = win_stream_proc, data = ctx}
}
