package sdlhost

// The native macOS menu bar (#352), the part every platform compiles.
//
// On macOS, a window on the Cocoa video driver shows App.menus in the system
// menu bar at the top of the screen (an NSMenu per menu, see
// native_menu_darwin.odin) instead of the bar the host draws in the window.
// This file holds what does not touch AppKit, so the unit tests run it on
// every platform:
//
//   - Native_Menu_Model, the flat description of the native bar built from
//     App.menus, App.submenus, App.menu_checks and App.menu_shortcuts, with
//     the standard Edit, Window and Help menus merged in;
//   - the mapping from a host shortcut label ("Cmd+Shift+S") to an AppKit key
//     equivalent;
//   - the queue a native item's selection goes through to App.handle, on the
//     host loop, with the same rules and origin (.Local) as the drawn menu.
//
// Other platforms never set Native_Menu_State.eligible, so none of this runs
// there and the drawn bar paints exactly as before.

import "core:unicode/utf8"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Menu_Bar_Mode chooses where a window's App.menus appear (#352). The
// system menu bar is opt-in: the zero value keeps the drawn bar.
// New values are appended, so existing values keep their numbers.
Menu_Bar_Mode :: enum u8 {
	// The bar the host draws in the window, on every platform, and nothing
	// added to the macOS system menu bar (the v0.17 behaviour). The default.
	Drawn,
	// The platform's own menu bar where there is one: on macOS, a window on
	// the Cocoa video driver shows App.menus in the system menu bar and the
	// host draws no bar in the window (lay out with menu_bar_is_native()).
	// Everywhere else, and on macOS under the dummy or offscreen drivers
	// (headless runs, --snap), the host draws the bar in the window.
	Platform,
	// macOS: both the system menu bar and the drawn bar. Elsewhere the same
	// as Drawn.
	Native_And_Drawn,
}

Native_Menu_Key_Mod :: enum u8 {
	Shift,
	Ctrl,
	Option,
	Cmd,
}
Native_Menu_Key_Mods :: bit_set[Native_Menu_Key_Mod;u8]

// Native_Menu_Standard names a command of the standard Edit menu. Choosing
// one sends its key chord through the host's keyboard route, so it does
// what the same keys do (the focused text field first, then on_undo or
// on_redo).
Native_Menu_Standard :: enum u8 {
	None,
	Undo,
	Redo,
	Cut,
	Copy,
	Paste,
	Select_All,
}

Native_Menu_Node_Kind :: enum u8 {
	Menu, // a top-level menu: its title is in the system menu bar
	Item, // an app command (id)
	Submenu, // an app item that opens a submenu (id); its items follow it
	Separator,
	Standard, // a standard Edit command (standard)
}

// Native_Menu_Role says how the darwin layer places a top-level menu.
Native_Menu_Role :: enum u8 {
	Plain,
	Edit, // the standard Edit menu, with the app's Edit items merged in
	Window, // app items appended to the system Window menu
	Help, // set as NSApp.helpMenu, which gets the menu search field
}

// Native_Menu_Node is one row of the native bar. Nodes are in display
// order; a node's parent is the index of its Menu or Submenu node, -1 for
// a top-level Menu. Strings are offsets into Native_Menu_Model.text, so a
// model compares with plain equality.
Native_Menu_Node :: struct {
	kind:      Native_Menu_Node_Kind,
	role:      Native_Menu_Role,
	standard:  Native_Menu_Standard,
	enabled:   bool,
	checkable: bool,
	checked:   bool,
	mods:      Native_Menu_Key_Mods,
	parent:    i32,
	id:        dagda.Object_Id,
	title_off: u32,
	title_len: u32,
	key_off:   u32,
	key_len:   u32,
}

Native_Menu_Model :: struct {
	nodes: [dynamic]Native_Menu_Node,
	text:  [dynamic]u8,
}

// More nodes than this (only reachable by sharing one submenu at many depths)
// are left out of the native bar; the driver and shortcuts still reach them.
NATIVE_MENU_MAX_NODES :: 4096

Native_Menu_Request :: struct {
	id:       dagda.Object_Id,
	standard: Native_Menu_Standard, // .None: the app item id
}

