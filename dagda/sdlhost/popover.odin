package sdlhost

import "core:encoding/json"
import "core:math"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// Popovers (#346, docs/popovers.md). The app lists a dagda.Popover in
// App.popovers and builds its content as ordinary elements in popover-local
// coordinates. On each rebuild the host:
//
//   - picks the first valid entry and finds its anchor: the caret band of a
//     focused field (text_edit_caret_band, the rect the IME gets), an
//     element's bounds, or a point;
//   - places the panel with dagda.popover_place inside the window (the fitted
//     canvas for a canvas), flipping and shifting it to fit;
//   - moves the content into the panel and to the end of the frame, after a
//     panel element with the popover's own ID, so the panel and its content
//     paint over the rest of the frame and hit-test first;
//   - for an .Element or .Point popover, adds a Modal focus scope over the
//     content, so focus moves in when it opens and back when it closes.
//
// While it is shown the popover sits under menus, dropdown lists and other
// host popups, which keep precedence. Keys: Up and Down move the highlight,
// Enter or Tab accept the highlighted item, Escape dismisses; everything
// else, typing included, goes where it would without the popover. A press
// outside the panel, the window losing focus and the anchor leaving view
// dismiss it. Each is reported through App.on_popover; the app then stops
// listing the popover (or keeps it, if it refuses the dismissal).

// Popover_Event_Kind says what happened to the shown popover.
//   .Highlight — the person or a driver moved the highlight to item_id
//                (has_item false: no item is highlighted). Changes made by a
//                rebuild, such as the first item on opening, are not reported.
//   .Accept    — item_id was accepted: Enter, Tab, a press on it, a driver
//                invoke or popover-set accept, or an assistive press.
//   .Dismiss   — the popover should close, for reason.
Popover_Event_Kind :: enum {
	Highlight,
	Accept,
	Dismiss,
}

Popover_Dismiss_Reason :: enum {
	None,
	Escape,        // Escape while the popover had the keyboard
	Outside_Press, // a press outside the panel (it does not reach what is under it)
	Deactivated,   // the window lost keyboard focus
	Anchor_Hidden, // the anchor left the frame or view, or the caret's field lost text focus
	Driver,        // a driver's popover-set dismiss
}

Popover_Event :: struct {
	popover_id: dagda.Object_Id,
	kind:       Popover_Event_Kind,
	item_id:    dagda.Object_Id,
	has_item:   bool,
	reason:     Popover_Dismiss_Reason, // .Dismiss only
}

// Popover_Handler runs on the host thread; current_action_origin() reports
// .Local or .Driver. Return true to rebuild. The host rebuilds after every
// .Accept and .Dismiss whatever the result.
Popover_Handler :: #type proc(user_data: rawptr, ev: Popover_Event) -> bool

@(private = "package")
Popover_State :: struct {
	entries:         [1]dagda.Popover_Entry, // backs frame.popovers
	shown:           bool,
	// The panel element's index in h.frame.elements and one past the last
	// content element: the tail painted over the panel. has_tail is false
	// when the frame has no popover tail.
	has_tail:        bool,
	tail_start:      int,
	tail_end:        int,
	listed_id:       dagda.Object_Id, // the entry resolved last rebuild
	listed:          bool,
	hidden_reported: bool, // Anchor_Hidden already reported for listed_id
	pending_hidden:  bool, // Anchor_Hidden to report after this rebuild
	swallow_up:      bool,
}

POPOVER_GAP :: CONTROL_POPUP_GAP

popover_is_open :: proc(h: ^Host) -> bool {
	return h.popover.shown
}

@(private = "package")
popover_entry :: proc(h: ^Host) -> ^dagda.Popover_Entry {
	if !h.popover.shown {
		return nil
	}
	return &h.popover.entries[0]
}

@(private = "file")
popover_is_content :: proc(p: dagda.Popover, id: dagda.Object_Id) -> bool {
	for c in p.content {
		if c == id {
			return true
		}
	}
	return false
}

@(private = "file")
popover_is_item :: proc(items: []dagda.Object_Id, id: dagda.Object_Id) -> bool {
	for it in items {
		if it == id {
			return true
		}
	}
	return false
}

// popover_valid reports whether entry p can be shown in this frame: it has an
// anchor kind and a positive size, its ID is free, App.on_popover is set,
// and at least one content element is in the frame.
@(private = "file")
popover_valid :: proc(h: ^Host, p: dagda.Popover) -> bool {
	if p.anchor == .None || h.app.on_popover == nil {
		return false
	}
	if !(p.size.width > 0 && p.size.height > 0) || math.is_inf(p.size.width) || math.is_inf(p.size.height) {
		return false
	}
	if _, used := dagda.find(h.frame, p.info.id); used {
		return false
	}
	if menu_id_used_host(h, nil, p.info.id, h.dropdown_options[:], h.color_swatches[:]) {
		return false
	}
	for c in p.content {
		if el, found := dagda.find(h.frame, c); found && !el.window_overlay && c != p.anchor_id {
			return true
		}
	}
	return false
}

