package sdlhost

import "dagda:dagda"
import sdl "vendor:sdl3"

// Text_Command identifies a standard clipboard or selection edit command to
// execute on the currently focused editable text field (typically from an Edit
// menu item or toolbar button).
Text_Command :: enum {
	Cut,
	Copy,
	Paste,
	Select_All,
}

// Text_Command_State summarizes whether a focused editable text field is
// available for Text_Command execution and which commands are currently
// applicable, so an application can enable or disable Edit menu items and
// toolbar buttons. Outside a host-thread callback (or when no editable field
// is focused), all booleans are false.
Text_Command_State :: struct {
	has_field:     bool,            // an editable field is focused and present in the current frame
	field_id:      dagda.Object_Id, // valid when has_field is true (Object_Id(0) is valid)
	has_selection: bool,            // focused field has a non-empty selection
	has_text:      bool,            // focused field has non-empty committed text
	has_clipboard: bool,            // clipboard currently holds non-empty text
	composing:     bool,            // focused field has an active IME preedit
	masked:        bool,            // focused field is masked (#347): Copy and Cut are disabled
}

@(private = "package", thread_local)
dispatch_in_builder: bool

@(private = "file")
clipboard_has_text :: proc(cb: Clipboard) -> bool {
	if cb.get != nil {
		if text, ok := cb.get(cb.ctx, context.temp_allocator); ok {
			return len(text) > 0
		}
		return false
	}
	return sdl.HasClipboardText()
}

@(private = "package")
host_text_command_state :: proc(h: ^Host) -> Text_Command_State {
	if h == nil {
		return {}
	}
	if !h.text_edit.focused {
		if h.label_sel.active {
			has_txt := false
			if el, found := dagda.find(h.frame, h.label_sel.focus.id); found {
				has_txt = len(el.text) > 0
			}
			return {
				field_id      = h.label_sel.focus.id,
				has_selection = label_sel_has_selection(h),
				has_text      = has_txt,
			}
		}
		return {}
	}
	if !text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, h.text_edit.active_id) {
		return {}
	}
	has_sel := false
	has_txt := false
	if el, found := dagda.find(h.frame, h.text_edit.active_id); found {
		start, end := dagda.selection_bounds(&h.text_edit.session)
		start = clamp(start, 0, len(el.text))
		end = clamp(end, start, len(el.text))
		has_sel = start < end
		has_txt = len(el.text) > 0
	} else if len(h.frame.elements) == 0 {
		// Inside App.view / App.canvas during host_rebuild_frame (between
		// frame_destroy and resolving the new frame). Use the live session
		// and the pre-rebuild non-empty snapshot without touching freed text.
		has_sel = dagda.has_selection(&h.text_edit.session)
		has_txt = h.text_edit_had_text || has_sel || h.text_edit.session.caret > 0
	} else {
		return {}
	}
	return {
		has_field     = true,
		field_id      = h.text_edit.active_id,
		has_selection = has_sel,
		has_text      = has_txt,
		has_clipboard = clipboard_has_text(h.clipboard),
		composing     = dagda.is_composing(&h.text_edit.session),
		masked        = host_is_masked_field(h, h.text_edit.active_id),
	}
}

// current_text_command_state queries the focused editable field and clipboard
// state of the host window currently dispatching a host-thread callback on
// this thread. Permitted call sites: App.view, App.canvas, App.handle,
// App.on_key, and App.on_text_selection. Read-only; returns the zero value
// outside host callbacks or on other threads.
current_text_command_state :: proc() -> Text_Command_State {
	return host_text_command_state(dispatch_host)
}

@(private = "package")
host_clear_pending_text_cmd_edit :: proc(h: ^Host) {
	if h != nil && h.has_pending_text_cmd_edit {
		dagda.edit_destroy(&h.text_edit.session, &h.pending_text_cmd_edit)
		h.has_pending_text_cmd_edit = false
	}
}

@(private = "package")
host_invoke_text_command :: proc(h: ^Host, cmd: Text_Command) -> bool {
	if h == nil || dispatch_in_builder {
		return false
	}
	if !h.text_edit.focused {
		if !h.label_sel.active {
			return false
		}
		#partial switch cmd {
		case .Copy:
			if label_sel_has_selection(h) {
				_ = label_sel_copy_to_clipboard(h)
				return true
			}
			return false
		case .Select_All:
			if el, found := dagda.find(h.frame, h.label_sel.focus.id); found && dagda.text_selectable(h.frame, el.info.id) {
				h.label_sel.anchor = {id = el.info.id, offset = 0}
				h.label_sel.focus = {id = el.info.id, offset = len(el.text)}
				h.label_sel.granularity = .Char
				h.label_sel.has_pref_x = false
				h.needs_redraw = true
				return true
			}
			return false
		}
		return false
	}
	_, found := dagda.find(h.frame, h.text_edit.active_id)
	if !found || !text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, h.text_edit.active_id) {
		return false
	}

	ev: sdl.Event
	ev.type = .KEY_DOWN
	when ODIN_OS == .Darwin {
		ev.key.mod = sdl.KMOD_LGUI
	} else {
		ev.key.mod = sdl.KMOD_LCTRL
	}
	switch cmd {
	case .Cut:        ev.key.key = sdl.K_X
	case .Copy:       ev.key.key = sdl.K_C
	case .Paste:      ev.key.key = sdl.K_V
	case .Select_All: ev.key.key = sdl.K_A
	}

	h.text_edit.logical_arrows = h.app.text_caret_movement == .Logical
	tres := text_edit_handle_event(
		&h.text_edit,
		h.ime_window,
		&h.font,
		h.frame,
		h.app.text_edit,
		h.app.user_data,
		&ev,
		h.app.editable_text_targets,
		h.clipboard,
		h.app.multiline_text_targets,
		h.app.on_text_redo,
		h.app.tab_text_targets,
		h.app.on_text_before_commit,
	)
	if tres.needs_redraw {
		h.needs_redraw = true
	}
	if tres.needs_rebuild {
		host_clear_pending_text_cmd_edit(h)
		if tres.has_pending_edit {
			h.pending_text_cmd_edit = tres.pending_edit
			h.has_pending_text_cmd_edit = true
		}
		h.text_cmd_needs_rebuild = true
		h.needs_redraw = true
	}
	return tres.consumed
}

// invoke_text_command executes Cut, Copy, Paste, or Select_All on the focused
// editable field of the active host window on this thread, using the same
// rules as the keyboard shortcuts (App.on_text_before_commit, multiline newline
// normalization, clipboard, and IME composition precedence).
//
// Permitted call sites: host-thread action and key callbacks (App.handle,
// App.on_key). Not permitted inside App.view or App.canvas builders (returns
// false without mutating or rebuilding). Any committed Cut/Paste edit and its
// caret update are applied at the single normal rebuild following the callback.
//
// Returns true when a focused editable field owns the command (including while
// composing or when the command is a no-op such as Copy without a selection).
// Returns false when no editable field is focused, inside a builder, or
// outside a host callback, allowing the application to run its own fallback
// command (for example, copying a selected canvas shape).
invoke_text_command :: proc(cmd: Text_Command) -> bool {
	return host_invoke_text_command(dispatch_host, cmd)
}
