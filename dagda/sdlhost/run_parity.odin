package sdlhost

import "core:fmt"
import "dagda:dagda"
import "dagda:dagda/driver"

// run / run_multi parity (#296, docs/multiwindow.md#same-tooling-as-run).
//
// The two runners share one list of per-window driver ops, one script engine
// and one tracer. run answers every op from its one window; run_multi
// registers the same list once and answers each request from the window it
// targets ("window": N, or the active window), so an op added to the list
// reaches both runners.

// host_register_window_ops registers every driver op a window answers itself
// (everything but tree/capture, which the view source answers, and the
// app-scope "windows"), answered by h.
@(private = "package")
host_register_window_ops :: proc(srv: ^driver.Server, h: ^Host) -> driver.Host_Op_Error {
	if err := driver.server_register_op(srv, {name = "locale-set", access = .Mutate, ctx = h, handle = locale_set_op}); err != .None {
		return err
	}
	if err := file_dialog_register_ops(srv, h); err != .None {
		return err
	}
	if err := host_register_cli_ops(srv, h); err != .None {
		return err
	}
	if err := hover_register_ops(srv, h); err != .None {
		return err
	}
	if err := scroll_register_ops(srv, h); err != .None {
		return err
	}
	if err := keymap_register_ops(srv, h); err != .None {
		return err
	}
	if err := palette_register_ops(srv, h); err != .None {
		return err
	}
	if err := popover_register_ops(srv, h); err != .None {
		return err
	}
	if err := appearance_register_ops(srv, h); err != .None {
		return err
	}
	if err := clock_register_ops(srv, h); err != .None {
		return err
	}
	if err := logs_register_ops(srv, h); err != .None {
		return err
	}
	if err := perf_register_ops(srv, h); err != .None {
		return err
	}
	if err := keytips_register_driver_ops(srv, h); err != .None {
		return err
	}
	if err := updates_register_ops(srv, h); err != .None {
		return err
	}
	if err := notification_register_ops(srv, h); err != .None {
		return err
	}
	return inspector_register_ops(srv, h)
}

// host_register_run_ops registers the full single-window run driver op set:
// view ops (tree/capture), per-window ops (host_register_window_ops), and
// app-scope ops ("windows", "displays", "display-sim"). Shared between run()
// and test_run_multi_registers_every_run_op so single- and multi-window
// registrations cannot drift.
@(private = "package")
host_register_run_ops :: proc(srv: ^driver.Server, h: ^Host) -> driver.Host_Op_Error {
	h.view_source = host_view_source(h)
	if err := driver.server_register_view(srv, &h.view_source); err != .None {
		return err
	}
	if err := host_register_window_ops(srv, h); err != .None {
		return err
	}
	if err := host_register_windows_op(srv, h); err != .None {
		return err
	}
	if err := host_register_tray_op(srv, h); err != .None {
		return err
	}
	if err := host_register_display_ops(srv, h); err != .None {
		return err
	}
	return host_register_url_ops(srv, h)
}

// Routed_Host_Op is one window op registered on a run_multi socket: the
// handler run would call with its host, called with the routed window's.
@(private = "package")
Routed_Host_Op :: struct {
	session: ^Window_Session,
	handle:  driver.Host_Op_Proc,
}

// multi_register_window_ops registers host_register_window_ops' list on the
// session's server, each op answered by the window multi_window_resolve
// picked for the request.
@(private = "package")
multi_register_window_ops :: proc(session: ^Window_Session) -> driver.Host_Op_Error {
	srv := &session.srv
	first := srv.host_op_count
	// The register procs only store the host as each op's ctx (and refuse
	// nil); every ctx is replaced below, before the server can call one.
	placeholder := (^Host)(rawptr(session))
	if err := host_register_window_ops(srv, placeholder); err != .None {
		return err
	}
	for i in first ..< srv.host_op_count {
		op := &srv.host_ops[i]
		session.routed_ops[i] = {session = session, handle = op.handle}
		op.ctx = &session.routed_ops[i]
		op.handle = multi_routed_op
	}
	return .None
}

@(private = "file")
multi_routed_op :: proc(ctx: rawptr, frame: dagda.Frame, req: driver.Request) -> (string, bool) {
	r := (^Routed_Host_Op)(ctx)
	s := r.session
	if s == nil || s.routed_slot == nil || s.routed_slot.closing {
		return driver.reply_error("Host_Unavailable"), false
	}
	return r.handle(&s.routed_slot.host, frame, req)
}