// Native_Menu_Chord is a key equivalent as a key press: key is the AppKit
// key equivalent character (lower case, or an NSFunctionKey code point).
Native_Menu_Chord :: struct {
	key:  rune,
	mods: Native_Menu_Key_Mods,
}

// Native_Menu_State is embedded in Host. eligible is decided once per window
// when it opens (native_menu_init); the rest is used only while it is set.
Native_Menu_State :: struct {
	eligible:      bool, // the window shows its menus in the system menu bar
	forced:        bool, // DAGDA_NATIVE_MENU=1: .Drawn counts as .Platform
	installed:     bool, // this window's menus are in the system menu bar now
	rebuild_failed: bool,
	synced_serial: u64,
	shown:         Native_Menu_Model, // what the system menu bar shows
	scratch:       Native_Menu_Model,
	pending:       [dynamic]Native_Menu_Request,
	// AppKit objects (darwin): retained top-level NSMenuItems this window
	// inserted into the main menu, and items appended to the Window menu.
	top_items:     [dynamic]rawptr,
	window_items:  [dynamic]rawptr,
}

// menu_bar_is_native reports whether the window whose builder or callback is
// running shows App.menus in the macOS system menu bar instead of the drawn
// bar (#352). The host then reserves nothing at the top of the window, so a
// layout that leaves room for the drawn bar can use the space. It is false
// outside a builder or host callback, on other platforms, under the dummy and
// offscreen video drivers, and for Menu_Bar_Mode.Drawn (the default) and
// .Native_And_Drawn (which keep the drawn bar).
//
// An app that opts in with menu_bar = .Platform and lays its content out
// below the drawn bar reclaims the strip in its builder:
//
//	top := sdlhost.menu_bar_is_native() ? 0 : sdlhost.MENU_BAR_HEIGHT
menu_bar_is_native :: proc() -> bool {
	h := callback_host
	if h == nil {
		h = dispatch_host
	}
	return h != nil && native_menu_replaces_bar(h)
}

// native_menu_replaces_bar: the drawn bar is hidden because the system menu
// bar shows App.menus (menu_bar_visible).
native_menu_replaces_bar :: proc(h: ^Host) -> bool {
	return h.native_menu.eligible && native_menu_mode(h) == .Platform
}

// native_menu_mode is App.menu_bar, with .Drawn read as .Platform while
// DAGDA_NATIVE_MENU=1 forces the system menu bar on (for testing).
native_menu_mode :: proc(h: ^Host) -> Menu_Bar_Mode {
	if h.native_menu.forced && h.app.menu_bar == .Drawn {
		return .Platform
	}
	return h.app.menu_bar
}

native_menu_model_clear :: proc(m: ^Native_Menu_Model) {
	clear(&m.nodes)
	clear(&m.text)
}

native_menu_model_destroy :: proc(m: ^Native_Menu_Model) {
	delete(m.nodes)
	delete(m.text)
	m^ = {}
}

native_menu_model_equal :: proc(a, b: ^Native_Menu_Model) -> bool {
	if len(a.nodes) != len(b.nodes) || len(a.text) != len(b.text) {
		return false
	}
	for n, i in a.nodes {
		if n != b.nodes[i] {
			return false
		}
	}
	return string(a.text[:]) == string(b.text[:])
}

native_menu_node_title :: proc(m: ^Native_Menu_Model, n: Native_Menu_Node) -> string {
	return string(m.text[n.title_off:][:n.title_len])
}

native_menu_node_key :: proc(m: ^Native_Menu_Model, n: Native_Menu_Node) -> string {
	return string(m.text[n.key_off:][:n.key_len])
}

// native_menu_title_equal compares a menu label with a plain title, ignoring
// ASCII case and the '&' mnemonic markers ("&Edit" is "Edit").
native_menu_title_equal :: proc(label: string, want: string) -> bool {
	j := 0
	for i := 0; i < len(label); i += 1 {
		c := label[i]
		if c == '&' {
			if i + 1 < len(label) && label[i + 1] == '&' {
				i += 1
			} else {
				continue
			}
		}
		if j >= len(want) || ascii_lower(c) != ascii_lower(want[j]) {
			return false
		}
		j += 1
	}
	return j == len(want)
}

