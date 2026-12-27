#+test
package sdlhost

// The native macOS menu bar's model and dispatch (#352), which run without
// AppKit, so every platform tests them.

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

@(private = "file")
STAMP :: dagda.Object_Id(10)
@(private = "file")
LOCKED :: dagda.Object_Id(11)
@(private = "file")
MARK :: dagda.Object_Id(12)
@(private = "file")
WRAP :: dagda.Object_Id(13)
@(private = "file")
TRIM :: dagda.Object_Id(14)
@(private = "file")
APP_UNDO :: dagda.Object_Id(15)
@(private = "file")
LAYOUT :: dagda.Object_Id(20) // opens a submenu
@(private = "file")
TITLE_SLIDE :: dagda.Object_Id(21)
@(private = "file")
SECTION :: dagda.Object_Id(22)
@(private = "file")
DEAD :: dagda.Object_Id(23) // disabled, opens a submenu
@(private = "file")
INSIDE_DEAD :: dagda.Object_Id(24)
@(private = "file")
ABOUT :: dagda.Object_Id(30)
@(private = "file")
LOOP :: dagda.Object_Id(40) // opens a submenu that contains itself

@(private = "file")
Native_Test_App :: struct {
	elements:   [1]dagda.Canvas_Element,
	file_items: [3]Menu_Item,
	view_items: [1]Menu_Item,
	edit_items: [2]Menu_Item,
	slide:      [3]Menu_Item,
	layouts:    [2]Menu_Item,
	dead:       [1]Menu_Item,
	loop:       [1]Menu_Item,
	help_items: [1]Menu_Item,
	menus:      [5]Menu,
	submenus:   [3]Submenu,
	checks:     [1]dagda.Menu_Check,
	shortcuts:  [3]Menu_Shortcut,
	activated:  [dynamic]dagda.Object_Id,
	origins:    [dynamic]Action_Origin,
}

@(private = "file")
native_test_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	app := (^Native_Test_App)(user_data)
	app.elements[0] = {info = {id = 1, role = "note.title"}, kind = .Label, text = "Note", bounds = {x = 40, y = 120, width = 300, height = 60}}
	return {size = {width = 480, height = 300}, elements = app.elements[:]}
}

@(private = "file")
native_test_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	app := (^Native_Test_App)(user_data)
	if action != .Activate {
		return false
	}
	append(&app.activated, id)
	append(&app.origins, current_action_origin())
	return true
}

@(private = "file")
native_test_host :: proc(t: ^testing.T, h: ^Host, app: ^Native_Test_App) -> (ok: bool) {
	app.file_items = {
		{info = {id = STAMP, role = "cmd.stamp"}, text = "&Stamp", enabled = true},
		{info = {id = LOCKED, role = "cmd.locked"}, text = "Locked", enabled = false},
		{info = {id = MARK, role = "cmd.mark"}, text = "Save && Mark", enabled = true},
	}
	app.view_items = {{info = {id = WRAP, role = "view.wrap"}, text = "Word Wrap", enabled = true}}
	app.edit_items = {
		{info = {id = APP_UNDO, role = "edit.undo"}, text = "&Undo", enabled = true},
		{info = {id = TRIM, role = "edit.trim"}, text = "Trim", enabled = true},
	}
	app.slide = {
		{info = {id = LAYOUT, role = "slide.layout"}, text = "Layout", enabled = true},
		{info = {id = DEAD, role = "slide.dead"}, text = "Dead", enabled = false},
		{info = {id = LOOP, role = "slide.loop"}, text = "Loop", enabled = true},
	}
	app.layouts = {
		{info = {id = TITLE_SLIDE, role = "layout.title"}, text = "Title Slide", enabled = true},
		{info = {id = SECTION, role = "layout.section"}, text = "Section Header", enabled = false},
	}
	app.dead = {{info = {id = INSIDE_DEAD, role = "dead.inside"}, text = "Inside", enabled = true}}
	app.loop = {{info = {id = LOOP, role = "slide.loop"}, text = "Loop", enabled = true}}
	app.help_items = {{info = {id = ABOUT, role = "help.about"}, text = "About Notes", enabled = true}}
	app.menus = {
		{text = "&File", items = app.file_items[:]},
		{text = "View", items = app.view_items[:]},
		{text = "&Help", items = app.help_items[:]},
		{text = "Slide", items = app.slide[:]},
		{text = "&Edit", items = app.edit_items[:]},
	}
	app.submenus = {
		{item_id = LAYOUT, items = app.layouts[:]},
		{item_id = DEAD, items = app.dead[:]},
		{item_id = LOOP, items = app.loop[:]},
	}
	app.checks = {{id = WRAP, checked = true}}
	app.shortcuts = {{item_id = STAMP, shortcut = .Print}, {item_id = MARK, shortcut = .Save_As}, {item_id = APP_UNDO, shortcut = .Undo}}
	h.app = App{
		title          = "Native",
		width          = 480,
		height         = 300,
		user_data      = app,
		canvas         = native_test_canvas,
		handle         = native_test_handle,
		menus          = app.menus[:],
		submenus       = app.submenus[:],
		menu_checks    = app.checks[:],
		menu_shortcuts = app.shortcuts[:],
	}
	h.viewport = {width = 480, height = 300}
	h.menu.highlighted = -1
	if !testing.expect(t, font_init(&h.font)) {
		h^ = {}
		return false
	}
	if !testing.expect(t, host_rebuild_frame(h)) {
		font_destroy(&h.font)
		h^ = {}
		return false
	}
	return true
}

