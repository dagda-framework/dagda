package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"
import "dagda:dagda/driver"

// Cancellation: SIGINT/SIGTERM (Ctrl+C on Windows) set this; every wait
// checks it.
cancel_flag: bool

is_cancelled :: proc() -> bool {
	return sync.atomic_load_explicit(&cancel_flag, .Acquire)
}

mark_cancelled :: proc "contextless" () {
	sync.atomic_store_explicit(&cancel_flag, true, .Release)
}

Deadline :: time.Tick

deadline_in :: proc(seconds: f64) -> Deadline {
	return time.tick_add(time.tick_now(), time.Duration(seconds * f64(time.Second)))
}

passed :: proc(d: Deadline) -> bool {
	return time.tick_diff(d, time.tick_now()) >= 0
}

// pause sleeps up to ms, waking early when cancelled. It returns false if
// cancelled.
pause :: proc(ms: int) -> bool {
	for _ in 0 ..< ms / 5 + 1 {
		if is_cancelled() {
			return false
		}
		time.sleep(5 * time.Millisecond)
	}
	return !is_cancelled()
}

Io_Result :: enum {
	Ok,
	Timeout,
	Lost,
	Cancelled,
}

// Conn is one driver connection with deadline-bounded line reads.
Conn :: struct {
	fd:      driver.Socket_Handle,
	buf:     [dynamic]u8,
	scanned: int,
	timeout: f64,
}

conn_close :: proc(c: ^Conn) {
	if c.fd != driver.INVALID_SOCKET_HANDLE {
		driver.close_socket(c.fd)
		c.fd = driver.INVALID_SOCKET_HANDLE
	}
}

conn_open :: proc(path: string, timeout: f64, allocator := context.allocator) -> (c: Conn, ok: bool) {
	fd, connected := driver.connect_unix(path)
	if !connected {
		return {fd = driver.INVALID_SOCKET_HANDLE}, false
	}
	if !driver.set_nonblocking_socket(fd) {
		driver.close_socket(fd)
		return {fd = driver.INVALID_SOCKET_HANDLE}, false
	}
	return Conn{fd = fd, buf = make([dynamic]u8, 0, 4096, allocator), timeout = timeout}, true
}

conn_send :: proc(c: ^Conn, data: string, deadline: Deadline) -> Io_Result {
	sent := 0
	for sent < len(data) {
		if is_cancelled() {
			return .Cancelled
		}
		n, serr := driver.socket_send(c.fd, raw_data(data[sent:]), len(data) - sent)
		if n > 0 {
			sent += n
			continue
		}
		if serr != .Again {
			return .Lost
		}
		if passed(deadline) {
			return .Timeout
		}
		time.sleep(time.Millisecond)
	}
	return .Ok
}

conn_read_line :: proc(c: ^Conn, deadline: Deadline) -> (line: string, res: Io_Result) {
	chunk: [16384]u8
	for {
		for i := c.scanned; i < len(c.buf); i += 1 {
			if c.buf[i] == '\n' {
				end := i
				if end > 0 && c.buf[end - 1] == '\r' {
					end -= 1
				}
				line = strings.clone(string(c.buf[:end]))
				remove_range(&c.buf, 0, i + 1)
				c.scanned = 0
				return line, .Ok
			}
		}
		c.scanned = len(c.buf)
		if is_cancelled() {
			return "", .Cancelled
		}
		if passed(deadline) {
			return "", .Timeout
		}
		reqs := [1]driver.Socket_Poll_Request{{fd = c.fd, want_read = true}}
		results: [1]driver.Socket_Poll_Result
		ready := driver.socket_poll(reqs[:], results[:])
		if ready < 0 {
			return "", .Lost
		}
		if ready == 0 || !(results[0].read || results[0].hup || results[0].err) {
			time.sleep(time.Millisecond)
			continue
		}
		n, serr := driver.socket_recv(c.fd, &chunk[0], len(chunk))
		if n > 0 {
			append(&c.buf, ..chunk[:n])
			continue
		}
		if n < 0 && serr == .Again {
			continue
		}
		return "", .Lost
	}
}

// reply_error_name is the "error" of a {"ok":false,...} reply, or "" for a
// success.
reply_error_name :: proc(reply: string) -> string {
	if strings.has_prefix(reply, `{"ok":true`) {
		return ""
	}
	v, err := json.parse_string(reply, parse_integers = true)
	if err != nil {
		return "Malformed_Reply"
	}
	obj, _ := v.(json.Object)
	ok, _ := obj["ok"].(json.Boolean)
	if ok {
		return ""
	}
	name, _ := obj["error"].(json.String)
	if len(name) == 0 {
		return "Unknown_Error"
	}
	return string(name)
}

