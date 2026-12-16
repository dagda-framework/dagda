package sdlhost

// Opt-in hovered-element target tracking and change callback (#400).
//
// Apps set App.on_hover_change (and optionally App.hover_targets, or
// Multi_App.on_hover_change for multi-window apps) to learn when the hovered
// element target(s) change on the host thread, and return true to trigger a
// single frame rebuild (for example to reveal per-row action toolbars).
//
// Apps that leave on_hover_change nil do zero per-frame work and get no extra
// rebuilds. The driver ops {"op":"hover"} (read) and {"op":"hover-set"}
// (mutate) share this exact hit-test and callback path. See docs/hover.md.

import "core:math"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// Maximum depth of nested/overlapping hovered targets reported in one Hover_Change.
HOVER_STACK_MAX :: 16

// Bounds the notify-and-rebuild cycle when an app's rebuild keeps altering
// what lies under a stationary pointer.
@(private = "package")
HOVER_SYNC_LIMIT :: 4

// Hover_Change describes a transition in the hovered target stack, delivered
// on the host thread to App.on_hover_change (and Multi_App.on_hover_change).
//
// - has_target is true when at least one eligible target is under the pointer;
//   target_id is the innermost (frontmost) target (stack[0]). Object_Id(0) is
//   a valid ID, so always test has_target.
// - prev_has_target and prev_target_id give the previous innermost target.
// - stack[:stack_len] holds every hovered target at the pointer, frontmost
//   (innermost) first, up to HOVER_STACK_MAX.
Hover_Change :: struct {
	has_target:      bool,
	target_id:       dagda.Object_Id,
	prev_has_target: bool,
	prev_target_id:  dagda.Object_Id,
	stack:           [HOVER_STACK_MAX]dagda.Object_Id,
	stack_len:       int,
}

// Hover_Change_Handler observes hover target changes on the host thread.
// Called only when the hovered target stack changes. Return true to request
// one frame rebuild.
Hover_Change_Handler :: #type proc(user_data: rawptr, change: Hover_Change) -> bool

// Multi_Hover_Change_Handler is the multi-window hover observer on Multi_App.
Multi_Hover_Change_Handler :: #type proc(user_data: rawptr, window_id: Window_Id, change: Hover_Change) -> bool

@(private = "package")
Hover_Stack :: struct {
	ids:   [HOVER_STACK_MAX]dagda.Object_Id,
	count: int,
}

@(private = "package")
Hover_Target_State :: struct {
	reported:             Hover_Stack,
	last_frame_serial:    u64,
	last_overlay_key:     u64,
	dirty:                bool,
	initialized:          bool,
	rebuilt_in_driver_op: bool,
}

// Set by server_poll / script dispatch loops that immediately call
// host_rebuild_cb / multi_rebuild_slot_cb when a host op returns applied=true.
// Lets hover-set report applied=true when it rebuilt without causing a second
// redundant rebuild in the poll loop.
@(private = "package")
driver_will_rebuild_on_applied: bool

// hover_change_contains reports whether id appears anywhere in change.stack[:change.stack_len].
hover_change_contains :: proc(change: Hover_Change, id: dagda.Object_Id) -> bool {
	n := clamp(change.stack_len, 0, HOVER_STACK_MAX)
	for i in 0 ..< n {
		if change.stack[i] == id {
			return true
		}
	}
	return false
}

@(private = "file")
hover_active_host :: proc() -> ^Host {
	if callback_host != nil {
		return callback_host
	}
	return dispatch_host
}

// set_hover_targets updates the current window's borrowed hover_targets slice
// on the host thread (for example inside a virtual-list builder so the slice
// length matches the currently visible rows without padding unused slots with 0).
set_hover_targets :: proc(targets: []dagda.Object_Id) {
	h := hover_active_host()
	if h == nil {
		return
	}
	h.app.hover_targets = targets
	if !dispatch_in_builder {
		h.hover.target.dirty = true
	}
}

@(private = "file")
hover_effective_stack :: proc(h: ^Host) -> Hover_Stack {
	if hover_target_tracking_active(h) {
		return h.hover.target.reported
	}
	return host_compute_hover_stack(h)
}

// current_hovered_target reports the innermost (frontmost) hovered target ID
// of the current window on the host thread, or ok = false when no target is
// hovered or outside a host-thread callback/builder.
current_hovered_target :: proc() -> (id: dagda.Object_Id, ok: bool) {
	stack, count := current_hover_stack()
	if count <= 0 {
		return 0, false
	}
	return stack[0], true
}

