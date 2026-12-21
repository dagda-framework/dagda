package sdlhost

import "base:runtime"
import "core:crypto/hash"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// URL scheme handling and single-instance apps (#350).
//
// An app opts into single-instance mode by setting App.single_instance.app_id
// (for example its reverse-DNS package.json "id"). The first instance acquires
// an exclusive OS lock and listens on a per-user Unix-domain socket inside the
// same private runtime directory the driver registry uses (driver.registry_dir:
// $DAGDA_RUNTIME_DIR, $XDG_RUNTIME_DIR/dagda, <temp>/dagda-<uid>, or
// <temp>\dagda). A second launch forwards its non-host CLI arguments over that
// channel and exits 0 without opening a window; the running instance brings
// its window forward and delivers the arguments on the host thread.
//
// Open-URL events arrive on the host thread via App.on_open_url from:
//   - command-line launch arguments matching App.url_schemes (or any valid
//     RFC 3986 scheme of length >= 2 when App.url_schemes is empty);
//   - forwarded arguments from a second instance;
//   - macOS Apple Events (kInternetEventClass / kAEGetURL);
//   - the driver "open-url" operation ({"op":"open-url","url":"..."}).

// Open_URL_Handler is invoked on the host thread when the app receives a URL
// to open. url is borrowed for the duration of the call; copy it if retained.
// Return true to request one frame rebuild.
Open_URL_Handler :: #type proc(user_data: rawptr, url: string) -> bool

// Second_Instance_Handler is invoked on the host thread when another launch of
// the same single-instance app forwards its non-host CLI arguments. args and
// its strings are borrowed for the duration of the call. Called even when args
// is empty (for example a second click on the app icon). Return true to
// request one frame rebuild.
Second_Instance_Handler :: #type proc(user_data: rawptr, args: []string) -> bool

// Single_Instance_Config configures per-user single-instance locking and
// argument forwarding on App and Multi_App.
Single_Instance_Config :: struct {
	// Stable application identifier (for example "dev.dagda.MyApp"). Leaving
	// app_id empty disables single-instance mode with zero per-frame work.
	app_id:          string,
	// Optional explicit non-host launch arguments (such as remaining from
	// parse_cli_args_split(os.args[1:])). When has_launch_args is false, the
	// host extracts non-host arguments from os.args[1:] via app_args().
	launch_args:     []string,
	// Set to true when launch_args was supplied explicitly (even if empty),
	// so the host does not fall back to os.args[1:].
	has_launch_args: bool,
}

@(private = "file")
SI_MAX_CLIENTS :: 16
@(private = "file")
SI_MAX_MSG_BYTES :: 64 * 1024
@(private = "file")
SI_FORWARD_RETRY_MS :: 2000
@(private = "file")
SI_REPLY_TIMEOUT_MS :: 5000

@(private = "package")
Single_Instance_Client :: struct {
	fd:       driver.Socket_Handle,
	in_buf:   [dynamic]u8,
	out_buf:  [dynamic]u8,
	out_sent: int,
	handled:  bool,
	drop:     bool,
}

@(private = "package")
Single_Instance_State :: struct {
	active:         bool,
	lock:           Instance_Lock,
	sock_path:      string,
	sock_allocator: runtime.Allocator,
	listen_fd:      driver.Socket_Handle,
	identity:       driver.Endpoint_Identity,
	clients:        [dynamic]Single_Instance_Client,
	raise_count:    int,
}

// ---------------------------------------------------------------------------
// URL scheme validation and matching

