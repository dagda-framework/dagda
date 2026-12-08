package sdlhost

import "core:c"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// Multi-window host support (#180).
//
// Each open window owns an independent Host (SDL window + renderer, focus,
// text_edit/caret/selection/IME state, menus, popups, rebuild handle, and
// platform accessibility adapter). Keyboard commands, typing, undo, and
// shortcuts target the active window only; driver requests can list windows
// ({"op":"windows"}) and address any window by ID ("window":<id>) without
// moving the person's focus.

Window_Id :: distinct u64

// Last_Window_Policy governs what run_multi does when the last open window closes.
Last_Window_Policy :: enum {
	// Quit on Windows and Linux; stay running on macOS until quit (Cmd+Q /
	// SDL_EVENT_QUIT / request_quit / signal / control-stdin quit).
	Platform_Default,
	// Always exit run_multi with code 0 when the last window closes.
	Quit,
	// Keep run_multi alive after the last window closes until explicitly quit.
	Keep_Running,
}

// Multi_App configures a multi-window Dagda application hosted by run_multi.
Multi_App :: struct {
	user_data:          rawptr,
	// Optional app-level shared menu bar (e.g. macOS menu bar, or fallback
	// menus for any window opened with empty App.menus). Borrowed until
	// run_multi returns.
	shared_menus:       []Menu,
	shared_menu_checks: []dagda.Menu_Check,
	shared_submenus:    []Submenu,
	shared_shortcuts:   []Menu_Shortcut,
	// Optional handler for app-level shared menu commands when no window is open.
	on_shared_action:   dagda.Action_Handler,
	// Behavior when the last open window closes. Defaults to .Platform_Default.
	last_window_policy: Last_Window_Policy,
	// Optional driver authentication/authorization policy for the shared socket.
	driver_policy:      driver.Policy,
	// Called once on the host thread after SDL and the driver server are live.
	// Open initial windows via open_window(session, app). Returning false ends
	// startup with exit code 1.
	on_start:           proc(user_data: rawptr, session: ^Window_Session) -> bool,
	// Optional notification invoked on the host thread after a window closes,
	// with its Window_Id and the number of remaining open windows.
	on_window_closed:   proc(user_data: rawptr, window_id: Window_Id, remaining: int),
	// Optional notification invoked on the host thread when displays are added,
	// removed, moved, or rescaled, or when an open window moves to another
	// display (#297).
	on_display_changed: proc(user_data: rawptr, session: ^Window_Session, ev: Display_Event),
}

@(private = "package")
Window_Slot :: struct {
	id:            Window_Id,
	sdl_window_id: sdl.WindowID,
	host:          Host,
	closing:       bool,
	// Per-window driver action dispatch storage (stable while slot is alive).
	driver_action: Action_Dispatch,
	session:       ^Window_Session,
}

// Window_Session manages all live windows on the host thread during run_multi.
// Obtain it in Multi_App.on_start or via current_window_session() during any
// host-thread callback.
Window_Session :: struct {
	app:              Multi_App,
	opts:             Run_Options,
	windows:          [dynamic]^Window_Slot,
	next_id:          Window_Id,
	has_active:       bool,
	active_id:        Window_Id,
	running:          bool,
	exit_code:        int,
	video_driver:     string,
	high_dpi:         bool,
	srv:              driver.Server,
	// Set by multi_window_resolve immediately before a window-scoped host op runs.
	routed_slot:      ^Window_Slot,
	view_source:      driver.View_Source,
	// Re-entrancy guard: when > 0, close_window marks slots closing and defers
	// destruction until the outer dispatch/poll unwinds to 0.
	dispatch_depth:   int,
	has_closing:      bool,
	logs:             Log_Buffer,
	display_sim:      Display_Sim_State,
}

@(private = "package", thread_local)
active_window_session: ^Window_Session

@(private = "package", thread_local)
active_dispatch_window_id: Window_Id

// current_window_session returns the live Window_Session when executing on the
// host thread inside run_multi (or nil outside run_multi).
current_window_session :: proc() -> ^Window_Session {
	return active_window_session
}

// current_window_id returns the Window_Id of the window currently dispatching
// a builder, action, or event callback (or 0 outside a window dispatch).
current_window_id :: proc() -> Window_Id {
	return active_dispatch_window_id
}

// multi_effective_last_window_policy resolves .Platform_Default for the given OS.
@(private = "package")
multi_effective_last_window_policy :: proc(policy: Last_Window_Policy, target_os := ODIN_OS) -> Last_Window_Policy {
	if policy != .Platform_Default {
		return policy
	}
	return target_os == .Darwin ? .Keep_Running : .Quit
}

@(private = "file")
multi_find_slot :: proc(s: ^Window_Session, id: Window_Id) -> (slot: ^Window_Slot, idx: int, ok: bool) {
	if s == nil {
		return nil, -1, false
	}
	for w, i in s.windows {
		if !w.closing && w.id == id {
			return w, i, true
		}
	}
	return nil, -1, false
}

@(private = "file")
multi_find_slot_by_sdl_id :: proc(s: ^Window_Session, sdl_id: sdl.WindowID) -> (slot: ^Window_Slot, ok: bool) {
	if s == nil || sdl_id == 0 {
		return nil, false
	}
	for w in s.windows {
		if !w.closing && w.sdl_window_id == sdl_id {
			return w, true
		}
	}
	return nil, false
}

@(private = "file")
multi_active_slot :: proc(s: ^Window_Session) -> (slot: ^Window_Slot, ok: bool) {
	if s == nil || !s.has_active {
		return nil, false
	}
	w, _, found := multi_find_slot(s, s.active_id)
	return w, found
}

// active_window returns the currently active Window_Id, if any window is open.
active_window :: proc(session: ^Window_Session) -> (Window_Id, bool) {
	if session == nil || !session.has_active {
		return 0, false
	}
	if _, _, ok := multi_find_slot(session, session.active_id); !ok {
		return 0, false
	}
	return session.active_id, true
}

// window_count returns the number of currently open (non-closing) windows.
window_count :: proc(session: ^Window_Session) -> int {
	if session == nil {
		return 0
	}
	n := 0
	for w in session.windows {
		if !w.closing {
			n += 1
		}
	}
	return n
}

@(private = "package")
multi_dispatch_enter :: proc(s: ^Window_Session) {
	if s != nil {
		s.dispatch_depth += 1
	}
}

@(private = "package")
multi_dispatch_leave :: proc(s: ^Window_Session) {
	if s == nil {
		return
	}
	if s.dispatch_depth > 0 {
		s.dispatch_depth -= 1
	}
	if s.dispatch_depth == 0 && s.has_closing {
		multi_flush_closing_windows(s)
	}
}

