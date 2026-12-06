package sdlhost

import "core:c"
import "core:math"
import "core:unicode/utf8"
import "dagda:dagda"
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

// Menu describes one top-level menu in the window's menu bar.
Menu :: struct {
	text:  string,
	items: []Menu_Item,
}

// Context_Menu binds a slice of commands to a stable element ID (for example,
// a slide row). Secondary-clicking that element or pressing Shift+F10 while
// it has keyboard focus opens this menu without moving keyboard focus or
// ending the live text session.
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
	swallow_up:      bool,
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
	found := false
	matched: Menu_Item
	for m in h.app.menus {
		for it in m.items {
			if !menu_shortcuts_claims(h.app.menu_shortcuts, it.info.id, sc) {
				continue
			}
			if found {
				return {}, false
			}
			found = true
			matched = it
		}
	}
	if !found {
		return {}, false
	}
	return matched, true
}

// menu_item_shortcut_label returns the platform shortcut text to render at the
// trailing edge of a menu-bar item row, or "" when the item has no unique
// non-conflicting binding in the current frame. Disabled items still receive
// their shortcut label.
menu_item_shortcut_label :: proc(h: ^Host, item_id: dagda.Object_Id) -> string {
	for entry in h.app.menu_shortcuts {
		if entry.shortcut == .None || entry.item_id != item_id {
			continue
		}
		if resolved, ok := menu_resolve_shortcut(h, entry.shortcut); ok && resolved.info.id == item_id {
			return menu_shortcut_label(entry.shortcut)
		}
	}
	return ""
}

