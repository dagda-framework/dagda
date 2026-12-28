package sdlhost

import "core:c"
import "core:math"
import "core:unicode/utf8"
import "dagda:dagda"
import "dagda:dagda/icons"
import sdl "vendor:sdl3"

// Menu_Item describes one command inside a menu bar menu or a context menu.
// The app owns the command ID, semantic role, label text, and enabled state.
// Choosing an enabled item locally closes the popup and dispatches .Activate
// through App.handle with current_action_origin() == .Local.
Menu_Item :: struct {
	info:    dagda.Object_Info,
	text:    string,
	enabled: bool,
}

// Menu_Icon binds an optional bundled icon to an app-owned menu item ID in a
// borrowed table (sdlhost.App.menu_icons), so Menu_Item keeps its existing
// shape (positional literals included). First entry with icon != .None wins.
// When an item is also checked in App.menu_checks, the check mark takes
// precedence in the leading gutter.
Menu_Icon :: struct {
	id:   dagda.Object_Id,
	icon: icons.Icon,
}

// Menu describes one top-level menu in the window's menu bar.
Menu :: struct {
	text:  string,
	items: []Menu_Item,
}

// Context_Menu binds a slice of commands to a stable element ID (for example,
// a slide row). Secondary-clicking that element, or pressing Shift+F10 or the
// Menu key while it has keyboard focus, opens this menu without moving
// keyboard focus or ending the live text session. An element that cannot
// take focus, such as an object selected on a canvas, opens its menu from
// the keyboard when App.context_menu_target names it (#265).
//
// On an editable field (#276) the menu acts where it was opened: a secondary
// click in the focused field moves the caret to the click unless it lands in
// the selection, the keys open the menu below the caret, and on a misspelled
// word the spelling rows come first. sdlhost.current_context_menu_text
// reports the field offset and word. A document field (spell-checked, or in
// App.context_menu_focus_targets) takes text focus and the caret from a
// secondary click, and its menu does not open during an IME composition;
// any other field keeps the slide-row behaviour and leaves focus where it is.
Context_Menu :: struct {
	target_id: dagda.Object_Id,
	items:     []Menu_Item,
}

// Standard_Shortcut identifies an opt-in platform-standard keyboard shortcut
// that an app may bind to a menu-bar item via App.menu_shortcuts. On Windows
// and Linux these map to Ctrl+P, Ctrl+S, Ctrl+F, Ctrl+N, Ctrl+O, Ctrl+Shift+S,
// Ctrl+B, Ctrl+I, and Ctrl+U; on macOS they map to Command+P, Command+S,
// Command+F, Command+N, Command+O, Command+Shift+S, Command+B, Command+I, and
// Command+U. Save and Save_As are told apart by Shift alone: primary+S is only
// ever Save and primary+Shift+S is only ever Save_As, so both may be bound at
// once. The zero value (.None) leaves a backing-array slot unbound so a
// host-thread builder can clear a binding in place without relying on a
// sentinel Object_Id (Object_Id 0 is valid).
// New values are appended, so existing values keep their numbers.
//
// Undo names the host's built-in undo chord (primary+Z: Ctrl+Z, or Command+Z
// on macOS) for display only. Binding it to an item, typically Edit > Undo,
// shows the chord on that row and in any dagda.Tooltip whose command is that
// item, including driver inspect. The key itself keeps its existing route:
// the focused text field undoes first, then App.on_undo. The binding never
// activates the item, so one press still undoes exactly once.
Standard_Shortcut :: enum {
	None,
	Print,
	Save,
	Find,
	New,
	Open,
	Save_As,
	Bold,
	Italic,
	Underline,
	Undo,
}

// Menu_Shortcut associates a standard keyboard shortcut with an app-owned
// menu-bar item ID. Bindings are scoped to the receiving window and resolved
// against its current App.menus on each frame and key event.
Menu_Shortcut :: struct {
	item_id:  dagda.Object_Id,
	shortcut: Standard_Shortcut,
}

Menu_Popup_Kind :: enum {
	None,
	Menu_Bar,
	Context,
}

Menu_State :: struct {
	kind:            Menu_Popup_Kind,
	menu_index:      int,
	context_index:   int,
	context_id:      dagda.Object_Id,
	anchor:          dagda.Point,
	highlighted:     int,
	has_highlighted: bool,
	highlighted_id:  dagda.Object_Id,
	mouse_pos:       dagda.Point,
	has_mouse:       bool,
	// Set when a MOUSE_BUTTON_DOWN was consumed by the menu bar or popup so
	// the matching MOUSE_BUTTON_UP is also swallowed cleanly.
	swallow_up:         bool,
	// True when the current popup was opened via keyboard (Alt+letter, Alt tap,
	// F10, Ctrl+F2) so mnemonic underlines show inside the open popup.
	opened_by_keyboard: bool,
	// Open submenus below the top popup: sub[k] is level k+1, opened by the
	// highlighted item of level k (see submenu.odin).
	depth:              int,
	sub:                [MENU_MAX_DEPTH]Menu_Level,
	// A field's context menu (#276): spelling rows at the top of level 0
	// (0 when none) with the first Ignore row's index, and the field
	// offset the menu was opened at (field_menu.odin).
	spell_rows:         int,
	spell_ignore_row:   int,
	// A selectable read-only label's context menu (#341): host-owned Copy
	// (and Select All when standalone) rows at the top of level 0.
	label_sel_rows:     int,
	text:               Context_Menu_Text,
	has_text:           bool,
}

MENU_BAR_HEIGHT :: f32(32)
MENU_TITLE_PAD_X :: f32(12)
MENU_TITLE_MIN_W :: f32(56)
MENU_TITLE_GAP :: f32(4)
MENU_TITLE_Y :: f32(2)
MENU_TITLE_H :: f32(28)
MENU_FONT_PX :: f32(15)
MENU_ITEM_HEIGHT :: f32(30)
MENU_POPUP_PAD_Y :: f32(4)
MENU_POPUP_MIN_W :: f32(180)
MENU_ITEM_PAD_X :: f32(16)
MENU_SHORTCUT_GAP :: f32(24)
// Leading column reserved for check marks, only in a popup that has at least
// one item with a bound App.menu_checks entry.
MENU_CHECK_GUTTER :: f32(20)
MENU_CHECK_X :: f32(12) // mark's left edge from the item row's left edge
MENU_CHECK_W :: f32(12)
MENU_CHECK_H :: f32(9)

menu_shortcut_label :: proc(sc: Standard_Shortcut) -> string {
	when ODIN_OS == .Darwin {
		switch sc {
		case .None:
			return ""
		case .Print:
			return "Cmd+P"
		case .Save:
			return "Cmd+S"
		case .Find:
			return "Cmd+F"
		case .New:
			return "Cmd+N"
		case .Open:
			return "Cmd+O"
		case .Save_As:
			return "Cmd+Shift+S"
		case .Bold:
			return "Cmd+B"
		case .Italic:
			return "Cmd+I"
		case .Underline:
			return "Cmd+U"
		case .Undo:
			return "Cmd+Z"
		}
	} else {
		switch sc {
		case .None:
			return ""
		case .Print:
			return "Ctrl+P"
		case .Save:
			return "Ctrl+S"
		case .Find:
			return "Ctrl+F"
		case .New:
			return "Ctrl+N"
		case .Open:
			return "Ctrl+O"
		case .Save_As:
			return "Ctrl+Shift+S"
		case .Bold:
			return "Ctrl+B"
		case .Italic:
			return "Ctrl+I"
		case .Underline:
			return "Ctrl+U"
		case .Undo:
			return "Ctrl+Z"
		}
	}
	return ""
}

// menu_shortcut_from_key_event maps a key press to the shortcut whose bound
// item it activates. It never returns .Undo: primary+Z stays with the text
// field and App.on_undo (see host_dispatch_key_event).
menu_shortcut_from_key_event :: proc(ev: ^sdl.Event) -> (sc: Standard_Shortcut, ok: bool) {
	if ev.type != .KEY_DOWN || ev.key.repeat {
		return .None, false
	}
	if !has_primary_modifier(ev.key.mod) {
		return .None, false
	}
	// Shift selects Save_As on S and no shortcut on any other key, so
	// primary+S stays Save and primary+Shift+S is never Save.
	if (ev.key.mod & sdl.KMOD_SHIFT) != {} {
		if ev.key.key == sdl.K_S {
			return .Save_As, true
		}
		return .None, false
	}
	switch ev.key.key {
	case sdl.K_P:
		return .Print, true
	case sdl.K_S:
		return .Save, true
	case sdl.K_F:
		return .Find, true
	case sdl.K_N:
		return .New, true
	case sdl.K_O:
		return .Open, true
	case sdl.K_B:
		return .Bold, true
	case sdl.K_I:
		return .Italic, true
	case sdl.K_U:
		return .Underline, true
	}
	return .None, false
}

menu_shortcuts_claims :: proc(shortcuts: []Menu_Shortcut, item_id: dagda.Object_Id, sc: Standard_Shortcut) -> bool {
	if sc == .None {
		return false
	}
	for entry in shortcuts {
		if entry.shortcut == sc && entry.item_id == item_id {
			return true
		}
	}
	return false
}

// menu_resolve_shortcut resolves a standard shortcut against the window's
// current menu bar items by item_id. If two different menu-bar items in the
// current frame claim the same shortcut, neither matches (conflict suppression).
menu_resolve_shortcut :: proc(h: ^Host, sc: Standard_Shortcut) -> (item: Menu_Item, ok: bool) {
	if sc == .None || len(h.app.menus) == 0 || len(h.app.menu_shortcuts) == 0 {
		return {}, false
	}
	// Context menus never take shortcuts. Items inside menu bar submenus do;
	// a row that opens a submenu is not a command and never matches. An item
	// reached twice through a shared submenu is still one item.
	found := false
	matched: Menu_Item
	w := Menu_Walk{root_limit = len(h.app.menus)}
	for v in menu_walk_next(h, &w) {
		it := v.item
		if !menu_shortcuts_claims(h.app.menu_shortcuts, it.info.id, sc) {
			continue
		}
		if menu_item_is_submenu(h, it.info.id) {
			continue
		}
		if found {
			if matched.info.id == it.info.id {
				continue
			}
			return {}, false
		}
		found = true
		matched = it
	}
	if !found || w.failed {
		return {}, false // a walk that could not run matches nothing
	}
	return matched, true
}

