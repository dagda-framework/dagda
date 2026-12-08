package sdlhost

import "dagda:dagda"

// Text_Focus names an editable field and its directional selection: anchor is
// where the selection started and caret is the moving end, both UTF-8 byte
// offsets into the field's committed text. anchor == caret is a plain caret.
Text_Focus :: struct {
	id:     dagda.Object_Id,
	anchor: int,
	caret:  int,
}

// The host running on this thread, for the host-thread focus calls below.
@(private = "package", thread_local)
callback_host: ^Host

// saved_text_focus reports the text focus this window would restore. While a
// field is focused it is that live session (the committed-text selection,
// excluding any preedit). Otherwise it is the last field whose session ended,
// either because the field left the frame or because a click landed outside
// it, as long as no other field or button has taken keyboard focus since.
// ok is false when there is neither, or when called off the host thread.
//
// Call it on the host thread: from App.handle, on_key, a menu command, the
// view or canvas builder, or another host-thread callback. An app that swaps
// views typically reads it as it leaves the editing view and keeps it with its
// own document and selection identity.
saved_text_focus :: proc() -> (focus: Text_Focus, ok: bool) {
	h := callback_host
	if h == nil {
		return {}, false
	}
	te := &h.text_edit
	if te.focused {
		return {id = te.active_id, anchor = te.session.anchor, caret = te.session.caret}, true
	}
	if te.has_saved {
		return te.saved, true
	}
	return {}, false
}

// restore_text_focus is an explicit opt-in to put typing back into field id
// after a view swap, with its saved selection. The host never restores focus
// on its own: an element ID can come back meaning a different object, and
// only the app knows whether it does.
//
// Call it from App.handle (button, menu, keyboard, or driver activation),
// App.on_key, or the view or canvas builder. Anywhere else it returns false.
// It returns true when the request was queued: the window remembers a session
// for exactly this id (see saved_text_focus) and no field is focused now.
//
// The request belongs to the callback that made it. If that callback returns
// true, the frame rebuild it causes applies the request, before any later
// queued input is dispatched, so a key typed right after the swap lands in
// the field. If it returns false, the request is dropped when the callback
// returns, so no later, unrelated rebuild can apply it. A request made in the
// builder is applied by that same rebuild. Starting another App.handle or
// on_key callback before the rebuild also drops an earlier request.
//
// On that rebuild the request does nothing unless id is again an eligible
// editable target in the new frame, nothing has taken keyboard focus
// (a field, or a button through Tab) in the meantime, and no text session is
// live. Otherwise it focuses the field, starts text input, and restores the
// anchor and caret, each clamped to a grapheme boundary of the current text,
// so a selection made before the swap keeps its direction and text that
// changed meanwhile never gets a caret inside a grapheme or past the end.
// Composition is not restored: a preedit is cancelled when its field leaves
// the frame, as before.
restore_text_focus :: proc(id: dagda.Object_Id) -> bool {
	h := callback_host
	if h == nil || !h.focus_restore_scope {
		return false
	}
	te := &h.text_edit
	if te.focused || !te.has_saved || te.saved.id != id {
		return false
	}
	host_clear_pending_focus_requests(h)
	h.has_focus_restore = true
	h.focus_restore_id = id
	return true
}

// host_clear_pending_focus_requests drops every queued focus, restore,
// selection, and blur request so at most one is pending at a time and the
// most recent successful request always wins.
@(private = "package")
host_clear_pending_focus_requests :: proc(h: ^Host) {
	h.has_focus_restore = false
	h.has_focus_request = false
	h.focus_request_any = false
	h.focus_request_selection = false
	h.has_focus_blur = false
}

@(private = "package")
Focus_Restore_Scope :: struct {
	host:     ^Host,
	previous: bool,
}

// focus_restore_enter opens a callback scope in which restore_text_focus is
// accepted. A callback scope (fresh = true) starts with no request, so one
// left by an earlier callback can never ride on this callback's rebuild.
@(private = "package")
focus_restore_enter :: proc(fresh: bool) -> Focus_Restore_Scope {
	h := callback_host
	if h == nil {
		return {}
	}
	scope := Focus_Restore_Scope{host = h, previous = h.focus_restore_scope}
	h.focus_restore_scope = true
	if fresh {
		host_clear_pending_focus_requests(h)
	}
	return scope
}

// focus_restore_leave closes the scope; a callback that did not ask for a
// rebuild drops its request here.
@(private = "package")
focus_restore_leave :: proc(scope: Focus_Restore_Scope, rebuild: bool) {
	h := scope.host
	if h == nil {
		return
	}
	h.focus_restore_scope = scope.previous
	if !rebuild {
		host_clear_pending_focus_requests(h)
	}
}