// native_menu_push_text appends a label to the model's text with its '&'
// mnemonic markers removed ("&&" is a literal '&'): macOS menus have no
// mnemonics.
@(private = "file")
native_menu_push_label :: proc(m: ^Native_Menu_Model, label: string) -> (off: u32, n: u32) {
	off = u32(len(m.text))
	for i := 0; i < len(label); i += 1 {
		c := label[i]
		if c == '&' {
			if i + 1 < len(label) && label[i + 1] == '&' {
				i += 1
			} else {
				continue
			}
		}
		append(&m.text, c)
	}
	return off, u32(len(m.text)) - off
}

@(private = "file")
native_menu_push_raw :: proc(m: ^Native_Menu_Model, s: string) -> (off: u32, n: u32) {
	off = u32(len(m.text))
	append(&m.text, s)
	return off, u32(len(s))
}

@(private = "file")
native_menu_add :: proc(m: ^Native_Menu_Model, node: Native_Menu_Node) -> (index: i32, ok: bool) {
	if len(m.nodes) >= NATIVE_MENU_MAX_NODES {
		return -1, false
	}
	append(&m.nodes, node)
	return i32(len(m.nodes) - 1), true
}

// native_menu_key_from_label maps a host shortcut label, as menu rows show it
// ("Cmd+P", "Cmd+Shift+S", "Ctrl+Option+Up", "Cmd+F5"), to an AppKit key
// equivalent and modifier mask. A letter becomes lower case (Shift is in the
// mask). Labels with more than one keystroke ("Cmd+K Cmd+S") or a modifier
// macOS menus cannot show have none: ok = false, and the row shows no key.
// So do chords without Command or Control ("F5", "Option+E", "Shift+Up"):
// AppKit matches a key equivalent before the window sees the key, and those
// keys type text, compose accents or edit in a field.
native_menu_key_from_label :: proc(label: string, buf: []u8) -> (key: string, mods: Native_Menu_Key_Mods, ok: bool) {
	if len(label) == 0 || len(buf) < 4 {
		return "", {}, false
	}
	for i in 0 ..< len(label) {
		if label[i] == ' ' {
			return "", {}, false // a key sequence
		}
	}
	start := 0
	key_tok := ""
	for i := 0; i <= len(label); i += 1 {
		if i < len(label) && label[i] != '+' {
			continue
		}
		tok := label[start:i]
		if i == len(label) {
			key_tok = tok
			break
		}
		if len(tok) == 0 {
			// "Cmd++": the key is '+'.
			if i + 1 == len(label) {
				key_tok = "+"
				break
			}
			return "", {}, false
		}
		switch tok {
		case "Cmd":
			mods += {.Cmd}
		case "Ctrl":
			mods += {.Ctrl}
		case "Option", "Alt":
			mods += {.Option}
		case "Shift":
			mods += {.Shift}
		case:
			return "", {}, false
		}
		start = i + 1
	}
	if len(key_tok) == 0 || mods & {.Cmd, .Ctrl} == {} {
		return "", {}, false
	}
	r: rune = -1
	if len(key_tok) == 1 {
		c := key_tok[0]
		if c < 0x20 || c >= 0x7F {
			return "", {}, false
		}
		r = rune(ascii_lower(c))
	} else {
		switch key_tok {
		case "Up":        r = 0xF700
		case "Down":      r = 0xF701
		case "Left":      r = 0xF702
		case "Right":     r = 0xF703
		case "Insert":    r = 0xF727
		case "Delete":    r = 0xF728
		case "Home":      r = 0xF729
		case "End":       r = 0xF72B
		case "PageUp":    r = 0xF72C
		case "PageDown":  r = 0xF72D
		case "Enter":     r = '\r'
		case "Esc":       r = 0x1B
		case "Space":     r = ' '
		case "Tab":       r = '\t'
		case "Backspace": r = 0x08
		case:
			if key_tok[0] == 'F' && len(key_tok) <= 3 {
				n := 0
				for c in key_tok[1:] {
					if c < '0' || c > '9' {
						return "", {}, false
					}
					n = n * 10 + int(c - '0')
				}
				if n >= 1 && n <= 35 {
					r = rune(0xF704 + n - 1)
				}
			}
		}
	}
	if r < 0 {
		return "", {}, false
	}
	b, w := utf8.encode_rune(r)
	copy(buf, b[:w])
	return string(buf[:w]), mods, true
}

