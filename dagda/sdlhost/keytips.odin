package sdlhost

import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"
import "core:unicode/utf8"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// Menu mnemonics, Alt-tap menu focus, and KeyTip hints (issue #245).
//
// - Menu and Menu_Item accept an optional access_key (rune) and default to `&`
//   in the label (e.g. "&File", "Save &As", with "&&" escaping a literal '&').
// - On Linux and Windows:
//     * Alt+<letter> opens the matching top-level menu bar menu.
//     * Pressing and releasing Alt alone (with no other key, click, text/IME
//       event, or focus loss in between) toggles menu-bar focus + KeyTip mode.
//     * With a menu open, typing an enabled item's mnemonic chooses it (or
//       opens its submenu, or cycles highlight when multiple items share one).
// - On macOS:
//     * Option (Alt) keeps its platform text/navigation behaviour and never
//       triggers mnemonics or KeyTips.
//     * Ctrl+F2 toggles menu-bar focus + KeyTip mode.
// - Hints never take over text editing, active IME composition, open file
//   dialogs, or open control popups (dropdowns / colour pickers).
// - Underlines show during Alt-tap / Ctrl+F2 mode, during keyboard-opened menu
//   navigation, or always when the platform setting asks for that (Windows
//   SPI_GETKEYBOARDCUES or DAGDA_ALWAYS_SHOW_ACCESS_KEYS=1).

KEYTIP_MAX_KEYS :: 8

// KEYTIP_MAX_LEVELS is how many opened levels Escape can step back through
// (issue #322). Opening more forgets the oldest.
KEYTIP_MAX_LEVELS :: 8

// Key_Tip attaches a short KeyTip sequence (for example "B", "HB", or "BF2")
// to an app element (by id) or a Named_Action (by action name).
// Borrowed like App.menus and App.action_controls: pass the slice once on
// App.key_tips, keep its backing array and strings valid until sdlhost.run
// returns, and refresh entries only from the host-thread builder.
//
// When action is non-empty, completing keys invokes that Named_Action through
// App.on_action (with optional arg). Its badge anchors to element id when
// found in the resolved frame, or otherwise to the first visible element in
// App.action_controls bound to that action. When action is empty, completing
// keys activates element id through App.handle / App.action_controls.
//
// Tips come in levels (issue #322). KeyTip mode starts at level 0 and shows
// and matches only the tips of the current level. Completing a tip whose
// opens is not 0 runs its target, rebuilds, and stays in KeyTip mode at level
// opens with nothing typed, so a tab's tip can show the tips of the commands
// on that tab. Escape or Backspace with nothing typed returns to the level
// that opened the current one, and leaves KeyTip mode at level 0. Both fields
// default to 0, so a table that sets neither is one level, as before.
Key_Tip :: struct {
	id:     dagda.Object_Id,
	keys:   string,
	action: string,
	arg:    string,
	level:  int,
	opens:  int,
}

// KEY_TIP_LEVEL_NONE is the level reported while KeyTip mode is off: by
// key_tip_level, and in Key_Tip_Level_Event.from when KeyTip mode starts and
// .to when it ends (#325).
KEY_TIP_LEVEL_NONE :: -1

// Key_Tip_Level_Reason says why the shown KeyTip level changed (#325).
Key_Tip_Level_Reason :: enum u8 {
	// KeyTip mode started at level 0: an Alt tap (Ctrl+F2 on macOS) or
	// hint-type with "open".
	Entered,
	// A tip with opens ran and its level is shown.
	Opened,
	// Escape or Backspace with nothing typed, or hint-type "step":"back",
	// returned to the level that opened the one being left.
	Stepped_Back,
	// KeyTip mode ended, to = KEY_TIP_LEVEL_NONE: a tip without opens ran,
	// Escape at level 0, another Alt tap, a click, losing window focus, the
	// command palette or a blocking popup, field or dialog taking the
	// keyboard, or hint-type "step":"cancel".
	Left,
}

// Key_Tip_Level_Event is one change of the shown KeyTip level, passed to
// App.on_key_tip_level (#325). from is the level that was shown and to the
// level shown now; either is KEY_TIP_LEVEL_NONE when KeyTip mode was or is
// off. Typing or removing a key of a tip does not change the level.
Key_Tip_Level_Event :: struct {
	from:   int,
	to:     int,
	reason: Key_Tip_Level_Reason,
}

// key_tip_level reports the KeyTip level shown in the window whose builder,
// handler or callback is running on this thread: 0 or a level a tip opened,
// or KEY_TIP_LEVEL_NONE while KeyTip mode is off, outside a callback, or on
// another thread (#325). A builder can use it to draw what belongs to a
// level, a collapsed group's list say, only while that level is shown. In
// the rebuild that follows a tip with opens, it already reports that level.
key_tip_level :: proc() -> int {
	h := dispatch_host
	if h == nil {
		h = callback_host
	}
	if h == nil || !h.keytips.active {
		return KEY_TIP_LEVEL_NONE
	}
	return h.keytips.level
}

// KEYTIP_LEVEL_EVENTS is how many level changes wait to be delivered at
// once. A host event or driver command makes at most a few; past this the
// last one absorbs the rest, so from and the final to stay right.
@(private = "package")
KEYTIP_LEVEL_EVENTS :: 2 * KEYTIP_MAX_LEVELS + 4

// Menu_Access_Target selects whether a Menu_Access_Key targets a top-level
// menu bar entry (by index) or a menu/submenu item (by stable Object_Id).
// The zero value (.None) leaves a backing-array slot unbound.
Menu_Access_Target :: enum u8 {
	None,
	Menu,
	Item,
}

// Menu_Access_Key binds an explicit mnemonic key to a top-level Menu or
// Menu_Item without altering Menu or Menu_Item's struct shape (existing
// positional literals continue to compile unchanged). Inline `&` markers in
// labels ("&File", "Save &As") also work without this table.
Menu_Access_Key :: struct {
	target:     Menu_Access_Target,
	menu_index: int,
	item_id:    dagda.Object_Id,
	key:        rune,
}

@(private = "package")
KeyTip_Platform_Override :: enum u8 {
	Auto,
	Linux_Windows,
	MacOS,
}

@(private = "package")
KeyTip_Bool_Override :: enum u8 {
	Auto,
	Force_On,
	Force_Off,
}

@(private = "package")
KeyTip_State :: struct {
	active:               bool,
	bar_focus:            int,
	prefix:               [KEYTIP_MAX_KEYS]u8,
	prefix_len:           int,
	// level is the level whose tips are shown; stack holds the levels that
	// opened it, oldest first (#322).
	level:                int,
	stack:                [KEYTIP_MAX_LEVELS]int,
	stack_len:            int,
	alt_tap_armed:        bool,
	alt_tap_key:          sdl.Keycode,
	always_show_queried:  bool,
	always_show_cached:   bool,
	platform_override:    KeyTip_Platform_Override,
	always_show_override: KeyTip_Bool_Override,
	// Level changes owed to App.on_key_tip_level (#325), in order, with the
	// origin each happened under. keytips_flush_level_events delivers them.
	// origin is what a change made now is recorded with: .Driver while a
	// hint-type op runs, otherwise .Local.
	level_events:         [KEYTIP_LEVEL_EVENTS]Key_Tip_Level_Event,
	level_origins:        [KEYTIP_LEVEL_EVENTS]Action_Origin,
	level_event_len:      int,
	origin:               Action_Origin,
}

@(private = "package")
host_use_macos_menu_keys :: proc(h: ^Host) -> bool {
	switch h.keytips.platform_override {
	case .MacOS:
		return true
	case .Linux_Windows:
		return false
	case .Auto:
		when ODIN_OS == .Darwin {
			return true
		} else {
			return false
		}
	}
	return false
}