@(private = "file")
multi_flush_closing_windows :: proc(session: ^Window_Session) {
	if session == nil || session.dispatch_depth > 0 {
		return
	}
	for session.has_closing {
		session.has_closing = false
		for i := 0; i < len(session.windows); {
			slot := session.windows[i]
			if !slot.closing {
				i += 1
				continue
			}
			closed_id := slot.id
			ordered_remove(&session.windows, i)
			if session.routed_slot == slot {
				session.routed_slot = nil
			}
			multi_window_destroy(slot)

			remaining := window_count(session)
			if session.app.on_window_closed != nil {
				// Guard on_window_closed against re-entrant closes on other windows.
				multi_dispatch_enter(session)
				session.app.on_window_closed(session.app.user_data, closed_id, remaining)
				session.dispatch_depth -= 1
			}
			// Re-check remaining after on_window_closed (it may have opened a window).
			if window_count(session) == 0 && !session.has_closing {
				if multi_effective_last_window_policy(session.app.last_window_policy) == .Quit {
					session.running = false
				}
			}
			// Restart scan if on_window_closed mutated session.windows.
			break
		}
		// Check whether any closing slots remain.
		for w in session.windows {
			if w.closing {
				session.has_closing = true
				break
			}
		}
	}
}

// window_exists reports whether id refers to a currently open window.
window_exists :: proc(session: ^Window_Session, id: Window_Id) -> bool {
	_, _, ok := multi_find_slot(session, id)
	return ok
}

// request_quit asks run_multi to exit cleanly with code 0 on the host thread.
request_quit :: proc(session: ^Window_Session) {
	if session != nil {
		session.running = false
	}
}

@(private = "package")
multi_window_destroy :: proc(slot: ^Window_Slot) {
	if slot == nil {
		return
	}
	h := &slot.host
	prev_cb := callback_host
	prev_wid := active_dispatch_window_id
	if prev_cb == h {
		prev_cb = nil
		prev_wid = 0
	}
	if dispatch_host == h {
		dispatch_host = nil
	}
	callback_host = h
	active_dispatch_window_id = slot.id
	defer {
		callback_host = prev_cb
		active_dispatch_window_id = prev_wid
		if dispatch_host == h {
			dispatch_host = nil
		}
	}

	if h.rebuild.event_type != 0 {
		rebuild_mark_closing(h.rebuild)
		rebuild_unregister(h.rebuild)
		h.rebuild = {}
	}
	a11y_destroy(h)
	host_destroy_window_resources(h)
	font_destroy(&h.font)
	edit_trace_destroy(&h.edit_trace)
	free(slot)
}

// open_window creates and initializes a new SDL3 window on the host thread,
// builds and presents its initial frame, invokes app.on_ready, and returns its
// stable Window_Id and Rebuild_Handle. If app.menus is empty and
// Multi_App.shared_menus is set, the window inherits the shared menu bar.
// If app.on_ready closes the window before returning, open_window clears
// app.rebuild_handle^ (if set) and returns (0, {}, false) rather than a dead
// handle.
open_window :: proc(session: ^Window_Session, app: App) -> (id: Window_Id, handle: Rebuild_Handle, ok: bool) {
	if session == nil {
		return 0, {}, false
	}

	slot := new(Window_Slot)
	if slot == nil {
		return 0, {}, false
	}
	if session.next_id == 0 {
		session.next_id = 1
	}
	slot.id = session.next_id
	session.next_id += 1
	slot.session = session

	h := &slot.host
	h.app = app
	if len(h.app.menus) == 0 && len(session.app.shared_menus) > 0 {
		h.app.menus = session.app.shared_menus
		if len(h.app.menu_checks) == 0 {
			h.app.menu_checks = session.app.shared_menu_checks
		}
		if len(h.app.submenus) == 0 {
			h.app.submenus = session.app.shared_submenus
		}
		if len(h.app.menu_shortcuts) == 0 {
			h.app.menu_shortcuts = session.app.shared_shortcuts
		}
	}
	edit_trace_init(&h.edit_trace)
	h.menu.highlighted = -1

	prev_cb := callback_host
	prev_wid := active_dispatch_window_id
	callback_host = h
	active_dispatch_window_id = slot.id
	defer {
		callback_host = prev_cb
		active_dispatch_window_id = prev_wid
	}

	video_driver := len(session.video_driver) > 0 ? session.video_driver : string(sdl.GetCurrentVideoDriver())
	deterministic := appearance_is_headless_driver(video_driver)
	if !font_init_ex(&h.font, appearance_use_system_fonts(deterministic)) {
		multi_window_destroy(slot)
		return 0, {}, false
	}

	title_cstr := strings.clone_to_cstring(len(h.app.title) > 0 ? h.app.title : "Dagda")
	defer delete(title_cstr)
	w := h.app.width > 0 ? c.int(h.app.width) : (session.opts.width > 0 ? c.int(session.opts.width) : 360)
	ht := h.app.height > 0 ? c.int(h.app.height) : (session.opts.height > 0 ? c.int(session.opts.height) : 180)
	window_flags := sdl.WindowFlags{.RESIZABLE}
	if session.high_dpi {
		window_flags += {.HIGH_PIXEL_DENSITY}
	}
	h.display_sim = &session.display_sim
	if !host_create_window_and_renderer(title_cstr, w, ht, window_flags, h.app.display, h.display_sim, &h.window, &h.renderer, &h.observed_display) {
		fmt.eprintf("SDL_CreateWindowAndRenderer failed: %s\n", sdl.GetError())
		multi_window_destroy(slot)
		return 0, {}, false
	}
	slot.sdl_window_id = sdl.GetWindowID(h.window)
	host_init_window_resources(h, session.opts.control_stdin, session.opts.reduced_motion, session.opts.driven_clock, session.video_driver)
	h.logs = &session.logs
	h.perf.enabled = session.logs.enabled
	appearance_init(h, deterministic)

	if !host_rebuild_frame(h) {
		multi_window_destroy(slot)
		return 0, {}, false
	}

	a11y_init(h)

	rebuild_handle, registered := rebuild_register()
	if !registered {
		fmt.eprintln("could not register rebuild event")
		multi_window_destroy(slot)
		return 0, {}, false
	}
	h.rebuild = rebuild_handle
	if _, app_err := append(&session.windows, slot); app_err != nil {
		multi_window_destroy(slot)
		return 0, {}, false
	}
	if h.app.rebuild_handle != nil {
		h.app.rebuild_handle^ = h.rebuild
	}
	if !session.has_active {
		session.has_active = true
		session.active_id = slot.id
	}

	win_id := slot.id
	out_handle := h.rebuild
	rebuild_handle_out := h.app.rebuild_handle

	_ = host_present(h)
	closed_in_ready := false
	if h.app.on_ready != nil {
		multi_dispatch_enter(session)
		h.app.on_ready(h.app.user_data, out_handle)
		closed_in_ready = slot.closing
		if closed_in_ready && rebuild_handle_out != nil && rebuild_handle_out^ == out_handle {
			rebuild_handle_out^ = {}
		}
		multi_dispatch_leave(session)
	}
	if closed_in_ready {
		return 0, {}, false
	}
	return win_id, out_handle, true
}

