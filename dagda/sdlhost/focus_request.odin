package sdlhost

// Keyboard focus on request (#284): request_focus for the app and the driver
// op {"op":"focus-set"}. Both reuse the Tab routing in focus_scope.odin: an
// element must be a Tab target (an enabled button with .Activate, or an
// editable field) inside the active modal, and a scope resolves to the
// member Tab or the scope's memory would focus. docs/focus-scopes.md is the
// guide.

import "core:fmt"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/driver"

// Why a focus request was refused, for the driver's reply.
@(private = "package")
Focus_Request_Result :: enum {
	Ok,
	Not_Found,     // not in the frame (hidden), or a scope with no live member
	Not_Focusable, // passive, or host chrome
	Disabled,      // a disabled button
	Modal,         // outside the open modal
	Composing,     // an IME composition is active
	Popup,         // a menu, popup, command palette, KeyTips or file dialog is open
	Empty_Scope,   // a live scope with nothing that can take focus
}

@(private = "file")
focus_request_result_name := [Focus_Request_Result]string {
	.Ok            = "ok",
	.Not_Found     = "not_found",
	.Not_Focusable = "not_focusable",
	.Disabled      = "disabled",
	.Modal         = "modal",
	.Composing     = "composing",
	.Popup         = "popup",
	.Empty_Scope   = "empty_scope",
}

// host_focus_overlay_open reports whether host chrome that owns the keyboard
// is open: a menu (bar, context or spelling), a control popup, the command
// palette, KeyTips, or a file dialog.
@(private = "package")
host_focus_overlay_open :: proc(h: ^Host) -> bool {
	return menu_is_open(&h.menu) || h.popup.kind != .None || palette_is_open(h) || h.keytips.active ||
		h.file_dialog.pending || h.file_dialog.native_open
}

// host_focus_request_target resolves id to the element that would take
// keyboard focus, in the current frame:
//
// - an element: itself, if it is a Tab target inside the active modal;
// - a live focus scope: the focused element if it is already inside, else
//   the member the scope last had, else its initial member, else its first
//   Tab stop (for a Toolbar the stop Tab would land on), else its first
//   focusable member in declaration order.
@(private = "package")
host_focus_request_target :: proc(h: ^Host, id: dagda.Object_Id) -> (target: dagda.Object_Id, result: Focus_Request_Result) {
	if dagda.is_composing(&h.text_edit.session) {
		return 0, .Composing
	}
	if host_focus_overlay_open(h) {
		return 0, .Popup
	}
	if scope, is_scope := dagda.focus_scope_of(h.frame, id); is_scope {
		if !host_in_modal(h, id) {
			return 0, .Modal
		}
		usable :: proc(h: ^Host, scope: dagda.Object_Id, id: dagda.Object_Id) -> bool {
			el, found := dagda.find(h.frame, id)
			return found && !el.window_overlay && is_tab_target(el, h.app.text_edit, h.app.editable_text_targets) &&
				dagda.focus_scope_contains(h.frame, scope, id) && host_in_modal(h, id)
		}
		if cur, ok := host_focused_id(h); ok && usable(h, id, cur) {
			return cur, .Ok
		}
		for m in h.toolbar_memory {
			if m.scope == id && usable(h, id, m.member) {
				return m.member, .Ok
			}
		}
		if scope.has_initial && usable(h, id, scope.initial) {
			return scope.initial, .Ok
		}
		stops := make([dynamic]dagda.Object_Id, 0, 32, context.temp_allocator)
		if host_tab_stops(h, &stops) {
			for s in stops {
				if usable(h, id, s) {
					return s, .Ok
				}
			}
		}
		for el in h.frame.elements {
			if usable(h, id, el.info.id) {
				return el.info.id, .Ok
			}
		}
		return 0, .Empty_Scope
	}
	el, found := dagda.find(h.frame, id)
	if !found {
		if link, is_link := dagda.text_link_find_action(h.frame, id); is_link {
			if parent, has_parent := dagda.find(h.frame, link.id); !has_parent || parent.disabled {
				return 0, .Disabled
			}
			if !host_in_modal(h, link.id) {
				return 0, .Modal
			}
			return id, .Ok
		}
		return 0, .Not_Found
	}
	switch {
	case el.window_overlay:
		return 0, .Not_Focusable
	case el.disabled:
		return 0, .Disabled
	case el.focus == .Child || !(is_focusable(el) || text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, id)):
		return 0, .Not_Focusable
	case !host_in_modal(h, id):
		return 0, .Modal
	}
	return id, .Ok
}