// current_hover_stack reports the full hovered target stack of the current
// window on the host thread, frontmost (innermost) first.
current_hover_stack :: proc() -> (stack: [HOVER_STACK_MAX]dagda.Object_Id, count: int) {
	h := hover_active_host()
	if h == nil {
		return {}, 0
	}
	s := hover_effective_stack(h)
	return s.ids, s.count
}

@(private = "package")
hover_stacks_equal :: proc(a, b: Hover_Stack) -> bool {
	if a.count != b.count {
		return false
	}
	for i in 0 ..< a.count {
		if a.ids[i] != b.ids[i] {
			return false
		}
	}
	return true
}

@(private = "package")
hover_target_tracking_active :: proc(h: ^Host) -> bool {
	if h == nil {
		return false
	}
	if h.app.on_hover_change != nil {
		return true
	}
	return active_window_session != nil && active_window_session.app.on_hover_change != nil
}

@(private = "package")
hover_is_captured :: proc(h: ^Host) -> bool {
	return h.pointer.active || h.text_edit.dragging || h.label_sel.dragging || h.scroll.dragging
}

// hover_overlay_open reports whether a transient host overlay (menu, control
// popup such as a dropdown/colour picker, command palette, or popover) is open.
// While open, hover target tracking freezes the last reported stack so opening
// an overlay from a hover-revealed toolbar does not tear down its anchor.
@(private = "package")
hover_overlay_open :: proc(h: ^Host) -> bool {
	return menu_is_open(&h.menu) || control_popup_is_open(h) || palette_is_open(h) || h.popover.shown
}

@(private = "file")
hover_overlay_key :: proc(h: ^Host) -> u64 {
	key: u64 = 0
	if h.hover.has_point        { key |= 1 << 0 }
	if h.hover.outside          { key |= 1 << 1 }
	if menu_is_open(&h.menu)    { key |= 1 << 2 }
	if control_popup_is_open(h) { key |= 1 << 3 }
	if palette_is_open(h)       { key |= 1 << 4 }
	if h.popover.shown          { key |= 1 << 5 }
	if hover_is_captured(h)     { key |= 1 << 6 }
	if menu_bar_visible(h)      { key |= 1 << 7 }
	if _, has_modal := dagda.focus_active_modal(h.frame); has_modal { key |= 1 << 8 }
	return key
}

@(private = "file")
hover_point_in_scrollbar :: proc(h: ^Host, sc_id: dagda.Object_Id, p: dagda.Point) -> bool {
	sc, ok := dagda.scroll_container_of(h.frame, sc_id)
	if !ok {
		return false
	}
	if track, _, vok := scroll_vbar_rects(sc); vok && dagda.contains(track, p) {
		return true
	}
	if track, _, hok := scroll_hbar_rects(sc); hok && dagda.contains(track, p) {
		return true
	}
	return false
}

@(private = "file")
rect_contains_rect :: proc(outer, inner: dagda.Rect) -> bool {
	eps :: f32(1e-3)
	return inner.x >= outer.x - eps &&
	       inner.y >= outer.y - eps &&
	       inner.x + inner.width <= outer.x + outer.width + eps &&
	       inner.y + inner.height <= outer.y + outer.height + eps
}

@(private = "file")
hover_in_targets_list :: proc(targets: []dagda.Object_Id, id: dagda.Object_Id) -> bool {
	for tid in targets {
		if tid == id {
			return true
		}
	}
	return false
}