@(private = "file")
multi_close_window_now :: proc(session: ^Window_Session, id: Window_Id) -> bool {
	slot, _, found := multi_find_slot(session, id)
	if !found {
		return false
	}
	slot.closing = true
	slot.host.closing = true
	session.has_closing = true
	if session.routed_slot == slot {
		session.routed_slot = nil
	}

	if session.has_active && session.active_id == id {
		next_slot: ^Window_Slot = nil
		for i := len(session.windows) - 1; i >= 0; i -= 1 {
			if !session.windows[i].closing {
				next_slot = session.windows[i]
				break
			}
		}
		if next_slot != nil {
			session.active_id = next_slot.id
			session.has_active = true
			if next_slot.host.window != nil {
				_ = sdl.RaiseWindow(next_slot.host.window)
			}
		} else {
			session.has_active = false
			session.active_id = 0
		}
	}

	if session.dispatch_depth == 0 {
		multi_flush_closing_windows(session)
	}
	return true
}

// close_window closes a live window from the host thread. When force is false,
// App.on_close_request is consulted first (if set), running as that window:
// current_window_id() and the callback host name it, whichever window asked.
// A refusal rebuilds and presents the window in the same context. The request
// may itself close the window (for example close_window(..., force = true)
// after saving) and return false; the window then stays closed and is not
// rebuilt. Returns true when the window closed, false when it stays open.
close_window :: proc(session: ^Window_Session, id: Window_Id, force := false) -> bool {
	slot, _, found := multi_find_slot(session, id)
	if !found {
		return false
	}
	if force {
		return multi_close_window_now(session, id)
	}

	// Keep the slot alive across on_close_request and the veto rebuild: the
	// request may close this window or others re-entrantly, and destruction
	// must wait until the window's context is no longer in use.
	multi_dispatch_enter(session)
	defer multi_dispatch_leave(session)
	prev_cb := callback_host
	prev_wid := active_dispatch_window_id
	callback_host = &slot.host
	active_dispatch_window_id = slot.id
	defer {
		callback_host = prev_cb
		active_dispatch_window_id = prev_wid
	}

	allowed := host_close_allowed(&slot.host)
	if slot.closing {
		return true
	}
	if allowed {
		return multi_close_window_now(session, id)
	}
	if !host_rebuild_frame(&slot.host) {
		session.exit_code = 1
		session.running = false
	} else if !slot.closing {
		_ = host_present(&slot.host)
	}
	// The guard keeps the slot alive, so this also reports a close made
	// during the veto rebuild.
	return slot.closing
}

// focus_window makes id the active window on the host thread, delivering
// WINDOW_FOCUS_LOST to the previously active window and raising id.
focus_window :: proc(session: ^Window_Session, id: Window_Id) -> bool {
	target, _, found := multi_find_slot(session, id)
	if !found {
		return false
	}
	if session.has_active && session.active_id == id {
		if target.host.window != nil {
			_ = sdl.RaiseWindow(target.host.window)
		}
		return true
	}
	if prev, has_prev := multi_active_slot(session); has_prev && prev != target {
		lost_ev: sdl.Event
		lost_ev.type = .WINDOW_FOCUS_LOST
		lost_ev.window.windowID = prev.sdl_window_id
		multi_dispatch_event_to_slot(session, prev, &lost_ev)
	}
	session.has_active = true
	session.active_id = id
	if target.host.window != nil {
		_ = sdl.RaiseWindow(target.host.window)
	}
	return true
}

// --- Per-Window Driver Ops & Routing ---

@(private = "package")
multi_op_windows :: proc(ctx: rawptr, frame: dagda.Frame, req: driver.Request) -> (reply: string, applied: bool) {
	_ = frame
	_ = req
	s := (^Window_Session)(ctx)
	infos := make([dynamic]driver.Window_Info, 0, len(s.windows), context.temp_allocator)
	for w in s.windows {
		if w.closing {
			continue
		}
		title := len(w.host.app.title) > 0 ? w.host.app.title : "Dagda"
		append(&infos, driver.Window_Info{
			id     = u64(w.id),
			title  = title,
			active = s.has_active && s.active_id == w.id,
			width  = w.host.viewport.width,
			height = w.host.viewport.height,
		})
	}
	return driver.format_windows_reply(infos[:], s.has_active, u64(s.active_id)), false
}

@(private = "file")
multi_rebuild_slot_cb :: proc(ctx: rawptr) -> bool {
	slot := (^Window_Slot)(ctx)
	if slot == nil || slot.closing {
		return true
	}
	prev_cb := callback_host
	prev_wid := active_dispatch_window_id
	callback_host = &slot.host
	active_dispatch_window_id = slot.id
	defer {
		callback_host = prev_cb
		active_dispatch_window_id = prev_wid
	}
	if !host_rebuild_frame(&slot.host) {
		return false
	}
	slot.host.has_focus_restore = false
	if !host_sync_text_selection(&slot.host) {
		return false
	}
	slot.host.needs_redraw = true
	return true
}

@(private = "package")
multi_window_resolve :: proc(ctx: rawptr, has_window: bool, window_id: u64) -> (driver.Window_Target, string, bool) {
	s := (^Window_Session)(ctx)
	slot: ^Window_Slot
	ok: bool
	if has_window {
		slot, _, ok = multi_find_slot(s, Window_Id(window_id))
		if !ok {
			return {}, "Unknown_Window", false
		}
	} else {
		slot, ok = multi_active_slot(s)
		if !ok {
			return {}, "No_Active_Window", false
		}
	}
	s.routed_slot = slot
	h := &slot.host
	dispatch_host = h
	callback_host = h
	active_dispatch_window_id = slot.id
	slot.driver_action = Action_Dispatch{
		handler   = h.app.handle,
		user_data = h.app.user_data,
		origin    = .Driver,
		host      = h,
	}
	driver_handler: dagda.Action_Handler = h.app.handle != nil || h.app.on_dropdown != nil || h.app.on_color != nil || h.app.on_action != nil || len(h.app.action_controls) > 0 ? action_dispatch_trampoline : nil
	return driver.Window_Target{
		frame         = host_driver_frame(h)^,
		handler       = driver_handler,
		user_data     = &slot.driver_action,
		source        = h.app.edits,
		use_edits     = h.app.edits.handler != nil,
		rebuild_ctx   = slot,
		rebuild_frame = multi_rebuild_slot_cb,
	}, "", true
}