// menu_item_shortcut_label returns the platform shortcut text to render at the
// trailing edge of a menu item row (menu bar or context menu), or "" when the item has no unique
// non-conflicting binding in the current frame. Disabled items still receive
// their shortcut label.
//
// A standard shortcut shows the active binding of its dagda.* action, so a
// user rebinding shows on the row. An item mapped in App.action_controls
// shows the binding of its action that is active for the current focus
// (#178). The strings are stable for the process's life.
menu_item_shortcut_label :: proc(h: ^Host, item_id: dagda.Object_Id) -> string {
	for entry in h.app.menu_shortcuts {
		if entry.shortcut == .None || entry.item_id != item_id {
			continue
		}
		if resolved, ok := menu_resolve_shortcut(h, entry.shortcut); ok && resolved.info.id == item_id {
			if entry.shortcut == .Undo {
				return menu_shortcut_label(.Undo) // display only; see Standard_Shortcut
			}
			if l := keymap_action_label(h, standard_action_name(entry.shortcut), "", false); len(l) > 0 {
				return l
			}
		}
	}
	return keymap_control_label(h, item_id)
}

// menu_item_checked returns the checked state bound to a menu item in
// App.menu_checks (first bound entry wins), or ok=false for an ordinary
// command.
menu_item_checked :: proc(h: ^Host, item_id: dagda.Object_Id) -> (checked: bool, ok: bool) {
	return dagda.menu_check_lookup(h.app.menu_checks, item_id)
}

// menu_item_icon returns the bundled icon bound to item_id in App.menu_icons
// (first entry with icon != .None wins), or .None when unbound (#442).
menu_item_icon :: proc(h: ^Host, item_id: dagda.Object_Id) -> icons.Icon {
	for entry in h.app.menu_icons {
		if entry.id == item_id && entry.icon != .None {
			return entry.icon
		}
	}
	return .None
}

// menu_items_has_icon reports whether any item in a popup carries a leading
// bundled icon (#442).
menu_items_has_icon :: proc(h: ^Host, items: []Menu_Item) -> bool {
	if len(h.app.menu_icons) == 0 {
		return false
	}
	for item in items {
		if menu_item_icon(h, item.info.id) != .None {
			return true
		}
	}
	return false
}

menu_items_leading_gutter :: proc(h: ^Host, items: []Menu_Item) -> bool {
	return menu_items_checkable(h, items) || menu_items_has_icon(h, items)
}

// menu_items_checkable reports whether any item in a popup has a bound
// checked state, which is when the popup reserves its check column.
menu_items_checkable :: proc(h: ^Host, items: []Menu_Item) -> bool {
	if len(h.app.menu_checks) == 0 {
		return false
	}
	for item in items {
		if _, ok := menu_item_checked(h, item.info.id); ok {
			return true
		}
	}
	return false
}

menu_is_open :: proc(m: ^Menu_State) -> bool {
	return m.kind != .None
}

// menu_bar_visible reports whether the menu bar is declared and not hidden by
// App.menus_hidden, or replaced by the macOS system menu bar (#352).
// Everything the person can see or reach in the bar (paint, title
// hit-testing, F10, Alt+<letter>, driver title entries) follows it.
menu_bar_visible :: proc(h: ^Host) -> bool {
	if len(h.app.menus) == 0 || native_menu_replaces_bar(h) {
		return false
	}
	return h.app.menus_hidden == nil || !h.app.menus_hidden^
}

// menu_bar_count is the number of menu-bar titles the person can reach:
// len(App.menus) when the bar is visible, otherwise 0.
menu_bar_count :: proc(h: ^Host) -> int {
	return menu_bar_visible(h) ? len(h.app.menus) : 0
}

menu_set_highlight :: proc(h: ^Host, items: []Menu_Item, index: int) {
	if index >= 0 && index < len(items) && items[index].enabled {
		h.menu.highlighted = index
		h.menu.has_highlighted = true
		h.menu.highlighted_id = items[index].info.id
	} else {
		h.menu.highlighted = -1
		h.menu.has_highlighted = false
		h.menu.highlighted_id = 0
	}
}

menu_close :: proc(h: ^Host) -> bool {
	if h.menu.kind == .None {
		return false
	}
	if h.overlay_motion.enabled {
		for level in 0 ..= h.menu.depth {
			if level < len(h.overlay_motion.menus) {
				rect := menu_level_rect(h, level)
				overlay_fade_capture_exit(h, &h.overlay_motion.menus[level], rect, overlay_draw_menu_level_cb, level)
			}
		}
	}
	h.menu.kind = .None
	h.menu.depth = 0
	h.menu.menu_index = 0
	h.menu.context_index = 0
	h.menu.context_id = 0
	h.menu.opened_by_keyboard = false
	field_menu_clear(h)
	label_sel_menu_clear(h)
	menu_set_highlight(h, nil, -1)
	h.needs_redraw = true
	host_sync_driver_frame(h)
	return true
}

menu_active_items :: proc(h: ^Host) -> []Menu_Item {
	switch h.menu.kind {
	case .None:
		return nil
	case .Menu_Bar:
		if h.menu.menu_index >= 0 && h.menu.menu_index < len(h.app.menus) {
			return h.app.menus[h.menu.menu_index].items
		}
	case .Context:
		if h.menu.spell_rows > 0 {
			return h.spell.menu.items[:]
		}
		if h.menu.label_sel_rows > 0 {
			return h.label_sel.menu.items[:]
		}
		if h.menu.context_index >= 0 && h.menu.context_index < len(h.app.context_menus) {
			return h.app.context_menus[h.menu.context_index].items
		}
	}
	return nil
}

menu_first_enabled :: proc(items: []Menu_Item) -> int {
	for item, i in items {
		if item.enabled {
			return i
		}
	}
	return -1
}

menu_last_enabled :: proc(items: []Menu_Item) -> int {
	for i := len(items) - 1; i >= 0; i -= 1 {
		if items[i].enabled {
			return i
		}
	}
	return -1
}

menu_step_enabled :: proc(items: []Menu_Item, current: int, delta: int) -> int {
	n := len(items)
	if n == 0 {
		return -1
	}
	if current < 0 || current >= n {
		return delta >= 0 ? menu_first_enabled(items) : menu_last_enabled(items)
	}
	step := delta >= 0 ? 1 : -1
	for k in 1 ..= n {
		idx := (current + k * step + n * 2) % n
		if items[idx].enabled {
			return idx
		}
	}
	return -1
}

menu_find_context :: proc(contexts: []Context_Menu, id: dagda.Object_Id) -> int {
	for ctx, i in contexts {
		if ctx.target_id == id {
			return i
		}
	}
	return -1
}

ascii_lower :: proc(b: u8) -> u8 {
	if b >= 'A' && b <= 'Z' {
		return b + ('a' - 'A')
	}
	return b
}

menu_find_by_letter :: proc(menus: []Menu, letter: u8) -> int {
	want := ascii_lower(letter)
	for m, i in menus {
		if len(m.text) > 0 && ascii_lower(m.text[0]) == want {
			return i
		}
	}
	return -1
}

menu_bar_title_rect :: proc(h: ^Host, index: int) -> dagda.Rect {
	if index < 0 || index >= menu_bar_count(h) {
		return {}
	}
	m := menu_metrics(h)
	x: f32 = 8
	for i in 0 ..= index {
		disp := menu_display_text_temp(h.app.menus[i].text)
		tw := font_measure_width_face(&h.font, disp, m.font_px, m.face)
		w := max(math.ceil(tw) + m.title_pad_x * 2, m.title_min_w)
		if i == index {
			return {x = x, y = m.title_y, width = w, height = m.title_h}
		}
		x += w + m.title_gap
	}
	return {}
}

menu_popup_rect :: proc(h: ^Host) -> dagda.Rect {
	items := menu_active_items(h)
	if h.menu.kind == .None || len(items) == 0 {
		return {}
	}
	m := menu_metrics(h)
	w := menu_items_width(h, items)
	ht := f32(len(items)) * m.item_h + m.popup_pad_y * 2 + menu_top_sep_total(h, len(items))

	vp_w := h.viewport.width > 0 ? h.viewport.width : 960
	vp_h := h.viewport.height > 0 ? h.viewport.height : 540
	w = min(w, vp_w)
	ht = min(ht, vp_h)

	x, y: f32
	switch h.menu.kind {
	case .None:
		return {}
	case .Menu_Bar:
		tr := menu_bar_title_rect(h, h.menu.menu_index)
		x = tr.x
		y = m.bar_h
	case .Context:
		x = h.menu.anchor.x
		y = h.menu.anchor.y
	}

	if x + w > vp_w {
		x = vp_w - w
	}
	if x < 0 {
		x = 0
	}
	if y + ht > vp_h {
		y = vp_h - ht
	}
	if y < 0 {
		y = 0
	}
	return {x = x, y = y, width = w, height = ht}
}

menu_popup_item_rect :: proc(h: ^Host, popup: dagda.Rect, item_index: int) -> dagda.Rect {
	items := menu_active_items(h)
	if item_index < 0 || item_index >= len(items) || popup.width <= 0 || popup.height <= 0 {
		return {}
	}
	m := menu_metrics(h)
	return {
		x      = popup.x + 2,
		y      = popup.y + m.popup_pad_y + f32(item_index) * m.item_h + menu_top_sep_before(h, item_index),
		width  = max(popup.width - 4, 0),
		height = m.item_h,
	}
}