@(private = "file")
native_test_destroy :: proc(h: ^Host, app: ^Native_Test_App) {
	native_menu_state_destroy(&h.native_menu)
	menu_submenu_index_destroy(&h.submenu_index)
	delete(h.menu_walk_levels)
	font_destroy_textures(&h.font)
	font_destroy(&h.font)
	text_edit_destroy(&h.text_edit)
	dagda.frame_destroy(&h.driver_frame)
	delete(h.driver_menu_checks)
	delete(h.driver_menu_tree)
	delete(h.driver_menu_access_keys)
	delete(h.driver_menu_labels)
	dagda.frame_destroy(&h.frame)
	delete(app.activated)
	delete(app.origins)
}

// native_test_outline writes the model one node per line, indented by depth:
// "kind title [id] [off] [key mods] [check]".
@(private = "file")
native_test_outline :: proc(m: ^Native_Menu_Model) -> string {
	b := strings.builder_make(context.temp_allocator)
	for n in m.nodes {
		depth := 0
		for p := n.parent; p >= 0; p = m.nodes[p].parent {
			depth += 1
		}
		for _ in 0 ..< depth {
			strings.write_string(&b, "  ")
		}
		fmt.sbprintf(&b, "%v %q", n.kind, native_menu_node_title(m, n))
		if n.kind == .Menu && n.role != .Plain {
			fmt.sbprintf(&b, " role=%v", n.role)
		}
		if n.kind == .Item || n.kind == .Submenu {
			fmt.sbprintf(&b, " id=%d", u64(n.id))
		}
		if !n.enabled && n.kind != .Separator {
			strings.write_string(&b, " off")
		}
		if key := native_menu_node_key(m, n); len(key) > 0 {
			fmt.sbprintf(&b, " key=%q", key)
			for mod in Native_Menu_Key_Mod {
				if mod in n.mods {
					fmt.sbprintf(&b, "+%v", mod)
				}
			}
		}
		if n.checkable {
			fmt.sbprintf(&b, " checked=%v", n.checked)
		}
		strings.write_byte(&b, '\n')
	}
	return strings.to_string(b)
}

// native_test_primary puts the primary modifier of the shortcut labels the
// host shows (Cmd on macOS, Ctrl elsewhere) in place of PRIMARY. The standard
// Edit commands only exist on macOS and always say Cmd.
@(private = "file")
native_test_primary :: proc(s: string) -> string {
	out, _ := strings.replace_all(s, "PRIMARY", ODIN_OS == .Darwin ? "Cmd" : "Ctrl", context.temp_allocator)
	return out
}