@(private = "file")
multi_view_source :: proc(s: ^Window_Session) -> driver.View_Source {
	return {
		ctx = s,
		info = proc(ctx: rawptr) -> (driver.View_Info, bool) {
			sess := (^Window_Session)(ctx)
			if sess == nil || sess.routed_slot == nil {
				return {}, false
			}
			vs := host_view_source(&sess.routed_slot.host)
			return vs.info(vs.ctx)
		},
		capture = proc(ctx: rawptr, rect: driver.Pixel_Rect, allocator := context.allocator) -> ([]u8, bool) {
			sess := (^Window_Session)(ctx)
			if sess == nil || sess.routed_slot == nil {
				return nil, false
			}
			vs := host_view_source(&sess.routed_slot.host)
			return vs.capture(vs.ctx, rect, allocator)
		},
	}
}

@(private = "file")
multi_routed_host :: proc(ctx: rawptr) -> (^Host, bool) {
	sess := (^Window_Session)(ctx)
	if sess == nil || sess.routed_slot == nil || sess.routed_slot.closing {
		return nil, false
	}
	return &sess.routed_slot.host, true
}

@(private = "file")
multi_op_dialog :: proc(ctx: rawptr, frame: dagda.Frame, req: driver.Request) -> (string, bool) {
	h, ok := multi_routed_host(ctx)
	if !ok {
		return driver.reply_error("Host_Unavailable"), false
	}
	return host_driver_dialog_op(h, frame, req)
}

@(private = "file")
multi_op_scroll :: proc(ctx: rawptr, frame: dagda.Frame, req: driver.Request) -> (string, bool) {
	h, ok := multi_routed_host(ctx)
	if !ok {
		return driver.reply_error("Host_Unavailable"), false
	}
	return host_driver_scroll_op(h, frame, req)
}

@(private = "file")
multi_op_about :: proc(ctx: rawptr, frame: dagda.Frame, req: driver.Request) -> (string, bool) {
	h, ok := multi_routed_host(ctx)
	if !ok {
		return driver.reply_error("Host_Unavailable"), false
	}
	return host_about_op(h, frame, req)
}

@(private = "file")
multi_op_cursor :: proc(ctx: rawptr, frame: dagda.Frame, req: driver.Request) -> (string, bool) {
	h, ok := multi_routed_host(ctx)
	if !ok {
		return driver.reply_error("Host_Unavailable"), false
	}
	return host_driver_cursor_op(h, frame, req)
}

@(private = "file")
multi_op_focus :: proc(ctx: rawptr, frame: dagda.Frame, req: driver.Request) -> (string, bool) {
	h, ok := multi_routed_host(ctx)
	if !ok {
		return driver.reply_error("Host_Unavailable"), false
	}
	return host_focus_op(h, frame, req)
}

@(private = "file")
multi_op_focus_set :: proc(ctx: rawptr, frame: dagda.Frame, req: driver.Request) -> (string, bool) {
	h, ok := multi_routed_host(ctx)
	if !ok {
		return driver.reply_error("Host_Unavailable"), false
	}
	return host_focus_set_op(h, frame, req)
}

@(private = "file")
multi_op_text_selection :: proc(ctx: rawptr, frame: dagda.Frame, req: driver.Request) -> (string, bool) {
	h, ok := multi_routed_host(ctx)
	if !ok {
		return driver.reply_error("Host_Unavailable"), false
	}
	return host_text_selection_op(h, frame, req)
}

@(private = "file")
multi_op_appearance :: proc(ctx: rawptr, frame: dagda.Frame, req: driver.Request) -> (string, bool) {
	h, ok := multi_routed_host(ctx)
	if !ok {
		return driver.reply_error("Host_Unavailable"), false
	}
	return host_driver_appearance_op(h, frame, req)
}

@(private = "file")
multi_op_prefer :: proc(ctx: rawptr, frame: dagda.Frame, req: driver.Request) -> (string, bool) {
	h, ok := multi_routed_host(ctx)
	if !ok {
		return driver.reply_error("Host_Unavailable"), false
	}
	return host_driver_prefer_op(h, frame, req)
}

@(private = "file")
multi_op_logs :: proc(ctx: rawptr, frame: dagda.Frame, req: driver.Request) -> (string, bool) {
	h, ok := multi_routed_host(ctx)
	if !ok {
		return driver.reply_error("Host_Unavailable"), false
	}
	return host_driver_logs_op(h, frame, req)
}

@(private = "file")
multi_op_perf :: proc(ctx: rawptr, frame: dagda.Frame, req: driver.Request) -> (string, bool) {
	h, ok := multi_routed_host(ctx)
	if !ok {
		return driver.reply_error("Host_Unavailable"), false
	}
	return host_driver_perf_op(h, frame, req)
}

@(private = "file")
multi_op_keymap :: proc(ctx: rawptr, frame: dagda.Frame, req: driver.Request) -> (string, bool) {
	h, ok := multi_routed_host(ctx)
	if !ok {
		return driver.reply_error("Host_Unavailable"), false
	}
	return keymap_driver_op(h, frame, req)
}

@(private = "file")
multi_op_clock :: proc(ctx: rawptr, frame: dagda.Frame, req: driver.Request) -> (string, bool) {
	h, ok := multi_routed_host(ctx)
	if !ok {
		return driver.reply_error("Host_Unavailable"), false
	}
	return clock_driver_op(h, frame, req)
}

@(private = "file")
multi_op_input :: proc(ctx: rawptr, frame: dagda.Frame, req: driver.Request) -> (string, bool) {
	h, ok := multi_routed_host(ctx)
	if !ok {
		return driver.reply_error("Host_Unavailable"), false
	}
	return host_input_op(h, frame, req)
}