@(private = "package")
is_mnemonic_alnum :: proc(b: u8) -> bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9')
}

@(private = "package")
ascii_upper :: proc(b: u8) -> u8 {
	if b >= 'a' && b <= 'z' {
		return b - ('a' - 'A')
	}
	return b
}

@(private = "package")
menu_explicit_access_key :: proc(h: ^Host, menu_index: int) -> rune {
	for entry in h.app.menu_access_keys {
		if entry.target == .Menu && entry.menu_index == menu_index && entry.key != 0 {
			return entry.key
		}
	}
	return 0
}

@(private = "package")
menu_item_explicit_access_key :: proc(h: ^Host, item_id: dagda.Object_Id) -> rune {
	for entry in h.app.menu_access_keys {
		if entry.target == .Item && entry.item_id == item_id && entry.key != 0 {
			return entry.key
		}
	}
	return 0
}

// menu_parse_mnemonic_alloc strips `&` mnemonic markers (unescaping `&&` to `&`)
// without truncating long or multi-byte UTF-8 labels, and resolves the mnemonic
// key and underline byte range in display.
// Fast path: when text contains no '&', returns display = text with zero
// allocations. When text contains '&', allocates exact display storage with
// allocator (default context.temp_allocator).
@(private = "package")
menu_parse_mnemonic_alloc :: proc(
	text: string,
	explicit_key: rune,
	fallback_first := false,
	allocator := context.temp_allocator,
) -> (
	display: string,
	key: u8,
	underline_byte: int,
	underline_len: int,
	explicit: bool,
) {
	underline_byte = -1
	amp_key: u8 = 0
	amp_byte := -1
	amp_len := 0

	if !menu_has_ampersand(text) {
		display = text
	} else {
		buf, aerr := make([]u8, len(text), allocator)
		if aerr != nil || len(buf) != len(text) {
			display = text
		} else {
			out_len := 0
			i := 0
			for i < len(text) {
				if text[i] == '&' {
					if i + 1 < len(text) && text[i + 1] == '&' {
						buf[out_len] = '&'
						out_len += 1
						i += 2
						continue
					}
					if i + 1 < len(text) {
						_, rlen := utf8.decode_rune_in_string(text[i + 1:])
						if rlen <= 0 {
							rlen = 1
						}
						if i + 1 + rlen > len(text) {
							rlen = len(text) - (i + 1)
						}
						if amp_key == 0 && rlen == 1 && is_mnemonic_alnum(text[i + 1]) {
							amp_key = ascii_lower(text[i + 1])
							amp_byte = out_len
							amp_len = 1
						}
						for k in 0 ..< rlen {
							buf[out_len] = text[i + 1 + k]
							out_len += 1
						}
						i += 1 + rlen
						continue
					}
					// Trailing '&' is dropped.
					i += 1
					continue
				}
				_, rlen := utf8.decode_rune_in_string(text[i:])
				if rlen <= 0 {
					rlen = 1
				}
				if i + rlen > len(text) {
					rlen = len(text) - i
				}
				for k in 0 ..< rlen {
					buf[out_len] = text[i + k]
					out_len += 1
				}
				i += rlen
			}
			display = string(buf[:out_len])
		}
	}

	if explicit_key > 0 && explicit_key < 128 && is_mnemonic_alnum(u8(explicit_key)) {
		key = ascii_lower(u8(explicit_key))
		explicit = true
		for pos in 0 ..< len(display) {
			if ascii_lower(display[pos]) == key {
				underline_byte = pos
				underline_len = 1
				break
			}
		}
		return
	}

	if amp_key != 0 {
		key = amp_key
		underline_byte = amp_byte
		underline_len = amp_len
		explicit = true
		return
	}

	if fallback_first && len(display) > 0 && is_mnemonic_alnum(display[0]) {
		key = ascii_lower(display[0])
		underline_byte = 0
		underline_len = 1
		explicit = false
	}
	return
}

// menu_display_text_temp unescapes `&` mnemonic markers in text without
// truncation (borrowing text directly with zero allocations when no '&' is
// present, and using context.temp_allocator otherwise).
@(private = "package")
menu_display_text_temp :: proc(text: string) -> string {
	display, _, _, _, _ := menu_parse_mnemonic_alloc(text, 0, false, context.temp_allocator)
	return display
}

@(private = "package")
menu_has_ampersand :: proc(text: string) -> bool {
	for i in 0 ..< len(text) {
		if text[i] == '&' {
			return true
		}
	}
	return false
}

// menu_driver_display_text returns text directly when it contains no '&', or
// streams the unescaped display bytes directly into h.driver_menu_labels
// (pre-reserved by host_sync_driver_frame so slices stay valid for the driver
// frame's lifetime, with no fixed length cap and full UTF-8 preservation).
@(private = "package")
menu_driver_display_text :: proc(h: ^Host, text: string) -> string {
	if !menu_has_ampersand(text) {
		return text
	}
	start := len(h.driver_menu_labels)
	if start + len(text) > cap(h.driver_menu_labels) {
		return text
	}
	i := 0
	for i < len(text) {
		if text[i] == '&' {
			if i + 1 < len(text) && text[i + 1] == '&' {
				append(&h.driver_menu_labels, '&')
				i += 2
				continue
			}
			if i + 1 < len(text) {
				_, rlen := utf8.decode_rune_in_string(text[i + 1:])
				if rlen <= 0 {
					rlen = 1
				}
				if i + 1 + rlen > len(text) {
					rlen = len(text) - (i + 1)
				}
				for k in 0 ..< rlen {
					append(&h.driver_menu_labels, text[i + 1 + k])
				}
				i += 1 + rlen
				continue
			}
			i += 1
			continue
		}
		_, rlen := utf8.decode_rune_in_string(text[i:])
		if rlen <= 0 {
			rlen = 1
		}
		if i + rlen > len(text) {
			rlen = len(text) - i
		}
		for k in 0 ..< rlen {
			append(&h.driver_menu_labels, text[i + k])
		}
		i += rlen
	}
	return string(h.driver_menu_labels[start:])
}

// menu_always_show_access_keys reports whether mnemonic underlines should be
// shown even outside Alt-tap / keyboard menu navigation.
@(private = "package")
menu_always_show_access_keys :: proc(h: ^Host) -> bool {
	switch h.keytips.always_show_override {
	case .Force_On:
		return true
	case .Force_Off:
		return false
	case .Auto:
	}
	if host_use_macos_menu_keys(h) {
		return false
	}
	if !h.keytips.always_show_queried {
		h.keytips.always_show_queried = true
		if raw, ok := os.lookup_env_alloc("DAGDA_ALWAYS_SHOW_ACCESS_KEYS", context.temp_allocator); ok {
			trimmed := strings.trim_space(raw)
			if trimmed == "1" || strings.equal_fold(trimmed, "true") || strings.equal_fold(trimmed, "on") {
				h.keytips.always_show_cached = true
				return true
			}
			if trimmed == "0" || strings.equal_fold(trimmed, "false") || strings.equal_fold(trimmed, "off") {
				h.keytips.always_show_cached = false
				return false
			}
		}
		h.keytips.always_show_cached = platform_always_show_access_keys()
	}
	return h.keytips.always_show_cached
}

@(private = "package")
menu_show_underlines :: proc(h: ^Host) -> bool {
	if h.keytips.active {
		return true
	}
	if menu_is_open(&h.menu) && h.menu.opened_by_keyboard {
		return true
	}
	return menu_always_show_access_keys(h)
}

