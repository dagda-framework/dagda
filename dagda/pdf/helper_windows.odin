#+build windows
package pdf

import "core:crypto"
import "core:encoding/hex"
import "core:fmt"
import "core:io"
import "core:strings"
import "core:sync"
import win32 "core:sys/windows"
import "core:time"
import "dagda:dagda/pdf/proto"
import "dagda:dagda/sdlhost"

foreign import advapi32_pdf "system:Advapi32.lib"

@(default_calling_convention = "system")
foreign advapi32_pdf {
	ConvertSidToStringSidW :: proc(
		Sid:       rawptr,
		StringSid: ^win32.wstring,
	) -> win32.BOOL ---

	ConvertStringSecurityDescriptorToSecurityDescriptorW :: proc(
		StringSecurityDescriptor: win32.LPCWSTR,
		StringSDRevision:         win32.DWORD,
		SecurityDescriptor:       ^win32.PSECURITY_DESCRIPTOR,
		SecurityDescriptorSize:   ^win32.ULONG,
	) -> win32.BOOL ---
}

@(private = "file")
WIN_SDDL_REVISION_1 :: win32.DWORD(1)
@(private = "file")
WIN_PIPE_BUFFER_BYTES :: win32.DWORD(2 * 1024 * 1024) // 2 MiB pipe buffer for large page bitmaps
@(private = "file")
WIN_FILE_FLAG_FIRST_PIPE_INSTANCE :: win32.DWORD(0x00080000)
@(private = "file")
WIN_PIPE_REJECT_REMOTE_CLIENTS :: win32.DWORD(0x00000008)
@(private = "file")
WIN_PROC_THREAD_ATTRIBUTE_HANDLE_LIST :: win32.DWORD_PTR(0x00020002)

@(private = "file")
g_win_pipe_seq: u64

@(private = "package")
Helper_Proc :: struct {
	running:  bool,
	gen:      u64,
	process:  win32.HANDLE,
	stdin_w:  win32.HANDLE,
	stdout_r: win32.HANDLE,
	read_ev:  win32.HANDLE,
	write_ev: win32.HANDLE,
}