@(test)
test_native_menu_model_mirrors_app_menus :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	app: Native_Test_App
	h: Host
	ok := native_test_host(t, &h, &app)
	if !ok {
		return
	}
	defer native_test_destroy(&h, &app)

	m: Native_Menu_Model
	defer native_menu_model_destroy(&m)
	testing.expect(t, native_menu_build(&h, &m))
	// Declaration order; '&' markers gone ("&&" is a literal '&'); Help moves
	// last; the app's Edit keeps its place, takes the standard commands and
	// its own Undo (with the shortcut the drawn row shows) replaces the
	// standard Undo; checks, disabled rows and shortcuts carry over;
	// submenus nest; a disabled submenu row stays disabled; a row inside its
	// own chain cannot open and is a disabled item.
	want := `Menu "File"
  Item "Stamp" id=10 key="p"+PRIMARY
  Item "Locked" id=11 off
  Item "Save & Mark" id=12 key="s"+Shift+PRIMARY
Menu "View"
  Item "Word Wrap" id=13 checked=true
Menu "Slide"
  Submenu "Layout" id=20
    Item "Title Slide" id=21
    Item "Section Header" id=22 off
  Submenu "Dead" id=23 off
    Item "Inside" id=24
  Submenu "Loop" id=40
    Item "Loop" id=40 off
Menu "Edit" role=Edit
  Standard "Redo" key="z"+Shift+Cmd
  Separator ""
  Standard "Cut" key="x"+Cmd
  Standard "Copy" key="c"+Cmd
  Standard "Paste" key="v"+Cmd
  Standard "Select All" key="a"+Cmd
  Separator ""
  Item "Undo" id=15 key="z"+PRIMARY
  Item "Trim" id=14
Menu "Help" role=Help
  Item "About Notes" id=30
`
	got := native_test_outline(&m)
	want = native_test_primary(want)
	testing.expectf(t, got == want, "model:\n%s\nwant:\n%s", got, want)

	// The same menus build the same model; a change in enabled state, a
	// check or a label does not.
	m2: Native_Menu_Model
	defer native_menu_model_destroy(&m2)
	testing.expect(t, native_menu_build(&h, &m2))
	testing.expect(t, native_menu_model_equal(&m, &m2))
	app.view_items[0].enabled = false
	testing.expect(t, native_menu_build(&h, &m2))
	testing.expect(t, !native_menu_model_equal(&m, &m2))
	app.view_items[0].enabled = true
	app.checks[0].checked = false
	testing.expect(t, native_menu_build(&h, &m2))
	testing.expect(t, !native_menu_model_equal(&m, &m2))
	app.checks[0].checked = true
	app.file_items[0].text = "Stamp!"
	testing.expect(t, native_menu_build(&h, &m2))
	testing.expect(t, !native_menu_model_equal(&m, &m2))
}

@(test)
test_native_menu_standard_menus_placement :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	app: Native_Test_App
	h: Host
	ok := native_test_host(t, &h, &app)
	if !ok {
		return
	}
	defer native_test_destroy(&h, &app)
	m: Native_Menu_Model
	defer native_menu_model_destroy(&m)

	// No app Edit menu, File first: Edit follows File, with every standard
	// command; no app Help: an empty Help is still last, for the search
	// field.
	window_items := [1]Menu_Item{{info = {id = 50, role = "window.tile"}, text = "Tile", enabled = true}}
	h.app.menus = {{text = "File", items = app.file_items[:1]}, {text = "Window", items = window_items[:]}, {text = "View", items = app.view_items[:]}}
	testing.expect(t, native_menu_build(&h, &m))
	want := `Menu "File"
  Item "Stamp" id=10 key="p"+PRIMARY
Menu "Edit" role=Edit
  Standard "Undo" key="z"+Cmd
  Standard "Redo" key="z"+Shift+Cmd
  Separator ""
  Standard "Cut" key="x"+Cmd
  Standard "Copy" key="c"+Cmd
  Standard "Paste" key="v"+Cmd
  Standard "Select All" key="a"+Cmd
Menu "View"
  Item "Word Wrap" id=13 checked=true
Menu "Window" role=Window
  Item "Tile" id=50
Menu "Help" role=Help
`
	got := native_test_outline(&m)
	want = native_test_primary(want)
	testing.expectf(t, got == want, "model:\n%s\nwant:\n%s", got, want)

	// No File first: Edit is first.
	h.app.menus = {{text = "View", items = app.view_items[:]}}
	testing.expect(t, native_menu_build(&h, &m))
	testing.expect(t, len(m.nodes) > 0 && m.nodes[0].kind == .Menu && m.nodes[0].role == .Edit)

	// No menus: nothing in the system menu bar.
	h.app.menus = nil
	testing.expect(t, native_menu_build(&h, &m))
	testing.expect_value(t, len(m.nodes), 0)
}