menu_open_bar :: proc(h: ^Host, index: int, highlight_first: bool, opened_by_keyboard := false) {
	if index < 0 || index >= menu_bar_count(h) {
		return
	}
	was_bar_open := h.menu.kind == .Menu_Bar
	if was_bar_open && h.menu.depth > 0 && h.overlay_motion.enabled {
		for lvl in 1 ..= h.menu.depth {
			if lvl < len(h.overlay_motion.menus) {
				overlay_fade_capture_exit(h, &h.overlay_motion.menus[lvl], menu_level_rect(h, lvl), overlay_draw_menu_level_cb, lvl)
			}
		}
	}
	field_menu_clear(h)
	h.menu.kind = .Menu_Bar
	h.menu.depth = 0
	h.menu.menu_index = index
	h.menu.context_index = 0
	h.menu.context_id = 0
	h.menu.opened_by_keyboard = opened_by_keyboard
	items := h.app.menus[index].items
	menu_set_highlight(h, items, highlight_first ? menu_first_enabled(items) : -1)
	if was_bar_open {
		overlay_slot_settle_open(h, &h.overlay_motion.menus[0])
	} else {
		overlay_fade_open(h, &h.overlay_motion.menus[0])
	}
	h.needs_redraw = true
	host_sync_driver_frame(h)
}

menu_open_context :: proc(h: ^Host, ctx_index: int, anchor: dagda.Point, highlight_first: bool) {
	if ctx_index < 0 || ctx_index >= len(h.app.context_menus) {
		return
	}
	ctx := h.app.context_menus[ctx_index]
	field_menu_clear(h)
	h.menu.kind = .Context
	h.menu.depth = 0
	h.menu.context_index = ctx_index
	h.menu.context_id = ctx.target_id
	h.menu.anchor = anchor
	menu_set_highlight(h, ctx.items, highlight_first ? menu_first_enabled(ctx.items) : -1)
	overlay_fade_open(h, &h.overlay_motion.menus[0])
	h.needs_redraw = true
	host_sync_driver_frame(h)
}

// menu_open_keyboard_context opens the context menu Shift+F10 or the Menu key
// asks for: the focused field's or control's own Context_Menu, else the one
// bound to App.context_menu_target's answer (#265). It reports whether a
// menu opened; when none does, nothing changes.
menu_open_keyboard_context :: proc(h: ^Host) -> bool {
	if len(h.app.context_menus) == 0 {
		return false
	}
	focused_id, has_focus := dagda.Object_Id(0), false
	if h.text_edit.focused {
		focused_id, has_focus = h.text_edit.active_id, true
	} else if h.focus.has_focus {
		focused_id, has_focus = h.focus.focused_id, true
	}
	if has_focus {
		if ctx_idx := menu_find_context(h.app.context_menus, focused_id); ctx_idx >= 0 {
			anchor := dagda.Point{x = 16, y = menu_bar_visible(h) ? menu_metrics(h).bar_h + 8 : 16}
			if el, ok := dagda.find(h.frame, focused_id); ok {
				anchor = {x = el.bounds.x + 16, y = el.bounds.y + el.bounds.height}
			}
			menu_open_context(h, ctx_idx, anchor, true)
			return true
		}
	}
	if h.app.context_menu_target == nil {
		return false
	}
	target_id, ok := h.app.context_menu_target(h.app.user_data, focused_id, has_focus)
	if !ok {
		return false
	}
	ctx_idx := menu_find_context(h.app.context_menus, target_id)
	if ctx_idx < 0 {
		return false
	}
	el, found := dagda.find(h.frame, target_id)
	if !found || !host_in_modal(h, target_id) {
		return false
	}
	menu_open_context(h, ctx_idx, {x = el.bounds.x, y = el.bounds.y}, true)
	return true
}

menu_reconcile_highlight :: proc(h: ^Host, items: []Menu_Item) {
	if !h.menu.has_highlighted {
		menu_set_highlight(h, nil, -1)
		return
	}
	for item, i in items {
		if item.info.id == h.menu.highlighted_id {
			if item.enabled {
				menu_set_highlight(h, items, i)
			} else {
				menu_set_highlight(h, nil, -1)
			}
			return
		}
	}
	menu_set_highlight(h, nil, -1)
}

menu_reconcile :: proc(h: ^Host) {
	menu_reconcile_top(h)
	menu_reconcile_levels(h)
}

menu_reconcile_top :: proc(h: ^Host) {
	switch h.menu.kind {
	case .None:
		return
	case .Menu_Bar:
		// Closing here when the bar becomes hidden leaves keyboard focus and
		// the focused text session untouched, as for a vanished menu.
		if h.menu.menu_index < 0 || h.menu.menu_index >= menu_bar_count(h) {
			h.menu.kind = .None
			menu_set_highlight(h, nil, -1)
			return
		}
		menu_reconcile_highlight(h, h.app.menus[h.menu.menu_index].items)
	case .Context:
		idx := menu_find_context(h.app.context_menus, h.menu.context_id)
		_, row_found := dagda.find(h.frame, h.menu.context_id)
		if h.menu.label_sel_rows > 0 {
			if !row_found || !dagda.text_selectable(h.frame, h.menu.context_id) {
				h.menu.kind = .None
				h.menu.context_index = 0
				h.menu.context_id = 0
				label_sel_menu_clear(h)
				menu_set_highlight(h, nil, -1)
				return
			}
			h.menu.context_index = idx
			if !label_sel_menu_build_items(h) {
				h.menu.kind = .None
				h.menu.context_index = 0
				h.menu.context_id = 0
				label_sel_menu_clear(h)
				menu_set_highlight(h, nil, -1)
				return
			}
			menu_reconcile_highlight(h, menu_active_items(h))
			return
		}
		// A field menu's spelling rows belong to the text it opened on: any
		// change to that text, its version or its focus closes the menu.
		if idx < 0 || !row_found || (h.menu.spell_rows > 0 && !field_menu_spell_still_valid(h)) {
			h.menu.kind = .None
			h.menu.context_index = 0
			h.menu.context_id = 0
			field_menu_clear(h)
			menu_set_highlight(h, nil, -1)
			return
		}
		h.menu.context_index = idx
		if h.menu.spell_rows > 0 && !field_menu_build_items(h) {
			h.menu.kind = .None
			h.menu.context_index = 0
			h.menu.context_id = 0
			field_menu_clear(h)
			menu_set_highlight(h, nil, -1)
			return
		}
		menu_reconcile_highlight(h, menu_active_items(h))
	}
}

menu_activate_local :: proc(h: ^Host, id: dagda.Object_Id) -> bool {
	if h.app.handle == nil && h.app.on_action == nil {
		return false
	}
	local_action := Action_Dispatch{handler = h.app.handle, user_data = h.app.user_data, origin = .Local, host = h}
	return action_dispatch_trampoline(&local_action, id, .Activate)
}

menu_is_composing :: proc(h: ^Host) -> bool {
	return h.text_edit.focused && h.text_edit.session.composing
}