// host_focus_apply gives keyboard focus to the element id resolves to, as a
// Tab move would. changed is false when it already had focus.
@(private = "package")
host_focus_apply :: proc(h: ^Host, id: dagda.Object_Id) -> (result: Focus_Request_Result, changed: bool) {
	target, res := host_focus_request_target(h, id)
	if res != .Ok {
		return res, false
	}
	if cur, ok := host_focused_id(h); ok && cur == target {
		return .Ok, false
	}
	changed = host_set_keyboard_focus(h, target)
	if changed {
		h.needs_redraw = true
	}
	return .Ok, changed
}

// request_focus asks the host to give keyboard focus to a focusable element
// (a button, toggle, list row or editable field) or to a focus scope by ID
// (#284): the building block for region shortcuts such as F6 / Shift+F6. A
// scope focuses the member it last had (a Toolbar: the member Tab would
// land on), else its initial member, else its first Tab stop; if focus is
// already inside the scope it stays where it is.
//
// Call it from the same host-thread callbacks as request_text_focus
// (App.handle, App.on_action, App.on_key, a menu command, a timer callback,
// or a builder). It
// returns false, and nothing changes, when id is not in the frame (hidden),
// not focusable, a disabled button, outside an open modal, or a scope with
// nothing to focus; and while an IME composition is active or a menu, popup,
// command palette, KeyTips or file dialog is open. Otherwise the request is
// queued and applies on the rebuild that follows the callback (a callback
// that asks for no rebuild drops it), after the same checks against the new
// frame. The last request_focus or request_text_focus of a callback wins.
//
// From a builder, the new frame does not exist yet, so only the composition
// and open-menu refusals are immediate: the request is accepted and applies
// at the end of that same rebuild if the new frame allows it, which focuses
// an element that first appears in this build (including the first build).
//
// The move is a Tab move: a button gets the focus ring, a field its caret
// (at the end of its text) and text input, App.on_focus_change hears what
// focus left and entered, and a Toolbar remembers the member.
request_focus :: proc(id: dagda.Object_Id) -> bool {
	h := callback_host
	if h == nil || !h.focus_restore_scope {
		return false
	}
	if dispatch_in_builder {
		// A builder runs before its frame exists: h.frame is still the
		// previous frame (empty on the first build), so the element may not
		// be in it yet. Only the checks that do not depend on the frame run
		// here; the rest run against the new frame when the request is
		// applied at the end of this rebuild.
		if dagda.is_composing(&h.text_edit.session) || host_focus_overlay_open(h) {
			return false
		}
	} else if _, res := host_focus_request_target(h, id); res != .Ok {
		return false
	}
	host_clear_pending_focus_requests(h)
	h.has_focus_request = true
	h.focus_request_id = id
	h.focus_request_any = true
	return true
}

// host_focus_set_op answers the driver op {"op":"focus-set","id":N}
// (.Mutate): the same rules as request_focus, applied at once.
//
//   {"ok":true,"id":N,"focused":T,"changed":true}
//   {"ok":false,"error":"Focus_Refused","reason":"disabled"}
//
// reason is not_found, not_focusable, disabled, modal, composing, popup or
// empty_scope. On success the host rebuilds and App.on_focus_change runs
// before the reply is read back by a following {"op":"focus"}.
@(private = "package")
host_focus_set_op :: proc(ctx: rawptr, frame: dagda.Frame, req: driver.Request) -> (reply: string, applied: bool) {
	h := (^Host)(ctx)
	raw_id, found_id, ok_id := driver.extract_top_level_u64(req.line, "id")
	if !found_id || !ok_id {
		return driver.reply_error("Malformed_Request"), false
	}
	id := dagda.Object_Id(raw_id)
	res, changed := host_focus_apply(h, id)
	b: strings.Builder
	strings.builder_init(&b)
	if res != .Ok {
		strings.write_string(&b, `{"ok":false,"error":"Focus_Refused","reason":`)
		driver.write_json_string(&b, focus_request_result_name[res])
		strings.write_byte(&b, '}')
		return strings.to_string(b), false
	}
	target, _ := host_focused_id(h)
	fmt.sbprintf(&b, `{{"ok":true,"id":%d,"focused":%d,"changed":%v}}`, u64(id), u64(target), changed)
	return strings.to_string(b), changed
}