// url_scheme_of validates that url has no NUL byte and begins with a valid
// RFC 3986 URI scheme of length >= 2 (ALPHA *( ALPHA / DIGIT / "+" / "-" / "." ))
// followed by ':'. Requiring length >= 2 prevents Windows drive paths such as
// "C:\file" or "C:/file" from being mistaken for URLs.
url_scheme_of :: proc(url: string) -> (scheme: string, ok: bool) {
	if len(url) < 3 {
		return "", false
	}
	if strings.index_byte(url, 0) >= 0 {
		return "", false
	}
	colon := strings.index_byte(url, ':')
	if colon < 2 {
		return "", false
	}
	first := url[0]
	if !((first >= 'a' && first <= 'z') || (first >= 'A' && first <= 'Z')) {
		return "", false
	}
	for i in 1 ..< colon {
		ch := url[i]
		valid := (ch >= 'a' && ch <= 'z') ||
			(ch >= 'A' && ch <= 'Z') ||
			(ch >= '0' && ch <= '9') ||
			ch == '+' || ch == '-' || ch == '.'
		if !valid {
			return "", false
		}
	}
	return url[:colon], true
}

// url_is_valid reports whether url is a non-empty string with a valid RFC 3986
// scheme (length >= 2) and no embedded NUL bytes.
url_is_valid :: proc(url: string) -> bool {
	_, ok := url_scheme_of(url)
	return ok
}

@(private = "file")
ascii_iequal :: proc(a, b: string) -> bool {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		ca, cb := a[i], b[i]
		if ca >= 'A' && ca <= 'Z' { ca += 32 }
		if cb >= 'A' && cb <= 'Z' { cb += 32 }
		if ca != cb {
			return false
		}
	}
	return true
}

@(private = "file")
normalize_scheme_spec :: proc(spec: string) -> string {
	s := spec
	if strings.has_suffix(s, "://") {
		s = s[:len(s) - 3]
	} else if strings.has_suffix(s, ":") {
		s = s[:len(s) - 1]
	}
	return s
}

// url_matches_schemes reports whether url is a valid URL whose scheme matches
// one of schemes (ASCII case-insensitive per RFC 3986). When schemes is empty,
// any valid URL matches.
url_matches_schemes :: proc(url: string, schemes: []string) -> bool {
	scheme, ok := url_scheme_of(url)
	if !ok {
		return false
	}
	if len(schemes) == 0 {
		return true
	}
	for raw in schemes {
		norm := normalize_scheme_spec(raw)
		if len(norm) >= 2 && ascii_iequal(scheme, norm) {
			return true
		}
	}
	return false
}

// ---------------------------------------------------------------------------
// Per-user single-instance endpoint paths

@(private = "package")
single_instance_hash_hex :: proc(app_id: string, out: ^[16]u8) -> string {
	digest := hash.hash_string(.SHA256, app_id, context.temp_allocator)
	defer delete(digest, context.temp_allocator)
	hex := "0123456789abcdef"
	for i in 0 ..< 8 {
		b := digest[i]
		out[i * 2] = hex[b >> 4]
		out[i * 2 + 1] = hex[b & 0x0f]
	}
	return string(out[:])
}

// single_instance_paths returns the per-user lock and socket paths for app_id
// inside driver.registry_dir. Short hashed filenames ("si-<16hex>.sock") keep
// paths well within macOS's 104-byte sockaddr_un.sun_path limit.
@(private = "package")
single_instance_paths :: proc(app_id: string, allocator := context.allocator) -> (lock_path: string, sock_path: string, ok: bool) {
	if len(app_id) == 0 {
		return "", "", false
	}
	dir, has_dir := driver.registry_dir(true, context.temp_allocator)
	if !has_dir {
		return "", "", false
	}
	hex_buf: [16]u8
	hex := single_instance_hash_hex(app_id, &hex_buf)
	lp, lerr := filepath.join({dir, fmt.tprintf("si-%s.lock", hex)}, allocator)
	if lerr != nil {
		return "", "", false
	}
	sp, serr := filepath.join({dir, fmt.tprintf("si-%s.sock", hex)}, allocator)
	if serr != nil {
		delete(lp, allocator)
		return "", "", false
	}
	return lp, sp, true
}

// ---------------------------------------------------------------------------
// Launch argument extraction

