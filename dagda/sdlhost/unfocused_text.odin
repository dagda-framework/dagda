package sdlhost

// Typing with no field focused (#305, docs/type-to-edit.md): an app that
// sets App.on_unfocused_text hears text typed while no editable field has
// text focus, and can start editing with it, the way a spreadsheet cell or a
// selected slide shape starts editing on the first typed character.
//
// The app claims the text by moving text focus to a field inside the
// callback (request_text_focus, request_text_selection, request_focus or
// restore_text_focus) and returning true. The rebuild that follows applies
// the focus, and the host then delivers the same input to that field: typed
// text is inserted at the field's caret as ordinary typing (on_before_commit
// and on_commit see a .Typing edit), and an input method composition carries
// on as that field's preedit.

import "dagda:dagda"
import sdl "vendor:sdl3"

// Unfocused_Text is the text App.on_unfocused_text hears. text is borrowed
// for the callback only.
Unfocused_Text :: struct {
	// The committed text (composing = false), or the first preedit of an
	// input method composition that is starting (composing = true).
	text:      string,
	composing: bool,
}

// Unfocused_Text_Handler is App.on_unfocused_text. Return true to rebuild
// the frame; a claim (a text focus request made in the callback) applies on
// that rebuild only.
Unfocused_Text_Handler :: #type proc(user_data: rawptr, typed: Unfocused_Text) -> bool

@(private = "package")
Unfocused_Text_State :: struct {
	// The last non-modifier key-down was taken by a shortcut, a focused
	// button, a key binding or App.on_key, or carried Ctrl or Cmd: the text
	// it produces is not offered. Cleared by the next key-up.
	key_taken:    bool,
	// A composition started with no field focused and was not claimed: its
	// later preedits are not offered again; its commit is offered as text.
	ime_declined: bool,
	// The host started native text input for this window itself.
	input_on:     bool,
}

// unfocused_text_shortcut_mods reports whether a key-down carries modifiers
// that make it a shortcut rather than typing: Cmd or Super, Ctrl without Alt
// (Ctrl+Alt is AltGr on Windows), and outside macOS a plain Alt (menu and
// KeyTip access keys). Shift, AltGr and macOS Option type characters.
@(private = "package")
unfocused_text_shortcut_mods :: proc(mod: sdl.Keymod) -> bool {
	if (mod & sdl.KMOD_GUI) != {} {
		return true
	}
	ctrl := (mod & sdl.KMOD_CTRL) != {}
	alt := (mod & sdl.KMOD_ALT) != {}
	if ctrl && !alt {
		return true
	}
	when ODIN_OS != .Darwin {
		if alt && !ctrl && (mod & sdl.KMOD_MODE) == {} {
			return true
		}
	}
	return false
}

// host_unfocused_text_note_key records, after key dispatch, whether a
// key-down's text may be offered: free is true when no stage took the key.
@(private = "package")
host_unfocused_text_note_key :: proc(h: ^Host, ev: ^sdl.Event, free: bool) {
	if h.app.on_unfocused_text == nil {
		return
	}
	#partial switch ev.type {
	case .KEY_DOWN:
		h.unfocused_text.key_taken = !free || unfocused_text_shortcut_mods(ev.key.mod)
	case .KEY_UP, .WINDOW_FOCUS_LOST:
		h.unfocused_text.key_taken = false
	}
}

// host_unfocused_text_open reports whether typed text may reach
// App.on_unfocused_text now: the app opted in, no field has text focus, and
// no modal focus scope is open. Menus, popups, KeyTips and the command
// palette take text before this is asked.
@(private = "package")
host_unfocused_text_open :: proc(h: ^Host) -> bool {
	if h.app.on_unfocused_text == nil || h.text_edit.focused {
		return false
	}
	_, modal := dagda.focus_active_modal(h.frame)
	return !modal
}

// host_sync_unfocused_text_input keeps native text input running while
// typed text can be offered, so the first character and an input method
// composition arrive at all, and stops what it started when it no longer
// can. A field that takes focus takes the running input over. Zero work for
// apps that leave App.on_unfocused_text nil.
@(private = "package")
host_sync_unfocused_text_input :: proc(h: ^Host) {
	st := &h.unfocused_text
	if h.app.on_unfocused_text == nil && !st.input_on {
		return
	}
	if host_unfocused_text_open(h) {
		if h.ime_window != nil && !sdl.TextInputActive(h.ime_window) {
			_ = sdl.StartTextInput(h.ime_window)
		}
		st.input_on = true
		return
	}
	if h.text_edit.focused {
		st.ime_declined = false
	}
	if !st.input_on {
		return
	}
	st.input_on = false
	// A field now owns text input; a palette or popup started its own.
	if !h.text_edit.focused && !host_focus_overlay_open(h) && h.ime_window != nil {
		_ = sdl.StopTextInput(h.ime_window)
	}
}

// host_dispatch_unfocused_text offers TEXT_EDITING / TEXT_INPUT that arrived
// with no field focused to App.on_unfocused_text, and delivers it to the
// field the app focused in response. Returns false only if a rebuild failed.
@(private = "package")
host_dispatch_unfocused_text :: proc(h: ^Host, ev: ^sdl.Event) -> bool {
	st := &h.unfocused_text
	if !host_unfocused_text_open(h) {
		st.ime_declined = false
		return true
	}
	typed: Unfocused_Text
	#partial switch ev.type {
	case .TEXT_EDITING:
		preedit := ev.edit.text != nil ? string(ev.edit.text) : ""
		if len(preedit) == 0 {
			st.ime_declined = false // the composition ended without text
			return true
		}
		if st.ime_declined {
			return true
		}
		if st.key_taken {
			st.ime_declined = true
			return true
		}
		typed = {text = preedit, composing = true}
	case .TEXT_INPUT:
		from_ime := st.ime_declined
		st.ime_declined = false
		text := ev.text.text != nil ? string(ev.text.text) : ""
		if len(text) == 0 || (st.key_taken && !from_ime) {
			return true
		}
		typed = {text = text}
	case:
		return true
	}

	prev_focused := dispatch_focused_button
	dispatch_focused_button = host_focused_button(h)
	scope := focus_restore_enter(true)
	rebuild := h.app.on_unfocused_text(h.app.user_data, typed)
	dispatch_focused_button = prev_focused
	focus_restore_leave(scope, rebuild)
	if rebuild && !host_rebuild_frame(h) {
		return false
	}
	if h.text_edit.focused {
		// Claimed: the same event now reaches the field the app focused.
		return host_dispatch_text_event(h, ev)
	}
	if typed.composing {
		st.ime_declined = true
	}
	return true
}