@(private = "file")
Native_Menu_Standard_Row :: struct {
	standard: Native_Menu_Standard,
	title:    string,
	key:      string,
	mods:     Native_Menu_Key_Mods,
}

// The standard Edit commands, in macOS order.
@(private = "file")
NATIVE_MENU_STANDARD_EDIT := [?]Native_Menu_Standard_Row{
	{.Undo, "Undo", "z", {.Cmd}},
	{.Redo, "Redo", "z", {.Cmd, .Shift}},
	{.Cut, "Cut", "x", {.Cmd}},
	{.Copy, "Copy", "c", {.Cmd}},
	{.Paste, "Paste", "v", {.Cmd}},
	{.Select_All, "Select All", "a", {.Cmd}},
}

// native_menu_standard_chord is the key press a standard Edit command sends
// through the host's keyboard route.
native_menu_standard_chord :: proc(s: Native_Menu_Standard) -> Native_Menu_Chord {
	for row in NATIVE_MENU_STANDARD_EDIT {
		if row.standard == s {
			return {key = rune(row.key[0]), mods = row.mods}
		}
	}
	return {}
}

// native_menu_chord_event maps a chord to the SDL key and modifiers of the
// same press. Printable ASCII keys are their own SDL keycodes.
native_menu_chord_event :: proc(chord: Native_Menu_Chord) -> (key: sdl.Keycode, mod: sdl.Keymod, ok: bool) {
	r := chord.key
	switch {
	case r >= 0x20 && r < 0x7F, r == '\r', r == '\t', r == 0x1B, r == 0x08:
		key = sdl.Keycode(r)
	case r == 0xF700:
		key = sdl.K_UP
	case r == 0xF701:
		key = sdl.K_DOWN
	case r == 0xF702:
		key = sdl.K_LEFT
	case r == 0xF703:
		key = sdl.K_RIGHT
	case r >= 0xF704 && r < 0xF704 + 12:
		key = sdl.Keycode(u32(sdl.K_F1) + u32(r - 0xF704))
	case r >= 0xF704 + 12 && r < 0xF704 + 24:
		key = sdl.Keycode(u32(sdl.K_F13) + u32(r - 0xF704 - 12))
	case r == 0xF727:
		key = sdl.K_INSERT
	case r == 0xF728:
		key = sdl.K_DELETE
	case r == 0xF729:
		key = sdl.K_HOME
	case r == 0xF72B:
		key = sdl.K_END
	case r == 0xF72C:
		key = sdl.K_PAGEUP
	case r == 0xF72D:
		key = sdl.K_PAGEDOWN
	case:
		return 0, {}, false
	}
	if .Cmd in chord.mods {mod |= sdl.KMOD_LGUI}
	if .Ctrl in chord.mods {mod |= sdl.KMOD_LCTRL}
	if .Option in chord.mods {mod |= sdl.KMOD_LALT}
	if .Shift in chord.mods {mod |= sdl.KMOD_LSHIFT}
	return key, mod, true
}

@(private = "file")
native_menu_add_items :: proc(h: ^Host, m: ^Native_Menu_Model, items: []Menu_Item, parent: i32, level: int, chain: ^[MENU_MAX_DEPTH + 1]dagda.Object_Id) -> bool {
	for item in items {
		id := item.info.id
		node := Native_Menu_Node{parent = parent, id = id, enabled = item.enabled}
		node.title_off, node.title_len = native_menu_push_label(m, item.text)
		sub, has_sub := menu_submenu_items(h, id)
		if has_sub {
			in_chain := false
			for k in 0 ..< level {
				if chain[k] == id {
					in_chain = true
				}
			}
			if level >= MENU_MAX_DEPTH || in_chain {
				// Drawn dimmed and inert where it cannot open.
				node.kind = .Item
				node.enabled = false
				if _, ok := native_menu_add(m, node); !ok {
					return false
				}
				continue
			}
			node.kind = .Submenu
			index, ok := native_menu_add(m, node)
			if !ok {
				return false
			}
			chain[level] = id
			if !native_menu_add_items(h, m, sub, index, level + 1, chain) {
				return false
			}
			continue
		}
		node.kind = .Item
		if checked, ok := menu_item_checked(h, id); ok {
			node.checkable = true
			node.checked = checked
		}
		if label := menu_item_shortcut_label(h, id); len(label) > 0 {
			buf: [8]u8
			if key, mods, ok := native_menu_key_from_label(label, buf[:]); ok {
				node.key_off, node.key_len = native_menu_push_raw(m, key)
				node.mods = mods
			}
		}
		if _, ok := native_menu_add(m, node); !ok {
			return false
		}
	}
	return true
}