// host_apply_focus_restore runs at the end of a frame rebuild, after focus and
// text-session reconciliation, and consumes any queued restore_text_focus.
@(private = "package")
host_apply_focus_restore :: proc(h: ^Host) {
	if !h.has_focus_restore {
		return
	}
	h.has_focus_restore = false
	id := h.focus_restore_id
	te := &h.text_edit
	if te.focused || h.focus.has_focus || !te.has_saved || te.saved.id != id {
		return
	}
	cfg := h.app.text_edit
	if !text_edit_is_target(cfg, h.app.editable_text_targets, id) {
		return
	}
	el, found := dagda.find(h.frame, id)
	if !found {
		return
	}
	saved := te.saved
	if !text_edit_focus_id(te, h.ime_window, &h.font, h.frame, cfg, id, h.app.editable_text_targets, h.app.multiline_text_targets) {
		return
	}
	te.session.anchor = dagda.clamp_grapheme_boundary(el.text, saved.anchor)
	te.session.caret = dagda.clamp_grapheme_boundary(el.text, saved.caret)
	text_edit_update_ime_area(te, h.ime_window, &h.font, h.frame, cfg, h.app.editable_text_targets, h.app.multiline_text_targets)
	h.needs_redraw = true
}

// request_text_focus asks the host to move editing focus to a live field
// (#251), for example the next placeholder after a scoped Ctrl+Enter
// action. Unlike restore_text_focus it needs no saved session for the
// target and it may move focus away from another field: the app, not the
// host, chose this target.
//
// Call it from the same host-thread callbacks as restore_text_focus
// (App.handle, App.on_action, App.on_key, a menu command, or the view or
// canvas builder). It returns true when the request was queued: id is an
// eligible editable target, no IME composition is active, and — for the
// request to apply — the callback's frame rebuild must follow, under the
// same drop-if-not-rebuilt lifetime as restore_text_focus.
//
// On that rebuild, if id is again an editable target present in the new
// frame, editing focus transfers to it directly (the session switches in
// place, native text input is not stopped or restarted, and the caret
// lands at the end of the target's text; request_text_selection chooses
// the selection instead, #290); a focused button loses
// keyboard focus. An active modal traps focus: a target outside the
// modal is refused. If the target vanished, focus stays where it was.
request_text_focus :: proc(id: dagda.Object_Id) -> bool {
	h := callback_host
	if h == nil || !h.focus_restore_scope {
		return false
	}
	te := &h.text_edit
	if dagda.is_composing(&te.session) {
		return false
	}
	if !text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, id) {
		return false
	}
	// Note: no modal check here. The trap is enforced at apply time, on
	// the rebuilt frame, so an action that opens a modal on this rebuild
	// is refused there while one that closes it can still move focus out.
	host_clear_pending_focus_requests(h)
	h.has_focus_request = true
	h.focus_request_id = id
	return true
}

// blur_text_focus asks the host to end text editing focus on the current
// rebuild (#289), for example when Escape in a canvas text box leaves text
// editing and selects the box as an object without removing the field from
// App.editable_text_targets.
//
// Call it from the same host-thread callbacks as request_text_focus
// (App.handle, App.on_action, App.on_key, a menu command, or the view or
// canvas builder). It returns true when a field is currently focused, no IME
// composition is active, and the blur was queued for the callback's rebuild;
// a callback that does not ask for a rebuild drops the request. On that
// rebuild, native text input stops and the field's caret/selection is saved
// for saved_text_focus / restore_text_focus as if the user clicked outside.
blur_text_focus :: proc() -> bool {
	h := callback_host
	if h == nil || !h.focus_restore_scope {
		return false
	}
	te := &h.text_edit
	if !te.focused || dagda.is_composing(&te.session) {
		return false
	}
	host_clear_pending_focus_requests(h)
	h.has_focus_blur = true
	return true
}

// host_apply_focus_request applies a queued request_text_focus at the
// end of a frame rebuild, beside host_apply_focus_restore.
@(private = "package")
host_apply_focus_request :: proc(h: ^Host) {
	if !h.has_focus_request {
		return
	}
	h.has_focus_request = false
	id := h.focus_request_id
	if h.focus_request_selection {
		h.focus_request_selection = false
		_ = host_apply_text_snapshot(h, h.focus_request_snapshot)
		return
	}
	if h.focus_request_any {
		h.focus_request_any = false
		_, _ = host_focus_apply(h, id)
		return
	}
	te := &h.text_edit
	if dagda.is_composing(&te.session) {
		return
	}
	if te.focused && te.active_id == id {
		return
	}
	cfg := h.app.text_edit
	if !text_edit_is_target(cfg, h.app.editable_text_targets, id) {
		return
	}
	if _, found := dagda.find(h.frame, id); !found {
		return
	}
	if !host_in_modal(h, id) {
		return // the modal that opened meanwhile keeps its trap
	}
	_ = focus_clear(&h.focus)
	// Transfer directly with text_edit_focus_id: while a field is focused
	// it switches the session in place, so native text input is neither
	// stopped nor restarted for the new field.
	if text_edit_focus_id(te, h.ime_window, &h.font, h.frame, cfg, id, h.app.editable_text_targets, h.app.multiline_text_targets) {
		h.needs_redraw = true
	}
}

// host_apply_focus_blur applies a queued blur_text_focus at the end of a frame
// rebuild, beside host_apply_focus_request.
@(private = "package")
host_apply_focus_blur :: proc(h: ^Host) {
	if !h.has_focus_blur {
		return
	}
	h.has_focus_blur = false
	te := &h.text_edit
	if !te.focused || dagda.is_composing(&te.session) {
		return
	}
	if text_edit_blur(te, h.ime_window) {
		h.needs_redraw = true
	}
}
