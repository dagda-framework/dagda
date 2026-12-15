package sdlhost

import "core:encoding/json"
import "core:strings"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Masked password fields (#347): resolution, bullet-buffer helpers, SDL text
// input properties, macOS secure input synchronization, and trace redaction
// helpers.

@(private = "package")
Secure_Input_Mode :: enum u8 {
	Normal,
	Password_Hidden,
	Password_Visible,
}

// host_resolve_masked_fields rebuilds h.frame.masked_fields from
// App.masked_fields: the first entry for each .Label element in this frame.
// Fast-paths with zero work when App.masked_fields is empty. Fails closed
// (returns false) on allocation failure so a secret field is never rendered
// or exposed as plain text.
@(private = "package")
host_resolve_masked_fields :: proc(h: ^Host) -> bool {
	clear(&h.masked_fields)
	h.frame.masked_fields = nil
	if len(h.app.masked_fields) == 0 {
		return true
	}
	outer: for entry in h.app.masked_fields {
		for seen in h.masked_fields {
			if seen.id == entry.id {
				continue outer
			}
		}
		el, found := dagda.find(h.frame, entry.id)
		if !found || el.kind != .Label {
			continue
		}
		prev := len(h.masked_fields)
		if _, err := append(&h.masked_fields, entry); err != nil || len(h.masked_fields) != prev + 1 {
			clear(&h.masked_fields)
			return false
		}
	}
	h.frame.masked_fields = h.masked_fields[:]
	return true
}

// host_is_masked_field reports whether id is masked in the current frame (or
// declared in App.masked_fields when called mid-rebuild before resolution).
@(private = "package")
host_is_masked_field :: proc "contextless" (h: ^Host, id: dagda.Object_Id) -> bool {
	if h == nil {
		return false
	}
	if len(h.frame.masked_fields) > 0 && dagda.is_masked_field(h.frame, id) {
		return true
	}
	if len(h.app.masked_fields) > 0 {
		_, ok := dagda.masked_field_lookup(h.app.masked_fields, id)
		return ok
	}
	return false
}

// host_is_masked_hidden reports whether id is masked and currently hidden.
@(private = "package")
host_is_masked_hidden :: proc "contextless" (h: ^Host, id: dagda.Object_Id) -> bool {
	if h == nil {
		return false
	}
	if e, ok := dagda.masked_field_of(h.frame, id); ok {
		return !e.revealed
	}
	return false
}

// masked_display_buf formats one MASK_BULLET per grapheme cluster of s into
// stack_buf when it fits, avoiding heap allocation for typical passwords, or
// allocates on the heap when longer. Caller deletes out when owned is true.
@(private = "package")
masked_display_buf :: proc(s: string, stack_buf: []u8) -> (out: string, owned: bool) {
	n := dagda.grapheme_count(s)
	if n == 0 {
		return "", false
	}
	blen := len(dagda.MASK_BULLET)
	total := n * blen
	if total <= len(stack_buf) {
		for i := 0; i < total; i += blen {
			copy(stack_buf[i:i + blen], dagda.MASK_BULLET)
		}
		return string(stack_buf[:total]), false
	}
	alloc_s, ok := dagda.masked_bullets(n)
	if !ok {
		return "", false
	}
	return alloc_s, true
}

// masked_bullets_buf formats count MASK_BULLET characters into stack_buf or
// allocates on the heap. Caller deletes out when owned is true.
@(private = "package")
masked_bullets_buf :: proc(count: int, stack_buf: []u8) -> (out: string, owned: bool) {
	if count <= 0 {
		return "", false
	}
	blen := len(dagda.MASK_BULLET)
	total := count * blen
	if total <= len(stack_buf) {
		for i := 0; i < total; i += blen {
			copy(stack_buf[i:i + blen], dagda.MASK_BULLET)
		}
		return string(stack_buf[:total]), false
	}
	alloc_s, ok := dagda.masked_bullets(count)
	if !ok {
		return "", false
	}
	return alloc_s, true
}

// host_sync_masked_input keeps SDL3 text-input properties and macOS secure
// input mode in sync with the focused field. Does zero work when no masked
// field is focused and neither state is active.
@(private = "package")
host_sync_masked_input :: proc(h: ^Host) {
	if h == nil {
		return
	}
	if len(h.frame.masked_fields) == 0 && len(h.app.masked_fields) == 0 &&
	   !h.secure_input.active && !h.secure_input.os_active && h.text_edit.ime_mode == .Normal {
		return
	}
	want_mode := Secure_Input_Mode.Normal
	masked_focused := false
	if h.text_edit.focused {
		if mf, ok := dagda.masked_field_of(h.frame, h.text_edit.active_id); ok {
			masked_focused = true
			want_mode = mf.revealed ? .Password_Visible : .Password_Hidden
		}
	}

	// Update SDL3 text input properties only when focused and the mode changed.
	if !h.text_edit.focused {
		h.text_edit.ime_mode = .Normal
	} else if h.text_edit.ime_mode != want_mode {
		if h.ime_window != nil {
			if want_mode == .Normal {
				_ = sdl.StartTextInput(h.ime_window)
			} else {
				props := sdl.CreateProperties()
				if props != 0 {
					defer sdl.DestroyProperties(props)
					t := want_mode == .Password_Visible ? sdl.TextInputType.TEXT_PASSWORD_VISIBLE : sdl.TextInputType.TEXT_PASSWORD_HIDDEN
					_ = sdl.SetNumberProperty(props, sdl.PROP_TEXTINPUT_TYPE_NUMBER, i64(t))
					_ = sdl.SetNumberProperty(props, sdl.PROP_TEXTINPUT_CAPITALIZATION_NUMBER, i64(sdl.Capitalization.NONE))
					_ = sdl.SetBooleanProperty(props, sdl.PROP_TEXTINPUT_AUTOCORRECT_BOOLEAN, false)
					_ = sdl.SetBooleanProperty(props, sdl.PROP_TEXTINPUT_MULTILINE_BOOLEAN, false)
					_ = sdl.StartTextInputWithProperties(h.ime_window, props)
				}
			}
		}
		h.text_edit.ime_mode = want_mode
	}

	// macOS secure input is active only while a masked field has focus in the
	// active window. On Cocoa, require real OS window input focus too so a
	// backgrounded app never holds Secure Event Input.
	window_active := !h.caret_blink.unfocused
	if h.window != nil {
		drv := sdl.GetCurrentVideoDriver()
		if drv != nil && string(drv) == "cocoa" {
			window_active = window_active && (.INPUT_FOCUS in sdl.GetWindowFlags(h.window))
		}
	}
	secure_input_set(&h.secure_input, masked_focused && window_active, h.window)
}

// trace_key_is_safe_in_masked_field reports whether key+mod is a control,
// navigation, modifier, or primary-shortcut key whose name cannot reveal a
// typed password character.
@(private = "package")
trace_key_is_safe_in_masked_field :: proc "contextless" (key: sdl.Keycode, mod: sdl.Keymod) -> bool {
	if (mod & (sdl.KMOD_CTRL | sdl.KMOD_ALT | sdl.KMOD_GUI)) != {} {
		return true
	}
	switch key {
	case sdl.K_RETURN, sdl.K_KP_ENTER, sdl.K_TAB, sdl.K_ESCAPE,
	     sdl.K_BACKSPACE, sdl.K_DELETE,
	     sdl.K_LEFT, sdl.K_RIGHT, sdl.K_UP, sdl.K_DOWN,
	     sdl.K_HOME, sdl.K_END, sdl.K_PAGEUP, sdl.K_PAGEDOWN,
	     sdl.K_LSHIFT, sdl.K_RSHIFT, sdl.K_LCTRL, sdl.K_RCTRL,
	     sdl.K_LALT, sdl.K_RALT, sdl.K_LGUI, sdl.K_RGUI,
	     sdl.K_CAPSLOCK, sdl.K_APPLICATION,
	     sdl.K_F1, sdl.K_F2, sdl.K_F3, sdl.K_F4, sdl.K_F5, sdl.K_F6,
	     sdl.K_F7, sdl.K_F8, sdl.K_F9, sdl.K_F10, sdl.K_F11, sdl.K_F12:
		return true
	}
	return false
}

// trace_key_name_is_safe_in_masked_field checks a script/driver key string
// (e.g. "return", "ctrl+c", "a") for whether it is safe to record verbatim
// while a masked field is focused.
@(private = "package")
trace_key_name_is_safe_in_masked_field :: proc(name: string) -> bool {
	lower := strings.to_lower(strings.trim_space(name), context.temp_allocator)
	if strings.contains(lower, "ctrl+") || strings.contains(lower, "primary+") ||
	   strings.contains(lower, "cmd+") || strings.contains(lower, "gui+") ||
	   strings.contains(lower, "alt+") || strings.contains(lower, "opt+") {
		return true
	}
	switch lower {
	case "return", "enter", "tab", "shift+tab", "escape", "esc",
	     "backspace", "delete", "left", "right", "up", "down",
	     "home", "end", "pageup", "pagedown", "menu", "shift+f10",
	     "f1", "f2", "f3", "f4", "f5", "f6", "f7", "f8", "f9", "f10", "f11", "f12":
		return true
	}
	return false
}

// trace_redact_masked_request redacts plain text from a parsed driver request
// targeting or typing into a masked field before the trace recorder writes it.
@(private = "package")
trace_redact_masked_request :: proc(h: ^Host, v: ^json.Value) {
	if h == nil {
		return
	}
	obj, is_obj := (&v^).(json.Object)
	if !is_obj {
		return
	}
	op_val, has_op := obj["op"].(json.String)
	if !has_op {
		return
	}
	op := string(op_val)
	if op == "input" {
		if !h.text_edit.focused || !host_is_masked_field(h, h.text_edit.active_id) {
			return
		}
		kind_val, has_kind := obj["kind"].(json.String)
		if !has_kind {
			return
		}
		kind := string(kind_val)
		if kind == "text" || kind == "preedit" {
			if tv, has_t := obj["text"]; has_t {
				json.destroy_value(tv)
				obj["text"] = json.String(strings.clone("[redacted]"))
			}
		} else if kind == "key" {
			if kv, has_k := obj["key"]; has_k {
				if ks, is_s := kv.(json.String); is_s && !trace_key_name_is_safe_in_masked_field(string(ks)) {
					json.destroy_value(kv)
					obj["key"] = json.String(strings.clone("[redacted]"))
				}
			}
		}
		return
	}
	if op == "preview" || op == "commit" {
		id_val, has_id := obj["id"].(json.Integer)
		if !has_id || !host_is_masked_field(h, dagda.Object_Id(id_val)) {
			return
		}
		if arg_v, has_arg := &obj["argument"]; has_arg {
			if arg_obj, is_aobj := arg_v.(json.Object); is_aobj {
				if tv, has_t := arg_obj["text"]; has_t {
					json.destroy_value(tv)
					arg_obj["text"] = json.String(strings.clone("[redacted]"))
				}
			}
		}
	}
}