// host_compute_hover_stack computes the current hovered target stack for h
// from h.hover.point against h.frame.
//
// Rules (documented in docs/hover.md):
// - No pointer point, pointer outside window, pointer over a drawn menu bar, or
//   pointer in the canvas letterbox yields an empty stack. (While a menu,
//   control popup, command palette, or popover is open, host_sync_hover_target
//   freezes the previously reported stack until it closes.)
// - An active modal focus scope suppresses hover on elements outside the modal.
// - Scrollbar tracks/thumbs occlude scrolled elements in that container, and a
//   topmost element outside a scroll container (such as a floating overlay
//   drawn on top of a list) occludes scrolled elements behind it.
// - Decorations (.Frame, .Handle), window overlays, and disabled buttons are
//   never reported as hovered targets. In unfiltered mode (App.hover_targets
//   empty), a disabled button covers everything beneath it and yields an empty
//   stack (docs/disabled-buttons.md). In filtered mode (App.hover_targets
//   non-empty), only listed IDs enter the stack, and a non-target topmost hit
//   passes through to a candidate target only when its bounds lie inside the
//   candidate target's bounds (so row labels and revealed toolbar buttons keep
//   the row hovered, while unclipped floating panels/sheets cover it).
@(private = "package")
host_compute_hover_stack :: proc(h: ^Host) -> Hover_Stack {
	if h == nil || !h.hover.has_point || h.hover.outside {
		return {}
	}
	p := h.hover.point
	if palette_is_open(h) || hover_over_menu(h, p) {
		return {}
	}
	if h.frame.has_canvas {
		fitted := dagda.Rect{
			x      = h.frame.transform.offset.x,
			y      = h.frame.transform.offset.y,
			width  = h.frame.transform.canvas.width * h.frame.transform.scale,
			height = h.frame.transform.canvas.height * h.frame.transform.scale,
		}
		if !dagda.contains(fitted, p) {
			return {}
		}
	}

	in_popover := false
	pop_entry: ^dagda.Popover_Entry = nil
	if h.popover.shown {
		if pe := popover_entry(h); pe != nil && dagda.contains(pe.bounds, p) {
			in_popover = true
			pop_entry = pe
		}
	}

	_, has_modal := dagda.focus_active_modal(h.frame)
	top_id, top_hit := dagda.hit_test(h.frame, p)
	top_el: dagda.Resolved_Element
	if top_hit {
		top_el, top_hit = dagda.find(h.frame, top_id)
	}
	if top_hit && top_el.window_overlay {
		return {}
	}

	filtered := len(h.app.hover_targets) > 0
	if !filtered && top_hit && top_el.disabled {
		return {}
	}
	top_is_non_target := filtered && top_hit && !hover_in_targets_list(h.app.hover_targets, top_el.info.id)

	out: Hover_Stack
	for i := len(h.frame.elements) - 1; i >= 0; i -= 1 {
		el := h.frame.elements[i]
		if el.window_overlay || dagda.is_decoration(el.kind) || el.disabled {
			continue
		}
		if in_popover {
			is_pop_el := el.info.id == pop_entry.info.id
			if !is_pop_el {
				for cid in pop_entry.content {
					if cid == el.info.id {
						is_pop_el = true
						break
					}
				}
			}
			if !is_pop_el {
				continue
			}
		}
		if has_modal && !host_in_modal(h, el.info.id) {
			continue
		}
		if el.has_clip {
			if hover_point_in_scrollbar(h, el.scroll_container_id, p) {
				continue
			}
			if top_hit && (!top_el.has_clip || top_el.scroll_container_id != el.scroll_container_id) {
				continue
			}
		}
		if filtered && !hover_in_targets_list(h.app.hover_targets, el.info.id) {
			continue
		}
		if top_is_non_target && top_el.info.id != el.info.id && !rect_contains_rect(el.bounds, top_el.bounds) {
			continue
		}
		if !dagda.element_hits(h.frame, el, p) {
			continue
		}
		out.ids[out.count] = el.info.id
		out.count += 1
		if out.count >= HOVER_STACK_MAX {
			break
		}
	}
	return out
}

// hover_refresh_button_hover reconciles the host's internal button hover state
// (h.has_hovered / h.hovered_id) against h.frame at h.hover.point so buttons
// revealed or shifted under a stationary pointer immediately show the right
// hover fill.
@(private = "file")
hover_refresh_button_hover :: proc(h: ^Host) {
	if !h.hover.has_point || h.hover.outside || palette_is_open(h) || hover_over_menu(h, h.hover.point) {
		if h.has_hovered {
			h.has_hovered = false
			h.hovered_id = 0
			h.needs_redraw = true
		}
		return
	}
	id, hit := dagda.hit_test(h.frame, h.hover.point)
	if hit != h.has_hovered || (hit && id != h.hovered_id) {
		h.has_hovered = hit
		h.hovered_id = hit ? id : 0
		h.needs_redraw = true
	}
}

// hover_note_pen_motion records pen hover coordinates on the host thread.
@(private = "package")
hover_note_pen_motion :: proc(h: ^Host, p: dagda.Point) {
	h.hover.point = p
	h.hover.has_point = true
	h.hover.outside = false
	h.hover.left = false
	h.hover.pending = !hover_is_captured(h)
	h.hover.refresh_cursor = true
	h.hover.target.dirty = true
	if !hover_is_captured(h) {
		if inline_link_update_hover(h, p, false) {
			h.needs_redraw = true
		}
		id, hit := dagda.hit_test(h.frame, p)
		if hit != h.has_hovered || (hit && id != h.hovered_id) {
			h.has_hovered = hit
			h.hovered_id = hit ? id : 0
			h.needs_redraw = true
		}
	}
}