// popover_area is where a popover must stay: the window, or for a canvas the
// fitted canvas inside it (outside it nothing paints or hit-tests).
@(private = "file")
popover_area :: proc(h: ^Host) -> dagda.Rect {
	vp_w := h.viewport.width > 0 ? h.viewport.width : 960
	vp_h := h.viewport.height > 0 ? h.viewport.height : 540
	area := dagda.Rect{0, 0, vp_w, vp_h}
	if h.frame.has_canvas {
		t := h.frame.transform
		area = popover_intersect(area, {t.offset.x, t.offset.y, t.canvas.width * t.scale, t.canvas.height * t.scale})
	}
	return area
}

@(private = "file")
popover_intersect :: proc(a, b: dagda.Rect) -> dagda.Rect {
	x0, y0 := max(a.x, b.x), max(a.y, b.y)
	x1, y1 := min(a.x + a.width, b.x + b.width), min(a.y + a.height, b.y + b.height)
	return {x0, y0, max(x1 - x0, 0), max(y1 - y0, 0)}
}

@(private = "file")
popover_has_area :: proc(r: dagda.Rect) -> bool {
	return r.width > 0 && r.height > 0
}

// popover_anchor_rect finds where p is anchored, in window coordinates, and
// whether that anchor is in view.
@(private = "package")
popover_anchor_rect :: proc(h: ^Host, p: dagda.Popover) -> (rect: dagda.Rect, visible: bool) {
	switch p.anchor {
	case .None:
		return {}, false
	case .Point:
		pt := p.point
		if h.frame.has_canvas {
			t := h.frame.transform
			pt = {t.offset.x + pt.x * t.scale, t.offset.y + pt.y * t.scale}
		}
		return {pt.x, pt.y, 0, 0}, true
	case .Element:
		el, found := dagda.find(h.frame, p.anchor_id)
		if !found {
			return {}, false
		}
		vis := popover_intersect(text_edit_visible_rect(h.frame, el.bounds, el.zoomed), popover_area(h))
		if el.has_clip {
			vis = popover_intersect(vis, el.clip_window)
		}
		return el.bounds, popover_has_area(vis)
	case .Caret:
		te := &h.text_edit
		if !te.focused || te.active_id != p.anchor_id {
			return {}, false
		}
		el, found := dagda.find(h.frame, p.anchor_id)
		if !found {
			return {}, false
		}
		vis, caret_x, band_y, band_h, _ := text_edit_caret_band(te, &h.font, h.frame, h.app.text_edit, el, h.app.editable_text_targets, h.app.multiline_text_targets)
		if el.has_clip {
			vis = popover_intersect(vis, el.clip_window)
		}
		vis = popover_intersect(vis, popover_area(h))
		if !popover_has_area(vis) {
			return {}, false
		}
		x := clamp(caret_x, vis.x, vis.x + vis.width)
		return {x, band_y, TEXT_EDIT_CARET_WIDTH, band_h}, true
	}
	return {}, false
}

// popover_window_size is p.size in window points.
@(private = "file")
popover_window_size :: proc(h: ^Host, p: dagda.Popover) -> dagda.Size {
	if h.frame.has_canvas {
		s := h.frame.transform.scale
		return {p.size.width * s, p.size.height * s}
	}
	return p.size
}