// menu_find_by_mnemonic finds the top-level menu matching letter. Explicit
// mnemonics (App.menu_access_keys or '&') take precedence over implicit
// first-letter fallbacks.
@(private = "package")
menu_find_by_mnemonic :: proc(h: ^Host, letter: u8) -> int {
	want := ascii_lower(letter)
	fallback := -1
	for m, i in h.app.menus {
		_, key, _, _, is_explicit := menu_parse_mnemonic_alloc(m.text, menu_explicit_access_key(h, i), true)
		if key == want {
			if is_explicit {
				return i
			}
			if fallback < 0 {
				fallback = i
			}
		}
	}
	return fallback
}

// menu_item_find_by_mnemonic finds an enabled item in items whose explicit
// mnemonic (App.menu_access_keys or '&') matches letter. When exactly one
// enabled item matches, unique is true; when multiple match, returns the next
// match after current_hi (wrapping around) with unique = false.
@(private = "package")
menu_item_find_by_mnemonic :: proc(h: ^Host, items: []Menu_Item, letter: u8, current_hi: int) -> (index: int, unique: bool) {
	want := ascii_lower(letter)
	matches := 0
	first := -1
	next_after := -1
	for item, i in items {
		if !item.enabled {
			continue
		}
		_, key, _, _, is_explicit := menu_parse_mnemonic_alloc(item.text, menu_item_explicit_access_key(h, item.info.id), false)
		if !is_explicit || key != want {
			continue
		}
		matches += 1
		if first < 0 {
			first = i
		}
		if i > current_hi && next_after < 0 {
			next_after = i
		}
	}
	if matches == 0 {
		return -1, false
	}
	if matches == 1 {
		return first, true
	}
	return next_after >= 0 ? next_after : first, false
}

@(private = "package")
keytip_normalize_keys :: proc(keys: string, out: ^[KEYTIP_MAX_KEYS]u8) -> (n: int, ok: bool) {
	if len(keys) == 0 || len(keys) > KEYTIP_MAX_KEYS {
		return 0, false
	}
	for i in 0 ..< len(keys) {
		b := keys[i]
		if !is_mnemonic_alnum(b) {
			return 0, false
		}
		out[i] = ascii_lower(b)
	}
	return len(keys), true
}

@(private = "file")
keytip_element_available :: proc(h: ^Host, id: dagda.Object_Id) -> bool {
	el, ok := dagda.find(h.frame, id)
	if !ok || el.disabled {
		return false
	}
	if el.kind == .Button {
		return .Activate in el.actions
	}
	return true
}

@(private = "file")
keytip_menu_item_enabled :: proc(h: ^Host, id: dagda.Object_Id) -> (found: bool, enabled: bool) {
	w: Menu_Walk
	for v in menu_walk_next(h, &w) {
		if v.item.info.id == id {
			return true, v.item.enabled && !menu_item_is_submenu(h, id)
		}
	}
	return false, false
}

@(private = "package")
keytip_target_enabled :: proc(h: ^Host, kt: Key_Tip) -> bool {
	if len(kt.action) > 0 {
		t := keymap_resolve_action(h, kt.action)
		if t.kind == .Unknown || !t.enabled {
			return false
		}
		if kt.id != 0 {
			if !keytip_element_available(h, kt.id) {
				return false
			}
		} else {
			has_mapped := false
			any_available := false
			for ctrl in h.app.action_controls {
				if ctrl.action != kt.action || (len(kt.arg) > 0 && ctrl.arg != kt.arg) {
					continue
				}
				has_mapped = true
				if keytip_element_available(h, ctrl.id) {
					any_available = true
					break
				}
				if found_mi, mi_en := keytip_menu_item_enabled(h, ctrl.id); found_mi && mi_en {
					any_available = true
					break
				}
			}
			if has_mapped && !any_available {
				return false
			}
		}
		return true
	}
	el, ok := dagda.find(h.frame, kt.id)
	if !ok || el.disabled || .Activate not_in el.actions {
		return false
	}
	if ctrl, mapped := action_control_of(h, kt.id); mapped {
		t := keymap_resolve_action(h, ctrl.action)
		if t.kind == .Unknown || !t.enabled {
			return false
		}
	}
	return true
}

@(private = "package")
keytip_target_element :: proc(h: ^Host, kt: Key_Tip) -> (el: dagda.Resolved_Element, ok: bool) {
	if len(kt.action) == 0 || kt.id != 0 {
		if found, has := dagda.find(h.frame, kt.id); has {
			return found, true
		}
	}
	if len(kt.action) > 0 {
		for ctrl in h.app.action_controls {
			if ctrl.action == kt.action && (len(kt.arg) == 0 || ctrl.arg == kt.arg) {
				if found, has := host_find_element(h, ctrl.id); has {
					return found, true
				}
			}
		}
	}
	return {}, false
}

@(private = "package")
keytip_invoke :: proc(h: ^Host, kt: Key_Tip, origin: Action_Origin) -> bool {
	if !keytip_target_enabled(h, kt) {
		return false
	}
	if len(kt.action) > 0 {
		_, rebuild := keymap_perform(h, {
			name   = kt.action,
			arg    = kt.arg,
			origin = origin,
			source = origin == .Driver ? .Name : .Key,
		})
		return rebuild
	}
	if h.app.handle == nil && h.app.on_action == nil {
		return false
	}
	dispatch := Action_Dispatch{handler = h.app.handle, user_data = h.app.user_data, origin = origin, host = h}
	return action_dispatch_trampoline(&dispatch, kt.id, .Activate)
}

// keytips_blocked reports whether hints / Alt-tap / Ctrl+F2 must yield to
// text editing, active IME composition, an open file dialog, an app modal
// focus scope, or an open control popup (dropdown or colour picker).
@(private = "package")
keytips_blocked :: proc(h: ^Host) -> (blocked: bool, reason: string) {
	// The command palette (#246) owns the keyboard while it is open, its
	// IME search included: no hint layer opens or types behind it.
	if palette_is_open(h) {
		return true, "the command palette is open"
	}
	if menu_is_composing(h) {
		return true, "IME composition is active"
	}
	if h.file_dialog.pending {
		return true, "a dialog is open"
	}
	if _, has_modal := dagda.focus_active_modal(h.frame); has_modal {
		return true, "a modal dialog is open"
	}
	if control_popup_is_open(h) {
		return true, "a control popup is open"
	}
	if h.text_edit.focused {
		return true, "an editable text field is focused"
	}
	return false, ""
}

@(private = "package")
keytips_can_open :: proc(h: ^Host) -> bool {
	if blocked, _ := keytips_blocked(h); blocked {
		return false
	}
	return menu_bar_visible(h) || len(h.app.key_tips) > 0
}

@(private = "package")
keytips_enter :: proc(h: ^Host) -> bool {
	if !keytips_can_open(h) {
		return false
	}
	from := h.keytips.active ? h.keytips.level : KEY_TIP_LEVEL_NONE
	h.keytips.active = true
	h.keytips.prefix_len = 0
	h.keytips.level = 0
	h.keytips.stack_len = 0
	h.keytips.bar_focus = menu_bar_visible(h) ? 0 : -1
	h.needs_redraw = true
	keytips_note_level(h, from, 0, .Entered)
	return true
}

@(private = "package")
keytips_leave :: proc(h: ^Host) -> bool {
	was := h.keytips.active
	from := h.keytips.level
	h.keytips.active = false
	h.keytips.prefix_len = 0
	h.keytips.level = 0
	h.keytips.stack_len = 0
	h.keytips.bar_focus = -1
	h.keytips.alt_tap_armed = false
	if was {
		h.needs_redraw = true
		keytips_note_level(h, from, KEY_TIP_LEVEL_NONE, .Left)
	}
	return was
}

