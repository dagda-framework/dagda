package sdlhost

// Accessibility actions on the host thread, shared by the desktop adapters:
// an assistive technology's focus, activate, value/range replacement and
// selection requests go through the same focus, dagda.invoke and on_commit
// paths as pointer and keyboard input.
//
// Composition. While a field has a live IME preedit, its committed text and
// selection belong to the input method: a replacement or selection request
// for that field is refused and the preedit, its range and the committed text
// stay as they are (as the Linux AT-SPI adapter does). Requests for other
// fields, focus, activation, and every request once the composition ends
// work as usual.

import "core:strings"
import "dagda:dagda"

// a11y_field_is_composing reports whether id is the active text field and
// has a live IME preedit.
@(private = "package")
a11y_field_is_composing :: proc(h: ^Host, id: dagda.Object_Id) -> bool {
	return h.text_edit.focused && h.text_edit.active_id == id && dagda.is_composing(&h.text_edit.session)
}

@(private = "package")
a11y_action_focus :: proc(h: ^Host, id: dagda.Object_Id) -> bool {
	// Run traces (#147): each helper records its request on entry as local
	// input from "accessibility" and every refusal (trace.odin). A helper
	// called inside another belongs to the outer request.
	trace_assistive(h, "a11y_focus", id)
	defer trace_assistive_done(h)
	el, found := dagda.find(h.frame, id)
	if !found || !a11y_is_exposed_element(el) {
		trace_assistive_refused(h, "not_focusable")
		return false
	}
	if text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, id) {
		_ = label_sel_clear(&h.label_sel)
		_ = focus_clear(&h.focus)
		if !h.text_edit.focused || h.text_edit.active_id != id {
			if !text_edit_focus_id(&h.text_edit, h.ime_window, &h.font, h.frame, h.app.text_edit, id, h.app.editable_text_targets, h.app.multiline_text_targets) {
				trace_assistive_refused(h, "not_focusable")
				return false
			}
		}
		h.needs_redraw = true
		return true
	}
	if is_focusable(el) {
		_ = text_edit_blur(&h.text_edit, h.ime_window)
		_ = focus_cancel_pending_space(&h.focus)
		h.focus.has_focus = true
		h.focus.focused_id = id
		h.needs_redraw = true
		return true
	}
	trace_assistive_refused(h, "not_focusable")
	return false
}

@(private = "package")
a11y_action_focus_link :: proc(h: ^Host, action_id: dagda.Object_Id) -> bool {
	trace_assistive(h, "a11y_focus", action_id)
	defer trace_assistive_done(h)
	link, ok := dagda.text_link_find_action(h.frame, action_id)
	if !ok || !host_in_modal(h, link.id) {
		trace_assistive_refused(h, "not_focusable")
		return false
	}
	_ = text_edit_blur(&h.text_edit, h.ime_window)
	_ = label_sel_clear(&h.label_sel)
	_ = focus_cancel_pending_space(&h.focus)
	h.focus.has_focus = true
	h.focus.focused_id = action_id
	h.needs_redraw = true
	return true
}

@(private = "package")
a11y_action_activate_link :: proc(h: ^Host, action_id: dagda.Object_Id) -> bool {
	trace_assistive(h, "a11y_activate", action_id)
	defer trace_assistive_done(h)
	link, ok := dagda.text_link_find_action(h.frame, action_id)
	if !ok || !host_in_modal(h, link.id) {
		trace_assistive_refused(h, "not_activatable")
		return false
	}
	if !inline_link_activate(h, action_id, .Local) {
		trace_assistive_refused(h, "not_activatable")
		return false
	}
	if !host_rebuild_frame(h) {
		h.a11y.rebuild_failed = true
		return false
	}
	h.needs_redraw = true
	return true
}