@(private = "file")
resolve_launch_args :: proc(cfg: Single_Instance_Config, allocator := context.temp_allocator) -> []string {
	if cfg.has_launch_args {
		return cfg.launch_args
	}
	raw := len(os.args) > 1 ? os.args[1:] : nil
	rem, ok := app_args(raw, allocator)
	if !ok || len(rem) == 0 {
		return nil
	}
	when ODIN_OS == .Darwin {
		// macOS LaunchServices may pass -psn_0_... to bundled apps; filter it.
		count := 0
		for a in rem {
			if !strings.has_prefix(a, "-psn_") {
				count += 1
			}
		}
		if count == len(rem) {
			return rem
		}
		if count == 0 {
			return nil
		}
		filtered := make([]string, count, allocator)
		idx := 0
		for a in rem {
			if !strings.has_prefix(a, "-psn_") {
				filtered[idx] = a
				idx += 1
			}
		}
		return filtered
	} else {
		return rem
	}
}

// ---------------------------------------------------------------------------
// Wire encoding & secondary-instance forwarding

@(private = "package")
single_instance_encode_forward :: proc(args: []string, allocator := context.allocator) -> string {
	b: strings.Builder
	strings.builder_init(&b, allocator)
	strings.write_string(&b, `{"op":"forward","args":[`)
	for a, i in args {
		if i > 0 {
			strings.write_byte(&b, ',')
		}
		driver.write_json_string(&b, a)
	}
	strings.write_string(&b, "]}\n")
	return strings.to_string(b)
}

@(private = "file")
single_instance_decode_forward :: proc(line: string, allocator := context.allocator) -> (args: []string, ok: bool) {
	value, jerr := json.parse(transmute([]u8)line, parse_integers = true, allocator = context.temp_allocator)
	defer json.destroy_value(value, context.temp_allocator)
	if jerr != nil {
		return nil, false
	}
	obj, is_obj := value.(json.Object)
	if !is_obj {
		return nil, false
	}
	op, has_op := driver.get_string(obj, "op")
	if !has_op || op != "forward" {
		return nil, false
	}
	raw_args, has_args := obj["args"]
	if !has_args {
		return nil, true
	}
	arr, is_arr := raw_args.(json.Array)
	if !is_arr {
		return nil, false
	}
	if len(arr) == 0 {
		return nil, true
	}
	out := make([]string, len(arr), allocator)
	for item, i in arr {
		s, is_str := item.(json.String)
		if !is_str {
			for j in 0 ..< i {
				delete(out[j], allocator)
			}
			delete(out, allocator)
			return nil, false
		}
		out[i] = strings.clone(string(s), allocator)
	}
	return out, true
}

@(private = "file")
single_instance_free_args :: proc(args: []string, allocator := context.allocator) {
	for a in args {
		delete(a, allocator)
	}
	delete(args, allocator)
}

// single_instance_forward connects to sock_path, sends args as one JSON line,
// and waits up to SI_REPLY_TIMEOUT_MS for {"ok":true}.
@(private = "package")
single_instance_forward :: proc(sock_path: string, args: []string) -> (connected: bool, ok: bool) {
	fd, conn_ok := driver.connect_unix(sock_path)
	if !conn_ok {
		return false, false
	}
	defer driver.close_socket(fd)

	payload := single_instance_encode_forward(args, context.allocator)
	defer delete(payload)
	if !driver.write_all(fd, payload) {
		return true, false
	}
	_ = driver.set_nonblocking_socket(fd)

	// Wait for reply line with bounded deadline so a hung primary cannot stall
	// the secondary forever.
	reply_buf: [dynamic]u8
	defer delete(reply_buf)
	deadline := time.tick_now()
	for {
		req := [1]driver.Socket_Poll_Request{{fd = fd, want_read = true}}
		res := [1]driver.Socket_Poll_Result{}
		ready := driver.socket_poll(req[:], res[:])
		if ready > 0 && (res[0].read || res[0].hup || res[0].err) {
			chunk: [512]u8
			n, serr := driver.socket_recv(fd, raw_data(chunk[:]), len(chunk))
			if n > 0 {
				append(&reply_buf, ..chunk[:n])
				if nl := strings.index_byte(string(reply_buf[:]), '\n'); nl >= 0 {
					line := string(reply_buf[:nl])
					return true, strings.contains(line, `"ok":true`)
				}
				if len(reply_buf) > 4096 {
					return true, false
				}
				continue
			}
			if n == 0 || serr == .Other {
				return true, strings.contains(string(reply_buf[:]), `"ok":true`)
			}
		}
		if time.duration_milliseconds(time.tick_since(deadline)) >= SI_REPLY_TIMEOUT_MS {
			return true, false
		}
		time.sleep(5 * time.Millisecond)
	}
}