// host_resolve_popovers runs on each rebuild after text editing reconciled
// (a caret anchor needs the session) and before focus scopes resolve. It
// shows the first valid App.popovers entry whose anchor is in view (see the
// file comment). An entry whose anchor is out of view shows nothing: its
// content is listed with zero bounds and no actions, and one .Dismiss
// (.Anchor_Hidden) is owed after the rebuild. Returns false only when
// allocation fails.
@(private = "package")
host_resolve_popovers :: proc(h: ^Host) -> bool {
	st := &h.popover
	was_shown := st.shown
	prev := st.entries[0]
	st.shown = false
	st.has_tail = false
	st.pending_hidden = false
	h.frame.popovers = nil
	if len(h.app.popovers) == 0 {
		st.listed = false
		st.hidden_reported = false
		return true
	}
	index := -1
	for p, i in h.app.popovers {
		if popover_valid(h, p) {
			index = i
			break
		}
	}
	if index < 0 {
		st.listed = false
		st.hidden_reported = false
		return true
	}
	p := h.app.popovers[index]
	if !st.listed || st.listed_id != p.info.id {
		st.hidden_reported = false
	}
	st.listed, st.listed_id = true, p.info.id

	anchor, visible := popover_anchor_rect(h, p)
	rect: dagda.Rect
	side := p.side
	if visible {
		rect, side = dagda.popover_place(popover_area(h), anchor, popover_window_size(h, p), p.side, POPOVER_GAP)
		rect = popover_snap(rect)
		visible = popover_has_area(rect)
	}

	// Rebuild the element list: everything else, then the panel, then the
	// content in declaration order.
	old := h.frame.elements
	n_content := 0
	for el in old {
		if popover_is_content(p, el.info.id) && el.info.id != p.anchor_id && !el.window_overlay {
			n_content += 1
		}
	}
	allocator := h.frame.allocator
	elems, err := make([]dagda.Resolved_Element, len(old) + 1, allocator)
	if err != nil || len(elems) != len(old) + 1 {
		return false
	}
	n := 0
	for el in old {
		if !(popover_is_content(p, el.info.id) && el.info.id != p.anchor_id && !el.window_overlay) {
			elems[n] = el
			n += 1
		}
	}
	panel_at := n
	panel := dagda.Resolved_Element{info = p.info, kind = .Rectangle}
	if visible {
		panel.bounds = rect
		panel.canvas_bounds = popover_window_to_canvas(h, rect)
	}
	elems[n] = panel
	n += 1
	first_y: f32
	has_first := false
	scale := h.frame.has_canvas ? h.frame.transform.scale : 1
	for el in old {
		if !(popover_is_content(p, el.info.id) && el.info.id != p.anchor_id && !el.window_overlay) {
			continue
		}
		c := el
		c.zoomed, c.has_clip, c.clip_window, c.scroll_container_id = false, false, {}, 0
		if !visible {
			c.bounds = {}
			c.actions = {}
		} else if h.frame.has_canvas {
			cb := el.canvas_bounds
			c.bounds = {rect.x + cb.x * scale, rect.y + cb.y * scale, cb.width * scale, cb.height * scale}
		} else {
			if !has_first {
				first_y, has_first = el.bounds.y, true
			}
			c.bounds = {rect.x, rect.y + (el.bounds.y - first_y), rect.width, el.bounds.height}
		}
		if visible && popover_is_item(p.items, c.info.id) && !c.disabled {
			c.actions += {.Activate}
		}
		elems[n] = c
		n += 1
	}
	delete(old, allocator)
	h.frame.elements = elems[:n]
	h.frame_el_index_valid = false // the order changed
	st.has_tail = true
	st.tail_start = panel_at
	st.tail_end = n

	if !visible {
		if !st.hidden_reported {
			st.pending_hidden = true
		}
		return true
	}
	st.hidden_reported = false

	e := &st.entries[0]
	same := was_shown && prev.info.id == p.info.id
	e^ = {
		info        = p.info,
		anchor      = p.anchor,
		anchor_id   = p.anchor_id,
		anchor_rect = anchor,
		side        = side,
		bounds      = rect,
		content     = p.content,
		items       = p.items,
	}
	// The highlight follows its item ID; it starts (or restarts, when its
	// item went away) on the first item that can be chosen.
	if same && prev.has_highlighted && popover_item_choosable(h, e, prev.highlighted) {
		e.highlighted, e.has_highlighted = prev.highlighted, true
	} else if first, ok := popover_step(h, e, 0, false, +1); ok {
		e.highlighted, e.has_highlighted = first, true
	}
	st.shown = true
	h.frame.popovers = st.entries[:]
	if !same {
		overlay_fade_open(h, &h.overlay_motion.popover)
		// Opening a popover closes menus and other host popups; it never
		// opens under them.
		_ = menu_close(h)
		_ = control_popup_close(h)
		st.swallow_up = false
		// A pointer-opened element popover returns focus to its anchor:
		// with nothing focused, the anchor control is the opener.
		if p.anchor == .Element {
			if _, focused := host_focused_id(h); !focused {
				if el, found := dagda.find(h.frame, p.anchor_id); found && is_focusable(el) {
					h.focus.has_focus, h.focus.focused_id = true, p.anchor_id
				}
			}
		}
	}
	// If the popover stayed open (e.g. app refused dismissal), clear any
	// pending exit snapshot captured by popover_dismiss.
	if same && h.overlay_motion.popover.exiting {
		overlay_fade_open(h, &h.overlay_motion.popover)
	}
	return true
}

// popover_snap puts the panel on whole logical points, so its edges fall on
// whole output pixels at 1x and 2x and every renderer paints the same pixels
// (a caret's x is fractional).
@(private = "file")
popover_snap :: proc(r: dagda.Rect) -> dagda.Rect {
	return {math.round(r.x), math.round(r.y), math.round(r.width), math.round(r.height)}
}

@(private = "file")
popover_window_to_canvas :: proc(h: ^Host, r: dagda.Rect) -> dagda.Rect {
	if !h.frame.has_canvas || h.frame.transform.scale <= 0 {
		return r
	}
	t := h.frame.transform
	return {(r.x - t.offset.x) / t.scale, (r.y - t.offset.y) / t.scale, r.width / t.scale, r.height / t.scale}
}