// keytips_note_level records a change of the shown level for
// App.on_key_tip_level (#325). Nothing is recorded without one, so an app
// that does not set it costs nothing.
@(private = "package")
keytips_note_level :: proc(h: ^Host, from, to: int, reason: Key_Tip_Level_Reason) {
	kt := &h.keytips
	if from == to || h.app.on_key_tip_level == nil {
		return
	}
	origin := kt.origin == .None ? Action_Origin.Local : kt.origin
	if kt.level_event_len == KEYTIP_LEVEL_EVENTS {
		last := &kt.level_events[kt.level_event_len - 1]
		last.to, last.reason = to, reason
		kt.level_origins[kt.level_event_len - 1] = origin
		return
	}
	kt.level_events[kt.level_event_len] = {from = from, to = to, reason = reason}
	kt.level_origins[kt.level_event_len] = origin
	kt.level_event_len += 1
}

// keytips_flush_level_events delivers the recorded level changes to
// App.on_key_tip_level, oldest first, on the host thread. It runs after each
// host event, at the end of each rebuild and in the hint-type op, so the
// callback never runs inside the key handling, click or rebuild that made
// the change. Returns whether any call asked for a rebuild.
@(private = "package")
keytips_flush_level_events :: proc(h: ^Host) -> (rebuild: bool) {
	kt := &h.keytips
	n := kt.level_event_len
	if n == 0 {
		return false
	}
	// Copied first: a callback's own changes are recorded for the next flush.
	events := kt.level_events
	origins := kt.level_origins
	kt.level_event_len = 0
	cb := h.app.on_key_tip_level
	if cb == nil {
		return false
	}
	prev_host := dispatch_host
	dispatch_host = h
	defer dispatch_host = prev_host
	prev := dispatch_action_origin
	defer dispatch_action_origin = prev
	for i in 0 ..< n {
		dispatch_action_origin = origins[i]
		if cb(h.app.user_data, events[i]) {
			rebuild = true
		}
	}
	return
}

@(private = "package")
keytips_note_non_alt_activity :: proc(h: ^Host) {
	h.keytips.alt_tap_armed = false
}

@(private = "package")
keytips_reconcile :: proc(h: ^Host) {
	if !h.keytips.active {
		return
	}
	if blocked, _ := keytips_blocked(h); blocked {
		_ = keytips_leave(h)
		return
	}
	n := menu_bar_count(h)
	if n == 0 && len(h.app.key_tips) == 0 {
		_ = keytips_leave(h)
		return
	}
	if n == 0 || h.keytips.level != 0 {
		// Menu-bar focus belongs to level 0 (#322).
		h.keytips.bar_focus = -1
	} else if h.keytips.bar_focus < 0 || h.keytips.bar_focus >= n {
		h.keytips.bar_focus = 0
	}
}

// keytips_open_level moves KeyTip mode to level with nothing typed and
// remembers the level it came from, so stepping back returns there. Opening
// a level that is already on the stack returns to it rather than growing the
// stack, so tips that move between sibling levels cannot fill it.
@(private = "package")
keytips_open_level :: proc(h: ^Host, level: int) {
	kt := &h.keytips
	kt.prefix_len = 0
	h.needs_redraw = true
	if level == kt.level {
		return
	}
	from := kt.level
	defer keytips_note_level(h, from, level, .Opened)
	found := false
	for i in 0 ..< kt.stack_len {
		if kt.stack[i] == level {
			kt.stack_len = i
			found = true
			break
		}
	}
	if !found {
		if kt.stack_len == KEYTIP_MAX_LEVELS {
			copy(kt.stack[:], kt.stack[1:])
			kt.stack_len -= 1
		}
		kt.stack[kt.stack_len] = kt.level
		kt.stack_len += 1
	}
	kt.level = level
	kt.bar_focus = level == 0 && menu_bar_visible(h) ? 0 : -1
}

// keytips_step_back is Escape or Backspace in KeyTip mode: it removes the
// last typed key, or with none typed returns to the level that opened the
// current one, or at the first level leaves KeyTip mode.
@(private = "package")
keytips_step_back :: proc(h: ^Host) {
	kt := &h.keytips
	if !kt.active {
		return
	}
	if kt.prefix_len > 0 {
		kt.prefix_len -= 1
	} else if kt.stack_len > 0 {
		from := kt.level
		kt.stack_len -= 1
		kt.level = kt.stack[kt.stack_len]
		kt.bar_focus = kt.level == 0 && menu_bar_visible(h) ? 0 : -1
		keytips_note_level(h, from, kt.level, .Stepped_Back)
	} else {
		_ = keytips_leave(h)
		return
	}
	h.needs_redraw = true
}

@(private = "package")
KeyTip_Step_Result :: struct {
	matched:       bool,
	invoked:       bool,
	needs_rebuild: bool,
	// opened is true when the invoked tip opened a level, so KeyTip mode is
	// still active and the next key is matched against that level (#322).
	opened:        bool,
	kind:          string, // "menu", "item", "keytip"
	id:            dagda.Object_Id,
	action:        string,
	menu_index:    int,
}

// keytips_type_char routes one ASCII alphanumeric hint key in either an open
// menu popup (item mnemonic) or active KeyTip/menu-bar mode.
@(private = "package")
keytips_type_char :: proc(h: ^Host, ch: u8, origin: Action_Origin) -> (res: KeyTip_Step_Result) {
	c := ascii_lower(ch)
	if !is_mnemonic_alnum(c) {
		return {}
	}

	// 1. Open menu popup: match enabled item mnemonics in the active level.
	if menu_is_open(&h.menu) {
		level := menu_key_level(h)
		items := menu_level_items(h, level)
		hi, has_hi, _ := menu_level_highlight(h, level)
		if !has_hi {
			hi = -1
		}
		idx, unique := menu_item_find_by_mnemonic(h, items, c, hi)
		if idx < 0 {
			return {}
		}
		res.matched = true
		res.kind = "item"
		res.id = items[idx].info.id
		if !unique {
			menu_level_set_highlight(h, level, items, idx)
			menu_truncate(h, level)
			h.needs_redraw = true
			return
		}
		if menu_item_opens(h, level, items[idx].info.id) {
			_ = menu_open_submenu(h, level, idx, true)
			return
		}
		if menu_item_is_submenu(h, items[idx].info.id) {
			return
		}
		res.invoked = true
		res.needs_rebuild = menu_choose_item(h, items[idx].info.id, origin)
		return
	}

	if !h.keytips.active {
		return {}
	}
	if blocked, _ := keytips_blocked(h); blocked {
		_ = keytips_leave(h)
		return {}
	}

	// 2. Build candidate prefix = current prefix + c.
	if h.keytips.prefix_len >= KEYTIP_MAX_KEYS {
		return {}
	}
	cand: [KEYTIP_MAX_KEYS]u8
	for i in 0 ..< h.keytips.prefix_len {
		cand[i] = h.keytips.prefix[i]
	}
	cand[h.keytips.prefix_len] = c
	cand_len := h.keytips.prefix_len + 1

	// Scan KeyTips for exact match or longer prefix matches.
	exact_idx := -1
	has_longer := false
	for kt, i in h.app.key_tips {
		if kt.level != h.keytips.level || !keytip_target_enabled(h, kt) {
			continue
		}
		norm: [KEYTIP_MAX_KEYS]u8
		n, ok := keytip_normalize_keys(kt.keys, &norm)
		if !ok || n < cand_len {
			continue
		}
		match := true
		for k in 0 ..< cand_len {
			if norm[k] != cand[k] {
				match = false
				break
			}
		}
		if !match {
			continue
		}
		if n == cand_len {
			if exact_idx < 0 {
				exact_idx = i
			}
		} else {
			has_longer = true
		}
	}

	if exact_idx >= 0 && !has_longer {
		kt := h.app.key_tips[exact_idx]
		res.matched = true
		res.invoked = true
		res.kind = "keytip"
		res.id = kt.id
		res.action = kt.action
		if kt.opens == 0 {
			_ = keytips_leave(h)
			res.needs_rebuild = keytip_invoke(h, kt, origin)
			return
		}
		// A tip that opens a level (#322) runs its target and stays in
		// KeyTip mode. The rebuild is unconditional: the next level's tips
		// are resolved against the frame the target leaves behind. A target
		// that itself left KeyTip mode (it opened the palette, say) keeps
		// it left.
		_ = keytip_invoke(h, kt, origin)
		res.needs_rebuild = true
		if h.keytips.active {
			keytips_open_level(h, kt.opens)
			res.opened = true
		}
		return
	}

	if has_longer {
		h.keytips.prefix[h.keytips.prefix_len] = c
		h.keytips.prefix_len = cand_len
		h.needs_redraw = true
		res.matched = true
		res.kind = "keytip"
		return
	}

	// 3. At root (level 0, prefix_len == 0), match top-level menu bar mnemonics.
	if h.keytips.level == 0 && h.keytips.prefix_len == 0 && menu_bar_visible(h) {
		m_idx := menu_find_by_mnemonic(h, c)
		if m_idx >= 0 {
			_ = keytips_leave(h)
			menu_open_bar(h, m_idx, true, true)
			res.matched = true
			res.kind = "menu"
			res.menu_index = m_idx
			return
		}
	}

	return {}
}