// multi_register_host_ops registers app-scope "windows" and every per-window
// host op (view, dialog, CLI, scroll) on session.srv so multi-window apps
// support the same driver and CLI surface as single-window run.
@(private = "package")
multi_register_host_ops :: proc(session: ^Window_Session) -> driver.Host_Op_Error {
	if session == nil {
		return .Invalid
	}
	if err := driver.server_register_op(&session.srv, {
		name   = "windows",
		access = .Read,
		ctx    = session,
		handle = multi_op_windows,
	}); err != .None {
		return err
	}
	if err := multi_register_display_ops(session); err != .None {
		return err
	}
	session.view_source = multi_view_source(session)
	if err := driver.server_register_view(&session.srv, &session.view_source); err != .None {
		return err
	}
	if err := driver.server_register_op(&session.srv, {name = "dialog", access = .Read, ctx = session, handle = multi_op_dialog}); err != .None {
		return err
	}
	if err := driver.server_register_op(&session.srv, {name = "dialog-mode", access = .Mutate, ctx = session, handle = multi_op_dialog}); err != .None {
		return err
	}
	if err := driver.server_register_op(&session.srv, {name = "dialog-answer", access = .Mutate, ctx = session, handle = multi_op_dialog}); err != .None {
		return err
	}
	if err := driver.server_register_op(&session.srv, {name = "about", access = .Read, ctx = session, handle = multi_op_about}); err != .None {
		return err
	}
	if err := driver.server_register_op(&session.srv, {name = "cursor", access = .Read, ctx = session, handle = multi_op_cursor}); err != .None {
		return err
	}
	if err := driver.server_register_op(&session.srv, {name = "focus", access = .Read, ctx = session, handle = multi_op_focus}); err != .None {
		return err
	}
	if err := driver.server_register_op(&session.srv, {name = "appearance", access = .Read, ctx = session, handle = multi_op_appearance}); err != .None {
		return err
	}
	if err := driver.server_register_op(&session.srv, {name = "prefer", access = .Mutate, ctx = session, handle = multi_op_prefer}); err != .None {
		return err
	}
	if err := driver.server_register_op(&session.srv, {name = "logs", access = .Read, ctx = session, handle = multi_op_logs}); err != .None {
		return err
	}
	if err := driver.server_register_op(&session.srv, {name = "perf", access = .Read, ctx = session, handle = multi_op_perf}); err != .None {
		return err
	}
	if err := driver.server_register_op(&session.srv, {name = "focus-set", access = .Mutate, ctx = session, handle = multi_op_focus_set}); err != .None {
		return err
	}
	if err := driver.server_register_op(&session.srv, {name = "text-selection", access = .Read, ctx = session, handle = multi_op_text_selection}); err != .None {
		return err
	}
	if err := driver.server_register_op(&session.srv, {name = "text-select", access = .Mutate, ctx = session, handle = multi_op_text_selection}); err != .None {
		return err
	}
	if err := driver.server_register_op(&session.srv, {name = "actions", access = .Read, ctx = session, handle = multi_op_keymap}); err != .None {
		return err
	}
	if err := driver.server_register_op(&session.srv, {name = "perform", access = .Mutate, ctx = session, handle = multi_op_keymap}); err != .None {
		return err
	}
	if err := driver.server_register_op(&session.srv, {name = "clock", access = .Read, ctx = session, handle = multi_op_clock}); err != .None {
		return err
	}
	if err := driver.server_register_op(&session.srv, {name = "clock-advance", access = .Mutate, ctx = session, handle = multi_op_clock}); err != .None {
		return err
	}
	if err := driver.server_register_op(&session.srv, {name = "clock-settle", access = .Mutate, ctx = session, handle = multi_op_clock}); err != .None {
		return err
	}
	if err := driver.server_register_op(&session.srv, {name = "input", access = .Mutate, ctx = session, handle = multi_op_input}); err != .None {
		return err
	}
	if err := driver.server_register_op(&session.srv, {name = "scroll", access = .Read, ctx = session, handle = multi_op_scroll}); err != .None {
		return err
	}
	if err := driver.server_register_op(&session.srv, {name = "scroll-set", access = .Mutate, ctx = session, handle = multi_op_scroll}); err != .None {
		return err
	}
	if err := driver.server_register_op(&session.srv, {name = "scroll-into-view", access = .Mutate, ctx = session, handle = multi_op_scroll}); err != .None {
		return err
	}
	if err := driver.server_register_op(&session.srv, {name = "hints", access = .Read, ctx = session, handle = multi_op_hints}); err != .None {
		return err
	}
	if err := driver.server_register_op(&session.srv, {name = "hint-type", access = .Mutate, ctx = session, handle = multi_op_hint_type}); err != .None {
		return err
	}
	when INSPECTOR_ENABLED {
		if err := driver.server_register_op(&session.srv, {name = "inspector", access = .Read, ctx = session, handle = multi_op_inspector}); err != .None {
			return err
		}
		if err := driver.server_register_op(&session.srv, {name = "inspector-set", access = .Mutate, ctx = session, handle = multi_op_inspector}); err != .None {
			return err
		}
	}
	return .None
}

@(private = "file")
multi_op_hints :: proc(ctx: rawptr, frame: dagda.Frame, req: driver.Request) -> (string, bool) {
	h, ok := multi_routed_host(ctx)
	if !ok {
		return driver.reply_error("Host_Unavailable"), false
	}
	return host_hints_op(h, frame, req)
}

@(private = "file")
multi_op_hint_type :: proc(ctx: rawptr, frame: dagda.Frame, req: driver.Request) -> (string, bool) {
	h, ok := multi_routed_host(ctx)
	if !ok {
		return driver.reply_error("Host_Unavailable"), false
	}
	return host_hint_type_op(h, frame, req)
}

when INSPECTOR_ENABLED {
	@(private = "file")
	multi_op_inspector :: proc(ctx: rawptr, frame: dagda.Frame, req: driver.Request) -> (string, bool) {
		h, ok := multi_routed_host(ctx)
		if !ok {
			return driver.reply_error("Host_Unavailable"), false
		}
		return inspector_op(h, frame, req)
	}
}

// multi_flush_hover dispatches pending hover callbacks and cursor updates across
// all live windows with per-window callback context and re-entrancy protection
// so App.on_hover can safely open or close windows.
@(private = "package")
multi_flush_hover :: proc(session: ^Window_Session) {
	if session == nil || !session.running {
		return
	}
	multi_dispatch_enter(session)
	defer multi_dispatch_leave(session)
	for i := 0; session.running && i < len(session.windows); i += 1 {
		slot := session.windows[i]
		if slot.closing {
			continue
		}
		h := &slot.host
		prev_cb := callback_host
		prev_wid := active_dispatch_window_id
		callback_host = h
		active_dispatch_window_id = slot.id
		_ = hover_flush(h)
		callback_host = prev_cb
		active_dispatch_window_id = prev_wid
	}
}