// hover_note_leave records that the pointer (mouse or pen) left the window/proximity.
@(private = "package")
hover_note_leave :: proc(h: ^Host) {
	h.hover.pending = false
	h.hover.left = true
	h.hover.outside = true
	h.hover.refresh_cursor = true
	h.hover.target.dirty = true
	if inline_link_update_hover(h, {}, true) {
		h.needs_redraw = true
	}
	if h.has_hovered {
		h.has_hovered = false
		h.hovered_id = 0
		h.needs_redraw = true
	}
}

// hover_note_touch clears hover on touch input (fingers have no passive hover).
@(private = "package")
hover_note_touch :: proc(h: ^Host) {
	h.hover.pending = false
	h.hover.outside = true
	h.hover.target.dirty = true
	if inline_link_update_hover(h, {}, true) {
		h.needs_redraw = true
	}
	if h.has_hovered {
		h.has_hovered = false
		h.hovered_id = 0
		h.needs_redraw = true
	}
}

// host_sync_hover_target compares the current hovered target stack against the
// last reported stack and invokes App.on_hover_change (and Multi_App.on_hover_change)
// only when it changed, rebuilding once if a callback returns true.
//
// No-op (zero per-frame work, zero rebuilds) when neither callback is set.
// Returns false only if a requested frame rebuild failed.
@(private = "package")
host_sync_hover_target :: proc(h: ^Host) -> bool {
	if !hover_target_tracking_active(h) {
		return true
	}
	if h.closing {
		return true
	}
	ov := hover_overlay_key(h)
	if h.hover.target.initialized &&
	   !h.hover.target.dirty &&
	   h.hover.target.last_frame_serial == h.frame_serial &&
	   h.hover.target.last_overlay_key == ov {
		return true
	}
	// Hold hover targets steady while a pointer/selection/scrollbar drag is
	// captured or a transient overlay (menu, control popup, command palette,
	// or popover) is open, then re-evaluate once it ends.
	if hover_is_captured(h) || hover_overlay_open(h) {
		h.hover.target.dirty = false
		h.hover.target.last_frame_serial = h.frame_serial
		h.hover.target.last_overlay_key = ov
		h.hover.target.initialized = true
		return true
	}

	prev_dispatch := dispatch_host
	prev_cb := callback_host
	dispatch_host = h
	callback_host = h
	defer {
		dispatch_host = prev_dispatch
		callback_host = prev_cb
	}

	for _ in 0 ..< HOVER_SYNC_LIMIT {
		if hover_is_captured(h) || hover_overlay_open(h) {
			break
		}
		current := host_compute_hover_stack(h)
		h.hover.target.dirty = false
		h.hover.target.last_frame_serial = h.frame_serial
		h.hover.target.last_overlay_key = hover_overlay_key(h)
		h.hover.target.initialized = true

		if hover_stacks_equal(current, h.hover.target.reported) {
			return true
		}

		prev := h.hover.target.reported
		h.hover.target.reported = current

		change := Hover_Change{
			has_target      = current.count > 0,
			target_id       = current.count > 0 ? current.ids[0] : 0,
			prev_has_target = prev.count > 0,
			prev_target_id  = prev.count > 0 ? prev.ids[0] : 0,
			stack           = current.ids,
			stack_len       = current.count,
		}

		want_rebuild := false
		if h.app.on_hover_change != nil {
			if h.app.on_hover_change(h.app.user_data, change) {
				want_rebuild = true
			}
		}
		if !h.closing && active_window_session != nil && active_window_session.app.on_hover_change != nil {
			wid := active_dispatch_window_id != 0 ? active_dispatch_window_id : Window_Id(1)
			if active_window_session.app.on_hover_change(active_window_session.app.user_data, wid, change) {
				want_rebuild = true
			}
		}
		if h.closing {
			return true
		}
		if !want_rebuild {
			hover_refresh_button_hover(h)
			return true
		}
		if !host_rebuild_frame(h) {
			return false
		}
		hover_refresh_button_hover(h)
	}
	// Cap reached (or overlay/capture opened during sync): record the latest
	// frame serial and overlay key so idle main-loop passes do not keep
	// re-entering the loop until real input or another frame/overlay change.
	h.hover.target.dirty = false
	h.hover.target.last_frame_serial = h.frame_serial
	h.hover.target.last_overlay_key = hover_overlay_key(h)
	h.hover.target.initialized = true
	return true
}