// menu_handle_key_event handles keyboard navigation/dismissal/activation while
// a popup is open, and when no popup is open and the IME is not composing,
// handles menu opening shortcuts (F10, Alt+<letter>, Shift+F10) and opt-in
// standard menu-bar shortcuts (App.menu_shortcuts).
menu_handle_key_event :: proc(h: ^Host, ev: ^sdl.Event) -> (consumed: bool, needs_rebuild: bool) {
	if ev.type == .WINDOW_FOCUS_LOST {
		keymap_cancel_pending(h)
		if menu_close(h) {
			h.needs_redraw = true
		}
		return false, false
	}

	if menu_is_open(&h.menu) {
		if ev.type != .KEY_DOWN {
			return true, false
		}
		// Arrows and Enter act on one open level: the deepest, or its parent's
		// level when the pointer opened it without highlighting a row.
		level := menu_key_level(h)
		items := menu_level_items(h, level)
		hi, has_hi, _ := menu_level_highlight(h, level)
		if !has_hi {
			hi = -1
		}

		switch ev.key.key {
		case sdl.K_ESCAPE:
			// Closes the whole chain, like choosing a command.
			_ = menu_close(h)
			return true, false

		case sdl.K_DOWN, sdl.K_UP:
			next := menu_step_enabled(items, hi, ev.key.key == sdl.K_DOWN ? +1 : -1)
			if next != hi {
				menu_level_set_highlight(h, level, items, next)
				menu_truncate(h, level)
				h.needs_redraw = true
			}
			return true, false

		case sdl.K_RIGHT:
			if hi >= 0 && hi < len(items) && items[hi].enabled && menu_item_opens(h, level, items[hi].info.id) {
				if h.menu.depth > level {
					// Opened by hover: move into it.
					sub := menu_level_items(h, level + 1)
					menu_level_set_highlight(h, level + 1, sub, menu_first_enabled(sub))
					h.needs_redraw = true
				} else {
					_ = menu_open_submenu(h, level, hi, true)
				}
				return true, false
			}
			if n := menu_bar_count(h); h.menu.kind == .Menu_Bar && n > 0 {
				next_menu := (h.menu.menu_index + 1) % n
				menu_open_bar(h, next_menu, h.menu.highlighted >= 0, h.menu.opened_by_keyboard)
			}
			return true, false

		case sdl.K_LEFT:
			if h.menu.depth > 0 {
				// Closes the deepest submenu; its parent row stays highlighted.
				menu_truncate(h, h.menu.depth - 1)
				return true, false
			}
			if n := menu_bar_count(h); h.menu.kind == .Menu_Bar && n > 0 {
				next_menu := (h.menu.menu_index - 1 + n) % n
				menu_open_bar(h, next_menu, h.menu.highlighted >= 0, h.menu.opened_by_keyboard)
			}
			return true, false

		case sdl.K_RETURN, sdl.K_KP_ENTER:
			if ev.key.repeat {
				return true, false
			}
			if hi >= 0 && hi < len(items) && items[hi].enabled {
				if menu_item_opens(h, level, items[hi].info.id) {
					if h.menu.depth > level {
						sub := menu_level_items(h, level + 1)
						menu_level_set_highlight(h, level + 1, sub, menu_first_enabled(sub))
						h.needs_redraw = true
					} else {
						_ = menu_open_submenu(h, level, hi, true)
					}
					return true, false
				}
				if menu_item_is_submenu(h, items[hi].info.id) {
					return true, false // inert: cannot open here, never a command
				}
				return true, menu_choose_item(h, items[hi].info.id, .Local)
			}
			return true, false
		}
		// Mnemonic letter/digit inside an open menu chooses the matching
		// enabled item (or opens its submenu, or cycles highlight on ties).
		if !ev.key.repeat && (ev.key.mod & (sdl.KMOD_CTRL | sdl.KMOD_ALT | sdl.KMOD_GUI)) == {} {
			if ch, ok := sdl_keycode_to_hint_char(ev.key.key); ok {
				res := keytips_type_char(h, ch, .Local)
				return true, res.needs_rebuild
			}
		}
		// All other keys are swallowed while a popup is open so nothing
		// reaches the underlying text field or buttons.
		return true, false
	}

	// Popup is closed. A key that continues a started key sequence (#178)
	// comes first; the keymap stage also ends a sequence when an IME
	// composes.
	if ev.type == .KEY_DOWN && h.keymap.pending_count > 0 || menu_is_composing(h) {
		if consumed, rebuild := keymap_handle_early(h, ev); consumed || rebuild {
			return consumed, rebuild
		}
	}
	// Check keyboard opening shortcuts unless IME is composing or a dialog is open.
	if ev.type != .KEY_DOWN || ev.key.repeat || menu_is_composing(h) || h.file_dialog.pending {
		return false, false
	}

	key := ev.key.key
	mod := ev.key.mod
	has_shift := (mod & sdl.KMOD_SHIFT) != {}
	has_alt := (mod & sdl.KMOD_ALT) != {}
	has_ctrl_gui := (mod & (sdl.KMOD_CTRL | sdl.KMOD_GUI)) != {}

	// Shift+F10 or the Menu key opens the context menu for the
	// keyboard-focused element (never the hovered row), else for the
	// element the app names in App.context_menu_target (#265).
	shift_f10 := key == sdl.K_F10 && has_shift && !has_alt && !has_ctrl_gui
	if shift_f10 || (key == sdl.K_APPLICATION && !has_alt && !has_ctrl_gui) {
		if menu_open_keyboard_context(h) {
			return true, false
		}
		if shift_f10 {
			return false, false
		}
	}

	// Unmodified F10 opens the first menu bar menu with its first enabled item highlighted.
	if key == sdl.K_F10 && !has_shift && !has_alt && !has_ctrl_gui {
		if menu_bar_visible(h) {
			menu_open_bar(h, 0, true, true)
			return true, false
		}
		return false, false
	}

	// Alt+<letter> opens the menu bar menu matching that mnemonic on Linux and
	// Windows. On macOS, Option (Alt) keeps its platform typing/navigation role.
	if !host_use_macos_menu_keys(h) && has_alt && !has_ctrl_gui && menu_bar_visible(h) {
		if ch, ok := sdl_keycode_to_hint_char(key); ok {
			idx := menu_find_by_mnemonic(h, ch)
			if idx >= 0 {
				menu_open_bar(h, idx, true, true)
				return true, false
			}
		}
	}

	// Standard opt-in menu-bar shortcuts (Print, Save, Find, New, Open, Save
	// As, Bold, Italic, Underline) are the dagda.* actions of the keymap:
	// their bindings, and any user rebinding, resolve here.
	return keymap_handle_early(h, ev)
}

// menu_hover_row moves the highlight to the row under the pointer in an open
// level. A row that opens a submenu opens it at once (keeping it if it is
// already open); any other enabled row closes deeper levels. A disabled row
// or the popup's padding clears the highlight only on the deepest level, so
// an open chain never loses the row that opened it.
menu_hover_row :: proc(h: ^Host, level: int, index: int) {
	items := menu_level_items(h, level)
	next := (index >= 0 && index < len(items) && items[index].enabled) ? index : -1
	if next < 0 {
		if level == h.menu.depth {
			if hi, has, _ := menu_level_highlight(h, level); has && hi >= 0 {
				menu_level_set_highlight(h, level, items, -1)
				h.needs_redraw = true
			}
		}
		return
	}
	id := items[next].info.id
	if menu_item_opens(h, level, id) {
		if h.menu.depth > level && h.menu.sub[level].parent_id == id {
			menu_truncate(h, level + 1)
		} else {
			_ = menu_open_submenu(h, level, next, false)
		}
		return
	}
	if hi, has, _ := menu_level_highlight(h, level); !has || hi != next {
		menu_level_set_highlight(h, level, items, next)
		h.needs_redraw = true
	}
	menu_truncate(h, level)
}

menu_hit_bar_title :: proc(h: ^Host, p: dagda.Point) -> int {
	for i in 0 ..< menu_bar_count(h) {
		if dagda.contains(menu_bar_title_rect(h, i), p) {
			return i
		}
	}
	return -1
}

menu_hit_popup_item :: proc(h: ^Host, p: dagda.Point) -> (in_popup: bool, item_index: int) {
	popup := menu_popup_rect(h)
	if !dagda.contains(popup, p) {
		return false, -1
	}
	items := menu_active_items(h)
	for i in 0 ..< len(items) {
		if dagda.contains(menu_popup_item_rect(h, popup, i), p) {
			return true, i
		}
	}
	return true, -1
}

// menu_handle_mouse_event handles menu bar clicks, popup clicks/hover/dismissal,
// and secondary-click context menu opening. Returns consumed=true when the host
// should not forward the event to text editing, canvas pointer gestures, or
// element activation.
menu_handle_mouse_event :: proc(h: ^Host, ev: ^sdl.Event) -> (consumed: bool, needs_rebuild: bool) {
	#partial switch ev.type {
	case .MOUSE_MOTION:
		p := dagda.Point{x = ev.motion.x, y = ev.motion.y}
		h.menu.mouse_pos = p
		h.menu.has_mouse = true
		if !menu_is_open(&h.menu) {
			return false, false
		}
		level, in_popup, item_idx := menu_hit_levels(h, p)
		if in_popup {
			menu_hover_row(h, level, item_idx)
			return true, false
		}
		if h.menu.kind == .Menu_Bar && menu_bar_visible(h) {
			if title_idx := menu_hit_bar_title(h, p); title_idx >= 0 && title_idx != h.menu.menu_index {
				menu_open_bar(h, title_idx, false)
				return true, true
			}
		}
		return true, false

	case .MOUSE_BUTTON_DOWN:
		p := dagda.Point{x = ev.button.x, y = ev.button.y}
		h.menu.mouse_pos = p
		h.menu.has_mouse = true

		if ev.button.button == sdl.BUTTON_LEFT {
			if menu_is_open(&h.menu) {
				level, in_popup, item_idx := menu_hit_levels(h, p)
				if in_popup {
					h.menu.swallow_up = true
					items := menu_level_items(h, level)
					if item_idx >= 0 && item_idx < len(items) && items[item_idx].enabled {
						item_id := items[item_idx].info.id
						if menu_item_opens(h, level, item_id) {
							// A row that opens a submenu is not a command.
							if !(h.menu.depth > level && h.menu.sub[level].parent_id == item_id) {
								_ = menu_open_submenu(h, level, item_idx, false)
							}
							return true, false
						}
						if menu_item_is_submenu(h, item_id) {
							return true, false // inert: cannot open here, never a command
						}
						return true, menu_choose_item(h, item_id, .Local)
					}
					return true, false
				}
				if title_idx := menu_hit_bar_title(h, p); title_idx >= 0 {
					h.menu.swallow_up = true
					if h.menu.kind == .Menu_Bar && h.menu.menu_index == title_idx {
						_ = menu_close(h)
					} else {
						menu_open_bar(h, title_idx, false)
					}
					return true, false
				}
				// Click outside closes the popup without disturbing focus/selection.
				h.menu.swallow_up = true
				_ = menu_close(h)
				return true, false
			}

			// No popup open: check menu bar title click.
			if title_idx := menu_hit_bar_title(h, p); title_idx >= 0 {
				h.menu.swallow_up = true
				menu_open_bar(h, title_idx, false)
				return true, false
			}
			return false, false
		}

		if ev.button.button == sdl.BUTTON_RIGHT {
			if h.pointer.active {
				pres := host_handle_pointer_cancel_event(h, ev)
				if pres.changed {
					needs_rebuild = true
				}
			}
			if len(h.app.context_menus) > 0 {
				if id, hit := dagda.hit_test(h.frame, p); hit {
					if ctx_idx := menu_find_context(h.app.context_menus, id); ctx_idx >= 0 {
						h.menu.swallow_up = true
						menu_open_context(h, ctx_idx, p, false)
						return true, needs_rebuild
					}
				}
			}
			if menu_is_open(&h.menu) {
				h.menu.swallow_up = true
				_ = menu_close(h)
				return true, needs_rebuild
			}
			return false, needs_rebuild
		}

	case .MOUSE_BUTTON_UP:
		if h.menu.swallow_up {
			h.menu.swallow_up = false
			return true, false
		}
		if menu_is_open(&h.menu) {
			return true, false
		}
	}

	return false, false
}

