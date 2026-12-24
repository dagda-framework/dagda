package sdlhost

import "dagda:dagda"
import sdl "vendor:sdl3"

// Focus_State tracks keyboard focus by stable element ID with an explicit
// has_focus flag (since Object_Id(0) is valid) plus any armed Space press.
Focus_State :: struct {
	has_focus:         bool,
	focused_id:        dagda.Object_Id,
	has_space_pending: bool,
	space_pending_id:  dagda.Object_Id,
	// The button that had keyboard focus until it was disabled (#243). Focus
	// leaves it; the next Tab or Shift+Tab continues from its place instead of
	// starting over. Any later focus change forgets it.
	has_anchor: bool,
	anchor_id:  dagda.Object_Id,
	// The composite that owns the focused Composite_Part (for example a table
	// cell control). If the part leaves the frame, such as a virtualised row
	// scrolling away, focus returns to its owner instead of being lost.
	has_part_owner: bool,
	part_id:        dagda.Object_Id,
	part_owner_id:  dagda.Object_Id,
	// ring_hidden is set by a pointer press and cleared by the next key
	// press: focus still moves on click (so arrow keys work in a tab strip
	// or list), but the ring shows only for keyboard navigation, like the
	// web's :focus-visible.
	ring_hidden: bool,
}

// focus_ring_visible reports whether element id paints the keyboard focus ring.
focus_ring_visible :: proc(f: ^Focus_State, id: dagda.Object_Id) -> bool {
	return f.has_focus && f.focused_id == id && !f.ring_hidden
}

// Focused_Button identifies the keyboard-focused focusable element (such as a
// canvas or flow button) during an App.on_key callback. An explicit focused
// flag is used because Object_Id(0) is a valid element ID.
Focused_Button :: struct {
	focused: bool,
	id:      dagda.Object_Id,
}

@(private = "package", thread_local)
dispatch_focused_button: Focused_Button

// current_focused_button reports the keyboard-focused button of the host
// window currently executing App.on_key on this thread, or
// Focused_Button{focused = false, id = 0} outside that callback (including
// during subsequent frame rebuilds, action handlers, or on other threads),
// when no button has focus, or when an editable field has focus.
current_focused_button :: proc() -> Focused_Button {
	return dispatch_focused_button
}

@(private = "package")
host_focused_button :: proc(h: ^Host) -> Focused_Button {
	if h == nil || h.text_edit.focused || !h.focus.has_focus {
		return {}
	}
	if el, found := dagda.find(h.frame, h.focus.focused_id); found && is_focusable(el) {
		return {focused = true, id = h.focus.focused_id}
	}
	return {}
}

is_focusable :: proc(el: dagda.Resolved_Element) -> bool {
	return !el.disabled && (el.focus == .Composite || (el.focus != .Child && .Activate in el.actions))
}

is_focusable_id :: proc(frame: dagda.Frame, id: dagda.Object_Id) -> bool {
	if el, found := dagda.find(frame, id); found {
		return is_focusable(el)
	}
	if link, is_link := dagda.text_link_find_action(frame, id); is_link {
		parent, has_parent := dagda.find(frame, link.id)
		return has_parent && !parent.disabled
	}
	return false
}

is_tab_target :: proc(el: dagda.Resolved_Element, cfg: Editable_Text_Config, targets: []dagda.Object_Id) -> bool {
	return el.focus != .Child && el.focus != .Composite_Part && (is_focusable(el) || text_edit_is_target(cfg, targets, el.info.id))
}

focus_cancel_pending_space :: proc(f: ^Focus_State) -> bool {
	if !f.has_space_pending {
		return false
	}
	f.has_space_pending = false
	f.space_pending_id = 0
	return true
}

focus_clear :: proc(f: ^Focus_State) -> bool {
	changed := f.has_focus || f.has_space_pending
	f.has_focus = false
	f.focused_id = 0
	f.has_anchor = false
	f.anchor_id = 0
	f.has_space_pending = false
	f.space_pending_id = 0
	f.has_part_owner = false
	f.part_id = 0
	f.part_owner_id = 0
	return changed
}

// focus_reconcile preserves focus after a frame rebuild if the focused element
// still exists and advertises .Activate; otherwise clears it, remembering a
// button that was disabled as the Tab anchor. It also cancels any pending
// Space press if the armed target disappeared or lost focus.
focus_reconcile :: proc(f: ^Focus_State, frame: dagda.Frame) -> (changed: bool) {
	if f.has_focus {
		f.has_anchor = false
		f.anchor_id = 0
		el, found := dagda.find(frame, f.focused_id)
		link_focusable := false
		if link, is_link := dagda.text_link_find_action(frame, f.focused_id); is_link {
			parent, has_parent := dagda.find(frame, link.id)
			link_focusable = has_parent && !parent.disabled
		}
		if !link_focusable && !found && f.has_part_owner && f.part_id == f.focused_id {
			if owner, owner_found := dagda.find(frame, f.part_owner_id); owner_found && is_focusable(owner) {
				f.focused_id = f.part_owner_id
				f.has_part_owner = false
				el, found = owner, true
				changed = true
			}
		}
		if !link_focusable && (!found || !is_focusable(el)) {
			if found && el.disabled {
				f.has_anchor = true
				f.anchor_id = f.focused_id
			}
			f.has_focus = false
			f.focused_id = 0
			changed = true
		}
	}
	f.has_part_owner = false
	if f.has_focus {
		if el, found := dagda.find(frame, f.focused_id); found && el.focus == .Composite_Part {
			f.has_part_owner = true
			f.part_id = f.focused_id
			f.part_owner_id = el.focus_owner
		}
	}
	if f.has_space_pending {
		el, found := dagda.find(frame, f.space_pending_id)
		if !found || !is_focusable(el) || !f.has_focus || f.focused_id != f.space_pending_id {
			f.has_space_pending = false
			f.space_pending_id = 0
			changed = true
		}
	}
	return changed
}