// multi_tick_windows runs per-window periodic updates (selection sync, a11y,
// caret blink, tooltip timers, transitions, and redraw present) under re-entrancy
// guards so every open window receives the same host ticks as single-window run.
@(private = "package")
multi_tick_windows :: proc(session: ^Window_Session, ticks: u64, anim_dt_ms: f32) {
	if session == nil || !session.running {
		return
	}
	multi_dispatch_enter(session)
	defer multi_dispatch_leave(session)
	for i := 0; session.running && i < len(session.windows); i += 1 {
		slot := session.windows[i]
		if slot.closing {
			continue
		}
		h := &slot.host
		prev_cb := callback_host
		prev_wid := active_dispatch_window_id
		callback_host = h
		active_dispatch_window_id = slot.id

		if !host_sync_text_selection(h) {
			session.exit_code = 1
			session.running = false
		}
		if session.running && !slot.closing && h.a11y.active {
			a11y_sync(h)
			a11y_poll(h)
			if h.a11y.rebuild_failed {
				session.exit_code = 1
				session.running = false
			}
		}
		win_ticks := h.clock.driven ? h.clock.now_ms : ticks
		if session.running && !slot.closing {
			_, timer_failed := host_clock_fire_timers(h, win_ticks)
			if timer_failed {
				session.exit_code = 1
				session.running = false
			}
		}
		if session.running && !slot.closing && h.text_edit.focused && caret_blink_tick(&h.caret_blink, win_ticks) {
			h.needs_redraw = true
		}
		if session.running && !slot.closing && tooltip_update(h, win_ticks) {
			h.needs_redraw = true
		}
		if session.running && !slot.closing {
			preferences_changed := appearance_poll_periodic(h, win_ticks, session.video_driver)
			keymap_changed := false
			if session.running && !slot.closing {
				keymap_changed = keymap_tick(h, win_ticks)
			}
			if session.running && !slot.closing && (preferences_changed || keymap_changed) {
				if !host_rebuild_frame(h) {
					session.exit_code = 1
					session.running = false
				} else if !slot.closing {
					h.needs_redraw = true
				}
			}
		}
		if session.running && !slot.closing && !h.clock.driven && anim_dt_ms > 0 {
			_ = transition_advance(h, anim_dt_ms)
		}
		if session.running && !slot.closing && h.needs_redraw {
			_ = host_present(h)
		}

		callback_host = prev_cb
		active_dispatch_window_id = prev_wid
	}
}

// Single-window "windows" op so single-window apps expose the same protocol.
@(private = "package")
host_register_windows_op :: proc(srv: ^driver.Server, h: ^Host) -> driver.Host_Op_Error {
	return driver.server_register_op(srv, {
		name   = "windows",
		access = .Read,
		ctx    = h,
		handle = proc(ctx: rawptr, frame: dagda.Frame, req: driver.Request) -> (string, bool) {
			_ = frame
			_ = req
			host := (^Host)(ctx)
			title := len(host.app.title) > 0 ? host.app.title : "Dagda"
			info := [1]driver.Window_Info{{
				id     = 1,
				title  = title,
				active = true,
				width  = host.viewport.width,
				height = host.viewport.height,
			}}
			return driver.format_windows_reply(info[:], true, 1), false
		},
	})
}

// --- SDL Event Routing ---

@(private = "file")
sdl_event_window_id :: proc(ev: ^sdl.Event) -> sdl.WindowID {
	#partial switch ev.type {
	case .WINDOW_EXPOSED, .WINDOW_RESIZED, .WINDOW_PIXEL_SIZE_CHANGED,
	     .WINDOW_ENTER_FULLSCREEN, .WINDOW_LEAVE_FULLSCREEN,
	     .WINDOW_DISPLAY_CHANGED, .WINDOW_DISPLAY_SCALE_CHANGED,
	     .WINDOW_CLOSE_REQUESTED, .WINDOW_FOCUS_GAINED, .WINDOW_FOCUS_LOST,
	     .WINDOW_MOUSE_ENTER, .WINDOW_MOUSE_LEAVE:
		return ev.window.windowID
	case .KEY_DOWN, .KEY_UP:
		return ev.key.windowID
	case .TEXT_INPUT:
		return ev.text.windowID
	case .TEXT_EDITING:
		return ev.edit.windowID
	case .TEXT_EDITING_CANDIDATES:
		return ev.edit_candidates.windowID
	case .MOUSE_MOTION:
		return ev.motion.windowID
	case .MOUSE_BUTTON_DOWN, .MOUSE_BUTTON_UP:
		return ev.button.windowID
	case .MOUSE_WHEEL:
		return ev.wheel.windowID
	case .PINCH_BEGIN, .PINCH_UPDATE, .PINCH_END:
		return ev.pinch.windowID
	case .DROP_BEGIN, .DROP_POSITION, .DROP_FILE, .DROP_TEXT, .DROP_COMPLETE:
		return ev.drop.windowID
	}
	return 0
}

@(private = "file")
multi_dispatch_event_to_slot :: proc(session: ^Window_Session, slot: ^Window_Slot, ev: ^sdl.Event) {
	if slot == nil || slot.closing {
		return
	}
	multi_dispatch_enter(session)
	defer multi_dispatch_leave(session)

	h := &slot.host
	prev_cb := callback_host
	prev_wid := active_dispatch_window_id
	if prev_cb == h {
		prev_cb = nil
		prev_wid = 0
	}
	if dispatch_host == h {
		dispatch_host = nil
	}
	callback_host = h
	active_dispatch_window_id = slot.id
	defer {
		callback_host = prev_cb
		active_dispatch_window_id = prev_wid
		if dispatch_host == h {
			dispatch_host = nil
		}
	}

	if ev.type == .WINDOW_CLOSE_REQUESTED {
		_ = close_window(session, slot.id, force = false)
		return
	}
	if ev.type == .WINDOW_FOCUS_GAINED || ev.type == .MOUSE_BUTTON_DOWN {
		session.has_active = true
		session.active_id = slot.id
	}
	next: sdl.Event
	ev_ok, has_next := host_dispatch_window_event_body(h, ev, session.video_driver, &next)
	if !ev_ok {
		session.exit_code = 1
		session.running = false
	} else if has_next {
		multi_dispatch_sdl_event(session, &next)
		return
	}
	if slot.closing {
		return
	}
	h.has_focus_restore = false
	if session.running && !host_sync_text_selection(h) {
		session.exit_code = 1
		session.running = false
	}
}