// host_driver_frame returns the frame exposed to external driver requests
// (inspect, invoke, hit-test). When no menus are declared it returns &h.frame
// directly; otherwise it returns &h.driver_frame, which appends menu bar titles
// and all menu/context-menu items (with actual bounds when open and zero bounds
// when closed) without turning them into Tab stops or canvas elements.
host_driver_frame :: proc(h: ^Host) -> ^dagda.Frame {
	// Hover and press change the active surface without a rebuild.
	host_refresh_surface_reports(h)
	if h.tray.active && h.tray.window_hidden {
		return &h.driver_frame
	}
	if len(h.app.menus) == 0 && len(h.app.context_menus) == 0 && len(h.dropdown_entries) == 0 && len(h.color_entries) == 0 && !spell_menu_active(h) && !tray_has_items(h.app.tray) && !label_sel_menu_active(h) {
		return &h.frame
	}
	return &h.driver_frame
}

// menu_id_used reports whether id is taken by a frame element, a menu or
// context menu item, an item of any bound submenu, a dropdown option, or a colour
// swatch. Menu items, submenu items, dropdown options and swatches share one
// ID namespace.
@(private = "file")
menu_id_used_non_submenu :: proc(
	elements: []dagda.Resolved_Element,
	menus: []Menu,
	contexts: []Context_Menu,
	id: dagda.Object_Id,
	options: []dagda.Dropdown_Option = nil,
	swatches: []dagda.Color_Swatch = nil,
) -> bool {
	for o in options {
		if o.info.id == id {
			return true
		}
	}
	for s in swatches {
		if s.info.id == id {
			return true
		}
	}
	for el in elements {
		if el.info.id == id {
			return true
		}
	}
	for m in menus {
		for item in m.items {
			if item.info.id == id {
				return true
			}
		}
	}
	for ctx in contexts {
		for item in ctx.items {
			if item.info.id == id {
				return true
			}
		}
	}
	return false
}

menu_id_used :: proc(elements: []dagda.Resolved_Element, menus: []Menu, contexts: []Context_Menu, submenus: []Submenu, id: dagda.Object_Id, options: []dagda.Dropdown_Option = nil, swatches: []dagda.Color_Swatch = nil) -> bool {
	if menu_id_used_non_submenu(elements, menus, contexts, id, options, swatches) {
		return true
	}
	for sub in submenus {
		for item in sub.items {
			if item.info.id == id {
				return true
			}
		}
	}
	return false
}

// menu_id_used_host is the host-side fast path for menu_id_used:
// when h.submenu_index is ready, it checks O(1) membership in
// h.submenu_index.child_ids (all nonempty submenu entries, including shadowed
// duplicates) instead of scanning h.app.submenus (#266).
@(private = "package")
menu_id_used_host :: proc(
	h: ^Host,
	elements: []dagda.Resolved_Element,
	id: dagda.Object_Id,
	extra_dropdowns: []dagda.Dropdown_Option = nil,
	extra_swatches: []dagda.Color_Swatch = nil,
) -> bool {
	if tray_id_used(h.app.tray, h.app.submenus, id) {
		return true
	}
	if !h.submenu_index.ready {
		return menu_id_used(elements, h.app.menus, h.app.context_menus, h.app.submenus, id, extra_dropdowns, extra_swatches)
	}
	if menu_id_used_non_submenu(elements, h.app.menus, h.app.context_menus, id, extra_dropdowns, extra_swatches) {
		return true
	}
	return id in h.submenu_index.child_ids
}