// focus_step moves focus forward (backward == false) or backward (backward == true)
// through elements that advertise .Activate in declaration order, wrapping at
// either end. From no focus, forward selects the first eligible element and
// backward selects the last. Moving focus cancels any pending Space.
focus_step :: proc(f: ^Focus_State, frame: dagda.Frame, backward: bool) -> (changed: bool) {
	first_idx := -1
	last_idx := -1
	cur_idx := -1
	current := f.focused_id
	if f.has_focus {
		if el, ok := dagda.find(frame, current); ok && el.focus == .Composite_Part { current = el.focus_owner }
	}
	for el, i in frame.elements {
		if !f.has_focus && f.has_anchor && el.info.id == f.anchor_id {
			cur_idx = i // step from a disabled button's place (#243)
		}
		if !is_tab_target(el, {}, nil) {
			continue
		}
		if first_idx < 0 {
			first_idx = i
		}
		last_idx = i
		if f.has_focus && el.info.id == current {
			cur_idx = i
		}
	}

	if first_idx < 0 {
		return focus_clear(f)
	}

	next_idx := first_idx
	if cur_idx < 0 {
		next_idx = backward ? last_idx : first_idx
	} else if !backward {
		next_idx = first_idx
		for i := cur_idx + 1; i < len(frame.elements); i += 1 {
			if is_tab_target(frame.elements[i], {}, nil) {
				next_idx = i
				break
			}
		}
	} else {
		next_idx = last_idx
		for i := cur_idx - 1; i >= 0; i -= 1 {
			if is_tab_target(frame.elements[i], {}, nil) {
				next_idx = i
				break
			}
		}
	}

	next_id := frame.elements[next_idx].info.id
	space_cancelled := focus_cancel_pending_space(f)
	f.has_anchor = false
	f.anchor_id = 0
	if !f.has_focus || f.focused_id != next_id {
		f.has_focus = true
		f.focused_id = next_id
		return true
	}
	return space_cancelled
}

// focus_handle_event handles Tab, Shift+Tab, Enter, Space, and WINDOW_FOCUS_LOST.
// Keyboard activation routes through dagda.invoke to the application handler.
focus_handle_event :: proc(
	f: ^Focus_State,
	frame: dagda.Frame,
	ev: ^sdl.Event,
	handler: dagda.Action_Handler,
	user_data: rawptr,
) -> (applied: bool, needs_redraw: bool) {
	#partial switch ev.type {
	case .KEY_DOWN:
		key := ev.key.key
		mod := ev.key.mod
		shift := (mod & sdl.KMOD_SHIFT) != {}
		other_mods := (mod & (sdl.KMOD_CTRL | sdl.KMOD_ALT | sdl.KMOD_GUI)) != {}

		if key == sdl.K_TAB && !other_mods {
			if focus_step(f, frame, shift) {
				needs_redraw = true
			}
			return false, needs_redraw
		}

		if key == sdl.K_RETURN || key == sdl.K_KP_ENTER {
			if ev.key.repeat || !f.has_focus {
				return false, false
			}
			_ = focus_cancel_pending_space(f)
			if dagda.invoke(frame, f.focused_id, .Activate, handler, user_data) == .Applied {
				return true, true
			}
			return false, false
		}

		if key == sdl.K_SPACE {
			if ev.key.repeat || !f.has_focus {
				return false, false
			}
			el, found := dagda.find(frame, f.focused_id)
			if found && .Activate in el.actions {
				f.has_space_pending = true
				f.space_pending_id = f.focused_id
				return false, true
			}
			return false, false
		}

	case .KEY_UP:
		if ev.key.key == sdl.K_SPACE && f.has_space_pending {
			target := f.space_pending_id
			f.has_space_pending = false
			f.space_pending_id = 0
			if f.has_focus && f.focused_id == target {
				if dagda.invoke(frame, target, .Activate, handler, user_data) == .Applied {
					return true, true
				}
			}
			return false, true
		}

	case .WINDOW_FOCUS_LOST:
		if focus_cancel_pending_space(f) {
			return false, true
		}
	}
	return false, false
}

// During on_key, activate an enabled part of the focused composite through the usual local handler.
activate_composite_part :: proc(id: dagda.Object_Id) -> bool {
	h := callback_host
	focus := current_focused_button()
	if h == nil || !focus.focused { return false }
	el, found := dagda.find(h.frame, id)
	if !found || el.focus != .Composite_Part || el.focus_owner != focus.id { return false }
	action := Action_Dispatch{handler = h.app.handle, user_data = h.app.user_data, origin = .Local, host = h}
	return dagda.invoke(h.frame, id, .Activate, action_dispatch_trampoline, &action) == .Applied
}