@(private = "package")
multi_dispatch_sdl_event :: proc(session: ^Window_Session, ev: ^sdl.Event) {
	// 1. Check per-window driver input markers, control-drop events, and rebuild wake events first.
	for i := 0; i < len(session.windows); i += 1 {
		slot := session.windows[i]
		if slot.closing {
			continue
		}
		if host_consume_input_marker(&slot.host, ev) {
			return
		}
		if slot.host.control_drop_event_type != 0 && u32(ev.type) == slot.host.control_drop_event_type {
			multi_dispatch_event_to_slot(session, slot, ev)
			return
		}
		if slot.host.rebuild.event_type != 0 &&
		   u32(ev.type) == slot.host.rebuild.event_type &&
		   ev.user.data1 == rawptr(uintptr(slot.host.rebuild.id)) {
			multi_dispatch_enter(session)
			defer multi_dispatch_leave(session)

			wake := rebuild_consume_wake(slot.host.rebuild)
			if wake.close {
				_ = multi_close_window_now(session, slot.id)
				return
			}
			h := &slot.host
			prev_cb := callback_host
			prev_wid := active_dispatch_window_id
			callback_host = h
			active_dispatch_window_id = slot.id
			defer {
				callback_host = prev_cb
				active_dispatch_window_id = prev_wid
			}
			need_rebuild := wake.rebuild
			if wake.fullscreen_requested {
				if host_apply_fullscreen_request(h, wake.fullscreen_target, wake.fullscreen_display) {
					need_rebuild = true
				}
			}
			if need_rebuild && !slot.closing {
				if !host_rebuild_frame(h) {
					session.exit_code = 1
					session.running = false
				} else if !slot.closing {
					_ = host_present(h)
				}
			}
			if session.running && !slot.closing && !host_sync_text_selection(h) {
				session.exit_code = 1
				session.running = false
			}
			return
		}
	}

	// 2. Display topology events (app-level, delivered to Multi_App and live windows).
	if host_is_display_event(ev) {
		multi_handle_display_event(session, ev)
		return
	}

	// 3. App-level QUIT (Cmd+Q / platform quit): ask every open window's close guard.
	if ev.type == .QUIT {
		multi_dispatch_enter(session)
		defer multi_dispatch_leave(session)

		all_allowed := true
		for i := len(session.windows) - 1; i >= 0; i -= 1 {
			if !session.running {
				break
			}
			slot := session.windows[i]
			if slot.closing {
				continue
			}
			prev_cb := callback_host
			prev_wid := active_dispatch_window_id
			callback_host = &slot.host
			active_dispatch_window_id = slot.id
			allowed := host_close_allowed(&slot.host)
			if !allowed && !slot.closing {
				all_allowed = false
				if !host_rebuild_frame(&slot.host) {
					session.exit_code = 1
					session.running = false
				} else if !slot.closing {
					_ = host_present(&slot.host)
				}
			}
			callback_host = prev_cb
			active_dispatch_window_id = prev_wid
		}
		if all_allowed {
			session.running = false
		}
		return
	}

	// 2b. App-level SYSTEM_THEME_CHANGED: refresh appearance on every live window.
	if ev.type == .SYSTEM_THEME_CHANGED {
		multi_dispatch_enter(session)
		defer multi_dispatch_leave(session)

		for i := 0; session.running && i < len(session.windows); i += 1 {
			slot := session.windows[i]
			if slot.closing {
				continue
			}
			h := &slot.host
			prev_cb := callback_host
			prev_wid := active_dispatch_window_id
			callback_host = h
			active_dispatch_window_id = slot.id
			if appearance_refresh(h) && !slot.closing {
				if !host_rebuild_frame(h) {
					session.exit_code = 1
					session.running = false
				} else if !slot.closing {
					h.needs_redraw = true
				}
			}
			if session.running && !slot.closing && !host_sync_text_selection(h) {
				session.exit_code = 1
				session.running = false
			}
			callback_host = prev_cb
			active_dispatch_window_id = prev_wid
		}
		return
	}

	// 3. Route window-scoped events by SDL WindowID, falling back to active window.
	sdl_id := sdl_event_window_id(ev)
	target: ^Window_Slot
	ok: bool
	if sdl_id != 0 {
		target, ok = multi_find_slot_by_sdl_id(session, sdl_id)
	} else {
		target, ok = multi_active_slot(session)
	}
	if !ok || target == nil {
		return
	}
	multi_dispatch_event_to_slot(session, target, ev)
}

// --- Control-stdin for Multi-Window Tests ---

@(private = "file")
multi_poll_control_stdin :: proc(session: ^Window_Session, buf: ^[dynamic]u8) {
	tmp: [512]u8
	for {
		n := platform_read_stdin_nonblocking(tmp[:])
		if n <= 0 {
			break
		}
		append(buf, ..tmp[:n])
	}
	for session.running {
		nl := -1
		for i in 0 ..< len(buf) {
			if buf[i] == '\n' {
				nl = i
				break
			}
		}
		if nl < 0 {
			break
		}
		line_end := nl
		if line_end > 0 && buf[line_end - 1] == '\r' {
			line_end -= 1
		}
		line := strings.trim_space(string(buf[:line_end]))
		if len(line) > 0 {
			if line == "quit" {
				fmt.println("CONTROL_OK quit")
				_ = os.flush(os.stdout)
				session.running = false
			} else if strings.has_prefix(line, "focus-window ") {
				raw := strings.trim_space(line[len("focus-window "):])
				if wid, ok_id := strconv.parse_u64(raw); ok_id && focus_window(session, Window_Id(wid)) {
					fmt.printf("CONTROL_OK focus-window %d\n", wid)
				} else {
					fmt.printf("CONTROL_ERR focus-window %s\n", raw)
				}
				_ = os.flush(os.stdout)
			} else if strings.has_prefix(line, "close-window ") {
				raw := strings.trim_space(line[len("close-window "):])
				if wid, ok_id := strconv.parse_u64(raw); ok_id {
					if slot, _, found := multi_find_slot(session, Window_Id(wid)); found {
						ev: sdl.Event
						ev.type = .WINDOW_CLOSE_REQUESTED
						ev.window.windowID = slot.sdl_window_id
						_ = sdl.PushEvent(&ev)
						fmt.printf("CONTROL_OK close-window %d\n", wid)
					} else {
						fmt.printf("CONTROL_ERR close-window %d\n", wid)
					}
				} else {
					fmt.printf("CONTROL_ERR close-window %s\n", raw)
				}
				_ = os.flush(os.stdout)
			} else if slot, has_act := multi_active_slot(session); has_act {
				// Forward standard control lines (click, key, text, etc.) to the active window.
				sub_buf: [dynamic]u8
				defer delete(sub_buf)
				append(&sub_buf, ..transmute([]u8)line)
				append(&sub_buf, '\n')
				prev_cb := callback_host
				prev_wid := active_dispatch_window_id
				callback_host = &slot.host
				active_dispatch_window_id = slot.id
				poll_control_stdin_lines(&slot.host, &sub_buf, &session.running, &session.exit_code)
				callback_host = prev_cb
				active_dispatch_window_id = prev_wid
			}
		}
		remaining := len(buf) - (nl + 1)
		if remaining > 0 {
			copy(buf[:remaining], buf[nl + 1:])
		}
		resize(buf, remaining)
	}
}