@(test)
test_native_menu_key_from_label :: proc(t: ^testing.T) {
	Case :: struct {
		label: string,
		key:   string,
		mods:  Native_Menu_Key_Mods,
		ok:    bool,
	}
	cases := [?]Case{
		{"Cmd+P", "p", {.Cmd}, true},
		{"Cmd+Shift+S", "s", {.Cmd, .Shift}, true},
		{"Ctrl+Option+Up", "\uF700", {.Ctrl, .Option}, true},
		{"Ctrl+Alt+Down", "\uF701", {.Ctrl, .Option}, true},
		{"Cmd+F5", "\uF708", {.Cmd}, true},
		{"F5", "", {}, false}, // no Command or Control: the key stays with the window
		{"Option+E", "", {}, false},
		{"Shift+Up", "", {}, false},
		{"Cmd+F12", "\uF70F", {.Cmd}, true},
		{"Cmd+Enter", "\r", {.Cmd}, true},
		{"Cmd+Esc", "\x1b", {.Cmd}, true},
		{"Cmd+Space", " ", {.Cmd}, true},
		{"Cmd+Delete", "\uF728", {.Cmd}, true},
		{"Cmd+Backspace", "\x08", {.Cmd}, true},
		{"Cmd+/", "/", {.Cmd}, true},
		{"Cmd+=", "=", {.Cmd}, true},
		{"Cmd++", "+", {.Cmd}, true},
		{"Cmd+K Cmd+S", "", {}, false}, // a key sequence
		{"Super+K", "", {}, false},
		{"Win+K", "", {}, false},
		{"Cmd+F99", "", {}, false},
		{"Cmd+", "", {}, false},
		{"", "", {}, false},
	}
	for c in cases {
		buf: [8]u8
		key, mods, ok := native_menu_key_from_label(c.label, buf[:])
		testing.expectf(t, ok == c.ok && key == c.key && mods == c.mods, "%q: got %q %v %v, want %q %v %v", c.label, key, mods, ok, c.key, c.mods, c.ok)
	}
}

@(test)
test_native_menu_chord_event :: proc(t: ^testing.T) {
	Case :: struct {
		chord: Native_Menu_Chord,
		key:   sdl.Keycode,
		mod:   sdl.Keymod,
		ok:    bool,
	}
	cases := [?]Case{
		{{'p', {.Cmd}}, sdl.K_P, sdl.KMOD_LGUI, true},
		{{'s', {.Cmd, .Shift}}, sdl.K_S, sdl.KMOD_LGUI | sdl.KMOD_LSHIFT, true},
		{{'/', {.Ctrl, .Option}}, sdl.K_SLASH, sdl.KMOD_LCTRL | sdl.KMOD_LALT, true},
		{{0xF700, {.Cmd}}, sdl.K_UP, sdl.KMOD_LGUI, true},
		{{0xF708, {.Cmd}}, sdl.K_F5, sdl.KMOD_LGUI, true},
		{{0xF704 + 12, {.Cmd}}, sdl.K_F13, sdl.KMOD_LGUI, true},
		{{0xF728, {.Cmd}}, sdl.K_DELETE, sdl.KMOD_LGUI, true},
		{{0x08, {.Cmd}}, sdl.K_BACKSPACE, sdl.KMOD_LGUI, true},
		{{'\r', {.Cmd}}, sdl.K_RETURN, sdl.KMOD_LGUI, true},
		{{0xF7FF, {.Cmd}}, 0, {}, false},
		{{0xE9, {.Cmd}}, 0, {}, false},
	}
	for c in cases {
		key, mod, ok := native_menu_chord_event(c.chord)
		testing.expectf(t, key == c.key && mod == c.mod && ok == c.ok, "%v: got %v %v %v", c.chord, key, mod, ok)
	}
	// Every standard Edit command has a chord the host understands.
	for s in Native_Menu_Standard {
		if s == .None {
			continue
		}
		_, _, ok := native_menu_chord_event(native_menu_standard_chord(s))
		testing.expectf(t, ok, "%v", s)
	}
}

@(test)
test_native_menu_selection_reaches_handle :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	app: Native_Test_App
	h: Host
	ok := native_test_host(t, &h, &app)
	if !ok {
		return
	}
	defer native_test_destroy(&h, &app)
	testing.expect(t, native_menu_build(&h, &h.native_menu.shown))

	@(static) chords: [8]Native_Menu_Chord
	@(static) chord_count: int
	chord_count = 0
	send :: proc(h: ^Host, chord: Native_Menu_Chord) -> bool {
		chords[chord_count] = chord
		chord_count += 1
		return true
	}
	serial := h.frame_serial
	// An enabled command, at the top and inside a submenu: once each, .Local,
	// one rebuild each, in order.
	native_menu_queue(&h, {id = STAMP})
	native_menu_queue(&h, {id = TITLE_SLIDE})
	// Refused: a disabled item, an item under a disabled submenu row, a row
	// that opens a submenu, an ID no menu shows.
	native_menu_queue(&h, {id = LOCKED})
	native_menu_queue(&h, {id = INSIDE_DEAD})
	native_menu_queue(&h, {id = LAYOUT})
	native_menu_queue(&h, {id = 999})
	// A standard Edit command sends its chord through the keyboard route.
	native_menu_queue(&h, {standard = .Copy})
	native_menu_queue(&h, {standard = .Redo})
	testing.expect(t, native_menu_apply(&h, send))
	testing.expect_value(t, len(h.native_menu.pending), 0)
	testing.expect_value(t, len(app.activated), 2)
	if len(app.activated) == 2 {
		testing.expect_value(t, app.activated[0], STAMP)
		testing.expect_value(t, app.activated[1], TITLE_SLIDE)
		testing.expect_value(t, app.origins[0], Action_Origin.Local)
		testing.expect_value(t, app.origins[1], Action_Origin.Local)
	}
	testing.expect_value(t, h.frame_serial, serial + 2)
	testing.expect_value(t, chord_count, 2)
	testing.expect_value(t, chords[0], Native_Menu_Chord{'c', {.Cmd}})
	testing.expect_value(t, chords[1], Native_Menu_Chord{'z', {.Cmd, .Shift}})

	// An open drawn popup closes before the command runs, as when a drawn
	// row is clicked.
	menu_open_bar(&h, 1, true)
	testing.expect(t, menu_is_open(&h.menu))
	native_menu_queue(&h, {id = WRAP})
	testing.expect(t, native_menu_apply(&h, send))
	testing.expect(t, !menu_is_open(&h.menu))
	testing.expect_value(t, len(app.activated), 3)
}