host_sync_driver_frame :: proc(h: ^Host) {
	h.frame_gen += 1
	// Both a rebuilt scene and opening/closing a popup can replace what is
	// under a stationary pointer. Refresh its shape without sending on_hover.
	h.hover.refresh_cursor = true
	dagda.frame_destroy(&h.driver_frame)
	clear(&h.driver_menu_checks)
	clear(&h.driver_menu_tree)
	clear(&h.driver_menu_access_keys)
	clear(&h.driver_menu_labels)
	if h.tray.active && h.tray.window_hidden {
		tray_sync_standalone_driver_frame(&h.driver_frame, &h.driver_menu_checks, &h.driver_menu_tree, &h.driver_menu_labels, h.app.tray, h.app.menu_checks, h.app.submenus)
		return
	}
	has_tray_items := tray_has_items(h.app.tray)
	if len(h.app.menus) == 0 && len(h.app.context_menus) == 0 && len(h.dropdown_entries) == 0 && len(h.color_entries) == 0 && !spell_menu_active(h) && !has_tray_items && !label_sel_menu_active(h) {
		return
	}
	if !h.submenu_index.ready && len(h.app.submenus) > 0 {
		menu_submenu_index_rebuild(h)
	}

	// Titles are listed only while the bar is visible; items always are,
	// including every reachable submenu item. Count visits and '&' label bytes
	// in a single pass.
	title_count := menu_bar_count(h)
	visits := 0
	amp_bytes := 0
	for m in h.app.menus[:title_count] {
		if menu_has_ampersand(m.text) {
			amp_bytes += len(m.text)
		}
	}
	{
		w: Menu_Walk
		for v in menu_walk_next(h, &w) {
			visits += 1
			if menu_has_ampersand(v.item.text) {
				amp_bytes += len(v.item.text)
			}
		}
		if w.failed {
			return // no driver frame rather than one missing submenu items
		}
	}
	tray_flat: [dynamic]Tray_Flat_Item
	tray_visits := 0
	if has_tray_items {
		tray_flat = tray_collect_flat(h.app.tray, h.app.menu_checks, h.app.submenus, context.temp_allocator)
		for f in tray_flat {
			if f.kind == .Separator {
				continue
			}
			tray_visits += 1
			if menu_has_ampersand(f.item.text) {
				amp_bytes += len(f.item.text)
			}
		}
	}
	spell_rows := spell_menu_active(h) ? len(h.spell.menu.rows) : 0
	label_sel_rows := label_sel_menu_active(h) ? h.label_sel.menu.row_count : 0
	total := len(h.frame.elements) + title_count + visits + tray_visits + len(h.dropdown_options) + len(h.color_swatches) + spell_rows + label_sel_rows

	elems, err := make([]dagda.Resolved_Element, total)
	if err != nil || len(elems) != total {
		delete(elems)
		return
	}
	// The side tables are sized once for every visit and checked for both
	// the error and the resulting length (an allocator can report no error
	// and hand back nothing), then filled by index and shrunk, which never
	// allocates. If either cannot be sized, no driver frame is published, as
	// for the element storage above, so inspect never reports partial state.
	has_checks := len(h.app.menu_checks) > 0 || (has_tray_items && len(h.app.tray.menu_checks) > 0)
	has_submenus := (h.submenu_index.ready ? len(h.submenu_index.bound) > 0 : len(h.app.submenus) > 0) || (has_tray_items && len(h.app.tray.submenus) > 0)
	all_menu_visits := visits + tray_visits
	if !menu_driver_size_table(&h.driver_menu_checks, has_checks ? all_menu_visits : 0) ||
	   !menu_driver_size_table(&h.driver_menu_tree, has_submenus ? all_menu_visits : 0) {
		clear(&h.driver_menu_checks)
		clear(&h.driver_menu_tree)
		delete(elems)
		return
	}
	n := copy(elems, h.frame.elements)
	// Drivers choose dropdown values by option ID; opening the list is the
	// person's presentation state, so a .List control offers no action here.
	for &el in elems[:n] {
		if e, ok := dagda.dropdown_of(h.frame, el.info.id); ok && e.kind == .List {
			el.actions = {}
		}
	}

	if amp_bytes > 0 {
		if rerr := reserve(&h.driver_menu_labels, amp_bytes); rerr != nil {
			clear(&h.driver_menu_checks)
			clear(&h.driver_menu_tree)
			clear(&h.driver_menu_access_keys)
			delete(elems)
			return
		}
	}
	has_explicit_access := amp_bytes > 0 || len(h.app.menu_access_keys) > 0
	if !menu_driver_size_table(&h.driver_menu_access_keys, has_explicit_access ? title_count + visits : 0) {
		clear(&h.driver_menu_checks)
		clear(&h.driver_menu_tree)
		clear(&h.driver_menu_access_keys)
		delete(elems)
		return
	}
	n_access := 0

	// Assign synthetic non-colliding IDs for menu bar titles. Their validity is
	// scoped to this driver frame only: drivers should rediscover titles by
	// role "menu.title" and text after rebuilds, and use app-owned item IDs to
	// invoke commands.
	next_title_id := max(u64) - 1
	for m, i in h.app.menus[:title_count] {
		for menu_id_used_host(h, elems[:n], dagda.Object_Id(next_title_id), h.dropdown_options[:], h.color_swatches[:]) {
			next_title_id -= 1
		}
		tr := menu_bar_title_rect(h, i)
		title_id := dagda.Object_Id(next_title_id)
		elems[n] = dagda.Resolved_Element{
			info           = {id = title_id, role = "menu.title"},
			kind           = .Label,
			text           = menu_driver_display_text(h, m.text),
			bounds         = tr,
			window_overlay = true,
		}
		if has_explicit_access && n_access < len(h.driver_menu_access_keys) {
			_, key, _, _, is_explicit := menu_parse_mnemonic_alloc(m.text, menu_explicit_access_key(h, i), false)
			if is_explicit && key != 0 {
				h.driver_menu_access_keys[n_access] = {id = title_id, access_key = key}
				n_access += 1
			}
		}
		n += 1
		next_title_id -= 1
	}
	// The open spelling menu's rows (#158), alone or at the top of a field's
	// context menu (#276), have synthetic IDs valid only while that menu is
	// open: rediscover them by role ("spelling.suggestion", "spelling.ignore",
	// "spelling.add"). An ID stays the same while the menu is open unless
	// something new takes it.
	if spell_rows > 0 {
		combined := field_menu_combined(h)
		spell_popup := combined ? menu_popup_rect(h) : spell_menu_rect(h)
		for &row, i in h.spell.menu.rows {
			if row.id == 0 || menu_id_used_host(h, elems[:n], row.id, h.dropdown_options[:], h.color_swatches[:]) {
				for menu_id_used_host(h, elems[:n], dagda.Object_Id(next_title_id), h.dropdown_options[:], h.color_swatches[:]) {
					next_title_id -= 1
				}
				spell_menu_set_row_id(h, i, dagda.Object_Id(next_title_id))
				next_title_id -= 1
			}
			choosable := spell_row_choosable(row)
			elems[n] = dagda.Resolved_Element{
				info           = {id = row.id, role = SPELL_ROW_ROLES[row.kind]},
				kind           = choosable ? .Button : .Label,
				text           = row.text,
				bounds         = combined ? menu_level_item_rect(h, 0, spell_popup, i) : spell_menu_row_rect(h, spell_popup, i),
				actions        = choosable ? {.Activate} : {},
				window_overlay = true,
			}
			n += 1
		}
	}
	if label_sel_rows > 0 {
		ls_popup := menu_popup_rect(h)
		for i in 0 ..< label_sel_rows {
			rid := h.label_sel.menu.row_ids[i]
			if rid == 0 || menu_id_used_host(h, elems[:n], rid, h.dropdown_options[:], h.color_swatches[:]) {
				for menu_id_used_host(h, elems[:n], dagda.Object_Id(next_title_id), h.dropdown_options[:], h.color_swatches[:]) {
					next_title_id -= 1
				}
				rid = dagda.Object_Id(next_title_id)
				label_sel_menu_set_row_id(h, i, rid)
				next_title_id -= 1
			}
			kind := h.label_sel.menu.row_kinds[i]
			enabled := i < len(h.label_sel.menu.items) && h.label_sel.menu.items[i].enabled
			elems[n] = dagda.Resolved_Element{
				info           = {id = rid, role = LABEL_SEL_MENU_ROLES[kind]},
				kind           = enabled ? .Button : .Label,
				text           = LABEL_SEL_MENU_TEXTS[kind],
				bounds         = menu_level_item_rect(h, 0, ls_popup, i),
				actions        = enabled ? {.Activate} : {},
				window_overlay = true,
			}
			n += 1
		}
	}

	// Every reachable item once, in declaration order with each submenu's
	// items right after the item that opens it, with zero bounds; open levels
	// get their bounds below.
	items_start := n
	n_checks, n_tree := 0, 0
	w: Menu_Walk
	walk: for v in menu_walk_next(h, &w) {
		item := v.item
		for el in elems[items_start:n] {
			if el.info.id == item.info.id {
				continue walk
			}
		}
		// Whether a row is a submenu is a property of its ID, not of where
		// the walk met it, so a parent is never exported as a command.
		is_submenu := menu_item_is_submenu(h, item.info.id)
		elems[n] = dagda.Resolved_Element{
			info           = item.info,
			kind           = item.enabled ? .Button : .Label,
			text           = menu_driver_display_text(h, item.text),
			actions        = item.enabled && !is_submenu ? {.Activate} : {},
			window_overlay = true,
		}
		n += 1
		if checked, ok := menu_item_checked(h, item.info.id); ok && n_checks < len(h.driver_menu_checks) {
			h.driver_menu_checks[n_checks] = {id = item.info.id, checked = checked}
			n_checks += 1
		}
		if (is_submenu || v.has_parent) && n_tree < len(h.driver_menu_tree) {
			h.driver_menu_tree[n_tree] = {id = item.info.id, parent = v.parent, has_parent = v.has_parent, submenu = is_submenu}
			n_tree += 1
		}
		if has_explicit_access && n_access < len(h.driver_menu_access_keys) {
			_, key, _, _, is_explicit := menu_parse_mnemonic_alloc(item.text, menu_item_explicit_access_key(h, item.info.id), false)
			if is_explicit && key != 0 {
				h.driver_menu_access_keys[n_access] = {id = item.info.id, access_key = key}
				n_access += 1
			}
		}
	}
	if w.failed {
		clear(&h.driver_menu_checks)
		clear(&h.driver_menu_tree)
		clear(&h.driver_menu_access_keys)
		delete(elems)
		return
	}
	if has_tray_items {
		tray_walk: for f in tray_flat {
			if f.kind == .Separator {
				continue
			}
			for el in elems[items_start:n] {
				if el.info.id == f.item.info.id {
					if f.kind == .Checkbox && n_checks < len(h.driver_menu_checks) {
						if _, has_chk := dagda.menu_check_lookup(h.driver_menu_checks[:n_checks], f.item.info.id); !has_chk {
							h.driver_menu_checks[n_checks] = {id = f.item.info.id, checked = f.checked}
							n_checks += 1
						}
					}
					continue tray_walk
				}
			}
			is_submenu := f.kind == .Submenu
			elems[n] = dagda.Resolved_Element{
				info           = f.item.info,
				kind           = f.item.enabled ? .Button : .Label,
				text           = menu_driver_display_text(h, f.item.text),
				actions        = f.item.enabled && !is_submenu ? {.Activate} : {},
				window_overlay = true,
			}
			n += 1
			if f.kind == .Checkbox && n_checks < len(h.driver_menu_checks) {
				h.driver_menu_checks[n_checks] = {id = f.item.info.id, checked = f.checked}
				n_checks += 1
			}
			if (is_submenu || f.has_parent) && n_tree < len(h.driver_menu_tree) {
				h.driver_menu_tree[n_tree] = {id = f.item.info.id, parent = f.parent_id, has_parent = f.has_parent, submenu = is_submenu}
				n_tree += 1
			}
		}
	}
	_ = resize(&h.driver_menu_checks, n_checks) // shrink only
	_ = resize(&h.driver_menu_tree, n_tree)
	_ = resize(&h.driver_menu_access_keys, n_access)

	if menu_is_open(&h.menu) {
		for level in 0 ..= h.menu.depth {
			popup := menu_level_rect(h, level)
			for item, i in menu_level_items(h, level) {
				for &el in elems[items_start:n] {
					if el.info.id == item.info.id {
						el.bounds = menu_level_item_rect(h, level, popup, i)
						break
					}
				}
			}
		}
	}

	// Options are listed whether or not their list is open, with row bounds
	// only while open and scrolled into view; they are not Tab stops.
	dd_popup, dd_rows := dropdown_popup_rect(h)
	for e in h.dropdown_entries {
		is_open := h.popup.kind == .Dropdown && h.popup.owner_id == e.id
		for o, i in e.options {
			choosable := !e.disabled && !o.disabled
			elems[n] = dagda.Resolved_Element{
				info           = o.info,
				kind           = choosable ? .Button : .Label,
				text           = o.text,
				bounds         = is_open ? dropdown_row_rect(h, dd_popup, dd_rows, i) : {},
				actions        = choosable ? {.Activate} : {},
				window_overlay = true,
			}
			n += 1
		}
	}
	// Swatches: a driver commits one by invoking .Activate. They have bounds
	// only while their palette is showing.
	color_rect := color_popup_rect(h)
	for &e in h.color_entries {
		showing := h.popup.kind == .Color && h.popup.owner_id == e.id && !h.color_popup.custom
		for sw, i in e.swatches {
			elems[n] = dagda.Resolved_Element{
				info           = sw.info,
				kind           = e.disabled ? .Label : .Button,
				text           = sw.name,
				bounds         = showing ? color_item_rect(h, &e, color_rect, i) : {},
				actions        = e.disabled ? {} : {.Activate},
				window_overlay = true,
			}
			n += 1
		}
	}

	h.driver_frame = dagda.Frame{
		elements         = elems[:n],
		allocator        = context.allocator,
		transform        = h.frame.transform,
		has_canvas       = h.frame.has_canvas,
		has_zoom         = h.frame.has_zoom,
		zoom_transform   = h.frame.zoom_transform,
		zoom_clip_window = h.frame.zoom_clip_window,
		zoom_clip_canvas = h.frame.zoom_clip_canvas,
		// Borrowed from the host like h.frame's; menu chrome has no style or toggle state.
		label_styles   = h.frame.label_styles,
		toggle_buttons = h.frame.toggle_buttons,
		styled_texts   = h.frame.styled_texts,
		paragraph_indents = h.frame.paragraph_indents,
		paragraph_tabs    = h.frame.paragraph_tabs,
		paragraph_spacings = h.frame.paragraph_spacings,
		tooltips       = h.frame.tooltips,
		menu_checks      = h.driver_menu_checks[:],
		menu_tree        = h.driver_menu_tree[:],
		menu_access_keys = h.driver_menu_access_keys[:],
		dropdowns      = h.frame.dropdowns,
		color_pickers  = h.frame.color_pickers,
		rotations      = h.frame.rotations,
		gradients      = h.frame.gradients,
		shadows        = h.frame.shadows,
		text_paths     = h.frame.text_paths,
		surface_reports = h.frame.surface_reports,
		spelling       = h.frame.spelling,
		popovers       = h.frame.popovers,
		selectable_text_targets = h.frame.selectable_text_targets,
		masked_fields  = h.frame.masked_fields,
		field_styles   = h.frame.field_styles,
		text_links     = h.frame.text_links,
		inline_images  = h.frame.inline_images,
		line_extents   = h.frame.line_extents,
		data_tables    = h.frame.data_tables,
	}
	// Dev source metadata follows the projected frame (#168): menu/dropdown/
	// colour-picker chrome switches inspect/tree to driver_frame, and the
	// app's annotated canvas/flow elements must keep their source there.
	when dagda.SOURCE_LOCATIONS_ENABLED {
		h.driver_frame.source_locations = h.frame.source_locations
	}
}