// menu_item_checked returns the checked state bound to a menu item in
// App.menu_checks (first bound entry wins), or ok=false for an ordinary
// command.
menu_item_checked :: proc(h: ^Host, item_id: dagda.Object_Id) -> (checked: bool, ok: bool) {
	return dagda.menu_check_lookup(h.app.menu_checks, item_id)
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
// App.menus_hidden. Everything the person can see or reach in the bar (paint,
// title hit-testing, F10, Alt+<letter>, driver title entries) follows it.
menu_bar_visible :: proc(h: ^Host) -> bool {
	if len(h.app.menus) == 0 {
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
	h.menu.kind = .None
	h.menu.menu_index = 0
	h.menu.context_index = 0
	h.menu.context_id = 0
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
	x: f32 = 8
	for i in 0 ..= index {
		tw := font_measure_width(&h.font, h.app.menus[i].text, MENU_FONT_PX)
		w := max(math.ceil(tw) + MENU_TITLE_PAD_X * 2, MENU_TITLE_MIN_W)
		if i == index {
			return {x = x, y = MENU_TITLE_Y, width = w, height = MENU_TITLE_H}
		}
		x += w + MENU_TITLE_GAP
	}
	return {}
}

menu_popup_rect :: proc(h: ^Host) -> dagda.Rect {
	items := menu_active_items(h)
	if h.menu.kind == .None || len(items) == 0 {
		return {}
	}
	w := MENU_POPUP_MIN_W
	gutter := menu_items_checkable(h, items) ? MENU_CHECK_GUTTER : 0
	for item in items {
		tw := font_measure_width(&h.font, item.text, MENU_FONT_PX)
		row_w := math.ceil(tw) + MENU_ITEM_PAD_X * 2 + gutter
		if h.menu.kind == .Menu_Bar {
			if shortcut := menu_item_shortcut_label(h, item.info.id); len(shortcut) > 0 {
				sw := font_measure_width(&h.font, shortcut, MENU_FONT_PX)
				row_w += MENU_SHORTCUT_GAP + math.ceil(sw)
			}
		}
		w = max(w, row_w)
	}
	ht := f32(len(items)) * MENU_ITEM_HEIGHT + MENU_POPUP_PAD_Y * 2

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
		y = MENU_BAR_HEIGHT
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
	return {
		x      = popup.x + 2,
		y      = popup.y + MENU_POPUP_PAD_Y + f32(item_index) * MENU_ITEM_HEIGHT,
		width  = max(popup.width - 4, 0),
		height = MENU_ITEM_HEIGHT,
	}
}

menu_open_bar :: proc(h: ^Host, index: int, highlight_first: bool) {
	if index < 0 || index >= menu_bar_count(h) {
		return
	}
	h.menu.kind = .Menu_Bar
	h.menu.menu_index = index
	h.menu.context_index = 0
	h.menu.context_id = 0
	items := h.app.menus[index].items
	menu_set_highlight(h, items, highlight_first ? menu_first_enabled(items) : -1)
	h.needs_redraw = true
	host_sync_driver_frame(h)
}

menu_open_context :: proc(h: ^Host, ctx_index: int, anchor: dagda.Point, highlight_first: bool) {
	if ctx_index < 0 || ctx_index >= len(h.app.context_menus) {
		return
	}
	ctx := h.app.context_menus[ctx_index]
	h.menu.kind = .Context
	h.menu.context_index = ctx_index
	h.menu.context_id = ctx.target_id
	h.menu.anchor = anchor
	menu_set_highlight(h, ctx.items, highlight_first ? menu_first_enabled(ctx.items) : -1)
	h.needs_redraw = true
	host_sync_driver_frame(h)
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
		if idx < 0 || !row_found {
			h.menu.kind = .None
			h.menu.context_index = 0
			h.menu.context_id = 0
			menu_set_highlight(h, nil, -1)
			return
		}
		h.menu.context_index = idx
		menu_reconcile_highlight(h, h.app.context_menus[idx].items)
	}
}

menu_activate_local :: proc(h: ^Host, id: dagda.Object_Id) -> bool {
	if h.app.handle == nil {
		return false
	}
	local_action := Action_Dispatch{handler = h.app.handle, user_data = h.app.user_data, origin = .Local}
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
		if menu_close(h) {
			h.needs_redraw = true
		}
		return false, false
	}

	if menu_is_open(&h.menu) {
		if ev.type != .KEY_DOWN {
			return true, false
		}
		key := ev.key.key
		items := menu_active_items(h)

		switch key {
		case sdl.K_ESCAPE:
			_ = menu_close(h)
			return true, false

		case sdl.K_DOWN:
			next := menu_step_enabled(items, h.menu.highlighted, +1)
			if next != h.menu.highlighted {
				menu_set_highlight(h, items, next)
				h.needs_redraw = true
			}
			return true, false

		case sdl.K_UP:
			next := menu_step_enabled(items, h.menu.highlighted, -1)
			if next != h.menu.highlighted {
				menu_set_highlight(h, items, next)
				h.needs_redraw = true
			}
			return true, false

		case sdl.K_RIGHT:
			if n := menu_bar_count(h); h.menu.kind == .Menu_Bar && n > 0 {
				next_menu := (h.menu.menu_index + 1) % n
				menu_open_bar(h, next_menu, h.menu.highlighted >= 0)
			}
			return true, false

		case sdl.K_LEFT:
			if n := menu_bar_count(h); h.menu.kind == .Menu_Bar && n > 0 {
				next_menu := (h.menu.menu_index - 1 + n) % n
				menu_open_bar(h, next_menu, h.menu.highlighted >= 0)
			}
			return true, false

		case sdl.K_RETURN, sdl.K_KP_ENTER:
			if ev.key.repeat {
				return true, false
			}
			hi := h.menu.highlighted
			if hi >= 0 && hi < len(items) && items[hi].enabled {
				item_id := items[hi].info.id
				_ = menu_close(h)
				if menu_activate_local(h, item_id) {
					return true, true
				}
			}
			return true, false
		}
		// All other keys are swallowed while a popup is open so nothing
		// reaches the underlying text field or buttons.
		return true, false
	}

	// Popup is closed: check keyboard opening shortcuts unless IME is composing.
	if ev.type != .KEY_DOWN || ev.key.repeat || menu_is_composing(h) {
		return false, false
	}

	key := ev.key.key
	mod := ev.key.mod
	has_shift := (mod & sdl.KMOD_SHIFT) != {}
	has_alt := (mod & sdl.KMOD_ALT) != {}
	has_ctrl_gui := (mod & (sdl.KMOD_CTRL | sdl.KMOD_GUI)) != {}

	// Shift+F10 opens the context menu for the keyboard-focused element
	// (never the hovered row).
	if key == sdl.K_F10 && has_shift && !has_alt && !has_ctrl_gui {
		if len(h.app.context_menus) == 0 {
			return false, false
		}
		has_target := false
		target_id: dagda.Object_Id
		if h.text_edit.focused {
			has_target = true
			target_id = h.text_edit.active_id
		} else if h.focus.has_focus {
			has_target = true
			target_id = h.focus.focused_id
		}
		if !has_target {
			return false, false
		}
		ctx_idx := menu_find_context(h.app.context_menus, target_id)
		if ctx_idx < 0 {
			return false, false
		}
		anchor := dagda.Point{x = 16, y = menu_bar_visible(h) ? MENU_BAR_HEIGHT + 8 : 16}
		if el, ok := dagda.find(h.frame, target_id); ok {
			anchor = {x = el.bounds.x + 16, y = el.bounds.y + el.bounds.height}
		}
		menu_open_context(h, ctx_idx, anchor, true)
		return true, false
	}

	// Unmodified F10 opens the first menu bar menu with its first enabled item highlighted.
	if key == sdl.K_F10 && !has_shift && !has_alt && !has_ctrl_gui {
		if menu_bar_visible(h) {
			menu_open_bar(h, 0, true)
			return true, false
		}
		return false, false
	}

	// Alt+<letter> opens the menu bar menu whose title starts with that letter.
	if has_alt && !has_ctrl_gui && key >= sdl.K_A && key <= sdl.K_Z && menu_bar_visible(h) {
		letter := u8('a') + u8(key - sdl.K_A)
		idx := menu_find_by_letter(h.app.menus, letter)
		if idx >= 0 {
			menu_open_bar(h, idx, true)
			return true, false
		}
	}

	// Standard opt-in menu-bar shortcuts (Print, Save, Find, New, Open, Save As).
	if sc, ok := menu_shortcut_from_key_event(ev); ok {
		if item, bound := menu_resolve_shortcut(h, sc); bound {
			if item.enabled && menu_activate_local(h, item.info.id) {
				return true, true
			}
			return true, false
		}
	}

	return false, false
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
		in_popup, item_idx := menu_hit_popup_item(h, p)
		if in_popup {
			items := menu_active_items(h)
			next := (item_idx >= 0 && item_idx < len(items) && items[item_idx].enabled) ? item_idx : -1
			if next != h.menu.highlighted {
				menu_set_highlight(h, items, next)
				h.needs_redraw = true
			}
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
				in_popup, item_idx := menu_hit_popup_item(h, p)
				if in_popup {
					h.menu.swallow_up = true
					items := menu_active_items(h)
					if item_idx >= 0 && item_idx < len(items) && items[item_idx].enabled {
						item_id := items[item_idx].info.id
						_ = menu_close(h)
						if menu_activate_local(h, item_id) {
							return true, true
						}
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
	if len(h.app.menus) == 0 && len(h.app.context_menus) == 0 && len(h.dropdown_entries) == 0 && len(h.color_entries) == 0 {
		return &h.frame
	}
	return &h.driver_frame
}

menu_id_used :: proc(elements: []dagda.Resolved_Element, menus: []Menu, contexts: []Context_Menu, id: dagda.Object_Id, options: []dagda.Dropdown_Option = nil, swatches: []dagda.Color_Swatch = nil) -> bool {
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

host_sync_driver_frame :: proc(h: ^Host) {
	// Both a rebuilt scene and opening/closing a popup can replace what is
	// under a stationary pointer. Refresh its shape without sending on_hover.
	h.hover.refresh_cursor = true
	dagda.frame_destroy(&h.driver_frame)
	clear(&h.driver_menu_checks)
	if len(h.app.menus) == 0 && len(h.app.context_menus) == 0 && len(h.dropdown_entries) == 0 && len(h.color_entries) == 0 {
		return
	}

	// Titles are listed only while the bar is visible; items always are.
	title_count := menu_bar_count(h)
	total := len(h.frame.elements) + title_count
	for m in h.app.menus {
		total += len(m.items)
	}
	for ctx in h.app.context_menus {
		total += len(ctx.items)
	}
	total += len(h.dropdown_options)
	total += len(h.color_swatches)

	elems, err := make([]dagda.Resolved_Element, total)
	if err != nil || len(elems) != total {
		delete(elems)
		return
	}
	// Publish the whole checked-state table or no driver frame at all, as for
	// the element storage above, so inspect never reports a partial table.
	if !menu_driver_resolve_checks(h) {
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

	// Assign synthetic non-colliding IDs for menu bar titles. Their validity is
	// scoped to this driver frame only: drivers should rediscover titles by
	// role "menu.title" and text after rebuilds, and use app-owned item IDs to
	// invoke commands.
	next_title_id := max(u64) - 1
	for m, i in h.app.menus[:title_count] {
		for menu_id_used(elems[:n], h.app.menus, h.app.context_menus, dagda.Object_Id(next_title_id), h.dropdown_options[:], h.color_swatches[:]) {
			next_title_id -= 1
		}
		tr := menu_bar_title_rect(h, i)
		elems[n] = dagda.Resolved_Element{
			info           = {id = dagda.Object_Id(next_title_id), role = "menu.title"},
			kind           = .Label,
			text           = m.text,
			bounds         = tr,
			window_overlay = true,
		}
		n += 1
		next_title_id -= 1
	}

	popup := menu_popup_rect(h)
	for m, mi in h.app.menus {
		is_open := h.menu.kind == .Menu_Bar && h.menu.menu_index == mi
		for item, ii in m.items {
			b := is_open ? menu_popup_item_rect(h, popup, ii) : dagda.Rect{}
			elems[n] = dagda.Resolved_Element{
				info           = item.info,
				kind           = item.enabled ? .Button : .Label,
				text           = item.text,
				bounds         = b,
				actions        = item.enabled ? {.Activate} : {},
				window_overlay = true,
			}
			n += 1
		}
	}

	for ctx, ci in h.app.context_menus {
		is_open := h.menu.kind == .Context && h.menu.context_index == ci
		for item, ii in ctx.items {
			b := is_open ? menu_popup_item_rect(h, popup, ii) : dagda.Rect{}
			elems[n] = dagda.Resolved_Element{
				info           = item.info,
				kind           = item.enabled ? .Button : .Label,
				text           = item.text,
				bounds         = b,
				actions        = item.enabled ? {.Activate} : {},
				window_overlay = true,
			}
			n += 1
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
		tooltips       = h.frame.tooltips,
		menu_checks    = h.driver_menu_checks[:],
		dropdowns      = h.frame.dropdowns,
		color_pickers  = h.frame.color_pickers,
	}
}

// menu_driver_resolve_checks fills h.driver_menu_checks with the checked
// state of every current menu bar and context menu item that has a bound
// App.menu_checks entry, once per ID. It sizes the table in one step for every
// bound item and checks both the error and the resulting length (an allocator
// can report no error and still hand back nothing), fills it by index, then
// shrinks it to the entries written, which never allocates. The table is
// either complete, or empty with false returned. Entries for IDs that are not
// current menu items are never copied, and nothing survives an earlier sync.
@(private = "file")
menu_driver_resolve_checks :: proc(h: ^Host) -> bool {
	clear(&h.driver_menu_checks)
	if len(h.app.menu_checks) == 0 {
		return true
	}
	bound := 0
	for m in h.app.menus {
		for item in m.items {
			if _, ok := menu_item_checked(h, item.info.id); ok { bound += 1 }
		}
	}
	for ctx in h.app.context_menus {
		for item in ctx.items {
			if _, ok := menu_item_checked(h, item.info.id); ok { bound += 1 }
		}
	}
	if bound == 0 {
		return true
	}
	if err := resize(&h.driver_menu_checks, bound); err != nil || len(h.driver_menu_checks) != bound {
		clear(&h.driver_menu_checks)
		return false
	}
	k := 0
	for m in h.app.menus {
		for item in m.items {
			k = menu_driver_check_fill(h, item.info.id, k)
		}
	}
	for ctx in h.app.context_menus {
		for item in ctx.items {
			k = menu_driver_check_fill(h, item.info.id, k)
		}
	}
	resize(&h.driver_menu_checks, k) // shrink only
	return true
}

// menu_driver_check_fill writes one item's entry at index k unless the item
// has no bound state or its ID already took an earlier slot, and returns the
// next free index.
@(private = "file")
menu_driver_check_fill :: proc(h: ^Host, item_id: dagda.Object_Id, k: int) -> int {
	checked, ok := menu_item_checked(h, item_id)
	if !ok {
		return k
	}
	for entry in h.driver_menu_checks[:k] {
		if entry.id == item_id {
			return k
		}
	}
	h.driver_menu_checks[k] = {id = item_id, checked = checked}
	return k + 1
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
	sdl.SetRenderDrawColor(r, MENU_CONTEXT_OUTLINE.r, MENU_CONTEXT_OUTLINE.g, MENU_CONTEXT_OUTLINE.b, MENU_CONTEXT_OUTLINE.a)
	ring1 := scale_frect(sdl.FRect{x = rect.x - 2, y = rect.y - 2, w = rect.w + 4, h = rect.h + 4}, scale_x, scale_y)
	ring2 := scale_frect(sdl.FRect{x = rect.x - 1, y = rect.y - 1, w = rect.w + 2, h = rect.h + 2}, scale_x, scale_y)
	sdl.RenderRect(r, &ring1)
	sdl.RenderRect(r, &ring2)
}

menu_window_clip_px :: proc(h: ^Host, scale_x, scale_y: f32) -> sdl.Rect {
	out_w, out_h: c.int
	if h.renderer != nil && sdl.GetCurrentRenderOutputSize(h.renderer, &out_w, &out_h) && out_w > 0 && out_h > 0 {
		return {x = 0, y = 0, w = out_w, h = out_h}
	}
	return {
		x = 0,
		y = 0,
		w = max(c.int(math.round(h.viewport.width * scale_x)), 1),
		h = max(c.int(math.round(h.viewport.height * scale_y)), 1),
	}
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

	if font_measure_width(font, text, MENU_FONT_PX) <= max_width {
		_ = font_draw_text(font, r, text, x, y, MENU_FONT_PX, color, scale_x, scale_y)
		return
	}

	ellipsis :: "..."
	ellipsis_w := font_measure_width(font, ellipsis, MENU_FONT_PX)
	if ellipsis_w >= max_width {
		_ = font_draw_text(font, r, text, x, y, MENU_FONT_PX, color, scale_x, scale_y)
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
		cw := font_measure_width(font, cluster, MENU_FONT_PX)
		if used + cw > budget {
			break
		}
		used += cw
		cut = grapheme.byte_index + len(cluster)
	}
	for cut > 0 && text[cut - 1] == ' ' {
		cut -= 1
	}
	drawn_w := font_draw_text(font, r, text[:cut], x, y, MENU_FONT_PX, color, scale_x, scale_y)
	_ = font_draw_text(font, r, ellipsis, x + drawn_w, y, MENU_FONT_PX, color, scale_x, scale_y)
}

// menu_draw_check_mark paints a check mark in the leading column of an item
// row, in the row's text color, about two logical points thick.
menu_draw_check_mark :: proc(r: ^sdl.Renderer, row: dagda.Rect, color: sdl.Color, scale_x, scale_y: f32) {
	x0 := row.x + MENU_CHECK_X
	cy := row.y + row.height * 0.5
	pts := [3][2]f32{
		{x0, cy},
		{x0 + MENU_CHECK_W * 0.35, cy + MENU_CHECK_H * 0.5},
		{x0 + MENU_CHECK_W, cy - MENU_CHECK_H * 0.5},
	}
	set_edit_color(r, color)
	thick := max(int(math.round(2 * scale_y)), 2)
	for k in 0 ..< thick {
		for seg in 0 ..< 2 {
			a, b := pts[seg], pts[seg + 1]
			_ = sdl.RenderLine(r, a[0] * scale_x, a[1] * scale_y + f32(k), b[0] * scale_x, b[1] * scale_y + f32(k))
		}
	}
}

menu_draw :: proc(h: ^Host, scale_x, scale_y: f32) {
	bar_visible := menu_bar_visible(h)
	if !bar_visible && !menu_is_open(&h.menu) {
		return
	}
	r := h.renderer
	win_clip := menu_window_clip_px(h, scale_x, scale_y)
	sdl.SetRenderClipRect(r, &win_clip)
	defer sdl.SetRenderClipRect(r, nil)

	// 1. Menu bar strip and titles.
	if bar_visible {
		bar := scale_frect({x = 0, y = 0, w = h.viewport.width, h = MENU_BAR_HEIGHT}, scale_x, scale_y)
		sdl.SetRenderDrawColor(r, MENU_BAR_BG.r, MENU_BAR_BG.g, MENU_BAR_BG.b, MENU_BAR_BG.a)
		sdl.RenderFillRect(r, &bar)
		border_y := scale_frect({x = 0, y = MENU_BAR_HEIGHT - 1, w = h.viewport.width, h = 1}, scale_x, scale_y)
		sdl.SetRenderDrawColor(r, MENU_BAR_BORDER.r, MENU_BAR_BORDER.g, MENU_BAR_BORDER.b, MENU_BAR_BORDER.a)
		sdl.RenderFillRect(r, &border_y)

		for m, i in h.app.menus {
			tr := menu_bar_title_rect(h, i)
			tr_px := scale_frect({x = tr.x, y = tr.y, w = tr.width, h = tr.height}, scale_x, scale_y)
			if h.menu.kind == .Menu_Bar && h.menu.menu_index == i {
				sdl.SetRenderDrawColor(r, MENU_TITLE_OPEN_BG.r, MENU_TITLE_OPEN_BG.g, MENU_TITLE_OPEN_BG.b, MENU_TITLE_OPEN_BG.a)
				sdl.RenderFillRect(r, &tr_px)
			}
			tx := tr.x + MENU_TITLE_PAD_X
			ty := tr.y + (tr.height - MENU_FONT_PX) * 0.5
			_ = font_draw_text(&h.font, r, m.text, tx, ty, MENU_FONT_PX, MENU_TITLE_TEXT, scale_x, scale_y)
		}
	}

	// 2. Open popup overlay (menu bar dropdown or context menu).
	if !menu_is_open(&h.menu) {
		return
	}
	popup := menu_popup_rect(h)
	items := menu_active_items(h)
	if popup.width <= 0 || popup.height <= 0 || len(items) == 0 {
		return
	}

	popup_px := scale_frect({x = popup.x, y = popup.y, w = popup.width, h = popup.height}, scale_x, scale_y)
	// Clip popup interior to the intersection of popup_px and the window output rect.
	px0 := max(c.int(math.floor(popup_px.x)), win_clip.x)
	py0 := max(c.int(math.floor(popup_px.y)), win_clip.y)
	px1 := min(c.int(math.ceil(popup_px.x + popup_px.w)), win_clip.x + win_clip.w)
	py1 := min(c.int(math.ceil(popup_px.y + popup_px.h)), win_clip.y + win_clip.h)
	popup_clip := sdl.Rect{x = px0, y = py0, w = max(px1 - px0, 0), h = max(py1 - py0, 0)}
	sdl.SetRenderClipRect(r, &popup_clip)

	sdl.SetRenderDrawColor(r, MENU_POPUP_BG.r, MENU_POPUP_BG.g, MENU_POPUP_BG.b, MENU_POPUP_BG.a)
	sdl.RenderFillRect(r, &popup_px)

	gutter := menu_items_checkable(h, items) ? MENU_CHECK_GUTTER : 0
	for item, i in items {
		ir := menu_popup_item_rect(h, popup, i)
		ir_px := scale_frect({x = ir.x, y = ir.y, w = ir.width, h = ir.height}, scale_x, scale_y)
		highlighted := item.enabled && h.menu.highlighted == i
		if highlighted {
			sdl.SetRenderDrawColor(r, MENU_ITEM_HIGHLIGHT_BG.r, MENU_ITEM_HIGHLIGHT_BG.g, MENU_ITEM_HIGHLIGHT_BG.b, MENU_ITEM_HIGHLIGHT_BG.a)
			sdl.RenderFillRect(r, &ir_px)
		}
		color := item.enabled ? MENU_ITEM_ENABLED_TEXT : MENU_ITEM_DISABLED_TEXT
		if checked, ok := menu_item_checked(h, item.info.id); ok && checked {
			menu_draw_check_mark(r, ir, color, scale_x, scale_y)
		}
		tx := ir.x + MENU_ITEM_PAD_X - 2 + gutter
		ty := ir.y + (ir.height - MENU_FONT_PX) * 0.5
		shortcut := h.menu.kind == .Menu_Bar ? menu_item_shortcut_label(h, item.info.id) : ""
		if len(shortcut) > 0 {
			sw := math.ceil(font_measure_width(&h.font, shortcut, MENU_FONT_PX))
			sx := max(popup.x + popup.width - MENU_ITEM_PAD_X - sw, popup.x + 2)
			label_max_w := max(sx - MENU_SHORTCUT_GAP - tx, 0)
			menu_draw_fitted_label(&h.font, r, item.text, tx, ty, label_max_w, color, scale_x, scale_y, &popup_clip)
			sc_color := MENU_ITEM_DISABLED_TEXT
			if item.enabled {
				sc_color = highlighted ? MENU_ITEM_HIGHLIGHT_SHORTCUT_TEXT : MENU_ITEM_SHORTCUT_TEXT
			}
			_ = font_draw_text(&h.font, r, shortcut, sx, ty, MENU_FONT_PX, sc_color, scale_x, scale_y)
		} else {
			label_max_w := max(popup.x + popup.width - MENU_ITEM_PAD_X - tx, 0)
			menu_draw_fitted_label(&h.font, r, item.text, tx, ty, label_max_w, color, scale_x, scale_y, &popup_clip)
		}
	}

	sdl.SetRenderDrawColor(r, MENU_POPUP_BORDER.r, MENU_POPUP_BORDER.g, MENU_POPUP_BORDER.b, MENU_POPUP_BORDER.a)
	sdl.RenderRect(r, &popup_px)
}