// ---------------------------------------------------------------------------
// Primary lifecycle (acquire lock + listen, poll, stop)

// single_instance_try_enter acquires the single-instance lock for cfg.app_id
// or forwards launch arguments to the running primary instance.
//
// Returns:
//   - should_exit = false: continue starting normally (either single-instance
//     is disabled/headless, or this process became the primary and state.active
//     is now true).
//   - should_exit = true: this launch forwarded its arguments (exit_code = 0)
//     or encountered an unrecoverable single-instance error (exit_code = 1).
@(private = "package")
single_instance_try_enter :: proc(state: ^Single_Instance_State, cfg: Single_Instance_Config, headless: bool) -> (should_exit: bool, exit_code: int) {
	if state == nil || headless || len(cfg.app_id) == 0 {
		return false, 0
	}
	lock_path, sock_path, paths_ok := single_instance_paths(cfg.app_id, context.allocator)
	if !paths_ok {
		fmt.eprintln("dagda: single_instance: no private runtime directory (set DAGDA_RUNTIME_DIR)")
		return true, 1
	}
	defer delete(lock_path)

	launch_args := resolve_launch_args(cfg, context.temp_allocator)
	start := time.tick_now()
	for {
		lock, acquired, lock_err := instance_lock_try_acquire(lock_path)
		if lock_err {
			delete(sock_path)
			fmt.eprintf("dagda: single_instance: could not open lock file %s\n", lock_path)
			return true, 1
		}
		if acquired {
			// Exclusive lock held: any existing socket file is stale from a crash.
			instance_remove_stale_socket(sock_path)
			listen_fd, identity, listen_ok := driver.listen_unix(sock_path)
			if !listen_ok {
				instance_lock_release(&lock)
				delete(sock_path)
				fmt.eprintf("dagda: single_instance: cannot open the instance socket %s\n", sock_path)
				return true, 1
			}
			driver.restrict_socket_owner_only(sock_path)
			if !driver.set_nonblocking_socket(listen_fd) {
				driver.close_socket(listen_fd)
				driver.remove_unix_owned(sock_path, identity)
				instance_lock_release(&lock)
				delete(sock_path)
				fmt.eprintf("dagda: single_instance: could not set nonblocking on %s\n", sock_path)
				return true, 1
			}
			state.active = true
			state.lock = lock
			state.sock_path = sock_path
			state.sock_allocator = context.allocator
			state.listen_fd = listen_fd
			state.identity = identity
			return false, 0
		}

		// Another instance holds the lock: forward arguments to it.
		connected, fwd_ok := single_instance_forward(sock_path, launch_args)
		if fwd_ok {
			delete(sock_path)
			return true, 0
		}
		if connected {
			delete(sock_path)
			fmt.eprintln("dagda: single_instance: running instance did not acknowledge forwarded arguments")
			return true, 1
		}
		// Connect failed (primary may still be between lock and listen, or
		// just crashed). Retry briefly until deadline.
		if time.duration_milliseconds(time.tick_since(start)) >= SI_FORWARD_RETRY_MS {
			delete(sock_path)
			fmt.eprintf("dagda: single_instance: timed out connecting to %s\n", sock_path)
			return true, 1
		}
		time.sleep(10 * time.Millisecond)
	}
}