// --- Driver hover ops (#400) -------------------------------------------------
//
//   {"op":"hover"}
//       Read. Reports the current hovered target stack and pointer point:
//       {"ok":true,"hovered":true,"id":1000042,"stack":[1000042],"point":{"x":120,"y":88}}
//
//   {"op":"hover-set","id":<u64>}
//   {"op":"hover-set","x":<f32>,"y":<f32>}
//   {"op":"hover-set","clear":true}
//       Mutate. Drives the exact same hover path as local pointer motion or
//       window leave (on_hover_change, on_hover, pointer_shape, button hover,
//       inline link hover) and runs any requested rebuild synchronously before
//       replying.

@(private = "file")
write_hover_state_json :: proc(b: ^strings.Builder, h: ^Host, stack: Hover_Stack) {
	strings.write_string(b, `{"ok":true,"hovered":`)
	strings.write_string(b, stack.count > 0 ? "true" : "false")
	strings.write_string(b, `,"id":`)
	if stack.count > 0 {
		strings.write_u64(b, u64(stack.ids[0]))
	} else {
		strings.write_string(b, "null")
	}
	strings.write_string(b, `,"stack":[`)
	for i in 0 ..< stack.count {
		if i > 0 {
			strings.write_byte(b, ',')
		}
		strings.write_u64(b, u64(stack.ids[i]))
	}
	strings.write_string(b, `],"point":`)
	if h.hover.has_point && !h.hover.outside {
		strings.write_string(b, `{"x":`)
		driver.write_f32_exact(b, h.hover.point.x)
		strings.write_string(b, `,"y":`)
		driver.write_f32_exact(b, h.hover.point.y)
		strings.write_byte(b, '}')
	} else {
		strings.write_string(b, "null")
	}
	strings.write_byte(b, '}')
}

@(private = "package")
host_driver_hover_op :: proc(ctx: rawptr, frame: dagda.Frame, req: driver.Request) -> (reply: string, applied: bool) {
	_ = frame
	_ = req
	h := (^Host)(ctx)
	if h == nil {
		return driver.reply_error("Host_Unavailable"), false
	}
	stack := hover_effective_stack(h)
	b: strings.Builder
	strings.builder_init(&b)
	write_hover_state_json(&b, h, stack)
	return strings.to_string(b), false
}

@(private = "file")
hover_clear_other_windows :: proc(target: ^Host) -> bool {
	sess := active_window_session
	if sess == nil {
		return true
	}
	prev_dispatch := dispatch_host
	prev_cb := callback_host
	prev_wid := active_dispatch_window_id
	defer {
		dispatch_host = prev_dispatch
		callback_host = prev_cb
		active_dispatch_window_id = prev_wid
	}
	for i := 0; i < len(sess.windows); i += 1 {
		slot := sess.windows[i]
		if slot == nil || slot.closing || &slot.host == target {
			continue
		}
		oh := &slot.host
		if !((oh.hover.has_point && !oh.hover.outside) || oh.hover.target.reported.count > 0 || oh.has_hovered) {
			continue
		}
		dispatch_host = oh
		callback_host = oh
		active_dispatch_window_id = slot.id
		ev: sdl.Event
		ev.type = .WINDOW_MOUSE_LEAVE
		if oh.window != nil {
			ev.window.windowID = sdl.GetWindowID(oh.window)
		}
		if !host_dispatch_mouse_event(oh, &ev) {
			return false
		}
		_ = hover_flush(oh)
		if !slot.closing && !host_sync_hover_target(oh) {
			return false
		}
	}
	return true
}