@(private = "file")
native_menu_add_menu :: proc(h: ^Host, m: ^Native_Menu_Model, title: string, role: Native_Menu_Role, items: []Menu_Item) -> bool {
	node := Native_Menu_Node{kind = .Menu, role = role, parent = -1, enabled = true}
	node.title_off, node.title_len = native_menu_push_label(m, title)
	index, ok := native_menu_add(m, node)
	if !ok {
		return false
	}
	if role == .Edit {
		// Undo and Redo, a separator, Cut to Select All, a separator, the
		// app's items: never a leading, trailing or doubled separator. An
		// app item named like a standard one replaces it.
		for row, k in NATIVE_MENU_STANDARD_EDIT {
			shadowed := false
			for item in items {
				if native_menu_title_equal(item.text, row.title) {
					shadowed = true
				}
			}
			if shadowed {
				continue
			}
			last := m.nodes[len(m.nodes) - 1].kind
			if k >= 2 && last == .Standard && m.nodes[len(m.nodes) - 1].standard <= .Redo {
				if _, sok := native_menu_add(m, {kind = .Separator, parent = index}); !sok {
					return false
				}
			}
			std := Native_Menu_Node{kind = .Standard, standard = row.standard, parent = index, enabled = true, mods = row.mods}
			std.title_off, std.title_len = native_menu_push_raw(m, row.title)
			std.key_off, std.key_len = native_menu_push_raw(m, row.key)
			if _, sok := native_menu_add(m, std); !sok {
				return false
			}
		}
		if len(items) > 0 && m.nodes[len(m.nodes) - 1].kind == .Standard {
			if _, sok := native_menu_add(m, {kind = .Separator, parent = index}); !sok {
				return false
			}
		}
	}
	chain: [MENU_MAX_DEPTH + 1]dagda.Object_Id
	return native_menu_add_items(h, m, items, index, 0, &chain)
}

// native_menu_build describes the native bar for h's App.menus into m:
//
//   - the app's menus in declaration order, labels without '&';
//   - Edit: the standard Undo, Redo, Cut, Copy, Paste and Select All, then the
//     items of the app's menu titled Edit (if any, at its position; otherwise
//     after a leading File menu, else first). An app item named like a
//     standard one replaces it;
//   - Window: the items of an app menu titled Window, appended to the system
//     Window menu;
//   - Help: the app's menu titled Help, or an empty one, last, so the system
//     menu search has a home.
//
// Items keep their IDs, enabled state, checks (App.menu_checks) and
// shortcuts (the label the drawn row shows, as a key equivalent). Submenus
// nest as in the drawn menu, with the same depth limit; a row that cannot
// open there is disabled here. Returns false when the menus need more than
// NATIVE_MENU_MAX_NODES nodes.
native_menu_build :: proc(h: ^Host, m: ^Native_Menu_Model) -> bool {
	native_menu_model_clear(m)
	if len(h.app.menus) == 0 {
		return true
	}
	if !h.submenu_index.ready && len(h.app.submenus) > 0 {
		menu_submenu_index_rebuild(h)
	}
	edit_at, window_at, help_at := -1, -1, -1
	for menu, i in h.app.menus {
		if edit_at < 0 && native_menu_title_equal(menu.text, "Edit") {
			edit_at = i
		} else if window_at < 0 && native_menu_title_equal(menu.text, "Window") {
			window_at = i
		} else if help_at < 0 && native_menu_title_equal(menu.text, "Help") {
			help_at = i
		}
	}
	// Without an app Edit menu, the standard one goes after a leading File
	// menu, else first.
	standard_edit_after := -1
	if edit_at < 0 && native_menu_title_equal(h.app.menus[0].text, "File") {
		standard_edit_after = 0
	}
	if edit_at < 0 && standard_edit_after < 0 {
		if !native_menu_add_menu(h, m, "Edit", .Edit, nil) {
			return false
		}
	}
	for menu, i in h.app.menus {
		if i == window_at || i == help_at {
			continue
		}
		role := i == edit_at ? Native_Menu_Role.Edit : .Plain
		if !native_menu_add_menu(h, m, menu.text, role, menu.items) {
			return false
		}
		if i == standard_edit_after {
			if !native_menu_add_menu(h, m, "Edit", .Edit, nil) {
				return false
			}
		}
	}
	if window_at >= 0 {
		if !native_menu_add_menu(h, m, h.app.menus[window_at].text, .Window, h.app.menus[window_at].items) {
			return false
		}
	}
	help_title := help_at >= 0 ? h.app.menus[help_at].text : "Help"
	help_items := help_at >= 0 ? h.app.menus[help_at].items : nil
	return native_menu_add_menu(h, m, help_title, .Help, help_items)
}