@(private = "file")
si_client_destroy :: proc(c: ^Single_Instance_Client) {
	driver.close_socket(c.fd)
	delete(c.in_buf)
	delete(c.out_buf)
	c^ = {}
}

@(private = "package")
single_instance_stop :: proc(state: ^Single_Instance_State) {
	if state == nil || !state.active {
		return
	}
	for &c in state.clients {
		si_client_destroy(&c)
	}
	delete(state.clients)
	driver.close_socket(state.listen_fd)
	if len(state.sock_path) > 0 {
		driver.remove_unix_owned(state.sock_path, state.identity)
		delete(state.sock_path, state.sock_allocator)
	}
	instance_lock_release(&state.lock)
	state^ = {}
}

@(private = "file")
si_flush_client :: proc(c: ^Single_Instance_Client) {
	for c.out_sent < len(c.out_buf) {
		rem := len(c.out_buf) - c.out_sent
		n, serr := driver.socket_send(c.fd, raw_data(c.out_buf[c.out_sent:]), rem)
		if n > 0 {
			c.out_sent += n
			continue
		}
		if serr == .Again {
			return
		}
		c.drop = true
		return
	}
	if c.handled {
		c.drop = true
	}
}

// single_instance_poll accepts secondary connections and delivers complete
// forwarded argument lists to on_args on the host thread, never blocking.
@(private = "package")
single_instance_poll :: proc(
	state: ^Single_Instance_State,
	on_args: proc(ctx: rawptr, args: []string),
	ctx: rawptr,
) {
	if state == nil || !state.active {
		return
	}
	// Accept any pending secondary connections.
	for {
		conn, ok := driver.socket_accept(state.listen_fd)
		if !ok {
			break
		}
		if len(state.clients) >= SI_MAX_CLIENTS || !driver.set_nonblocking_socket(conn) {
			driver.close_socket(conn)
			continue
		}
		append(&state.clients, Single_Instance_Client{fd = conn})
	}
	if len(state.clients) == 0 {
		return
	}

	reqs := make([]driver.Socket_Poll_Request, len(state.clients), context.temp_allocator)
	res := make([]driver.Socket_Poll_Result, len(state.clients), context.temp_allocator)
	for c, i in state.clients {
		reqs[i] = {
			fd         = c.fd,
			want_read  = !c.handled,
			want_write = c.out_sent < len(c.out_buf),
		}
	}
	ready := driver.socket_poll(reqs, res)
	if ready > 0 {
		for &c, i in state.clients {
			if res[i].err {
				c.drop = true
				continue
			}
			if !c.handled && (res[i].read || res[i].hup) {
				chunk: [2048]u8
				for {
					n, serr := driver.socket_recv(c.fd, raw_data(chunk[:]), len(chunk))
					if n > 0 {
						if len(c.in_buf) + n > SI_MAX_MSG_BYTES {
							c.drop = true
							break
						}
						append(&c.in_buf, ..chunk[:n])
						if nl := strings.index_byte(string(c.in_buf[:]), '\n'); nl >= 0 {
							line := strings.trim_right(string(c.in_buf[:nl]), "\r")
							args, ok := single_instance_decode_forward(line, context.allocator)
							if ok {
								defer single_instance_free_args(args, context.allocator)
								if on_args != nil {
									on_args(ctx, args)
								}
								append(&c.out_buf, ..transmute([]u8)string("{\"ok\":true}\n"))
							} else {
								append(&c.out_buf, ..transmute([]u8)string("{\"ok\":false,\"error\":\"Malformed_Request\"}\n"))
							}
							c.handled = true
							si_flush_client(&c)
							break
						}
						continue
					}
					if n == 0 {
						c.drop = true
					} else if serr == .Other {
						c.drop = true
					}
					break
				}
			}
			if !c.drop && res[i].write && c.out_sent < len(c.out_buf) {
				si_flush_client(&c)
			}
		}
	}

	// Compact dropped/completed clients.
	for i := len(state.clients) - 1; i >= 0; i -= 1 {
		if state.clients[i].drop {
			si_client_destroy(&state.clients[i])
			ordered_remove(&state.clients, i)
		}
	}
}