// popover_item_choosable: id is an item of e that is in the frame and not a
// disabled button.
@(private = "package")
popover_item_choosable :: proc(h: ^Host, e: ^dagda.Popover_Entry, id: dagda.Object_Id) -> bool {
	if !popover_is_item(e.items, id) || !popover_is_item(e.content, id) || id == e.anchor_id {
		return false
	}
	el, found := dagda.find(h.frame, id)
	return found && !el.disabled && !el.window_overlay
}

// popover_step moves delta choosable items from item from (no wrap); with
// has_from false it starts before the first item (+1) or after the last (-1).
// ok is false when there is no item in that direction.
@(private = "package")
popover_step :: proc(h: ^Host, e: ^dagda.Popover_Entry, from: dagda.Object_Id, has_from: bool, delta: int) -> (id: dagda.Object_Id, ok: bool) {
	n := len(e.items)
	if n == 0 || delta == 0 {
		return from, has_from
	}
	at := -1
	if has_from {
		for it, i in e.items {
			if it == from {
				at = i
				break
			}
		}
	}
	step := delta > 0 ? 1 : -1
	i := at
	if at < 0 {
		i = delta > 0 ? -1 : n
	}
	best := from
	found := false
	moved := 0
	for i += step; i >= 0 && i < n && moved < abs(delta); i += step {
		if popover_item_choosable(h, e, e.items[i]) {
			best, found = e.items[i], true
			moved += 1
		}
	}
	if !found {
		return from, has_from
	}
	return best, true
}

// popover_dispatch delivers one event to App.on_popover with origin visible
// through current_action_origin().
@(private = "package")
popover_dispatch :: proc(h: ^Host, ev: Popover_Event, origin: Action_Origin) -> bool {
	if h.app.on_popover == nil {
		return false
	}
	prev_host := dispatch_host
	dispatch_host = h
	defer dispatch_host = prev_host
	prev := dispatch_action_origin
	dispatch_action_origin = origin
	defer dispatch_action_origin = prev
	scope := focus_restore_enter(true)
	rebuild := h.app.on_popover(h.app.user_data, ev)
	focus_restore_leave(scope, true)
	return rebuild
}

// popover_set_highlight moves the highlight to id (an item that can be
// chosen) and reports it. Returns whether the app asked for a rebuild.
@(private = "package")
popover_set_highlight :: proc(h: ^Host, id: dagda.Object_Id, origin: Action_Origin) -> (rebuild: bool) {
	e := popover_entry(h)
	if e == nil || !popover_item_choosable(h, e, id) || (e.has_highlighted && e.highlighted == id) {
		return false
	}
	e.highlighted, e.has_highlighted = id, true
	h.needs_redraw = true
	host_sync_driver_frame(h)
	return popover_dispatch(h, {popover_id = e.info.id, kind = .Highlight, item_id = id, has_item = true}, origin)
}

// popover_accept reports item id as accepted. The caller rebuilds.
@(private = "package")
popover_accept :: proc(h: ^Host, id: dagda.Object_Id, origin: Action_Origin) -> bool {
	e := popover_entry(h)
	if e == nil || !popover_item_choosable(h, e, id) {
		return false
	}
	e.highlighted, e.has_highlighted = id, true
	_ = popover_dispatch(h, {popover_id = e.info.id, kind = .Accept, item_id = id, has_item = true}, origin)
	return true
}

// popover_dismiss asks the app to close the shown popover. Until the rebuild
// that follows, it stays as it is. The caller rebuilds.
@(private = "package")
popover_dismiss :: proc(h: ^Host, reason: Popover_Dismiss_Reason, origin: Action_Origin) -> bool {
	e := popover_entry(h)
	if e == nil {
		return false
	}
	if h.overlay_motion.enabled && popover_tail_valid(h) {
		overlay_fade_capture_exit(h, &h.overlay_motion.popover, e.bounds, overlay_draw_popover_cb, 0)
	}
	_ = popover_dispatch(h, {popover_id = e.info.id, kind = .Dismiss, reason = reason}, origin)
	return true
}

// popover_flush_hidden reports a popover whose anchor left view during the
// last rebuild, once while it stays listed. True means the caller rebuilds.
@(private = "package")
popover_flush_hidden :: proc(h: ^Host) -> bool {
	st := &h.popover
	if !st.pending_hidden {
		return false
	}
	st.pending_hidden = false
	st.hidden_reported = true
	if h.app.on_popover == nil {
		return false
	}
	_ = popover_dispatch(h, {popover_id = st.listed_id, kind = .Dismiss, reason = .Anchor_Hidden}, .Local)
	return true
}

// popover_invoke_item routes .Activate on an item of the shown popover (a
// driver invoke or an assistive press) to .Accept.
@(private = "package")
popover_invoke_item :: proc(h: ^Host, id: dagda.Object_Id, origin: Action_Origin) -> (handled: bool, rebuild: bool) {
	e := popover_entry(h)
	if e == nil || !popover_is_item(e.items, id) {
		return false, false
	}
	return true, popover_accept(h, id, origin)
}