@(private = "package")
sdl_keycode_to_hint_char :: proc(key: sdl.Keycode) -> (ch: u8, ok: bool) {
	if key >= sdl.K_A && key <= sdl.K_Z {
		return u8('a') + u8(key - sdl.K_A), true
	}
	if key >= sdl.K_0 && key <= sdl.K_9 {
		return u8('0') + u8(key - sdl.K_0), true
	}
	return 0, false
}

// keytips_handle_key_event tracks Alt-tap (Linux/Windows), Ctrl+F2 (macOS),
// and keyboard navigation while menu-bar focus / KeyTip mode is active.
@(private = "package")
keytips_handle_key_event :: proc(h: ^Host, ev: ^sdl.Event) -> (consumed: bool, needs_rebuild: bool) {
	if ev.type == .WINDOW_FOCUS_LOST {
		h.keytips.alt_tap_armed = false
		_ = keytips_leave(h)
		return false, false
	}

	macos := host_use_macos_menu_keys(h)

	// 1. Track lone Alt press/release on Linux and Windows.
	if !macos {
		is_alt_key := ev.key.key == sdl.K_LALT || ev.key.key == sdl.K_RALT
		if ev.type == .KEY_DOWN {
			if is_alt_key {
				other_mods := (ev.key.mod & (sdl.KMOD_CTRL | sdl.KMOD_SHIFT | sdl.KMOD_GUI)) != {}
				if ev.key.repeat {
					// Key repeat while holding Alt keeps current armed state.
				} else if !other_mods && !h.keytips.alt_tap_armed {
					if h.keytips.active || menu_is_open(&h.menu) || keytips_can_open(h) {
						h.keytips.alt_tap_armed = true
						h.keytips.alt_tap_key = ev.key.key
					}
				} else {
					h.keytips.alt_tap_armed = false
				}
				return h.keytips.active, false
			}
			// Any other key while Alt is held disarms Alt-tap so Alt+chord
			// never triggers hints on release.
			h.keytips.alt_tap_armed = false
		} else if ev.type == .KEY_UP && is_alt_key {
			armed := h.keytips.alt_tap_armed && h.keytips.alt_tap_key == ev.key.key
			h.keytips.alt_tap_armed = false
			if armed {
				if h.keytips.active {
					_ = keytips_leave(h)
					return true, false
				}
				if menu_is_open(&h.menu) {
					_ = menu_close(h)
					return true, false
				}
				if keytips_enter(h) {
					return true, false
				}
			}
			return h.keytips.active, false
		}
	} else {
		// macOS: Ctrl+F2 toggles menu-bar focus + KeyTip mode.
		if ev.type == .KEY_DOWN && !ev.key.repeat && ev.key.key == sdl.K_F2 {
			has_ctrl := (ev.key.mod & sdl.KMOD_CTRL) != {}
			other_mods := (ev.key.mod & (sdl.KMOD_ALT | sdl.KMOD_SHIFT | sdl.KMOD_GUI)) != {}
			if has_ctrl && !other_mods {
				if h.keytips.active {
					_ = keytips_leave(h)
					return true, false
				}
				if menu_is_open(&h.menu) {
					_ = menu_close(h)
					return true, false
				}
				if keytips_enter(h) {
					return true, false
				}
			}
		}
	}

	if !h.keytips.active || menu_is_open(&h.menu) {
		return false, false
	}
	// The command palette's own shortcut (#246) leaves hint mode and passes
	// on to open it, as it does from anywhere else.
	if ev.type == .KEY_DOWN {
		if _, opens := palette_key_surface(h, ev); opens {
			_ = keytips_leave(h)
			return false, false
		}
	}
	// If focus moved into an editable field or a modal/dialog/IME/popup became
	// active after entering hint mode, leave immediately and let the key pass.
	if blocked, _ := keytips_blocked(h); blocked {
		_ = keytips_leave(h)
		return false, false
	}

	// While KeyTip / menu-bar focus mode is active, consume key events so
	// nothing leaks to underlying buttons or fields.
	if ev.type != .KEY_DOWN {
		return true, false
	}

	switch ev.key.key {
	case sdl.K_ESCAPE, sdl.K_BACKSPACE:
		keytips_step_back(h)
		return true, false

	case sdl.K_LEFT, sdl.K_RIGHT:
		if n := menu_bar_count(h); n > 0 && h.keytips.level == 0 {
			delta := ev.key.key == sdl.K_RIGHT ? 1 : -1
			cur := h.keytips.bar_focus
			if cur < 0 || cur >= n {
				cur = 0
			} else {
				cur = (cur + delta + n) % n
			}
			h.keytips.bar_focus = cur
			h.keytips.prefix_len = 0
			h.needs_redraw = true
		}
		return true, false

	case sdl.K_DOWN, sdl.K_RETURN, sdl.K_KP_ENTER, sdl.K_SPACE:
		if !ev.key.repeat && h.keytips.level == 0 && menu_bar_visible(h) && h.keytips.bar_focus >= 0 && h.keytips.bar_focus < menu_bar_count(h) {
			idx := h.keytips.bar_focus
			_ = keytips_leave(h)
			menu_open_bar(h, idx, true, true)
		}
		return true, false
	}

	if !ev.key.repeat && (ev.key.mod & (sdl.KMOD_CTRL | sdl.KMOD_ALT | sdl.KMOD_GUI)) == {} {
		if ch, ok := sdl_keycode_to_hint_char(ev.key.key); ok {
			res := keytips_type_char(h, ch, .Local)
			return true, res.needs_rebuild
		}
	}

	return true, false
}