// ---------------------------------------------------------------------------
// Host-thread delivery (single-window Host)

@(private = "package")
host_bring_window_forward :: proc(h: ^Host) {
	if h == nil {
		return
	}
	h.single_instance.raise_count += 1
	if h.window != nil && !h.tray.window_hidden {
		flags := sdl.GetWindowFlags(h.window)
		if .MINIMIZED in flags {
			_ = sdl.RestoreWindow(h.window)
		}
		_ = sdl.RaiseWindow(h.window)
	}
}

@(private = "package")
host_deliver_open_url :: proc(h: ^Host, url: string) -> (delivered: bool, rebuild: bool) {
	if h == nil || h.app.on_open_url == nil || !url_is_valid(url) {
		return false, false
	}
	prev_dispatch := dispatch_host
	prev_cb := callback_host
	dispatch_host = h
	callback_host = h
	defer {
		dispatch_host = prev_dispatch
		callback_host = prev_cb
	}
	return true, h.app.on_open_url(h.app.user_data, url)
}

@(private = "package")
host_deliver_second_instance :: proc(h: ^Host, args: []string) -> (rebuild: bool) {
	if h == nil {
		return false
	}
	h.tray.visibility_changed = false
	host_bring_window_forward(h)
	if h.app.on_open_url != nil {
		for arg in args {
			if url_matches_schemes(arg, h.app.url_schemes) {
				_, rb := host_deliver_open_url(h, arg)
				if rb {
					rebuild = true
				}
			}
		}
	}
	if h.app.on_second_instance != nil {
		prev_dispatch := dispatch_host
		prev_cb := callback_host
		dispatch_host = h
		callback_host = h
		defer {
			dispatch_host = prev_dispatch
			callback_host = prev_cb
		}
		if h.app.on_second_instance(h.app.user_data, args) {
			rebuild = true
		}
	}
	if h.tray.visibility_changed {
		h.tray.visibility_changed = false
		rebuild = true
	}
	return rebuild
}

// host_deliver_launch_urls delivers any URL launch arguments (and any early
// macOS Apple Events captured during startup) on the host thread before the
// first frame presentation. Returns false only if a requested rebuild failed.
@(private = "package")
host_deliver_launch_urls :: proc(h: ^Host) -> bool {
	if h == nil || (h.app.on_open_url == nil && !darwin_url_has_pending()) {
		return true
	}
	need_rebuild := false
	if h.app.on_open_url != nil {
		launch_args := resolve_launch_args(h.app.single_instance, context.temp_allocator)
		for arg in launch_args {
			if url_matches_schemes(arg, h.app.url_schemes) {
				_, rb := host_deliver_open_url(h, arg)
				if rb {
					need_rebuild = true
				}
			}
		}
	}
	if darwin_url_has_pending() {
		pending := make([dynamic]string, 0, 4, context.temp_allocator)
		if darwin_url_drain(&pending) {
			for url in pending {
				_, rb := host_deliver_open_url(h, url)
				if rb {
					need_rebuild = true
				}
			}
		}
	}
	if need_rebuild {
		if !host_rebuild_frame(h) {
			return false
		}
		h.needs_redraw = true
	}
	return true
}

@(private = "file")
Host_SI_Poll_Ctx :: struct {
	h:       ^Host,
	rebuild: bool,
}