@(private = "package")
a11y_action_activate :: proc(h: ^Host, id: dagda.Object_Id) -> bool {
	trace_assistive(h, "a11y_activate", id)
	defer trace_assistive_done(h)
	el, found := dagda.find(h.frame, id)
	if !found || !a11y_is_exposed_element(el) || .Activate not_in el.actions {
		trace_assistive_refused(h, "not_activatable")
		return false
	}
	local_action := Action_Dispatch{handler = h.app.handle, user_data = h.app.user_data, origin = .Local, host = h}
	local_handler: dagda.Action_Handler = h.app.handle != nil || h.app.on_dropdown != nil || h.app.on_color != nil || h.app.on_action != nil ? action_dispatch_trampoline : nil
	if dagda.invoke(h.frame, id, .Activate, local_handler, &local_action) != .Applied {
		trace_assistive_refused(h, "not_activatable")
		return false
	}
	if !host_rebuild_frame(h) {
		h.a11y.rebuild_failed = true
		return false
	}
	h.needs_redraw = true
	return true
}

// a11y_action_replace replaces committed bytes [start, end) of id through the app's
// on_commit, as typed input does, then rebuilds.
@(private = "package")
a11y_action_replace :: proc(h: ^Host, id: dagda.Object_Id, start: int, end: int, inserted: string) -> bool {
	trace_assistive(h, "a11y_text_replace", id)
	defer trace_assistive_done(h)
	if a11y_field_is_composing(h, id) {
		trace_assistive_refused(h, "composing")
		return false
	}
	if h.app.text_edit.on_commit == nil {
		trace_assistive_refused(h, "not_editable")
		return false
	}
	if !a11y_action_focus(h, id) {
		return false // a11y_action_focus recorded why
	}
	el, found := dagda.find(h.frame, id)
	if !found {
		trace_assistive_refused(h, "not_editable")
		return false
	}
	if !text_edit_is_multiline(h.app.text_edit, h.app.editable_text_targets, h.app.multiline_text_targets, id) && strings.contains_any(inserted, "\r\n") {
		trace_assistive_refused(h, "invalid_edit")
		return false
	}
	lo := dagda.clamp_grapheme_boundary(el.text, min(start, end))
	hi := dagda.clamp_grapheme_boundary(el.text, max(start, end))
	edit := dagda.replace_range(&h.text_edit.session, el.text, lo, hi, inserted)
	if edit.err != .None {
		trace_assistive_refused(h, "invalid_edit")
		dagda.edit_destroy(&h.text_edit.session, &edit)
		return false
	}
	if !edit.changed {
		dagda.set_caret(&h.text_edit.session, el.text, edit.caret, false)
		dagda.edit_destroy(&h.text_edit.session, &edit)
		h.needs_redraw = true
		return true
	}
	if !h.app.text_edit.on_commit(h.app.user_data, id, edit.text) {
		trace_assistive_refused(h, "rejected_by_app")
		dagda.edit_destroy(&h.text_edit.session, &edit)
		return false
	}
	if !host_rebuild_frame(h) {
		dagda.edit_destroy(&h.text_edit.session, &edit)
		h.a11y.rebuild_failed = true
		return false
	}
	text_edit_apply_committed(&h.text_edit, h.ime_window, &h.font, h.frame, h.app.text_edit, &edit, h.app.editable_text_targets, h.app.multiline_text_targets)
	h.needs_redraw = true
	return true
}

@(private = "package")
a11y_action_select :: proc(h: ^Host, id: dagda.Object_Id, start16: int, len16: int) -> bool {
	trace_assistive(h, "a11y_select", id)
	defer trace_assistive_done(h)
	if a11y_field_is_composing(h, id) {
		trace_assistive_refused(h, "composing")
		return false
	}
	if !a11y_action_focus(h, id) {
		return false // a11y_action_focus recorded why
	}
	el, found := dagda.find(h.frame, id)
	if !found || a11y_field_is_composing(h, id) {
		trace_assistive_refused(h, !found ? "not_focusable" : "composing")
		return false
	}
	lo, hi: int
	if host_is_masked_field(h, id) {
		lo = dagda.byte_offset_at_grapheme(el.text, start16)
		hi = dagda.byte_offset_at_grapheme(el.text, start16 + max(len16, 0))
	} else {
		lo, hi = a11y_utf16_range_to_grapheme_bytes(el.text, start16, len16)
	}
	dagda.set_caret(&h.text_edit.session, el.text, lo, false)
	dagda.set_caret(&h.text_edit.session, el.text, hi, true)
	h.text_edit.has_preferred_x = false
	text_edit_update_ime_area(&h.text_edit, h.ime_window, &h.font, h.frame, h.app.text_edit, h.app.editable_text_targets, h.app.multiline_text_targets)
	h.needs_redraw = true
	return true
}