// menu_driver_size_table sets a side table's length to n in one step and
// reports whether it really has n entries.
@(private = "file")
menu_driver_size_table :: proc(table: ^[dynamic]$T, n: int) -> bool {
	clear(table)
	if n == 0 {
		return true
	}
	if err := resize(table, n); err != nil || len(table) != n {
		clear(table)
		return false
	}
	return true
}

// Distinct colors for menu chrome, highlighted items, and disabled items.
MENU_BAR_BG :: sdl.Color{20, 24, 33, 255}
MENU_BAR_BORDER :: sdl.Color{54, 62, 80, 255}
MENU_TITLE_OPEN_BG :: sdl.Color{56, 108, 196, 255}
MENU_TITLE_TEXT :: sdl.Color{236, 240, 248, 255}
MENU_POPUP_BG :: sdl.Color{30, 35, 46, 255}
MENU_POPUP_BORDER :: sdl.Color{92, 108, 138, 255}
MENU_ITEM_HIGHLIGHT_BG :: sdl.Color{58, 118, 212, 255}
MENU_ITEM_ENABLED_TEXT :: sdl.Color{242, 246, 252, 255}
MENU_ITEM_SHORTCUT_TEXT :: sdl.Color{176, 186, 206, 255}
MENU_ITEM_HIGHLIGHT_SHORTCUT_TEXT :: sdl.Color{228, 236, 250, 255}
MENU_ITEM_DISABLED_TEXT :: sdl.Color{120, 128, 146, 255}
MENU_CONTEXT_OUTLINE :: sdl.Color{164, 136, 255, 255}

// menu_draw_context_outline draws a distinct outline around the row that owns
// the currently open context menu, using its current bounds in h.frame. Called
// while the canvas clip is still active so the outline clips cleanly with the
// row, before menu_draw paints the popup overlay on top.
menu_draw_context_outline :: proc(h: ^Host, scale_x, scale_y: f32) {
	if h.menu.kind != .Context {
		return
	}
	el, found := dagda.find(h.frame, h.menu.context_id)
	if !found {
		return
	}
	r := h.renderer
	rect := sdl.FRect{
		x = el.bounds.x,
		y = el.bounds.y,
		w = el.bounds.width,
		h = el.bounds.height,
	}
	outline := host_chrome(h).context_outline
	sdl.SetRenderDrawColor(r, outline.r, outline.g, outline.b, outline.a)
	ring1 := scale_frect(sdl.FRect{x = rect.x - 2, y = rect.y - 2, w = rect.w + 4, h = rect.h + 4}, scale_x, scale_y)
	ring2 := scale_frect(sdl.FRect{x = rect.x - 1, y = rect.y - 1, w = rect.w + 2, h = rect.h + 2}, scale_x, scale_y)
	stroke_rect_snapped(r, ring1)
	stroke_rect_snapped(r, ring2)
}

menu_window_clip_px :: proc(h: ^Host, scale_x, scale_y: f32) -> sdl.Rect {
	out_w, out_h: c.int
	if h.renderer != nil && sdl.GetCurrentRenderOutputSize(h.renderer, &out_w, &out_h) && out_w > 0 && out_h > 0 {
		return host_clip_rect(h, {x = 0, y = 0, w = out_w, h = out_h})
	}
	return host_clip_rect(h, {
		x = 0,
		y = 0,
		w = max(c.int(math.round(h.viewport.width * scale_x)), 1),
		h = max(c.int(math.round(h.viewport.height * scale_y)), 1),
	})
}

@(private = "file")
menu_draw_underline :: proc(
	font: ^Font,
	r: ^sdl.Renderer,
	text: string,
	x, y: f32,
	underline_byte, underline_len: int,
	color: sdl.Color,
	scale_x, scale_y: f32,
	px: f32 = MENU_FONT_PX,
	face: Run_Face = {},
) {
	if underline_byte < 0 || underline_len <= 0 || underline_byte + underline_len > len(text) {
		return
	}
	ux0 := font_measure_width_face(font, text[:underline_byte], px, face)
	ux1 := font_measure_width_face(font, text[:underline_byte + underline_len], px, face)
	if ux1 <= ux0 {
		return
	}
	uy := y + px - 1
	rect_px := scale_frect({x = x + ux0, y = uy, w = ux1 - ux0, h = 1}, scale_x, scale_y)
	if rect_px.h < 1 {
		rect_px.h = 1
	}
	sdl.SetRenderDrawColor(r, color.r, color.g, color.b, color.a)
	fill_rect_snapped(r, rect_px)
}

// menu_draw_fitted_label draws a menu item label within max_width logical
// points, eliding on a grapheme boundary with "..." when it overflows and
// clipping strictly inside popup_clip so glyphs never enter the trailing
// shortcut column. Never mutates text.
menu_draw_fitted_label :: proc(
	font: ^Font,
	r: ^sdl.Renderer,
	text: string,
	x, y: f32,
	max_width: f32,
	color: sdl.Color,
	scale_x, scale_y: f32,
	popup_clip: ^sdl.Rect,
	underline_byte := -1,
	underline_len := 0,
	px: f32 = MENU_FONT_PX,
	face: Run_Face = {},
) {
	if len(text) == 0 || max_width <= 0 {
		return
	}
	clip_x1 := min(c.int(math.floor((x + max_width) * scale_x)), popup_clip.x + popup_clip.w)
	label_clip := sdl.Rect{
		x = popup_clip.x,
		y = popup_clip.y,
		w = max(clip_x1 - popup_clip.x, 0),
		h = popup_clip.h,
	}
	if label_clip.w <= 0 || label_clip.h <= 0 {
		return
	}
	sdl.SetRenderClipRect(r, &label_clip)
	defer sdl.SetRenderClipRect(r, popup_clip)

	if font_measure_width_face(font, text, px, face) <= max_width {
		_ = font_draw_text_face(font, r, text, x, y, px, face, color, scale_x, scale_y)
		menu_draw_underline(font, r, text, x, y, underline_byte, underline_len, color, scale_x, scale_y, px, face)
		return
	}

	ellipsis :: "..."
	ellipsis_w := font_measure_width_face(font, ellipsis, px, face)
	if ellipsis_w >= max_width {
		_ = font_draw_text_face(font, r, text, x, y, px, face, color, scale_x, scale_y)
		return
	}

	budget := max_width - ellipsis_w
	used: f32 = 0
	cut := 0
	it := utf8.decode_grapheme_iterator_make(text)
	for {
		cluster, grapheme, ok := utf8.decode_grapheme_iterate(&it)
		if !ok {
			break
		}
		cw := font_measure_width_face(font, cluster, px, face)
		if used + cw > budget {
			break
		}
		used += cw
		cut = grapheme.byte_index + len(cluster)
	}
	for cut > 0 && text[cut - 1] == ' ' {
		cut -= 1
	}
	drawn_w := font_draw_text_face(font, r, text[:cut], x, y, px, face, color, scale_x, scale_y)
	if underline_byte >= 0 && underline_byte + underline_len <= cut {
		menu_draw_underline(font, r, text[:cut], x, y, underline_byte, underline_len, color, scale_x, scale_y, px, face)
	}
	_ = font_draw_text_face(font, r, ellipsis, x + drawn_w, y, px, face, color, scale_x, scale_y)
}

// menu_draw_check_mark paints a check mark in the leading column of an item
// row, in the row's text color, about two logical points thick.
menu_draw_check_mark :: proc(h: ^Host, row: dagda.Rect, color: sdl.Color, scale_x, scale_y: f32, check_x := MENU_CHECK_X, check_w := MENU_CHECK_W, check_h := MENU_CHECK_H) {
	if h == nil || h.renderer == nil {
		return
	}
	r := h.renderer
	x0 := row.x + check_x
	cy := row.y + row.height * 0.5
	pts := [3][2]f32{
		{x0, cy},
		{x0 + check_w * 0.35, cy + check_h * 0.5},
		{x0 + check_w, cy - check_h * 0.5},
	}
	set_edit_color(r, color)
	thick := max(int(math.round(2 * scale_y)), 2)
	for k in 0 ..< thick {
		for seg in 0 ..< 2 {
			a, b := pts[seg], pts[seg + 1]
			_ = host_render_line(h, a[0] * scale_x, a[1] * scale_y + f32(k), b[0] * scale_x, b[1] * scale_y + f32(k))
		}
	}
}