// keytips_draw paints KeyTip badges on matching app controls while KeyTip mode
// is active and no menu popup is open.
@(private = "package")
keytips_draw :: proc(h: ^Host, scale_x, scale_y: f32) {
	if !h.keytips.active || menu_is_open(&h.menu) || len(h.app.key_tips) == 0 || h.renderer == nil {
		return
	}
	if blocked, _ := keytips_blocked(h); blocked {
		return
	}
	r := h.renderer
	win_clip := menu_window_clip_px(h, scale_x, scale_y)
	sdl.SetRenderClipRect(r, &win_clip)
	defer host_reset_clip(h)

	ch := host_chrome(h)
	badge_font_px :: f32(12)
	pad_x :: f32(5)
	badge_h :: f32(18)
	vp_w := h.viewport.width > 0 ? h.viewport.width : 960
	vp_h := h.viewport.height > 0 ? h.viewport.height : 540

	for kt, kt_index in h.app.key_tips {
		if kt.level != h.keytips.level || !keytip_target_enabled(h, kt) {
			continue
		}
		norm: [KEYTIP_MAX_KEYS]u8
		n, ok := keytip_normalize_keys(kt.keys, &norm)
		if !ok || n <= h.keytips.prefix_len {
			continue
		}
		match := true
		for k in 0 ..< h.keytips.prefix_len {
			if norm[k] != h.keytips.prefix[k] {
				match = false
				break
			}
		}
		if !match {
			continue
		}
		el, has_el := keytip_target_element(h, kt)
		if !has_el || el.bounds.width <= 0 || el.bounds.height <= 0 {
			continue
		}

		// Uppercase remaining suffix for display.
		rem_buf: [KEYTIP_MAX_KEYS]u8
		rem_len := n - h.keytips.prefix_len
		for k in 0 ..< rem_len {
			rem_buf[k] = ascii_upper(norm[h.keytips.prefix_len + k])
		}
		rem_text := string(rem_buf[:rem_len])

		tw := math.ceil(font_measure_width(&h.font, rem_text, badge_font_px))
		bw := max(tw + pad_x * 2, badge_h)
		bx := clamp(el.bounds.x + el.bounds.width - bw * 0.5, 2, max(vp_w - bw - 2, 2))
		by := clamp(el.bounds.y + el.bounds.height - badge_h * 0.65, 2, max(vp_h - badge_h - 2, 2))

		rect_px := scale_frect({x = bx, y = by, w = bw, h = badge_h}, scale_x, scale_y)
		badge := dagda.Rect{bx, by, bw, badge_h}
		tx := bx + (bw - tw) * 0.5
		ty := optical_text_y(&h.font, badge, badge_font_px, scale_y = scale_y)
		// #313: a popup surface paints the badge, with the chrome text and
		// border colours; without one it keeps the highlight colours.
		if chrome_surface_fill(h, .Popup, .Keytip, kt_index, badge, scale_x, scale_y, win_clip) {
			if chrome_border_drawn(ch.popup_border) {
				sdl.SetRenderDrawColor(r, ch.popup_border.r, ch.popup_border.g, ch.popup_border.b, ch.popup_border.a)
				stroke_rect_snapped(r, rect_px)
			}
			chrome_note_text(h, .Popup, "keytip", el.info.id, rem_text, badge, {tx, ty, tw, badge_font_px}, badge_font_px, ch.text)
			_ = font_draw_text(&h.font, r, rem_text, tx, ty, badge_font_px, ch.text, scale_x, scale_y, device_baseline = true)
			continue
		}
		sdl.SetRenderDrawColor(r, ch.highlight.r, ch.highlight.g, ch.highlight.b, 245)
		fill_rect_snapped(r, rect_px)
		sdl.SetRenderDrawColor(r, ch.highlight_text.r, ch.highlight_text.g, ch.highlight_text.b, 220)
		stroke_rect_snapped(r, rect_px)

		_ = font_draw_text(&h.font, r, rem_text, tx, ty, badge_font_px, ch.highlight_text, scale_x, scale_y, device_baseline = true)
	}
}

// --- Driver ops (#245) ---

@(private = "package")
keytips_register_driver_ops :: proc(srv: ^driver.Server, h: ^Host) -> driver.Host_Op_Error {
	if err := driver.server_register_op(srv, {name = "hints", access = .Read, ctx = h, handle = host_hints_op}); err != .None {
		return err
	}
	return driver.server_register_op(srv, {name = "hint-type", access = .Mutate, ctx = h, handle = host_hint_type_op})
}

@(private = "file")
write_rect_json :: proc(b: ^strings.Builder, r: dagda.Rect) {
	fmt.sbprintf(b, `{{"x":%.2f,"y":%.2f,"width":%.2f,"height":%.2f}}`, r.x, r.y, r.width, r.height)
}

@(private = "package")
host_hints_op :: proc(ctx: rawptr, frame: dagda.Frame, req: driver.Request) -> (reply: string, applied: bool) {
	h := (^Host)(ctx)
	if h.keytips.active {
		if blocked, _ := keytips_blocked(h); blocked {
			_ = keytips_leave(h)
		}
	}
	b: strings.Builder
	strings.builder_init(&b)

	prefix_buf: [KEYTIP_MAX_KEYS]u8
	for i in 0 ..< h.keytips.prefix_len {
		prefix_buf[i] = ascii_upper(h.keytips.prefix[i])
	}
	prefix_str := string(prefix_buf[:h.keytips.prefix_len])
	always_show := menu_always_show_access_keys(h)
	menu_open := menu_is_open(&h.menu)

	strings.write_string(&b, `{"ok":true,"active":`)
	strings.write_string(&b, h.keytips.active ? "true" : "false")
	strings.write_string(&b, `,"prefix":`)
	driver.write_json_string(&b, prefix_str)
	strings.write_string(&b, `,"always_show_access_keys":`)
	strings.write_string(&b, always_show ? "true" : "false")
	fmt.sbprintf(&b, `,"level":%d,"menu_bar_focus":%d,"menu_open":%s,"hints":[`, h.keytips.level, h.keytips.bar_focus, menu_open ? "true" : "false")

	first := true

	// 1. Open menu level item mnemonics.
	if menu_open {
		level := menu_key_level(h)
		items := menu_level_items(h, level)
		popup := menu_level_rect(h, level)
		for item, i in items {
			disp, key, _, _, is_explicit := menu_parse_mnemonic_alloc(item.text, menu_item_explicit_access_key(h, item.info.id), false)
			if !is_explicit || key == 0 {
				continue
			}
			if !first { strings.write_byte(&b, ',') }
			first = false
			k_arr := [1]u8{ascii_upper(key)}
			k_str := string(k_arr[:])
			ir := menu_level_item_rect(h, level, popup, i)
			strings.write_string(&b, `{"kind":"item","keys":`)
			driver.write_json_string(&b, k_str)
			strings.write_string(&b, `,"remaining":`)
			driver.write_json_string(&b, k_str)
			strings.write_string(&b, `,"label":`)
			driver.write_json_string(&b, disp)
			fmt.sbprintf(&b, `,"id":%d,"role":`, item.info.id)
			driver.write_json_string(&b, item.info.role)
			fmt.sbprintf(&b, `,"enabled":%s,"visible":true,"bounds":`, item.enabled ? "true" : "false")
			write_rect_json(&b, ir)
			strings.write_byte(&b, '}')
		}
	} else if h.keytips.active || always_show {
		// 2. Top-level menu bar mnemonics (level 0, at root prefix).
		if h.keytips.level == 0 && h.keytips.prefix_len == 0 && menu_bar_visible(h) {
			for m, i in h.app.menus {
				disp, key, _, _, _ := menu_parse_mnemonic_alloc(m.text, menu_explicit_access_key(h, i), true)
				if key == 0 {
					continue
				}
				if !first { strings.write_byte(&b, ',') }
				first = false
				k_arr := [1]u8{ascii_upper(key)}
				k_str := string(k_arr[:])
				tr := menu_bar_title_rect(h, i)
				strings.write_string(&b, `{"kind":"menu","keys":`)
				driver.write_json_string(&b, k_str)
				strings.write_string(&b, `,"remaining":`)
				driver.write_json_string(&b, k_str)
				strings.write_string(&b, `,"label":`)
				driver.write_json_string(&b, disp)
				fmt.sbprintf(&b, `,"menu_index":%d,"enabled":true,"visible":true,"bounds":`, i)
				write_rect_json(&b, tr)
				strings.write_byte(&b, '}')
			}
		}

		// 3. Matching KeyTip badges (when active).
		if h.keytips.active {
			for kt in h.app.key_tips {
				if kt.level != h.keytips.level {
					continue
				}
				norm: [KEYTIP_MAX_KEYS]u8
				n, ok := keytip_normalize_keys(kt.keys, &norm)
				if !ok || n <= h.keytips.prefix_len {
					continue
				}
				match := true
				for k in 0 ..< h.keytips.prefix_len {
					if norm[k] != h.keytips.prefix[k] {
						match = false
						break
					}
				}
				if !match {
					continue
				}
				enabled := keytip_target_enabled(h, kt)
				if !enabled {
					continue
				}
				if !first { strings.write_byte(&b, ',') }
				first = false
				full_buf, rem_buf: [KEYTIP_MAX_KEYS]u8
				for k in 0 ..< n {
					full_buf[k] = ascii_upper(norm[k])
				}
				rem_len := n - h.keytips.prefix_len
				for k in 0 ..< rem_len {
					rem_buf[k] = ascii_upper(norm[h.keytips.prefix_len + k])
				}
				el, has_el := keytip_target_element(h, kt)
				vis := has_el && el.bounds.width > 0 && el.bounds.height > 0

				strings.write_string(&b, `{"kind":"keytip","keys":`)
				driver.write_json_string(&b, string(full_buf[:n]))
				strings.write_string(&b, `,"remaining":`)
				driver.write_json_string(&b, string(rem_buf[:rem_len]))
				fmt.sbprintf(&b, `,"id":%d,"role":`, has_el ? el.info.id : kt.id)
				driver.write_json_string(&b, has_el ? el.info.role : "")
				strings.write_string(&b, `,"action":`)
				driver.write_json_string(&b, kt.action)
				fmt.sbprintf(&b, `,"enabled":true,"visible":%s,"bounds":`, vis ? "true" : "false")
				write_rect_json(&b, vis ? el.bounds : dagda.Rect{})
				if kt.opens != 0 {
					fmt.sbprintf(&b, `,"opens":%d`, kt.opens)
				}
				strings.write_byte(&b, '}')
			}
		}
	}

	strings.write_string(&b, `]}`)
	return strings.to_string(b), false
}