// popover_has_keyboard reports whether keys reach the popover: it is shown
// and no menu, host popup or composition is in front of it.
@(private = "file")
popover_has_keyboard :: proc(h: ^Host) -> bool {
	return h.popover.shown && !menu_is_open(&h.menu) && !control_popup_is_open(h) && !menu_is_composing(h)
}

// popover_handle_key_event runs after the command palette and before menus,
// popups and text editing. Escape dismisses; Up and Down move the highlight;
// Enter, keypad Enter and Tab accept the highlighted item. Other keys, and
// these when there is no item to act on, go on to the focused field or
// control. Losing window focus dismisses.
@(private = "package")
popover_handle_key_event :: proc(h: ^Host, ev: ^sdl.Event) -> (consumed: bool, needs_rebuild: bool) {
	if !h.popover.shown {
		return false, false
	}
	if ev.type == .WINDOW_FOCUS_LOST {
		return false, popover_dismiss(h, .Deactivated, .Local)
	}
	if ev.type != .KEY_DOWN || !popover_has_keyboard(h) {
		return false, false
	}
	e := popover_entry(h)
	mod := ev.key.mod
	plain := (mod & (sdl.KMOD_ALT | sdl.KMOD_CTRL | sdl.KMOD_GUI | sdl.KMOD_SHIFT)) == {}
	if !plain {
		return false, false
	}
	switch ev.key.key {
	case sdl.K_ESCAPE:
		return true, popover_dismiss(h, .Escape, .Local)
	case sdl.K_UP, sdl.K_DOWN:
		if len(e.items) == 0 {
			return false, false
		}
		next, ok := popover_step(h, e, e.highlighted, e.has_highlighted, ev.key.key == sdl.K_DOWN ? 1 : -1)
		if ok {
			return true, popover_set_highlight(h, next, .Local)
		}
		return true, false
	case sdl.K_RETURN, sdl.K_KP_ENTER, sdl.K_TAB:
		if !e.has_highlighted || !popover_item_choosable(h, e, e.highlighted) {
			return false, false
		}
		if ev.key.repeat {
			return true, false
		}
		return true, popover_accept(h, e.highlighted, .Local)
	}
	return false, false
}

// popover_handle_mouse_event runs after the command palette and before
// menus. Hovering an item highlights it. A press on an item accepts it; a
// press on the panel's background does nothing; a press outside the panel
// dismisses the popover and goes no further. Presses on other content are
// ordinary, except that in a caret popover a press on passive content (not a
// button) is kept from blurring the field.
@(private = "package")
popover_handle_mouse_event :: proc(h: ^Host, ev: ^sdl.Event) -> (consumed: bool, needs_rebuild: bool) {
	if ev.type == .MOUSE_BUTTON_UP && h.popover.swallow_up {
		h.popover.swallow_up = false
		return true, false
	}
	if !h.popover.shown || menu_is_open(&h.menu) || control_popup_is_open(h) {
		return false, false
	}
	e := popover_entry(h)
	#partial switch ev.type {
	case .MOUSE_MOTION:
		p := dagda.Point{ev.motion.x, ev.motion.y}
		if !dagda.contains(e.bounds, p) {
			return false, false
		}
		if id, hit := dagda.hit_test(h.frame, p); hit && popover_item_choosable(h, e, id) {
			return false, popover_set_highlight(h, id, .Local)
		}
		return false, false
	case .MOUSE_BUTTON_DOWN:
		p := dagda.Point{ev.button.x, ev.button.y}
		if !dagda.contains(e.bounds, p) {
			h.popover.swallow_up = true
			return true, popover_dismiss(h, .Outside_Press, .Local)
		}
		id, hit := dagda.hit_test(h.frame, p)
		if !hit || id == e.info.id {
			h.popover.swallow_up = true
			return true, false
		}
		if popover_item_choosable(h, e, id) {
			h.popover.swallow_up = true
			if ev.button.button != sdl.BUTTON_LEFT {
				return true, false
			}
			return true, popover_accept(h, id, .Local)
		}
		if e.anchor == .Caret {
			if el, found := dagda.find(h.frame, id); found && !is_tab_target(el, h.app.text_edit, h.app.editable_text_targets) {
				h.popover.swallow_up = true
				return true, false
			}
		}
	}
	return false, false
}