// --- Queued requests ----------------------------------------------------------
//
// An adapter whose platform calls arrive outside the host loop (macOS) checks
// each request when it arrives, queues it, and applies it from a11y_poll with
// a11y_apply_request, which checks it again against the node as it is then.
// Every request either reaches a helper above (which traces it) or is
// recorded as refused: a trace never loses a request the platform made.

A11y_Request_Kind :: enum {
	Press,
	Focus,
	Set_Value,
	Set_Selection, // [start16, start16 + len16)
	Replace_Selection,
}

A11y_Request :: struct {
	kind:    A11y_Request_Kind,
	key:     A11y_Key,
	text:    string,
	start16: int,
	len16:   int,
}

a11y_node_enabled :: proc "contextless" (n: ^A11y_Model_Node) -> bool {
	return .Disabled not_in n.states
}

a11y_node_can_press :: proc "contextless" (n: ^A11y_Model_Node) -> bool {
	return n.can_activate && a11y_node_enabled(n)
}

a11y_node_can_focus :: proc "contextless" (n: ^A11y_Model_Node) -> bool {
	return (n.key.kind == .Element || n.key.kind == .Palette_Row || n.key.kind == .Text_Link) && .Focusable in n.states && a11y_node_enabled(n)
}

a11y_node_is_text :: proc "contextless" (n: ^A11y_Model_Node) -> bool {
	return n.key.kind == .Element && .Editable in n.states
}

a11y_node_can_edit :: proc "contextless" (n: ^A11y_Model_Node) -> bool {
	return a11y_node_is_text(n) && a11y_node_enabled(n)
}

// a11y_request_trace_kind is the trace kind of a request on a node of kind key.
a11y_request_trace_kind :: proc(kind: A11y_Request_Kind, key: A11y_Node_Kind) -> string {
	switch kind {
	case .Press:
		#partial switch key {
		case .Menu_Bar_Item:
			return "a11y_menu_open"
		case .Menu_Item:
			return "a11y_menu_activate"
		case .Palette_Row:
			return "a11y_palette_run"
		}
		return "a11y_activate"
	case .Focus:
		return "a11y_focus"
	case .Set_Value, .Replace_Selection:
		return "a11y_text_replace"
	case .Set_Selection:
		return "a11y_select"
	}
	return "a11y_activate"
}

// a11y_trace_refused records a request that is refused before it reaches a
// helper (by the platform adapter's own check, or because its node changed
// while it was queued): its input and its refusal, and nothing it would have
// caused. A menu title is recorded by menu_index (its key id is synthetic).
a11y_trace_refused :: proc(h: ^Host, kind: A11y_Request_Kind, key: A11y_Key, reason: string, menu_index := -1) {
	name := a11y_request_trace_kind(kind, key.kind)
	if key.kind == .Menu_Bar_Item {
		trace_assistive_menu(h, name, menu_index)
	} else {
		trace_assistive(h, name, key.id)
	}
	trace_assistive_refused(h, reason)
	trace_assistive_done(h)
}