// host_poll_url_and_instance polls the single-instance socket and macOS Apple
// Event queue on the host thread. Returns true when a callback requested a
// frame rebuild. Zero work when neither single-instance nor Apple Events are active.
@(private = "package")
host_poll_url_and_instance :: proc(h: ^Host) -> bool {
	if h == nil || (!h.single_instance.active && !darwin_url_has_pending()) {
		return false
	}
	need_rebuild := false
	if h.single_instance.active {
		pctx := Host_SI_Poll_Ctx{h = h}
		single_instance_poll(&h.single_instance, proc(raw: rawptr, args: []string) {
			p := (^Host_SI_Poll_Ctx)(raw)
			if host_deliver_second_instance(p.h, args) {
				p.rebuild = true
			}
		}, &pctx)
		if pctx.rebuild {
			need_rebuild = true
		}
	}
	if darwin_url_has_pending() {
		pending := make([dynamic]string, 0, 4, context.temp_allocator)
		if darwin_url_drain(&pending) {
			host_bring_window_forward(h)
			for url in pending {
				_, rb := host_deliver_open_url(h, url)
				if rb {
					need_rebuild = true
				}
			}
		}
	}
	return need_rebuild
}

// ---------------------------------------------------------------------------
// Host-thread delivery (multi-window Window_Session)

@(private = "file")
si_find_active_slot :: proc(session: ^Window_Session) -> (^Window_Slot, bool) {
	if session == nil || !session.has_active {
		return nil, false
	}
	for w in session.windows {
		if !w.closing && w.id == session.active_id {
			return w, true
		}
	}
	return nil, false
}

@(private = "package")
multi_bring_window_forward :: proc(session: ^Window_Session) {
	if session == nil {
		return
	}
	session.single_instance.raise_count += 1
	target: ^Window_Slot
	if act, ok := si_find_active_slot(session); ok {
		target = act
	} else {
		for w in session.windows {
			if !w.closing {
				target = w
				break
			}
		}
	}
	if target != nil {
		host_bring_window_forward(&target.host)
	}
}

@(private = "package")
multi_deliver_open_url :: proc(session: ^Window_Session, url: string) -> (delivered: bool, handled: bool) {
	if session == nil || !url_is_valid(url) {
		return false, false
	}
	multi_dispatch_enter(session)
	defer multi_dispatch_leave(session)

	if session.app.on_open_url != nil {
		session.app.on_open_url(session.app.user_data, session, url)
		return true, true
	}
	target: ^Window_Slot
	if act, ok := si_find_active_slot(session); ok && act.host.app.on_open_url != nil {
		target = act
	} else {
		for w in session.windows {
			if !w.closing && w.host.app.on_open_url != nil {
				target = w
				break
			}
		}
	}
	if target == nil {
		return false, false
	}
	prev_wid := active_dispatch_window_id
	active_dispatch_window_id = target.id
	defer active_dispatch_window_id = prev_wid
	deliv, rb := host_deliver_open_url(&target.host, url)
	if rb && !target.closing {
		if !host_rebuild_frame(&target.host) {
			session.exit_code = 1
			session.running = false
		} else {
			target.host.needs_redraw = true
		}
	}
	return deliv, rb
}

@(private = "package")
multi_deliver_second_instance :: proc(session: ^Window_Session, args: []string) {
	if session == nil {
		return
	}
	multi_bring_window_forward(session)
	for arg in args {
		if url_matches_schemes(arg, session.app.url_schemes) {
			_, _ = multi_deliver_open_url(session, arg)
		}
	}
	if session.app.on_second_instance != nil {
		multi_dispatch_enter(session)
		defer multi_dispatch_leave(session)
		session.app.on_second_instance(session.app.user_data, session, args)
	}
}

@(private = "package")
multi_deliver_launch_urls :: proc(session: ^Window_Session) {
	if session == nil {
		return
	}
	has_handler := session.app.on_open_url != nil
	if !has_handler {
		for w in session.windows {
			if !w.closing && w.host.app.on_open_url != nil {
				has_handler = true
				break
			}
		}
	}
	if !has_handler && !darwin_url_has_pending() {
		return
	}
	if has_handler {
		launch_args := resolve_launch_args(session.app.single_instance, context.temp_allocator)
		for arg in launch_args {
			if url_matches_schemes(arg, session.app.url_schemes) {
				_, _ = multi_deliver_open_url(session, arg)
			}
		}
	}
	if darwin_url_has_pending() {
		pending := make([dynamic]string, 0, 4, context.temp_allocator)
		if darwin_url_drain(&pending) {
			for url in pending {
				_, _ = multi_deliver_open_url(session, url)
			}
		}
	}
}