@(private = "package")
Helper_IO :: struct {
	process:    win32.HANDLE,
	stdin_w:    win32.HANDLE,
	stdout_r:   win32.HANDLE,
	read_ev:    win32.HANDLE,
	write_ev:   win32.HANDLE,
	deadline:   time.Tick,
	abort_flag: ^bool,
	cancel:     ^sdlhost.Task_Cancel,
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

@(private = "package")
helper_kill_externally_for_test :: proc(h: ^Helper_Proc) {
	if h != nil && h.running && h.process != nil {
		_ = win32.TerminateProcess(h.process, 9)
		_ = win32.WaitForSingleObject(h.process, 2000)
	}
}

@(private = "file")
close_helper_handles :: proc(h: ^Helper_Proc) {
	if h.stdin_w != nil {
		win32.CloseHandle(h.stdin_w)
		h.stdin_w = nil
	}
	if h.stdout_r != nil {
		win32.CloseHandle(h.stdout_r)
		h.stdout_r = nil
	}
	if h.read_ev != nil {
		win32.CloseHandle(h.read_ev)
		h.read_ev = nil
	}
	if h.write_ev != nil {
		win32.CloseHandle(h.write_ev)
		h.write_ev = nil
	}
	if h.process != nil {
		win32.CloseHandle(h.process)
		h.process = nil
	}
}

// helper_is_alive checks whether the spawned helper process is still alive
// (non-blocking WaitForSingleObject with 0 timeout). If it exited while idle,
// closes handles, clears running, and returns false.
@(private = "package")
helper_is_alive :: proc(h: ^Helper_Proc) -> bool {
	if h == nil || !h.running || h.process == nil {
		return false
	}
	if win32.WaitForSingleObject(h.process, 0) == win32.WAIT_TIMEOUT {
		return true
	}
	h.running = false
	close_helper_handles(h)
	return false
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

@(private = "file")
create_owner_only_sd :: proc() -> (sd: win32.PSECURITY_DESCRIPTOR, ok: bool) {
	tok: win32.HANDLE
	if !win32.OpenProcessToken(win32.GetCurrentProcess(), win32.TOKEN_QUERY, &tok) {
		return nil, false
	}
	defer win32.CloseHandle(tok)

	needed: win32.DWORD
	_ = win32.GetTokenInformation(tok, .TokenUser, nil, 0, &needed)
	if needed == 0 {
		return nil, false
	}
	words := (int(needed) + size_of(uintptr) - 1) / size_of(uintptr)
	buf, berr := make([]uintptr, words, context.temp_allocator)
	if berr != nil || len(buf) != words {
		return nil, false
	}
	if !win32.GetTokenInformation(tok, .TokenUser, raw_data(buf), win32.DWORD(words * size_of(uintptr)), &needed) {
		return nil, false
	}
	tu := (^win32.TOKEN_USER)(raw_data(buf))
	if tu.User.Sid == nil {
		return nil, false
	}
	sid_w: win32.wstring
	if !ConvertSidToStringSidW(tu.User.Sid, &sid_w) || sid_w == nil {
		return nil, false
	}
	defer win32.LocalFree(rawptr(sid_w))

	sid_str, serr := win32.wstring_to_utf8_alloc(sid_w, -1, context.temp_allocator)
	if serr != nil || len(sid_str) == 0 {
		return nil, false
	}
	sddl := fmt.tprintf("O:%sD:P(A;;GA;;;%s)", sid_str, sid_str)
	sddl_w := win32.utf8_to_utf16(sddl, context.temp_allocator)
	if !ConvertStringSecurityDescriptorToSecurityDescriptorW(cstring16(raw_data(sddl_w)), WIN_SDDL_REVISION_1, &sd, nil) || sd == nil {
		return nil, false
	}
	return sd, true
}

// create_overlapped_pipe_pair creates a single-instance, local-only,
// owner-only named pipe with a random name suffix and 2 MiB buffer: the parent
// end is opened with FILE_FLAG_OVERLAPPED (non-inheritable) for deadline/cancel
// blocking I/O without sleep-polling, while the child end is synchronous.
@(private = "file")
create_overlapped_pipe_pair :: proc(
	parent_is_writer: bool,
	suffix:           string,
) -> (parent_h: win32.HANDLE, child_h: win32.HANDLE, ok: bool) {
	sd, sd_ok := create_owner_only_sd()
	if !sd_ok {
		return nil, nil, false
	}
	defer win32.LocalFree(sd)

	rand_raw: [16]u8
	crypto.rand_bytes(rand_raw[:])
	rand_hex := string(hex.encode(rand_raw[:], context.temp_allocator))

	pid := win32.GetCurrentProcessId()
	seq := sync.atomic_add(&g_win_pipe_seq, 1) + 1
	name_utf8 := fmt.tprintf(`\\.\pipe\dagda-pdf-%d-%d-%s-%s`, pid, seq, rand_hex, suffix)
	name_w := win32.utf8_to_utf16(name_utf8, context.temp_allocator)

	pipe_sa := win32.SECURITY_ATTRIBUTES{
		nLength              = size_of(win32.SECURITY_ATTRIBUTES),
		lpSecurityDescriptor = sd,
		bInheritHandle       = false, // non-inheritable parent end
	}
	open_mode := (parent_is_writer ? win32.PIPE_ACCESS_OUTBOUND : win32.PIPE_ACCESS_INBOUND) |
		win32.FILE_FLAG_OVERLAPPED | WIN_FILE_FLAG_FIRST_PIPE_INSTANCE

	srv := win32.CreateNamedPipeW(
		cstring16(raw_data(name_w)),
		open_mode,
		win32.PIPE_TYPE_BYTE | win32.PIPE_WAIT | WIN_PIPE_REJECT_REMOTE_CLIENTS,
		1,
		WIN_PIPE_BUFFER_BYTES,
		WIN_PIPE_BUFFER_BYTES,
		0,
		&pipe_sa,
	)
	if srv == nil || srv == win32.INVALID_HANDLE_VALUE {
		return nil, nil, false
	}

	// Win32 requires every handle listed in PROC_THREAD_ATTRIBUTE_HANDLE_LIST
	// to have HANDLE_FLAG_INHERIT set (else CreateProcessW fails with
	// ERROR_INVALID_PARAMETER); the attribute list itself ensures ONLY the
	// helper's stdio handles are inherited by the child process.
	child_sa := win32.SECURITY_ATTRIBUTES{
		nLength        = size_of(win32.SECURITY_ATTRIBUTES),
		bInheritHandle = true,
	}
	child_access := parent_is_writer ? win32.GENERIC_READ : win32.GENERIC_WRITE
	cli := win32.CreateFileW(
		cstring16(raw_data(name_w)),
		child_access,
		0,
		&child_sa,
		win32.OPEN_EXISTING,
		win32.FILE_ATTRIBUTE_NORMAL, // synchronous handle for child stdio
		nil,
	)
	if cli == nil || cli == win32.INVALID_HANDLE_VALUE {
		win32.CloseHandle(srv)
		return nil, nil, false
	}

	return srv, cli, true
}

@(private = "package")
helper_spawn :: proc(exe_path: string) -> (h: Helper_Proc, ok: bool) {
	stdin_w, stdin_r, ok1 := create_overlapped_pipe_pair(true, "in")
	if !ok1 {
		return {}, false
	}
	stdout_r, stdout_w, ok2 := create_overlapped_pipe_pair(false, "out")
	if !ok2 {
		win32.CloseHandle(stdin_w)
		win32.CloseHandle(stdin_r)
		return {}, false
	}

	read_ev := win32.CreateEventW(nil, true, false, nil)
	write_ev := win32.CreateEventW(nil, true, false, nil)
	if read_ev == nil || write_ev == nil {
		if read_ev != nil  { win32.CloseHandle(read_ev) }
		if write_ev != nil { win32.CloseHandle(write_ev) }
		win32.CloseHandle(stdin_w)
		win32.CloseHandle(stdin_r)
		win32.CloseHandle(stdout_r)
		win32.CloseHandle(stdout_w)
		return {}, false
	}

	nul_sa := win32.SECURITY_ATTRIBUTES{
		nLength        = size_of(win32.SECURITY_ATTRIBUTES),
		bInheritHandle = true,
	}
	nul := win32.CreateFileW(
		win32.L("NUL"),
		win32.GENERIC_READ | win32.GENERIC_WRITE,
		win32.FILE_SHARE_READ | win32.FILE_SHARE_WRITE,
		&nul_sa,
		win32.OPEN_EXISTING,
		win32.FILE_ATTRIBUTE_NORMAL,
		nil,
	)
	has_nul := nul != nil && nul != win32.INVALID_HANDLE_VALUE

	// Restrict handle inheritance strictly to the helper's stdio handles via
	// PROC_THREAD_ATTRIBUTE_HANDLE_LIST so no unrelated host handles leak.
	inherit_handles: [3]win32.HANDLE
	inherit_count := 2
	inherit_handles[0] = stdin_r
	inherit_handles[1] = stdout_w
	if has_nul {
		inherit_handles[2] = nul
		inherit_count = 3
	}

	attr_size: win32.SIZE_T
	_ = win32.InitializeProcThreadAttributeList(nil, 1, 0, &attr_size)
	attr_buf: []byte
	attr_list: win32.LPPROC_THREAD_ATTRIBUTE_LIST
	attr_ready := false
	if attr_size > 0 {
		var_buf, berr := make([]byte, int(attr_size), context.temp_allocator)
		if berr == nil {
			attr_buf = var_buf
			attr_list = win32.LPPROC_THREAD_ATTRIBUTE_LIST(raw_data(attr_buf))
			if win32.InitializeProcThreadAttributeList(attr_list, 1, 0, &attr_size) {
				if win32.UpdateProcThreadAttribute(
					attr_list,
					0,
					WIN_PROC_THREAD_ATTRIBUTE_HANDLE_LIST,
					raw_data(inherit_handles[:inherit_count]),
					win32.SIZE_T(inherit_count * size_of(win32.HANDLE)),
					nil,
					nil,
				) {
					attr_ready = true
				} else {
					win32.DeleteProcThreadAttributeList(attr_list)
				}
			}
		}
	}
	defer if attr_ready {
		win32.DeleteProcThreadAttributeList(attr_list)
	}

	cmd_utf8 := quote_win_arg(exe_path, context.temp_allocator)
	cmd_w := win32.utf8_to_utf16(cmd_utf8, context.temp_allocator)

	si_ex := win32.STARTUPINFOEXW{
		StartupInfo = win32.STARTUPINFOW{
			cb         = attr_ready ? size_of(win32.STARTUPINFOEXW) : size_of(win32.STARTUPINFOW),
			hStdInput  = stdin_r,
			hStdOutput = stdout_w,
			hStdError  = has_nul ? nul : nil,
			dwFlags    = win32.STARTF_USESTDHANDLES,
		},
		lpAttributeList = attr_ready ? attr_list : nil,
	}
	flags := win32.DWORD(win32.CREATE_NO_WINDOW | win32.CREATE_UNICODE_ENVIRONMENT)
	if attr_ready {
		flags |= win32.DWORD(win32.EXTENDED_STARTUPINFO_PRESENT)
	}

	pi: win32.PROCESS_INFORMATION
	created := win32.CreateProcessW(
		nil,
		cstring16(raw_data(cmd_w)),
		nil,
		nil,
		true,
		flags,
		nil,
		nil,
		&si_ex.StartupInfo,
		&pi,
	)

	// Always close child ends in the parent immediately.
	win32.CloseHandle(stdin_r)
	win32.CloseHandle(stdout_w)
	if has_nul {
		win32.CloseHandle(nul)
	}
	if !created {
		win32.CloseHandle(read_ev)
		win32.CloseHandle(write_ev)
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
		read_ev  = read_ev,
		write_ev = write_ev,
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
		_ = win32.WaitForSingleObject(h.process, 2000)
	}
	close_helper_handles(h)
}

@(private = "package")
helper_graceful_stop :: proc(h: ^Helper_Proc, timeout_ms: u64) {
	if h == nil || !h.running {
		return
	}
	deadline := time.tick_add(time.tick_now(), time.Duration(timeout_ms) * time.Millisecond)
	io_ctx := helper_io_begin(h, deadline, nil, nil)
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
	}
	h.running = false
	close_helper_handles(h)
}

@(private = "package")
helper_io_begin :: proc(
	h:          ^Helper_Proc,
	deadline:   time.Tick,
	abort_flag: ^bool,
	cancel:     ^sdlhost.Task_Cancel,
) -> Helper_IO {
	return Helper_IO{
		process    = h.process,
		stdin_w    = h.stdin_w,
		stdout_r   = h.stdout_r,
		read_ev    = h.read_ev,
		write_ev   = h.write_ev,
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

// wait_overlapped blocks on the overlapped completion event until the I/O
// finishes, the deadline expires, or abort/cancel fires. Always cancels and
// drains the overlapped request before returning on timeout/abort so the
// kernel never writes to stack memory after return.
@(private = "file")
wait_overlapped :: proc(
	ctx:    ^Helper_IO,
	handle: win32.HANDLE,
	ov:     ^win32.OVERLAPPED,
) -> (transferred: win32.DWORD, err: io.Error) {
	for {
		if io_check_abort(ctx) {
			_ = win32.CancelIoEx(handle, ov)
			_ = win32.GetOverlappedResult(handle, ov, &transferred, true)
			return 0, .Closed
		}
		rem := time.tick_diff(time.tick_now(), ctx.deadline)
		if rem <= 0 {
			ctx.timed_out = true
			_ = win32.CancelIoEx(handle, ov)
			_ = win32.GetOverlappedResult(handle, ov, &transferred, true)
			return 0, .Unexpected_EOF
		}
		wait_ms := win32.DWORD(min(max(i64(rem / time.Millisecond), 1), 25))
		w := win32.WaitForSingleObject(ov.hEvent, wait_ms)
		if w == win32.WAIT_OBJECT_0 {
			if win32.GetOverlappedResult(handle, ov, &transferred, false) {
				return transferred, .None
			}
			last := win32.GetLastError()
			if last == win32.ERROR_BROKEN_PIPE || last == 233 /* ERROR_PIPE_NOT_CONNECTED */ {
				return 0, .EOF
			}
			return 0, .Unknown
		}
		if w != win32.WAIT_TIMEOUT {
			_ = win32.CancelIoEx(handle, ov)
			_ = win32.GetOverlappedResult(handle, ov, &transferred, true)
			return 0, .Unknown
		}
	}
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
		if io_check_abort(ctx) {
			return 0, .Closed
		}
		if time.tick_diff(time.tick_now(), ctx.deadline) <= 0 {
			ctx.timed_out = true
			return 0, .Unexpected_EOF
		}
		_ = win32.ResetEvent(ctx.read_ev)
		ov := win32.OVERLAPPED{hEvent = ctx.read_ev}
		want := win32.DWORD(min(len(p), int(WIN_PIPE_BUFFER_BYTES)))
		got: win32.DWORD
		if win32.ReadFile(ctx.stdout_r, raw_data(p), want, &got, &ov) {
			if got == 0 {
				return 0, .EOF
			}
			return i64(got), .None
		}
		last := win32.GetLastError()
		if last == win32.ERROR_IO_PENDING {
			transferred, werr := wait_overlapped(ctx, ctx.stdout_r, &ov)
			if werr != .None {
				return 0, werr
			}
			if transferred == 0 {
				return 0, .EOF
			}
			return i64(transferred), .None
		}
		if last == win32.ERROR_BROKEN_PIPE || last == 233 /* ERROR_PIPE_NOT_CONNECTED */ {
			return 0, .EOF
		}
		return 0, .Unknown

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
		_ = win32.ResetEvent(ctx.write_ev)
		ov := win32.OVERLAPPED{hEvent = ctx.write_ev}
		want := win32.DWORD(min(len(p), int(WIN_PIPE_BUFFER_BYTES)))
		wrote: win32.DWORD
		if win32.WriteFile(ctx.stdin_w, raw_data(p), want, &wrote, &ov) {
			if wrote == 0 {
				return 0, .Short_Write
			}
			return i64(wrote), .None
		}
		last := win32.GetLastError()
		if last == win32.ERROR_IO_PENDING {
			transferred, werr := wait_overlapped(ctx, ctx.stdin_w, &ov)
			if werr != .None {
				return 0, werr == .EOF ? .Closed : werr
			}
			if transferred == 0 {
				return 0, .Short_Write
			}
			return i64(transferred), .None
		}
		return 0, .Closed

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