@(test)
test_native_menu_replaces_the_drawn_bar :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	app: Native_Test_App
	h: Host
	ok := native_test_host(t, &h, &app)
	if !ok {
		return
	}
	defer native_test_destroy(&h, &app)

	count_titles :: proc(h: ^Host) -> int {
		n := 0
		for el in host_driver_frame(h).elements {
			if el.info.role == "menu.title" {
				n += 1
			}
		}
		return n
	}
	// Not eligible (every platform but macOS on Cocoa): the drawn bar, as
	// before. native_menu_init never makes a non-Cocoa window eligible.
	native_menu_init(&h, "dummy")
	native_menu_init(&h, "offscreen")
	testing.expect(t, !h.native_menu.eligible)
	testing.expect(t, menu_bar_visible(&h))
	testing.expect_value(t, count_titles(&h), len(app.menus))

	// The zero value is .Drawn: the drawn bar, even on an eligible window.
	testing.expect_value(t, h.app.menu_bar, Menu_Bar_Mode.Drawn)
	h.native_menu.eligible = true
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, menu_bar_visible(&h))
	testing.expect_value(t, count_titles(&h), len(app.menus))
	// DAGDA_NATIVE_MENU=1 (forced) reads .Drawn as .Platform.
	h.native_menu.forced = true
	testing.expect(t, !menu_bar_visible(&h))
	h.native_menu.forced = false

	// Eligible, .Platform (the opt-in): no drawn bar. Titles leave inspect;
	// every item is still listed and a driver invoke still reaches handle
	// (.Driver).
	testing.expect(t, !menu_bar_is_native()) // outside a builder or callback
	h.app.menu_bar = .Platform
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, !menu_bar_visible(&h))
	prev_cb := callback_host
	callback_host = &h
	testing.expect(t, menu_bar_is_native())
	callback_host = prev_cb
	testing.expect_value(t, count_titles(&h), 0)
	_, found := dagda.find(host_driver_frame(&h)^, STAMP)
	testing.expect(t, found)
	_, found = dagda.find(host_driver_frame(&h)^, TITLE_SLIDE)
	testing.expect(t, found)
	driver_action := Action_Dispatch{handler = h.app.handle, user_data = h.app.user_data, origin = .Driver, host = &h}
	reply, applied := driver.dispatch(host_driver_frame(&h)^, action_dispatch_trampoline, &driver_action, `{"op":"invoke","id":10,"action":"activate"}`)
	delete(reply)
	testing.expect(t, applied)
	testing.expect_value(t, len(app.origins), 1)
	if len(app.origins) == 1 {
		testing.expect_value(t, app.origins[0], Action_Origin.Driver)
	}
	// F10 opens nothing: there is no drawn bar to open.
	f10: sdl.Event
	f10.type = .KEY_DOWN
	f10.key.key = sdl.K_F10
	f10.key.down = true
	_, _, _ = host_dispatch_key_event(&h, &f10)
	testing.expect(t, !menu_is_open(&h.menu))

	// .Native_And_Drawn keeps the drawn bar; .Drawn too.
	h.app.menu_bar = .Native_And_Drawn
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, menu_bar_visible(&h))
	testing.expect_value(t, count_titles(&h), len(app.menus))
	h.app.menu_bar = .Drawn
	testing.expect(t, menu_bar_visible(&h))
	h.native_menu.forced = true // .Native_And_Drawn is never read as .Platform
	h.app.menu_bar = .Native_And_Drawn
	testing.expect(t, menu_bar_visible(&h))
}