menu_draw :: proc(h: ^Host, scale_x, scale_y: f32) {
	bar_visible := menu_bar_visible(h)
	has_exiting_menu := false
	for &s in h.overlay_motion.menus {
		if s.exiting && s.alpha > 0.001 {
			has_exiting_menu = true
			break
		}
	}
	if !bar_visible && !menu_is_open(&h.menu) && !has_exiting_menu {
		return
	}
	r := h.renderer
	win_clip := menu_window_clip_px(h, scale_x, scale_y)
	sdl.SetRenderClipRect(r, &win_clip)
	defer host_reset_clip(h)

	ch := host_chrome(h)
	m := menu_metrics(h)
	// 1. Menu bar strip and titles.
	if bar_visible {
		bar_rect := dagda.Rect{0, 0, h.viewport.width, m.bar_h}
		bar_surface := chrome_surface_fill(h, .Bar, .Bar, 0, bar_rect, scale_x, scale_y, win_clip) // #313
		if !bar_surface {
			bar := scale_frect({x = 0, y = 0, w = h.viewport.width, h = m.bar_h}, scale_x, scale_y)
			sdl.SetRenderDrawColor(r, ch.bar.r, ch.bar.g, ch.bar.b, ch.bar.a)
			fill_rect_snapped(r, bar)
		}
		// A chrome border with alpha 0 is not drawn (chrome_border_drawn).
		if chrome_border_drawn(ch.bar_border) {
			border_y := scale_frect({x = 0, y = m.bar_h - 1, w = h.viewport.width, h = 1}, scale_x, scale_y)
			sdl.SetRenderDrawColor(r, ch.bar_border.r, ch.bar_border.g, ch.bar_border.b, ch.bar_border.a)
			fill_rect_snapped(r, border_y)
		}

		show_ul := menu_show_underlines(h)
		for menu, i in h.app.menus {
			tr := menu_bar_title_rect(h, i)
			tr_px := scale_frect({x = tr.x, y = tr.y, w = tr.width, h = tr.height}, scale_x, scale_y)
			title_active := (h.menu.kind == .Menu_Bar && h.menu.menu_index == i) ||
				(h.keytips.active && !menu_is_open(&h.menu) && h.keytips.bar_focus == i)
			title_surface := false
			if title_active {
				title_surface = chrome_surface_fill(h, .Highlight, .Title, 0, tr, scale_x, scale_y, win_clip) // #313
				if !title_surface {
					sdl.SetRenderDrawColor(r, ch.title_open.r, ch.title_open.g, ch.title_open.b, ch.title_open.a)
					fill_rect_snapped(r, tr_px)
				}
			}
			tx := tr.x + m.title_pad_x
			ty := optical_text_y(&h.font, tr, m.font_px, m.face, scale_y)
			title_col := title_active ? ch.title_open_text : ch.title_text
			disp, _, ul_byte, ul_len, _ := menu_parse_mnemonic_alloc(menu.text, menu_explicit_access_key(h, i), true)
			if title_surface || (!title_active && bar_surface) {
				chrome_note_text(h, title_active ? .Highlight : .Bar, "menu.title", 0, disp,
					title_active ? tr : bar_rect, chrome_text_rect(h, disp, tx, ty, tr.x + tr.width - tx, m.font_px, m.face), m.font_px, title_col)
			}
			_ = font_draw_text_face(&h.font, r, disp, tx, ty, m.font_px, m.face, title_col, scale_x, scale_y)
			if show_ul && ul_byte >= 0 && ul_len > 0 {
				menu_draw_underline(&h.font, r, disp, tx, ty, ul_byte, ul_len, title_col, scale_x, scale_y, m.font_px, m.face)
			}
		}
	}

	// 2. Open popups: the menu bar dropdown or context menu, then each open
	// submenu over its parent, plus any fading-out closed levels (#438).
	if menu_is_open(&h.menu) {
		for level in 0 ..= h.menu.depth {
			sdl.SetRenderClipRect(r, &win_clip)
			if level < len(h.overlay_motion.menus) {
				slot := &h.overlay_motion.menus[level]
				if overlay_fade_draw_entering(h, slot, menu_level_rect(h, level), scale_x, scale_y, overlay_draw_menu_level_cb, level) {
					continue
				}
			}
			menu_draw_level(h, level, win_clip, scale_x, scale_y)
		}
	}
	for &slot in h.overlay_motion.menus {
		if slot.exiting && slot.alpha > 0.001 {
			sdl.SetRenderClipRect(r, &win_clip)
			overlay_fade_draw_exiting(h, &slot)
		}
	}
}

menu_draw_level :: proc(h: ^Host, level: int, win_clip: sdl.Rect, scale_x, scale_y: f32) {
	r := h.renderer
	popup := menu_level_rect(h, level)
	items := menu_level_items(h, level)
	if popup.width <= 0 || popup.height <= 0 || len(items) == 0 {
		return
	}
	hi, has_hi, _ := menu_level_highlight(h, level)
	if !has_hi {
		hi = -1
	}

	ch := host_chrome(h)
	popup_px := scale_frect({x = popup.x, y = popup.y, w = popup.width, h = popup.height}, scale_x, scale_y)
	// Clip popup interior to the intersection of popup_px and the window output rect.
	px0 := max(c.int(math.floor(popup_px.x)), win_clip.x)
	py0 := max(c.int(math.floor(popup_px.y)), win_clip.y)
	px1 := min(c.int(math.ceil(popup_px.x + popup_px.w)), win_clip.x + win_clip.w)
	py1 := min(c.int(math.ceil(popup_px.y + popup_px.h)), win_clip.y + win_clip.h)
	popup_clip := sdl.Rect{x = px0, y = py0, w = max(px1 - px0, 0), h = max(py1 - py0, 0)}
	popup_bb := chrome_surface_prepare_blur(h, .Popup, .Menu, level, popup, scale_x, scale_y, popup_clip) // #443
	popup_shadow_draw(h, popup, win_clip, scale_x, scale_y, level == 0 ? .Menu : .Submenu, level) // #310
	sdl.SetRenderClipRect(r, &popup_clip)

	popup_surface := chrome_surface_fill(h, .Popup, .Menu, level, popup, scale_x, scale_y, popup_clip, popup_bb) // #313
	if !popup_surface {
		sdl.SetRenderDrawColor(r, ch.popup.r, ch.popup.g, ch.popup.b, ch.popup.a)
		fill_rect_snapped(r, popup_px)
	}
	if level == 0 {
		menu_draw_top_separators(h, popup, scale_x, scale_y)
	}

	m := menu_metrics(h)
	gutter := menu_items_leading_gutter(h, items) ? m.check_gutter : 0
	show_ul := menu_show_underlines(h)
	for item, i in items {
		ir := menu_level_item_rect(h, level, popup, i)
		ir_px := scale_frect({x = ir.x, y = ir.y, w = ir.width, h = ir.height}, scale_x, scale_y)
		highlighted := item.enabled && hi == i
		row_surface := false
		if highlighted {
			row_surface = chrome_surface_fill(h, .Highlight, .Menu_Row, level, ir, scale_x, scale_y, popup_clip) // #313
			if !row_surface {
				sdl.SetRenderDrawColor(r, ch.highlight.r, ch.highlight.g, ch.highlight.b, ch.highlight.a)
				fill_rect_snapped(r, ir_px)
			}
		}
		color := item.enabled ? (highlighted ? ch.highlight_text : ch.text) : ch.inert_text
		is_submenu := menu_item_is_submenu(h, item.info.id)
		if is_submenu && !menu_item_opens(h, level, item.info.id) {
			color = ch.inert_text // inert here: inside its own chain or at the depth limit
		}
		drew_check := false
		if checked, ok := menu_item_checked(h, item.info.id); ok && checked {
			menu_draw_check_mark(h, ir, color, scale_x, scale_y, m.check_x, m.check_w, m.check_h)
			drew_check = true
		}
		if icon := menu_item_icon(h, item.info.id); !drew_check && icon != .None {
			isz := min(max(m.font_px, 14), max(ir.height - 8, 10))
			ix := ir.x + m.check_x + (m.check_w - isz) * 0.5
			iy := ir.y + (ir.height - isz) * 0.5
			icon_px := scale_frect({ix, iy, isz, isz}, scale_x, scale_y)
			icon_g := Graphic{
				id         = item.info.id,
				image_id   = icons.image_id(icon),
				image_fit  = .Fit,
				image_tint = {color.r, color.g, color.b, color.a},
			}
			draw_image(h, icon_g, icon_px, scale_x, scale_y, 0, 1, 1)
		}
		disp, _, ul_byte, ul_len, _ := menu_parse_mnemonic_alloc(item.text, menu_item_explicit_access_key(h, item.info.id), false)
		if !show_ul {
			ul_byte, ul_len = -1, 0
		}
		tx := ir.x + m.item_pad_x - 2 + gutter
		ty := optical_text_y(&h.font, ir, m.font_px, m.face, scale_y)
		inert := !item.enabled || (is_submenu && !menu_item_opens(h, level, item.info.id))
		if !inert && (row_surface || (!highlighted && popup_surface)) {
			label_right := popup.x + popup.width - m.item_pad_x - (is_submenu ? m.arrow_col : 0)
			chrome_note_text(h, highlighted ? .Highlight : .Popup, "menu.item", item.info.id, disp,
				highlighted ? ir : popup, chrome_text_rect(h, disp, tx, ty, label_right - tx, m.font_px, m.face), m.font_px, color)
		}
		if is_submenu {
			// A submenu row shows an arrow instead of a shortcut.
			menu_draw_submenu_arrow(h, ir, color, scale_x, scale_y, m.item_pad_x, m.arrow_w, m.arrow_h)
			label_max_w := max(popup.x + popup.width - m.item_pad_x - m.arrow_col - tx, 0)
			menu_draw_fitted_label(&h.font, r, disp, tx, ty, label_max_w, color, scale_x, scale_y, &popup_clip, ul_byte, ul_len, m.font_px, m.face)
			continue
		}
		shortcut := menu_item_shortcut_label(h, item.info.id)
		if len(shortcut) > 0 {
			sw := math.ceil(font_measure_width_face(&h.font, shortcut, m.font_px, m.face))
			sx := max(popup.x + popup.width - m.item_pad_x - sw, popup.x + 2)
			label_max_w := max(sx - m.shortcut_gap - tx, 0)
			menu_draw_fitted_label(&h.font, r, disp, tx, ty, label_max_w, color, scale_x, scale_y, &popup_clip, ul_byte, ul_len, m.font_px, m.face)
			sc_color := ch.inert_text
			if item.enabled {
				sc_color = highlighted ? ch.highlight_shortcut : ch.shortcut
			}
			_ = font_draw_text_face(&h.font, r, shortcut, sx, ty, m.font_px, m.face, sc_color, scale_x, scale_y)
		} else {
			label_max_w := max(popup.x + popup.width - m.item_pad_x - tx, 0)
			menu_draw_fitted_label(&h.font, r, disp, tx, ty, label_max_w, color, scale_x, scale_y, &popup_clip, ul_byte, ul_len, m.font_px, m.face)
		}
	}

	if chrome_border_drawn(ch.popup_border) {
		sdl.SetRenderDrawColor(r, ch.popup_border.r, ch.popup_border.g, ch.popup_border.b, ch.popup_border.a)
		stroke_rect_snapped(r, popup_px)
	}
}
