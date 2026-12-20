package sdlhost

import "base:runtime"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "core:unicode/utf8"

// Open links, files and folders with the system, and show a file selected in
// the file manager (#433).
//
//   open_url(url)                 a link, in the default browser or mail app
//   open_path(path)               a file in its default app, a folder in the
//                                 file manager
//   reveal_in_file_manager(path)  the containing folder, with path selected
//
// Per system:
//   - Linux:   xdg-open, or the XDG portal (org.freedesktop.portal.OpenURI)
//              inside Flatpak or Snap or when xdg-open is missing; reveal uses
//              org.freedesktop.FileManager1.ShowItems, falling back to
//              opening the folder.
//   - macOS:   NSWorkspace openURL: and activateFileViewerSelectingURLs:.
//   - Windows: ShellExecuteW and SHOpenFolderAndSelectItems.
//
// No shell is involved on any system: the target reaches the system as one
// argument, so spaces, quotes, ';' and non-ASCII names pass through unchanged
// and nothing in a name can run as a command.
//
// Untrusted links: open_url accepts only the schemes in DEFAULT_URL_SCHEMES
// (https, http, mailto) unless the app passes its own list. Handing an
// arbitrary URL to the system is how a link in a message can run a program
// (for example a file: URL to an executable, or a Windows protocol handler),
// so widen the list only with schemes the app trusts. open_path and
// reveal_in_file_manager are for paths the app itself chose; on Windows,
// open_path on an executable runs it, as a double-click would.
//
// Threads: all three procs may be called from any thread, including the host
// thread. They check the argument, return false at once if it is refused, and
// otherwise hand the request to a short-lived worker thread and return true.
// The optional done callback runs on that worker thread with ok = false when
// the system could not open the target. It must not touch SDL, the view or
// other host state: record the outcome under your own lock and call
// request_rebuild, as with any worker (see examples/worker-rebuild).
//
// Testing: when the environment variable DAGDA_TEST_OPENER names a program,
// every request runs that program instead, with argv [program, kind, target]
// where kind is "url", "path" or "reveal". done receives true when it exits
// with status 0. CI uses this to check that targets pass through unchanged
// without opening a real browser.

DEFAULT_URL_SCHEMES :: []string{"https", "http", "mailto"}

// Open_Done reports whether the system accepted the request. It runs on a
// worker thread; see the Threads note above.
Open_Done :: #type proc(user_data: rawptr, ok: bool)

TEST_OPENER_ENV :: "DAGDA_TEST_OPENER"

@(private = "package")
Open_Kind :: enum u8 {
	Url,
	Path,
	Reveal,
}

@(private = "package")
Open_Request :: struct {
	kind:      Open_Kind,
	target:    string,
	done:      Open_Done,
	user_data: rawptr,
}

// open_url hands url to the system's handler for its scheme. It returns false
// at once if url is malformed or its scheme is not in allowed_schemes (nil
// means DEFAULT_URL_SCHEMES); otherwise true, and done reports the outcome.
open_url :: proc(url: string, allowed_schemes: []string = nil, done: Open_Done = nil, user_data: rawptr = nil) -> bool {
	if !open_url_allowed(url, allowed_schemes) {
		return false
	}
	return open_dispatch(.Url, url, done, user_data)
}

// open_path opens a file in its default app or a folder in the file manager.
// path must be absolute and exist; otherwise it returns false at once.
open_path :: proc(path: string, done: Open_Done = nil, user_data: rawptr = nil) -> bool {
	if !open_path_valid(path) {
		return false
	}
	return open_dispatch(.Path, path, done, user_data)
}

// reveal_in_file_manager opens the folder containing path with path selected.
// path must be absolute and exist; otherwise it returns false at once.
reveal_in_file_manager :: proc(path: string, done: Open_Done = nil, user_data: rawptr = nil) -> bool {
	if !open_path_valid(path) {
		return false
	}
	return open_dispatch(.Reveal, path, done, user_data)
}

// open_url_allowed reports whether open_url would accept url: valid UTF-8 with
// no control characters or spaces, an RFC 3986 scheme, something after the
// colon, and a scheme in allowed_schemes (nil or empty means
// DEFAULT_URL_SCHEMES),
// compared without regard to ASCII case.
open_url_allowed :: proc(url: string, allowed_schemes: []string = nil) -> bool {
	if !open_text_valid(url) || strings.index_byte(url, ' ') >= 0 {
		return false
	}
	scheme, ok := url_scheme_of(url)
	if !ok || len(url) == len(scheme) + 1 {
		return false
	}
	schemes := allowed_schemes if len(allowed_schemes) > 0 else DEFAULT_URL_SCHEMES
	for s in schemes {
		if strings.equal_fold(s, scheme) {
			return true
		}
	}
	return false
}