// popover_follow_anchor moves a caret popover with the caret between
// rebuilds (arrow keys and clicks move the caret without one). Called before
// painting; a no-op unless a caret popover is shown.
@(private = "package")
popover_follow_anchor :: proc(h: ^Host) {
	e := popover_entry(h)
	if e == nil || e.anchor != .Caret || !popover_tail_valid(h) {
		return
	}
	p := dagda.Popover{info = e.info, anchor = e.anchor, anchor_id = e.anchor_id}
	anchor, visible := popover_anchor_rect(h, p)
	if !visible || anchor == e.anchor_rect {
		return
	}
	// Place for the size and side it was given, not what it was cut to.
	size := dagda.Size{e.bounds.width, e.bounds.height}
	for ap in h.app.popovers {
		if ap.info.id == e.info.id {
			size, p.side = popover_window_size(h, ap), ap.side
			break
		}
	}
	rect, side := dagda.popover_place(popover_area(h), anchor, size, p.side, POPOVER_GAP)
	rect = popover_snap(rect)
	dx, dy := rect.x - e.bounds.x, rect.y - e.bounds.y
	e.anchor_rect, e.side = anchor, side
	if dx == 0 && dy == 0 && rect == e.bounds {
		return
	}
	e.bounds = rect
	st := &h.popover
	for i in st.tail_start ..< st.tail_end {
		el := &h.frame.elements[i]
		if i == st.tail_start {
			el.bounds = rect
			el.canvas_bounds = popover_window_to_canvas(h, rect)
			continue
		}
		el.bounds.x += dx
		el.bounds.y += dy
	}
	h.needs_redraw = true
	host_sync_driver_frame(h)
}

// popover_tail_valid reports whether the recorded tail still matches the
// frame (a rebuild that failed part way leaves a frame without one).
@(private = "package")
popover_tail_valid :: proc(h: ^Host) -> bool {
	st := &h.popover
	if !st.has_tail || st.tail_start < 0 || st.tail_end > len(h.frame.elements) || st.tail_start >= st.tail_end {
		return false
	}
	return h.frame.elements[st.tail_start].info.id == h.popover.listed_id
}

// popover_append_focus_scope adds a Modal scope over the content of a shown
// .Element or .Point popover to the resolved focus scopes, so focus moves
// into the popover when it opens and back to where it was when it closes. A
// caret popover adds none: the field keeps focus.
@(private = "package")
popover_append_focus_scope :: proc(h: ^Host) -> bool {
	e := popover_entry(h)
	if e == nil || e.anchor == .Caret {
		return true
	}
	for s in h.focus_scopes {
		if s.id == e.info.id {
			return true
		}
	}
	if _, err := append(&h.focus_scopes, dagda.Focus_Scope{id = e.info.id, role = e.info.role, kind = .Modal, members = e.content}); err != nil {
		return false
	}
	h.frame.focus_scopes = h.focus_scopes[:]
	return true
}

// popover_draw_prelude runs in the element loop of host_draw for each element
// of the popover tail. At the panel it paints the popup shadow, the chrome
// popup surface (#313), the highlight behind the highlighted item and the
// border, and returns false (the panel element itself paints nothing). For
// content it clips painting to the panel and returns true. Nothing in the
// tail paints while the popover is not shown.
@(private = "package")
popover_draw_prelude :: proc(h: ^Host, index: int, scale_x, scale_y: f32) -> bool {
	if !popover_tail_valid(h) || index >= h.popover.tail_end {
		return true
	}
	e := popover_entry(h)
	if e == nil {
		return false // listed but not shown: its tail paints nothing
	}
	r := h.renderer
	win_clip := menu_window_clip_px(h, scale_x, scale_y)
	panel_px := scale_frect({e.bounds.x, e.bounds.y, e.bounds.width, e.bounds.height}, scale_x, scale_y)
	px0 := max(i32(math.floor(panel_px.x)), win_clip.x)
	py0 := max(i32(math.floor(panel_px.y)), win_clip.y)
	px1 := min(i32(math.ceil(panel_px.x + panel_px.w)), win_clip.x + win_clip.w)
	py1 := min(i32(math.ceil(panel_px.y + panel_px.h)), win_clip.y + win_clip.h)
	clip := sdl.Rect{x = px0, y = py0, w = max(px1 - px0, 0), h = max(py1 - py0, 0)}
	if index > h.popover.tail_start {
		sdl.SetRenderClipRect(r, &clip)
		return true
	}
	host_reset_clip(h)
	// Prepare backdrop blur BEFORE popup_shadow_draw so a blurred popover
	// never absorbs its own drop shadow (#443).
	pop_bb_prep: Backdrop_Blur_Prepared
	if surf, ok := chrome_surface(h, .Popup); ok {
		if bb, has_bb := dagda.surface_backdrop_blur(surf); has_bb && clip.w > 0 && clip.h > 0 {
			pop_el := dagda.Resolved_Element{info = {id = chrome_surface_id(.Popover, 0)}, kind = .Rectangle}
			pop_bb_prep = backdrop_blur_prepare(h, pop_el, panel_px, bb, 0, nil, scale_x, scale_y, 0, 1, clip)
		}
	}
	popup_shadow_draw(h, e.bounds, win_clip, scale_x, scale_y, .Popover)
	sdl.SetRenderClipRect(r, &clip)
	ch := host_chrome(h)
	if !chrome_surface_fill(h, .Popup, .Popover, 0, e.bounds, scale_x, scale_y, clip, pop_bb_prep) {
		sdl.SetRenderDrawColor(r, ch.popup.r, ch.popup.g, ch.popup.b, ch.popup.a)
		fill_rect_snapped(r, panel_px)
	}
	if e.has_highlighted {
		if el, found := dagda.find(h.frame, e.highlighted); found && popover_has_area(el.bounds) {
			if !chrome_surface_fill(h, .Highlight, .Popover_Row, 0, el.bounds, scale_x, scale_y, clip) {
				row_px := scale_frect({el.bounds.x, el.bounds.y, el.bounds.width, el.bounds.height}, scale_x, scale_y)
				sdl.SetRenderDrawColor(r, ch.highlight.r, ch.highlight.g, ch.highlight.b, ch.highlight.a)
				fill_rect_snapped(r, row_px)
			}
		}
	}
	if chrome_border_drawn(ch.popup_border) {
		sdl.SetRenderDrawColor(r, ch.popup_border.r, ch.popup_border.g, ch.popup_border.b, ch.popup_border.a)
		stroke_rect_snapped(r, panel_px)
	}
	return false
}