@(private = "package")
multi_poll_url_and_instance :: proc(session: ^Window_Session) {
	if session == nil || (!session.single_instance.active && !darwin_url_has_pending()) {
		return
	}
	if session.single_instance.active {
		single_instance_poll(&session.single_instance, proc(raw: rawptr, args: []string) {
			s := (^Window_Session)(raw)
			multi_deliver_second_instance(s, args)
		}, session)
	}
	if darwin_url_has_pending() {
		pending := make([dynamic]string, 0, 4, context.temp_allocator)
		if darwin_url_drain(&pending) {
			multi_bring_window_forward(session)
			for url in pending {
				_, _ = multi_deliver_open_url(session, url)
			}
		}
	}
}

// ---------------------------------------------------------------------------
// Driver "open-url" operation (app-scope, Mutate access)

@(private = "file")
url_op_error :: proc(code: string, detail: string) -> string {
	b: strings.Builder
	strings.builder_init(&b)
	strings.write_string(&b, `{"ok":false,"error":`)
	driver.write_json_string(&b, code)
	strings.write_string(&b, `,"detail":`)
	driver.write_json_string(&b, detail)
	strings.write_byte(&b, '}')
	return strings.to_string(b)
}

@(private = "file")
url_op_ok :: proc(url: string, handled: bool) -> string {
	b: strings.Builder
	strings.builder_init(&b)
	strings.write_string(&b, `{"ok":true,"url":`)
	driver.write_json_string(&b, url)
	strings.write_string(&b, handled ? `,"handled":true}` : `,"handled":false}`)
	return strings.to_string(b)
}

@(private = "package")
host_open_url_op :: proc(ctx: rawptr, frame: dagda.Frame, req: driver.Request) -> (reply: string, applied: bool) {
	_ = frame
	h := (^Host)(ctx)
	url, has_url := driver.get_string(req.obj, "url")
	if !has_url || !url_is_valid(url) {
		return url_op_error("Malformed_Request", `"url" must be a non-empty URL with a valid scheme`), false
	}
	if h == nil || h.app.on_open_url == nil {
		return url_op_error("Not_Supported", "app has no on_open_url handler"), false
	}
	host_bring_window_forward(h)
	_, handled := host_deliver_open_url(h, url)
	return url_op_ok(url, handled), handled
}

@(private = "package")
multi_open_url_op :: proc(ctx: rawptr, frame: dagda.Frame, req: driver.Request) -> (reply: string, applied: bool) {
	_ = frame
	session := (^Window_Session)(ctx)
	url, has_url := driver.get_string(req.obj, "url")
	if !has_url || !url_is_valid(url) {
		return url_op_error("Malformed_Request", `"url" must be a non-empty URL with a valid scheme`), false
	}
	if session == nil {
		return url_op_error("Host_Unavailable", "no active window session"), false
	}
	multi_bring_window_forward(session)
	delivered, handled := multi_deliver_open_url(session, url)
	if !delivered {
		return url_op_error("Not_Supported", "app has no on_open_url handler"), false
	}
	return url_op_ok(url, handled), false
}

@(private = "package")
host_register_url_ops :: proc(srv: ^driver.Server, h: ^Host) -> driver.Host_Op_Error {
	return driver.server_register_op(srv, {
		name   = "open-url",
		access = .Mutate,
		ctx    = h,
		handle = host_open_url_op,
	})
}

@(private = "package")
multi_register_url_ops :: proc(session: ^Window_Session) -> driver.Host_Op_Error {
	return driver.server_register_op(&session.srv, {
		name   = "open-url",
		access = .Mutate,
		ctx    = session,
		handle = multi_open_url_op,
	})
}