// open_path_valid reports whether open_path would accept path: valid UTF-8
// with no control characters, absolute, and existing.
open_path_valid :: proc(path: string) -> bool {
	return open_text_valid(path) && filepath.is_abs(path) && os.exists(path)
}

@(private = "package")
open_text_valid :: proc(s: string) -> bool {
	if len(s) == 0 || !utf8.valid_string(s) {
		return false
	}
	for i in 0 ..< len(s) {
		if s[i] < 0x20 || s[i] == 0x7f {
			return false
		}
	}
	return true
}

// file_uri_from_path builds a file:// URI for an absolute POSIX path,
// percent-encoding every byte outside RFC 3986 unreserved characters and '/'.
// The result is allocated with allocator.
file_uri_from_path :: proc(path: string, allocator := context.allocator) -> string {
	HEX := "0123456789ABCDEF"
	b := strings.builder_make(0, len(path) + 16, allocator)
	strings.write_string(&b, "file://")
	for i in 0 ..< len(path) {
		ch := path[i]
		unreserved := (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') ||
			(ch >= '0' && ch <= '9') || ch == '-' || ch == '.' || ch == '_' || ch == '~' || ch == '/'
		if unreserved {
			strings.write_byte(&b, ch)
		} else {
			strings.write_byte(&b, '%')
			strings.write_byte(&b, HEX[ch >> 4])
			strings.write_byte(&b, HEX[ch & 0xf])
		}
	}
	return strings.to_string(b)
}

@(private = "file")
open_dispatch :: proc(kind: Open_Kind, target: string, done: Open_Done, user_data: rawptr) -> bool {
	heap := runtime.heap_allocator()
	req := new(Open_Request, heap)
	if req == nil {
		return false
	}
	copy, err := strings.clone(target, heap)
	if err != nil {
		free(req, heap)
		return false
	}
	req^ = {kind = kind, target = copy, done = done, user_data = user_data}
	// No init_context, so the thread package frees the worker's temp allocator.
	t := thread.create_and_start_with_poly_data(req, open_worker, nil, .Normal, true, "dagda-open")
	if t == nil {
		delete(copy, heap)
		free(req, heap)
		return false
	}
	return true
}

@(private = "file")
open_worker :: proc(req: ^Open_Request) {
	heap := runtime.heap_allocator()
	ok: bool
	if opener, has := os.lookup_env(TEST_OPENER_ENV, context.temp_allocator); has && len(opener) > 0 {
		KIND_WORD := [Open_Kind]string{.Url = "url", .Path = "path", .Reveal = "reveal"}
		ok = open_run_command({opener, KIND_WORD[req.kind], req.target})
	} else {
		switch req.kind {
		case .Url:    ok = platform_open_url(req.target)
		case .Path:   ok = platform_open_path(req.target)
		case .Reveal: ok = platform_reveal(req.target)
		}
	}
	if req.done != nil {
		req.done(req.user_data, ok)
	}
	delete(req.target, heap)
	free(req, heap)
}

// os.process_start is not thread-safe (it changes handle inheritance), so
// workers start their child processes one at a time.
@(private = "file")
g_open_spawn_lock: sync.Mutex

// OPEN_SETTLE_TIME is how long open_run_command waits for the opener to
// exit. Some openers stay running until the app they started closes (on
// Omarchy, xdg-open waits for the terminal editor), so an opener still
// running after this long is taken to have succeeded.
@(private = "package")
OPEN_SETTLE_TIME :: 3 * time.Second

// open_run_command runs argv directly (no shell) and reports whether it
// exited with status 0, or was still running after OPEN_SETTLE_TIME. A
// process still running is waited for on its own thread, so it is reaped
// when it exits.
@(private = "package")
open_run_command :: proc(argv: []string) -> bool {
	p: os.Process
	err: os.Error
	{
		sync.mutex_guard(&g_open_spawn_lock)
		p, err = os.process_start({command = argv})
	}
	if err != nil {
		return false
	}
	state, werr := os.process_wait(p, OPEN_SETTLE_TIME)
	if werr == os.General_Error.Timeout {
		reap :: proc(p: os.Process) {
			_, _ = os.process_wait(p)
		}
		if thread.create_and_start_with_poly_data(p, reap, nil, .Normal, true, "dagda-open-reap") == nil {
			_, _ = os.process_wait(p)
		}
		return true
	}
	return werr == nil && state.exited && state.exit_code == 0
}