@(private = "package")
host_driver_hover_set_op :: proc(ctx: rawptr, frame: dagda.Frame, req: driver.Request) -> (reply: string, applied: bool) {
	_ = frame
	h := (^Host)(ctx)
	if h == nil {
		return driver.reply_error("Host_Unavailable"), false
	}

	// Mode 1: {"op":"hover-set","clear":true} (or "leave":true or "id":null)
	is_clear := false
	if cv, has_clear := req.obj["clear"]; has_clear {
		b, ok_b := cv.(bool)
		if !ok_b {
			return driver.reply_error("Malformed_Request"), false
		}
		is_clear = b
	}
	if lv, has_leave := req.obj["leave"]; has_leave {
		b, ok_b := lv.(bool)
		if !ok_b {
			return driver.reply_error("Malformed_Request"), false
		}
		if b {
			is_clear = true
		}
	}
	if idv, has_id_key := req.obj["id"]; has_id_key && idv == nil {
		is_clear = true
	}

	serial_before := h.frame_serial

	if is_clear {
		ev: sdl.Event
		ev.type = .WINDOW_MOUSE_LEAVE
		if h.window != nil {
			ev.window.windowID = sdl.GetWindowID(h.window)
		}
		if !host_dispatch_mouse_event(h, &ev) {
			return driver.reply_error("Frame_Invalid"), false
		}
		_ = hover_flush(h)
		if !host_sync_hover_target(h) {
			return driver.reply_error("Frame_Invalid"), false
		}
		rebuilt := h.frame_serial != serial_before
		if rebuilt && driver_will_rebuild_on_applied {
			h.hover.target.rebuilt_in_driver_op = true
		}
		stack := hover_effective_stack(h)
		b: strings.Builder
		strings.builder_init(&b)
		write_hover_state_json(&b, h, stack)
		return strings.to_string(b), rebuilt
	}

	target_point: dagda.Point
	has_point := false

	// Mode 2: {"op":"hover-set","id":<u64>}
	if id_u64, has_id, ok_id := driver.extract_top_level_u64(req.line, "id"); has_id {
		if !ok_id {
			return driver.reply_error("Malformed_Request"), false
		}
		driver_frame := host_driver_frame(h)^
		el, found := dagda.find(driver_frame, dagda.Object_Id(id_u64))
		if !found {
			return driver.reply_error("Unknown_Object"), false
		}
		info := driver.View_Info{
			window       = h.viewport,
			pixel_width  = max(int(math.round(h.viewport.width)), 1),
			pixel_height = max(int(math.round(h.viewport.height)), 1),
			frame_serial = h.frame_serial,
		}
		ev := driver.element_view(driver_frame, info, el)
		if !ev.visible {
			return driver.reply_error("Not_Visible"), false
		}
		target_point = {
			x = ev.drawn.x + ev.drawn.width * 0.5,
			y = ev.drawn.y + ev.drawn.height * 0.5,
		}
		has_point = true
	} else if _, has_x := req.obj["x"]; has_x {
		// Mode 3: {"op":"hover-set","x":<f32>,"y":<f32>}
		fx, ok_x := driver.get_number(req.obj, "x")
		fy, ok_y := driver.get_number(req.obj, "y")
		if !ok_x || !ok_y || math.is_nan(fx) || math.is_inf(fx) || math.is_nan(fy) || math.is_inf(fy) {
			return driver.reply_error("Malformed_Request"), false
		}
		target_point = {x = fx, y = fy}
		has_point = true
	}

	if !has_point {
		return driver.reply_error("Malformed_Request"), false
	}

	// Moving hover into this window leaves any other open window in the
	// session, matching a real single system pointer.
	if !hover_clear_other_windows(h) {
		return driver.reply_error("Frame_Invalid"), false
	}
	if h.closing {
		return driver.reply_error("Host_Unavailable"), false
	}

	// Drive the exact same mouse-motion path as local pointer input.
	ev: sdl.Event
	ev.type = .MOUSE_MOTION
	ev.motion.x = target_point.x
	ev.motion.y = target_point.y
	if h.window != nil {
		ev.motion.windowID = sdl.GetWindowID(h.window)
	}
	if !host_dispatch_mouse_event(h, &ev) {
		return driver.reply_error("Frame_Invalid"), false
	}
	_ = hover_flush(h)
	if !host_sync_hover_target(h) {
		return driver.reply_error("Frame_Invalid"), false
	}

	rebuilt := h.frame_serial != serial_before
	if rebuilt && driver_will_rebuild_on_applied {
		h.hover.target.rebuilt_in_driver_op = true
	}
	stack := hover_effective_stack(h)
	b: strings.Builder
	strings.builder_init(&b)
	write_hover_state_json(&b, h, stack)
	return strings.to_string(b), rebuilt
}

// push_sdl_mouse_leave injects an SDL_EVENT_WINDOW_MOUSE_LEAVE event for --control-stdin.
@(private = "package")
push_sdl_mouse_leave :: proc(window: ^sdl.Window) -> bool {
	if window == nil {
		return false
	}
	ev: sdl.Event
	ev.type = .WINDOW_MOUSE_LEAVE
	ev.window.windowID = sdl.GetWindowID(window)
	return sdl.PushEvent(&ev)
}