// request sends one request line and reads its reply. mutating marks a
// request that changes app state, for may_have_applied. A driver error reply
// becomes App_Error (or Unauthorized / Permission_Denied), with the request
// known not to have applied.
request :: proc(c: ^Conn, line: string, mutating: bool) -> (reply: string, err: Cli_Error, failed: bool) {
	deadline := deadline_in(c.timeout)
	if is_cancelled() {
		return "", {code = "Cancelled", phase = "request", message = "cancelled before sending"}, true
	}
	payload := strings.concatenate({line, "\n"})
	switch conn_send(c, payload, deadline) {
	case .Ok:
	case .Timeout:
		return "", {code = "Timeout", phase = "request", message = "the app did not accept the request in time"}, true
	case .Lost:
		return "", {code = "Connection_Lost", phase = "request", message = "the connection closed while sending"}, true
	case .Cancelled:
		return "", {code = "Cancelled", phase = "request", message = "cancelled while sending"}, true
	}
	r, res := conn_read_line(c, deadline)
	switch res {
	case .Ok:
	case .Timeout:
		return "", {code = "Timeout", phase = "reply", message = fmt.tprintf("no reply within %gs (--timeout)", c.timeout), may_have_applied = mutating}, true
	case .Lost:
		return "", {code = "Connection_Lost", phase = "reply", message = "the app closed the connection before replying", may_have_applied = mutating}, true
	case .Cancelled:
		return "", {code = "Cancelled", phase = "reply", message = "cancelled while waiting for the reply", may_have_applied = mutating}, true
	}
	if name := reply_error_name(r); len(name) > 0 {
		return r, app_error(name), true
	}
	return r, {}, false
}

app_error :: proc(name: string) -> Cli_Error {
	switch name {
	case "Unauthorized":
		return {code = "Unauthorized", phase = "auth", message = "the app requires a token", app_error = name,
			hint = "pass --token-file with the file the app was started with (--auth-token-file), or set DAGDA_TOKEN_FILE"}
	case "Permission_Denied":
		return {code = "Permission_Denied", phase = "app", message = "the token's scopes or the app's role allowlists do not allow this", app_error = name,
			hint = "see docs/driver-permissions.md"}
	}
	return {code = "App_Error", phase = "app", message = fmt.tprintf("the app refused the request: %s", name), app_error = name}
}

// authenticate sends the token from path, if any. The token is read from the
// file, sent once and wiped; it never appears in argv, output or errors.
authenticate :: proc(c: ^Conn, token_file: string) -> (err: Cli_Error, failed: bool) {
	if len(token_file) == 0 {
		return {}, false
	}
	data, rerr := os.read_entire_file_from_path(token_file, context.allocator)
	if rerr != nil {
		return {code = "Bad_Arguments", phase = "auth", message = fmt.tprintf("cannot read token file %s", token_file)}, true
	}
	defer {
		for i in 0 ..< len(data) { data[i] = 0 }
		delete(data)
	}
	tok := strings.trim_space(string(data))
	if len(tok) == 0 {
		return {code = "Bad_Arguments", phase = "auth", message = fmt.tprintf("token file %s is empty", token_file)}, true
	}
	b: strings.Builder
	strings.builder_init(&b)
	defer {
		for i in 0 ..< len(b.buf) { b.buf[i] = 0 }
		strings.builder_destroy(&b)
	}
	strings.write_string(&b, `{"op":"auth","token":`)
	driver.write_json_string(&b, tok)
	strings.write_string(&b, "}\n")
	deadline := deadline_in(c.timeout)
	if conn_send(c, strings.to_string(b), deadline) != .Ok {
		return {code = "Connection_Lost", phase = "auth", message = "could not send the token"}, true
	}
	reply, res := conn_read_line(c, deadline)
	if res == .Cancelled {
		return {code = "Cancelled", phase = "auth", message = "cancelled during authentication"}, true
	}
	if res != .Ok {
		return {code = res == .Timeout ? "Timeout" : "Connection_Lost", phase = "auth", message = "no reply to authentication"}, true
	}
	if name := reply_error_name(reply); len(name) > 0 {
		e := app_error(name)
		e.code = "Unauthorized"
		e.phase = "auth"
		e.message = "the app rejected the token"
		return e, true
	}
	return {}, false
}