@(private = "file")
hint_type_error :: proc(code, detail: string) -> string {
	b: strings.Builder
	strings.builder_init(&b)
	strings.write_string(&b, `{"ok":false,"error":`)
	driver.write_json_string(&b, code)
	strings.write_string(&b, `,"detail":`)
	driver.write_json_string(&b, detail)
	strings.write_byte(&b, '}')
	return strings.to_string(b)
}

// keytips_validate_sequence dry-runs keys_str against h (assuming hints will
// be opened first when will_open is true) without mutating host state or
// invoking any command/action. Ensures malformed bytes, unmatched keys, or
// extra keys after a completed invocation never produce partial side effects.
//
// A tip that opens a level (#322) ends the dry run: the keys after it belong
// to a frame that does not exist until its target has run. used is then the
// number of keys up to and including that tip, and the caller validates the
// rest once it has typed those and rebuilt. Otherwise used is len(keys_str).
@(private = "file")
keytips_validate_sequence :: proc(h: ^Host, keys_str: string, will_open: bool) -> (err_code, err_detail: string, used: int) {
	for i in 0 ..< len(keys_str) {
		if !is_mnemonic_alnum(keys_str[i]) {
			return "Malformed_Request", "hint keys must be ASCII letters or digits", 0
		}
	}

	sim_menu_open := menu_is_open(&h.menu)
	sim_level := 0
	sim_items: []Menu_Item
	sim_hi := -1
	sim_chain: [MENU_MAX_DEPTH]dagda.Object_Id
	sim_prefix: [KEYTIP_MAX_KEYS]u8
	sim_prefix_len := 0
	sim_tip_level := 0

	if sim_menu_open {
		sim_level = menu_key_level(h)
		sim_items = menu_level_items(h, sim_level)
		hi, has_hi, _ := menu_level_highlight(h, sim_level)
		sim_hi = has_hi ? hi : -1
		for k in 0 ..< min(sim_level, MENU_MAX_DEPTH) {
			sim_chain[k] = h.menu.sub[k].parent_id
		}
	} else if h.keytips.active {
		sim_tip_level = h.keytips.level
		sim_prefix_len = h.keytips.prefix_len
		for k in 0 ..< sim_prefix_len {
			sim_prefix[k] = h.keytips.prefix[k]
		}
	} else if !will_open {
		return "Hints_Not_Active", "hints are not active; pass \"open\":true or tap Alt first", 0
	}

	for i in 0 ..< len(keys_str) {
		c := ascii_lower(keys_str[i])
		if sim_menu_open {
			idx, unique := menu_item_find_by_mnemonic(h, sim_items, c, sim_hi)
			if idx < 0 {
				return "Hint_Not_Found", fmt.tprintf("no hint matches %q", keys_str[:i + 1]), 0
			}
			if !unique {
				sim_hi = idx
				continue
			}
			item_id := sim_items[idx].info.id
			in_chain := false
			for k in 0 ..< min(sim_level, MENU_MAX_DEPTH) {
				if sim_chain[k] == item_id {
					in_chain = true
					break
				}
			}
			if sub_items, has_sub := menu_submenu_items(h, item_id); has_sub {
				if sim_level < MENU_MAX_DEPTH && !in_chain {
					sim_chain[sim_level] = item_id
					sim_level += 1
					sim_items = sub_items
					sim_hi = menu_first_enabled(sub_items)
				}
				continue
			}
			// Unique command item: would invoke here.
			if i + 1 < len(keys_str) {
				return "Hint_Extra_Keys", "hint sequence has extra keys after a completed action", 0
			}
			return "", "", len(keys_str)
		}

		if sim_prefix_len >= KEYTIP_MAX_KEYS {
			return "Hint_Not_Found", fmt.tprintf("no hint matches %q", keys_str[:i + 1]), 0
		}
		cand: [KEYTIP_MAX_KEYS]u8
		for k in 0 ..< sim_prefix_len {
			cand[k] = sim_prefix[k]
		}
		cand[sim_prefix_len] = c
		cand_len := sim_prefix_len + 1

		exact_idx := -1
		has_longer := false
		for kt, j in h.app.key_tips {
			if kt.level != sim_tip_level || !keytip_target_enabled(h, kt) {
				continue
			}
			norm: [KEYTIP_MAX_KEYS]u8
			n, ok := keytip_normalize_keys(kt.keys, &norm)
			if !ok || n < cand_len {
				continue
			}
			match := true
			for k in 0 ..< cand_len {
				if norm[k] != cand[k] {
					match = false
					break
				}
			}
			if !match {
				continue
			}
			if n == cand_len {
				if exact_idx < 0 {
					exact_idx = j
				}
			} else {
				has_longer = true
			}
		}

		if exact_idx >= 0 && !has_longer {
			if h.app.key_tips[exact_idx].opens != 0 {
				return "", "", i + 1
			}
			if i + 1 < len(keys_str) {
				return "Hint_Extra_Keys", "hint sequence has extra keys after a completed action", 0
			}
			return "", "", len(keys_str)
		}
		if has_longer {
			sim_prefix[sim_prefix_len] = c
			sim_prefix_len = cand_len
			continue
		}
		if sim_tip_level == 0 && sim_prefix_len == 0 && menu_bar_visible(h) {
			if m_idx := menu_find_by_mnemonic(h, c); m_idx >= 0 {
				sim_menu_open = true
				sim_level = 0
				sim_items = h.app.menus[m_idx].items
				sim_hi = menu_first_enabled(sim_items)
				continue
			}
		}
		return "Hint_Not_Found", fmt.tprintf("no hint matches %q", keys_str[:i + 1]), 0
	}

	return "", "", len(keys_str)
}