// run_multi runs a multi-window Dagda application on the current (host) thread.
run_multi :: proc(app: Multi_App, opts: Run_Options = {}) -> int {
	signal_reset()
	signals_installed := platform_install_signals()
	defer platform_uninstall_signals(signals_installed)

	// Always manage last-window quit policy in Dagda so macOS Stay-Running and
	// per-window close guards work identically and predictably across platforms.
	quit_hint, ok_hint := quit_hint_override()
	if !ok_hint {
		fmt.eprintf("could not hold SDL_QUIT_ON_LAST_WINDOW_CLOSE for run_multi: %s\n", sdl.GetError())
		return 1
	}
	defer quit_hint_restore(&quit_hint)

	if !sdl.Init({.VIDEO}) {
		fmt.eprintf("SDL_Init failed: %s\n", sdl.GetError())
		return 1
	}
	defer sdl.Quit()

	session: Window_Session
	session.app = app
	session.opts = opts
	session.next_id = 1
	session.running = true
	session.video_driver = string(sdl.GetCurrentVideoDriver())
	diagnostics_active := len(opts.socket_path) > 0 || opts.driver_auto || len(opts.script_path) > 0
	log_buffer_init(&session.logs, diagnostics_active)
	defer log_buffer_destroy(&session.logs)
	logger_data: Host_Logger_Data
	prev_logger := context.logger
	context.logger = diagnostics_active ? host_logger_wrap(&logger_data, &session.logs, prev_logger) : prev_logger
	defer context.logger = prev_logger
	if high_dpi, ok_dpi := os.lookup_env("DAGDA_SDL_HIGH_PIXEL_DENSITY", context.allocator); ok_dpi {
		session.high_dpi = high_dpi == "1"
		delete(high_dpi)
	}

	prev_session := active_window_session
	active_window_session = &session
	defer active_window_session = prev_session

	defer {
		for i := len(session.windows) - 1; i >= 0; i -= 1 {
			multi_window_destroy(session.windows[i])
		}
		delete(session.windows)
		display_sim_destroy(&session.display_sim)
	}

	// Register app-scope "windows" and per-window host ops (view, dialog, CLI, scroll).
	if multi_register_host_ops(&session) != .None {
		return 1
	}

	socket_path := opts.socket_path
	if opts.driver_auto {
		auto_path, has_auto := driver.registry_socket_path(os.get_pid(), context.temp_allocator)
		if !has_auto {
			fmt.eprintln("dagda: --driver: no private runtime directory for the driver socket (set DAGDA_RUNTIME_DIR)")
			return 1
		}
		socket_path = auto_path
	}
	if len(socket_path) > 0 {
		policy := app.driver_policy
		if len(opts.auth_token_file) > 0 {
			policy.enabled = true
			policy.token_file = opts.auth_token_file
		}
		if policy.enabled {
			if !driver.server_start_with_policy(&session.srv, socket_path, policy) {
				return 1
			}
		} else {
			if !driver.server_start(&session.srv, socket_path) {
				return 1
			}
		}
	}
	defer driver.server_stop(&session.srv)

	if app.on_start != nil {
		if !app.on_start(app.user_data, &session) {
			return 1
		}
	}

	registered_socket := ""
	if len(socket_path) > 0 {
		reg_title := host_app_name()
		if act, has_act := multi_active_slot(&session); has_act && len(act.host.app.title) > 0 {
			reg_title = act.host.app.title
		} else if len(session.windows) > 0 && len(session.windows[0].host.app.title) > 0 {
			reg_title = session.windows[0].host.app.title
		}
		registered_socket = host_register_app_title(reg_title, socket_path, session.srv.policy.enabled)
	}
	defer if len(registered_socket) > 0 {
		driver.registry_unregister(os.get_pid(), registered_socket)
		delete(registered_socket)
	}

	control_buf: [dynamic]u8
	defer delete(control_buf)
	last_anim_tick := sdl.GetTicks()

	for session.running && !signal_is_stopped() {
		wait_ms: c.int = (session.srv.active || opts.control_stdin) ? 16 : 100
		now := sdl.GetTicks()
		for slot in session.windows {
			if slot.closing {
				continue
			}
			if (slot.host.a11y.active || (!opts.control_stdin && !slot.host.clock.driven && transition_has_active(&slot.host.transitions))) && wait_ms > 16 {
				wait_ms = 16
			}
			if !slot.host.clock.driven {
				wait_ms = host_clock_wait_ms(&slot.host, now, keymap_wait_ms(&slot.host, now, tooltip_wait_ms(&slot.host.tooltip, now, caret_wait_ms(&slot.host.caret_blink, now, wait_ms, slot.host.text_edit.focused))))
			}
		}

		ev: sdl.Event
		if sdl.WaitEventTimeout(&ev, wait_ms) {
			for {
				multi_dispatch_sdl_event(&session, &ev)
				if !session.running || !sdl.PollEvent(&ev) {
					break
				}
			}
			for slot in session.windows {
				host_clear_control_cstrs(&slot.host)
			}
		}

		if session.running {
			multi_flush_hover(&session)
		}

		if session.running && session.srv.active {
			prev_host := dispatch_host
			prev_cb := callback_host
			prev_wid := active_dispatch_window_id
			multi_dispatch_enter(&session)
			applied, rebuild_failed := driver.server_poll_windows(&session.srv, &session, multi_window_resolve)
			multi_dispatch_leave(&session)
			dispatch_host = prev_host
			callback_host = prev_cb
			active_dispatch_window_id = prev_wid
			session.routed_slot = nil
			if rebuild_failed {
				session.exit_code = 1
				session.running = false
			} else {
				_ = applied
			}
		}

		if session.running && opts.control_stdin {
			multi_poll_control_stdin(&session, &control_buf)
		}

		ticks := sdl.GetTicks()
		anim_dt_ms: f32 = 0
		if !opts.control_stdin && ticks > last_anim_tick {
			anim_dt_ms = f32(ticks - last_anim_tick)
			last_anim_tick = ticks
		}
		multi_tick_windows(&session, ticks, anim_dt_ms)
	}

	return session.exit_code
}