// popover_a11y_adjust maps the panel to a Menu container and its items to
// Menu_Items under it, for every accessibility adapter. The highlighted item
// is reported as focus (a11y_current_focus), as the command palette's row is.
@(private = "package")
popover_a11y_adjust :: proc(h: ^Host, n: ^A11y_Model_Node) {
	e := popover_entry(h)
	if e == nil || n.key.kind != .Element {
		return
	}
	if n.key.id == e.info.id {
		n.role = .Menu
		return
	}
	if !popover_is_item(e.content, n.key.id) || n.key.id == e.anchor_id {
		return
	}
	n.has_parent, n.parent = true, {e.info.id, .Element}
	if popover_item_choosable(h, e, n.key.id) {
		n.role = .Menu_Item
		n.is_menu_item = true
		n.can_activate = true
		n.states += {.Focusable}
	}
}

// popover_a11y_focus is the highlighted item while a popover has the
// keyboard.
@(private = "package")
popover_a11y_focus :: proc(h: ^Host) -> (key: A11y_Key, ok: bool) {
	e := popover_entry(h)
	if e == nil || !e.has_highlighted || menu_is_open(&h.menu) || control_popup_is_open(h) {
		return {}, false
	}
	return {e.highlighted, .Element}, true
}

// Driver (#346):
//   {"op":"popover"} -> the shown popover: its ID, role, anchor, side,
//                       bounds, items and highlight, or "open":false (Read).
//   {"op":"popover-set", ...} -> "highlight" moves the highlight to an item
//                       ID, or "next"/"previous"; "accept" accepts the
//                       highlighted item (true) or an item ID; "dismiss":true
//                       dismisses it (reason Driver). Applied in that order,
//                       with origin Driver (Mutate). The reply is the state
//                       afterwards. Opening is the app's: type into the field
//                       or invoke the control that lists the popover.
@(private = "package")
popover_register_ops :: proc(srv: ^driver.Server, h: ^Host) -> driver.Host_Op_Error {
	if err := driver.server_register_op(srv, {name = "popover", access = .Read, ctx = h, handle = popover_driver_op}); err != .None {
		return err
	}
	return driver.server_register_op(srv, {name = "popover-set", access = .Mutate, ctx = h, handle = popover_driver_op})
}

@(private = "file")
popover_id_arg :: proc(v: json.Value) -> (dagda.Object_Id, bool) {
	#partial switch n in v {
	case json.Integer:
		if n >= 0 {
			return dagda.Object_Id(n), true
		}
	case json.Float:
		if n >= 0 && n == math.floor(n) {
			return dagda.Object_Id(u64(n)), true
		}
	}
	return 0, false
}