@(private = "package")
host_hint_type_op :: proc(ctx: rawptr, frame: dagda.Frame, req: driver.Request) -> (reply: string, applied: bool) {
	h := (^Host)(ctx)
	// Level changes this op makes reach App.on_key_tip_level as .Driver (#325).
	prev_origin := h.keytips.origin
	h.keytips.origin = .Driver
	defer h.keytips.origin = prev_origin

	open_req := false
	has_open := false
	if raw_open, ok_open := req.obj["open"]; ok_open {
		bval, is_bool := raw_open.(json.Boolean)
		if !is_bool {
			return hint_type_error("Malformed_Request", `"open" must be a boolean`), false
		}
		open_req = bool(bval)
		has_open = true
	}
	keys_str, has_keys := driver.get_string(req.obj, "keys")
	step_str, has_step := driver.get_string(req.obj, "step")

	if !has_open && !has_keys && !has_step {
		return hint_type_error("Malformed_Request", `expected "keys", "open", or "step"`), false
	}

	if has_step {
		switch step_str {
		case "back":
			if !h.keytips.active {
				return hint_type_error("Hints_Not_Active", "hints are not active"), false
			}
			keytips_step_back(h)
		case "cancel":
			_ = keytips_leave(h)
			_ = menu_close(h)
		case:
			return hint_type_error("Malformed_Request", `unknown "step" value (expected "back" or "cancel")`), false
		}
		// The app hears the level change and rebuilds here (#325), so the
		// reply and the next command see the frame it leaves (a list it
		// drew for the level it closed, say).
		if keytips_flush_level_events(h) && !host_rebuild_cb(h) {
			return hint_type_error("Rebuild_Failed", fmt.tprintf("the app could not rebuild after step %q", step_str)), true
		}
		return host_hint_type_reply(h, false, true, "", 0, ""), false
	}

	if h.keytips.active {
		if blocked, reason := keytips_blocked(h); blocked {
			_ = keytips_leave(h)
			return hint_type_error("Hints_Blocked", reason), false
		}
	}

	will_open := has_open && open_req && !h.keytips.active && !menu_is_open(&h.menu)
	if will_open {
		if blocked, reason := keytips_blocked(h); blocked {
			return hint_type_error("Hints_Blocked", reason), false
		}
		if !keytips_can_open(h) {
			return hint_type_error("Hints_Unavailable", "no menu bar or key tips are declared"), false
		}
	}

	// Validate the key sequence before opening hints or dispatching any
	// action so malformed or overlong input causes zero side effects. A
	// sequence that crosses levels (#322) is validated one level at a time,
	// each against the frame its level lands on: used is how many keys the
	// current level takes.
	used := 0
	if has_keys && len(keys_str) > 0 {
		err_code, err_detail: string
		err_code, err_detail, used = keytips_validate_sequence(h, keys_str, will_open)
		if len(err_code) > 0 {
			return hint_type_error(err_code, err_detail), false
		}
	}

	if will_open {
		_ = keytips_enter(h)
	}

	if !has_keys || len(keys_str) == 0 {
		// Opening hints is a level change too (#325); a rebuild the app asks
		// for runs after the reply.
		return host_hint_type_reply(h, false, true, "", 0, ""), keytips_flush_level_events(h)
	}

	invoked := false
	any_matched := false
	needs_rebuild := false
	last_kind := ""
	last_id: dagda.Object_Id = 0
	last_action := ""

	done := 0
	for done < len(keys_str) {
		opened := false
		for i in done ..< done + used {
			res := keytips_type_char(h, keys_str[i], .Driver)
			if !res.matched {
				return hint_type_error("Hint_Not_Found", fmt.tprintf("no hint matches %q", keys_str[:i + 1])), needs_rebuild
			}
			any_matched = true
			last_kind = res.kind
			last_id = res.id
			// Copied: a later level's rebuild may free the frame text it borrows.
			last_action = strings.clone(res.action, context.temp_allocator)
			if res.needs_rebuild {
				needs_rebuild = true
			}
			invoked = res.invoked
			opened = res.opened
			if res.invoked {
				break
			}
		}
		done += used
		if done >= len(keys_str) {
			break
		}
		// More keys follow a tip that opened a level: build the frame its
		// target left, then check the rest against it before typing any of it.
		// What the earlier levels ran stays run; the error says where it stopped.
		if !opened {
			return hint_type_error("Hint_Extra_Keys", "hint sequence has extra keys after a completed action"), needs_rebuild
		}
		if !host_rebuild_cb(h) {
			return hint_type_error("Rebuild_Failed", fmt.tprintf("the app could not rebuild after %q", keys_str[:done])), true
		}
		if !h.keytips.active {
			return hint_type_error("Hints_Not_Active", fmt.tprintf("hints closed after %q", keys_str[:done])), true
		}
		err_code, err_detail: string
		err_code, err_detail, used = keytips_validate_sequence(h, keys_str[done:], false)
		if len(err_code) > 0 {
			return hint_type_error(err_code, fmt.tprintf("after %q, at level %d: %s", keys_str[:done], h.keytips.level, err_detail)), true
		}
	}

	// Without a rebuild to come, level changes are delivered now (#325);
	// otherwise the rebuild after the reply delivers them.
	if !needs_rebuild {
		needs_rebuild = keytips_flush_level_events(h)
	}
	return host_hint_type_reply(h, invoked, any_matched, last_kind, last_id, last_action), needs_rebuild
}

@(private = "file")
host_hint_type_reply :: proc(
	h: ^Host,
	invoked, matched: bool,
	kind: string,
	id: dagda.Object_Id,
	action: string,
) -> string {
	b: strings.Builder
	strings.builder_init(&b)
	prefix_buf: [KEYTIP_MAX_KEYS]u8
	for i in 0 ..< h.keytips.prefix_len {
		prefix_buf[i] = ascii_upper(h.keytips.prefix[i])
	}
	fmt.sbprintf(&b, `{{"ok":true,"active":%s,"level":%d,"menu_open":%s,"prefix":`,
		h.keytips.active ? "true" : "false",
		h.keytips.level,
		menu_is_open(&h.menu) ? "true" : "false",
	)
	driver.write_json_string(&b, string(prefix_buf[:h.keytips.prefix_len]))
	fmt.sbprintf(&b, `,"matched":%s,"invoked":%s`, matched ? "true" : "false", invoked ? "true" : "false")
	if len(kind) > 0 {
		strings.write_string(&b, `,"kind":`)
		driver.write_json_string(&b, kind)
	}
	if invoked || kind == "item" || kind == "keytip" {
		fmt.sbprintf(&b, `,"id":%d`, id)
	}
	if len(action) > 0 {
		strings.write_string(&b, `,"action":`)
		driver.write_json_string(&b, action)
	}
	strings.write_byte(&b, '}')
	return strings.to_string(b)
}
