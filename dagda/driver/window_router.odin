package driver

import "core:fmt"
import "core:strings"
import "dagda:dagda"

// Window_Info describes one live window for the {"op":"windows"} driver reply.
Window_Info :: struct {
	id:     u64,
	title:  string,
	active: bool,
	width:  f32,
	height: f32,
}

// Window_Target supplies the per-window frame, handlers, edit source, and
// rebuild callback resolved for one driver request in a multi-window host.
Window_Target :: struct {
	frame:         dagda.Frame,
	handler:       dagda.Action_Handler,
	user_data:     rawptr,
	source:        Edit_Source,
	use_edits:     bool,
	rebuild_ctx:   rawptr,
	rebuild_frame: proc(ctx: rawptr) -> bool,
}

// Window_Resolve_Proc resolves the target window for a driver request.
// When has_window is false, the host selects its active window (or returns
// ok=false with err="No_Active_Window" when no windows are open).
// When has_window is true, the host selects the window with id==window_id
// without changing active window or user focus (or returns ok=false with
// err="Unknown_Window").
Window_Resolve_Proc :: #type proc(
	ctx: rawptr,
	has_window: bool,
	window_id: u64,
) -> (target: Window_Target, err: string, ok: bool)

// extract_optional_window_id extracts an optional top-level "window":<u64>
// selector from a raw JSON request line. Returns (0, false, true) when omitted,
// (id, true, true) when valid, and (0, true, false) when present but invalid.
extract_optional_window_id :: proc(line: string) -> (window_id: u64, has_window: bool, ok: bool) {
	val, found, valid := extract_top_level_u64(line, "window")
	if !found {
		return 0, false, true
	}
	if !valid {
		return 0, true, false
	}
	return val, true, true
}

// format_windows_reply formats the JSON reply for {"op":"windows"}.
// Caller owns the returned string.
format_windows_reply :: proc(windows: []Window_Info, has_active: bool, active_id: u64) -> string {
	b: strings.Builder
	strings.builder_init(&b)
	strings.write_string(&b, `{"ok":true,"active_window":`)
	if has_active {
		fmt.sbprintf(&b, "%d", active_id)
	} else {
		strings.write_string(&b, "null")
	}
	strings.write_string(&b, `,"windows":[`)
	for w, i in windows {
		if i > 0 {
			strings.write_byte(&b, ',')
		}
		fmt.sbprintf(&b, `{{"id":%d,"title":`, w.id)
		write_json_string(&b, w.title)
		strings.write_string(&b, w.active ? `,"active":true,"width":` : `,"active":false,"width":`)
		write_f32_exact(&b, w.width)
		strings.write_string(&b, `,"height":`)
		write_f32_exact(&b, w.height)
		strings.write_byte(&b, '}')
	}
	strings.write_string(&b, "]}")
	return strings.to_string(b)
}

// server_dispatch_line_routed answers one request line using a per-window
// resolver. "auth" and "windows" are handled at server/app scope; all other
// ops resolve an optional top-level "window":<u64> selector (defaulting to the
// active window) and dispatch against that window's frame and handlers.
server_dispatch_line_routed :: proc(
	srv: ^Server,
	router_ctx: rawptr,
	resolve: Window_Resolve_Proc,
	line: string,
	client: ^Client_Conn = nil,
) -> (
	reply: string,
	applied: bool,
	rebuild_ctx: rawptr,
	rebuild_frame: proc(ctx: rawptr) -> bool,
) {
	req, parsed := parse_request(line)
	defer if parsed { request_destroy(&req) }

	observed_line := line
	if parsed && req.op == "auth" {
		observed_line = `{"op":"auth","token":"[REDACTED]"}`
	} else if !parsed && strings.contains(line, "\"token\"") {
		observed_line = `{"redacted":true}`
	}
	if srv.observer.request != nil {
		srv.observer.request(srv.observer.ctx, observed_line)
	}
	defer if srv.observer.reply != nil {
		srv.observer.reply(srv.observer.ctx, observed_line, reply, applied)
	}

	if !parsed {
		return reply_error("Malformed_Request"), false, nil, nil
	}

	if client != nil && srv.policy.enabled {
		if req.op == "auth" {
			count_changed: bool
			reply, count_changed = handle_auth_request(srv, client, req)
			if count_changed && srv.policy.on_clients_changed != nil {
				if srv.policy.on_clients_changed(srv.policy.on_clients_changed_data, srv.authenticated_clients) {
					applied = true
					if resolve != nil {
						if t, _, ok_t := resolve(router_ctx, false, 0); ok_t {
							rebuild_ctx = t.rebuild_ctx
							rebuild_frame = t.rebuild_frame
						}
					}
				}
			}
			return reply, applied, rebuild_ctx, rebuild_frame
		}
		if !client.authenticated {
			return reply_error("Unauthorized"), false, nil, nil
		}
	}

	// "windows" and "tray" operate at app scope even when zero windows are open.
	if req.op == "windows" || req.op == "tray" {
		if client != nil && srv.policy.enabled {
			if ok_auth, err_code := authorize_request(srv, {}, client.scopes, req); !ok_auth {
				return reply_error(err_code), false, nil, nil
			}
		}
		if host_op, is_host := find_host_op(srv, req.op); is_host {
			r, a := host_op.handle(host_op.ctx, {}, req)
			return r, a, nil, nil
		}
		return reply_error("Unknown_Operation"), false, nil, nil
	}

	window_id, has_window, ok_win := extract_optional_window_id(line)
	if !ok_win {
		return reply_error("Malformed_Request"), false, nil, nil
	}
	if resolve == nil {
		return reply_error("No_Active_Window"), false, nil, nil
	}
	target, resolve_err, ok_target := resolve(router_ctx, has_window, window_id)
	if !ok_target {
		return reply_error(len(resolve_err) > 0 ? resolve_err : "Unknown_Window"), false, nil, nil
	}

	if client != nil && srv.policy.enabled {
		if ok_auth, err_code := authorize_request(srv, target.frame, client.scopes, req); !ok_auth {
			return reply_error(err_code), false, nil, nil
		}
	}

	if host_op, is_host := find_host_op(srv, req.op); is_host {
		r, a := host_op.handle(host_op.ctx, target.frame, req)
		return r, a, target.rebuild_ctx, target.rebuild_frame
	}
	if target.use_edits {
		r, a := dispatch_edits_op(target.frame, target.handler, target.user_data, target.source, req)
		return r, a, target.rebuild_ctx, target.rebuild_frame
	}
	r, a := dispatch_op(target.frame, target.handler, target.user_data, req)
	return r, a, target.rebuild_ctx, target.rebuild_frame
}

// server_poll_windows polls connected driver clients and routes each request
// through resolve so one socket serves multiple windows with per-window
// addressing ("window":<id>) and per-window rebuilds.
server_poll_windows :: proc(
	srv: ^Server,
	router_ctx: rawptr,
	resolve: Window_Resolve_Proc,
) -> (any_applied: bool, rebuild_failed: bool) {
	return server_poll_internal(srv, router_ctx, resolve)
}