@(private = "package")
popover_driver_op :: proc(ctx: rawptr, frame: dagda.Frame, req: driver.Request) -> (reply: string, applied: bool) {
	_ = frame
	h := (^Host)(ctx)
	if h == nil {
		return driver.reply_error("Host_Unavailable"), false
	}
	if req.op == "popover" {
		return popover_state_json(h), false
	}
	e := popover_entry(h)
	if e == nil {
		return driver.reply_error("Popover_Closed"), false
	}
	if menu_is_composing(h) {
		return driver.reply_error("Composing"), false
	}
	if v, has := req.obj["highlight"]; has {
		target: dagda.Object_Id
		ok := false
		if s, is_str := v.(json.String); is_str {
			switch s {
			case "next", "previous":
				target, ok = popover_step(h, e, e.highlighted, e.has_highlighted, s == "next" ? 1 : -1)
			case:
				return driver.reply_error("Invalid_Highlight"), false
			}
		} else if id, is_id := popover_id_arg(v); is_id {
			target, ok = id, true
		} else {
			return driver.reply_error("Invalid_Highlight"), false
		}
		if !ok || !popover_item_choosable(h, e, target) {
			return driver.reply_error("No_Item"), false
		}
		_ = popover_set_highlight(h, target, .Driver)
		applied = true
	}
	if v, has := req.obj["accept"]; has {
		e = popover_entry(h)
		if e == nil {
			return driver.reply_error("Popover_Closed"), false
		}
		target: dagda.Object_Id
		ok := false
		if b, is_bool := v.(json.Boolean); is_bool {
			if b {
				target, ok = e.highlighted, e.has_highlighted
			}
		} else if id, is_id := popover_id_arg(v); is_id {
			target, ok = id, true
		} else {
			return driver.reply_error("Invalid_Accept"), false
		}
		if ok {
			if !popover_item_choosable(h, e, target) {
				return driver.reply_error("No_Item"), false
			}
			_ = popover_accept(h, target, .Driver)
			applied = true
		}
	}
	if v, has := req.obj["dismiss"]; has {
		b, is_bool := v.(json.Boolean)
		if !is_bool {
			return driver.reply_error("Invalid_Dismiss"), false
		}
		if b && popover_entry(h) != nil {
			_ = popover_dismiss(h, .Driver, .Driver)
			applied = true
		}
	}
	if applied {
		// Reply with the state the app leaves: rebuild here (the server
		// rebuilds once more after an applied op, which changes nothing).
		if !host_rebuild_frame(h) {
			return driver.reply_error("Rebuild_Failed"), false
		}
	}
	return popover_state_json(h), applied
}

@(private = "file")
POPOVER_ANCHOR_NAMES := [dagda.Popover_Anchor]string{
	.None    = "none",
	.Caret   = "caret",
	.Element = "element",
	.Point   = "point",
}

@(private = "file")
POPOVER_SIDE_NAMES := [dagda.Popover_Side]string{
	.Below = "below",
	.Above = "above",
	.Right = "right",
	.Left  = "left",
}

@(private = "package")
popover_state_json :: proc(h: ^Host) -> string {
	b := strings.builder_make()
	e := popover_entry(h)
	if e == nil {
		strings.write_string(&b, "{\"ok\":true,\"open\":false}")
		return strings.to_string(b)
	}
	strings.write_string(&b, "{\"ok\":true,\"open\":true,\"id\":")
	strings.write_u64(&b, u64(e.info.id))
	strings.write_string(&b, ",\"role\":")
	driver.write_json_string(&b, e.info.role)
	strings.write_string(&b, ",\"anchor\":")
	driver.write_json_string(&b, POPOVER_ANCHOR_NAMES[e.anchor])
	if e.anchor == .Caret || e.anchor == .Element {
		strings.write_string(&b, ",\"anchor_id\":")
		strings.write_u64(&b, u64(e.anchor_id))
	}
	strings.write_string(&b, ",\"side\":")
	driver.write_json_string(&b, POPOVER_SIDE_NAMES[e.side])
	write_rect :: proc(b: ^strings.Builder, r: dagda.Rect) {
		strings.write_string(b, "{\"x\":")
		driver.write_f32_exact(b, r.x)
		strings.write_string(b, ",\"y\":")
		driver.write_f32_exact(b, r.y)
		strings.write_string(b, ",\"width\":")
		driver.write_f32_exact(b, r.width)
		strings.write_string(b, ",\"height\":")
		driver.write_f32_exact(b, r.height)
		strings.write_byte(b, '}')
	}
	strings.write_string(&b, ",\"bounds\":")
	write_rect(&b, e.bounds)
	strings.write_string(&b, ",\"anchor_rect\":")
	write_rect(&b, e.anchor_rect)
	strings.write_string(&b, ",\"highlight\":")
	if e.has_highlighted {
		strings.write_u64(&b, u64(e.highlighted))
	} else {
		strings.write_string(&b, "null")
	}
	strings.write_string(&b, ",\"items\":[")
	first := true
	for it in e.items {
		if !popover_item_choosable(h, e, it) {
			continue
		}
		if !first {
			strings.write_byte(&b, ',')
		}
		first = false
		el, _ := dagda.find(h.frame, it)
		strings.write_string(&b, "{\"id\":")
		strings.write_u64(&b, u64(it))
		strings.write_string(&b, ",\"role\":")
		driver.write_json_string(&b, el.info.role)
		strings.write_string(&b, ",\"text\":")
		driver.write_json_string(&b, el.text)
		strings.write_string(&b, ",\"highlighted\":")
		strings.write_string(&b, e.has_highlighted && e.highlighted == it ? "true" : "false")
		strings.write_byte(&b, '}')
	}
	strings.write_string(&b, "]}")
	return strings.to_string(b)
}