// multi_target_slot is the window a window-specific output (--snap, --tree,
// --final-frame) is taken from: --window N, or the first open window.
@(private = "package")
multi_target_slot :: proc(s: ^Window_Session) -> (^Window_Slot, bool) {
	for w in s.windows {
		if w.closing {
			continue
		}
		if s.opts.window_id == 0 || u64(w.id) == s.opts.window_id {
			return w, true
		}
	}
	return nil, false
}

// multi_enter_slot makes slot the callback host, as a dispatch to it does.
@(private = "package")
multi_enter_slot :: proc(slot: ^Window_Slot) {
	callback_host = &slot.host
	active_dispatch_window_id = slot.id
}

// --- Scripts --------------------------------------------------------------

@(private = "package")
multi_script_window_host :: proc(ctx: rawptr, has_window: bool, window_id: u64) -> (^Host, bool) {
	s := (^Window_Session)(ctx)
	slot: ^Window_Slot
	ok: bool
	if has_window {
		for w in s.windows {
			if !w.closing && u64(w.id) == window_id {
				slot, ok = w, true
				break
			}
		}
	} else if s.has_active {
		for w in s.windows {
			if !w.closing && w.id == s.active_id {
				slot, ok = w, true
				break
			}
		}
	}
	if !ok {
		return nil, false
	}
	multi_enter_slot(slot)
	return &slot.host, true
}

@(private = "file")
Script_Route :: struct {
	session:    ^Window_Session,
	has_window: bool,
	window_id:  u64,
}

// A driver step names its window in the request ("window": N) as a socket
// client does; without one it goes to the step's window.
@(private = "file")
multi_script_resolve :: proc(ctx: rawptr, has_window: bool, window_id: u64) -> (driver.Window_Target, string, bool) {
	r := (^Script_Route)(ctx)
	if !has_window && r.has_window {
		return multi_window_resolve(r.session, true, r.window_id)
	}
	return multi_window_resolve(r.session, has_window, window_id)
}

// multi_script_driver_line answers a script's driver step on the socket's
// own path (server_dispatch_line_routed): the same window routing, the
// .Driver origin, and a rebuild of the window it applied to.
@(private = "package")
multi_script_driver_line :: proc(ctx: rawptr, has_window: bool, window_id: u64, line: string) -> (reply: string, failed: bool) {
	s := (^Window_Session)(ctx)
	route := Script_Route{session = s, has_window = has_window, window_id = window_id}
	prev_dispatch := dispatch_host
	prev_cb := callback_host
	prev_wid := active_dispatch_window_id
	prev_driver_rebuild := driver_will_rebuild_on_applied
	driver_will_rebuild_on_applied = true
	multi_dispatch_enter(s)
	defer {
		multi_dispatch_leave(s)
		driver_will_rebuild_on_applied = prev_driver_rebuild
		dispatch_host = prev_dispatch
		callback_host = prev_cb
		active_dispatch_window_id = prev_wid
		s.routed_slot = nil
	}
	applied: bool
	rebuild_ctx: rawptr
	rebuild_frame: proc(ctx: rawptr) -> bool
	reply, applied, rebuild_ctx, rebuild_frame = driver.server_dispatch_line_routed(&s.srv, &route, multi_script_resolve, line)
	if applied && rebuild_frame != nil && !rebuild_frame(rebuild_ctx) {
		return reply, true
	}
	if slot := s.routed_slot; slot != nil && !slot.closing {
		slot.host.has_focus_restore = false
		if !host_sync_text_selection(&slot.host) || !host_sync_hover_target(&slot.host) {
			return reply, true
		}
	}
	return reply, false
}

// multi_script_final_frame writes --final-frame for a finished script.
@(private = "package")
multi_write_final_frame :: proc(s: ^Window_Session, dir: string, status: ^Final_Script_Status) -> bool {
	slot, ok := multi_target_slot(s)
	if !ok {
		fmt.eprintf("--final-frame %s: window %d is not open\n", dir, s.opts.window_id)
		return false
	}
	prev_cb := callback_host
	prev_wid := active_dispatch_window_id
	multi_enter_slot(slot)
	defer {
		callback_host = prev_cb
		active_dispatch_window_id = prev_wid
	}
	return host_write_final_frame(&slot.host, dir, status)
}