// native_menu_queue records a native item's selection. AppKit calls the item's
// action inside SDL's event pump; the request runs on the next host loop turn
// (native_menu_apply), outside the pump, like an accessibility press.
native_menu_queue :: proc(h: ^Host, req: Native_Menu_Request) {
	append(&h.native_menu.pending, req)
	host_wake()
}

// native_menu_item_shown reports whether the native bar shows id as an
// enabled command that can be reached: every menu and submenu above it is
// enabled too.
native_menu_item_shown :: proc(m: ^Native_Menu_Model, id: dagda.Object_Id) -> bool {
	for n in m.nodes {
		if n.kind != .Item || n.id != id || !n.enabled {
			continue
		}
		reachable := true
		for p := n.parent; p >= 0; p = m.nodes[p].parent {
			if !m.nodes[p].enabled {
				reachable = false
				break
			}
		}
		if reachable {
			return true
		}
	}
	return false
}

// native_menu_apply runs the queued selections in order. An app item reaches
// App.handle (or on_action, for an item in App.action_controls) with
// .Activate and current_action_origin() == .Local, exactly as a click on the
// drawn row: only if the native bar shows it as an enabled command (its menu
// and every submenu above it enabled), never for a row that opens a submenu.
// It closes any open host popup first and rebuilds once when the handler
// returns true.
//
// A standard Edit command sends its key press to the host's keyboard route
// instead (send_key), which does what that key does on every platform: the
// focused field first, then on_undo or on_redo. Returns false when a rebuild
// failed.
native_menu_apply :: proc(h: ^Host, send_key: proc(h: ^Host, chord: Native_Menu_Chord) -> bool = nil) -> bool {
	if len(h.native_menu.pending) == 0 {
		return true
	}
	for i := 0; i < len(h.native_menu.pending); i += 1 {
		req := h.native_menu.pending[i]
		if h.closing {
			break
		}
		if req.standard != .None {
			if send_key != nil {
				_ = send_key(h, native_menu_standard_chord(req.standard))
			}
			continue
		}
		if !native_menu_item_shown(&h.native_menu.shown, req.id) || menu_item_is_submenu(h, req.id) {
			continue
		}
		_ = menu_close(h)
		if menu_activate_local(h, req.id) {
			if !host_rebuild_frame(h) {
				clear(&h.native_menu.pending)
				h.native_menu.rebuild_failed = true
				return false
			}
		}
		h.needs_redraw = true
	}
	clear(&h.native_menu.pending)
	return true
}

native_menu_state_destroy :: proc(st: ^Native_Menu_State) {
	native_menu_model_destroy(&st.shown)
	native_menu_model_destroy(&st.scratch)
	delete(st.pending)
	delete(st.top_items)
	delete(st.window_items)
	st^ = {}
}
