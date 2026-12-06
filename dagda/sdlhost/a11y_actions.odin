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
	el, found := dagda.find(h.frame, id)
	if !found || !a11y_is_exposed_element(el) {
		return false
	}
	if text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, id) {
		_ = focus_clear(&h.focus)
		if !h.text_edit.focused || h.text_edit.active_id != id {
			if !text_edit_focus_id(&h.text_edit, h.ime_window, &h.font, h.frame, h.app.text_edit, id, h.app.editable_text_targets, h.app.multiline_text_targets) {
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
	return false
}

@(private = "package")
a11y_action_activate :: proc(h: ^Host, id: dagda.Object_Id) -> bool {
	el, found := dagda.find(h.frame, id)
	if !found || !a11y_is_exposed_element(el) || .Activate not_in el.actions {
		return false
	}
	local_action := Action_Dispatch{handler = h.app.handle, user_data = h.app.user_data, origin = .Local}
	local_handler: dagda.Action_Handler = h.app.handle != nil || h.app.on_dropdown != nil || h.app.on_color != nil ? action_dispatch_trampoline : nil
	if dagda.invoke(h.frame, id, .Activate, local_handler, &local_action) != .Applied {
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
	if h.app.text_edit.on_commit == nil || a11y_field_is_composing(h, id) || !a11y_action_focus(h, id) {
		return false
	}
	el, found := dagda.find(h.frame, id)
	if !found {
		return false
	}
	if !text_edit_is_multiline(h.app.text_edit, h.app.editable_text_targets, h.app.multiline_text_targets, id) && strings.contains_any(inserted, "\r\n") {
		return false
	}
	lo := dagda.clamp_grapheme_boundary(el.text, min(start, end))
	hi := dagda.clamp_grapheme_boundary(el.text, max(start, end))
	edit := dagda.replace_range(&h.text_edit.session, el.text, lo, hi, inserted)
	if edit.err != .None {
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
	if a11y_field_is_composing(h, id) || !a11y_action_focus(h, id) {
		return false
	}
	el, found := dagda.find(h.frame, id)
	if !found || dagda.is_composing(&h.text_edit.session) {
		return false
	}
	lo, hi := a11y_utf16_range_to_grapheme_bytes(el.text, start16, len16)
	dagda.set_caret(&h.text_edit.session, el.text, lo, false)
	dagda.set_caret(&h.text_edit.session, el.text, hi, true)
	h.text_edit.has_preferred_x = false
	text_edit_update_ime_area(&h.text_edit, h.ime_window, &h.font, h.frame, h.app.text_edit, h.app.editable_text_targets, h.app.multiline_text_targets)
	h.needs_redraw = true
	return true
}