// a11y_apply_palette_request applies a request on a palette node. A row is
// found by its uid as the palette is now: one filtered away since the
// request was queued is gone, and nothing else runs in its place.
@(private = "file")
a11y_apply_palette_request :: proc(h: ^Host, req: A11y_Request, n: ^A11y_Model_Node) {
	i := n.key.kind == .Palette_Row ? palette_row_by_uid(h, n.key.id) : -1
	if n.key.kind == .Palette_Row && i < 0 {
		a11y_trace_refused(h, req.kind, n.key, "gone")
		return
	}
	#partial switch req.kind {
	case .Press:
		if n.key.kind != .Palette_Row || !palette_choosable(h.cmd_palette.entries[i]) {
			a11y_trace_refused(h, req.kind, n.key, n.key.kind == .Palette_Row ? "disabled" : "not_activatable")
			return
		}
		trace_assistive(h, "a11y_palette_run", n.key.id)
		defer trace_assistive_done(h)
		if ran, rebuild := palette_run(h, i, .Local); ran && rebuild {
			_ = host_rebuild_frame(h)
		}
	case .Focus:
		// Focus on a row moves the highlight there; the field already has it.
		if n.key.kind == .Palette_Row {
			if !palette_choosable(h.cmd_palette.entries[i]) {
				a11y_trace_refused(h, req.kind, n.key, "not_focusable")
				return
			}
			trace_assistive(h, "a11y_focus", n.key.id)
			defer trace_assistive_done(h)
			h.cmd_palette.highlighted = i
			palette_scroll_to_highlight(h)
			h.needs_redraw = true
		} else if n.key.kind != .Palette_Field {
			a11y_trace_refused(h, req.kind, n.key, "not_focusable")
		}
	case:
		// The query is typed, not set: keyboard and IME own it.
		a11y_trace_refused(h, req.kind, n.key, "not_editable")
	}
}

// a11y_apply_request applies a queued request. n is the request's node as it
// is now, nil when it went away while the request was queued.
a11y_apply_request :: proc(h: ^Host, req: A11y_Request, n: ^A11y_Model_Node) {
	if n == nil {
		a11y_trace_refused(h, req.kind, req.key, "gone")
		return
	}
	// An open command palette (#246) is modal: only its own nodes answer,
	// known by kind, never by id.
	if palette_is_open(h) && !a11y_kind_is_palette(n.key.kind) {
		a11y_trace_refused(h, req.kind, n.key, "modal", n.menu_index)
		return
	}
	if a11y_kind_is_palette(n.key.kind) {
		a11y_apply_palette_request(h, req, n)
		return
	}
	switch req.kind {
	case .Press:
		if !a11y_node_can_press(n) || n.key.kind == .Menu {
			a11y_trace_refused(h, req.kind, n.key, a11y_node_enabled(n) ? "not_activatable" : "disabled", n.menu_index)
			return
		}
		#partial switch n.key.kind {
		case .Element:
			_ = a11y_action_activate(h, n.key.id)
		case .Text_Link:
			_ = a11y_action_activate_link(h, n.key.id)
		case .Menu_Bar_Item:
			_ = a11y_open_menu_bar(h, n.menu_index)
		case .Menu_Item:
			_ = a11y_activate_menu_item(h, n.key.id)
		}
	case .Focus:
		if !a11y_node_can_focus(n) {
			a11y_trace_refused(h, req.kind, n.key, "not_focusable")
			return
		}
		if n.key.kind == .Text_Link {
			_ = a11y_action_focus_link(h, n.key.id)
		} else {
			_ = a11y_action_focus(h, n.key.id)
		}
	case .Set_Value:
		el, found := dagda.find(h.frame, n.key.id)
		if !found || !a11y_node_can_edit(n) {
			a11y_trace_refused(h, req.kind, n.key, "not_editable")
			return
		}
		_ = a11y_action_replace(h, n.key.id, 0, len(el.text), req.text)
	case .Replace_Selection:
		if !a11y_node_can_edit(n) {
			a11y_trace_refused(h, req.kind, n.key, "not_editable")
			return
		}
		// One traced request: the focus it needs is part of the replace.
		trace_assistive(h, "a11y_text_replace", n.key.id)
		defer trace_assistive_done(h)
		if a11y_action_focus(h, n.key.id) {
			lo, hi := dagda.selection_bounds(&h.text_edit.session)
			_ = a11y_action_replace(h, n.key.id, lo, hi, req.text)
		}
	case .Set_Selection:
		if !a11y_node_can_edit(n) {
			a11y_trace_refused(h, req.kind, n.key, "not_editable")
			return
		}
		_ = a11y_action_select(h, n.key.id, req.start16, req.len16)
	}
}
