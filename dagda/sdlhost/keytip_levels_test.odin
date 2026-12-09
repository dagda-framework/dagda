#+test
package sdlhost

import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// KeyTip levels (#322): a ribbon with two tabs. Each tab's tip opens the
// level holding that tab's commands, which are only in the frame while the
// tab is shown. On Insert, the Shapes group is collapsed to one button whose
// tip opens a third level for the items of its list.

@(private = "file")
KL_TAB_HOME :: dagda.Object_Id(10)
@(private = "file")
KL_TAB_INSERT :: dagda.Object_Id(11)
@(private = "file")
KL_BOLD :: dagda.Object_Id(20)
@(private = "file")
KL_ITALIC :: dagda.Object_Id(21)
@(private = "file")
KL_PICTURE :: dagda.Object_Id(30)
@(private = "file")
KL_SHAPES :: dagda.Object_Id(31)
@(private = "file")
KL_RECT :: dagda.Object_Id(40)
@(private = "file")
KL_ELLIPSE :: dagda.Object_Id(41)
@(private = "file")
KL_ITEM_NEW :: dagda.Object_Id(100)

@(private = "file")
KL_HOME :: 1
@(private = "file")
KL_INSERT :: 2
@(private = "file")
KL_SHAPE_LIST :: 3

@(private = "file")
KL_App :: struct {
	elements:    [dynamic]dagda.Canvas_Element,
	file_items:  [1]Menu_Item,
	menus:       [1]Menu,
	key_tips:    [8]Key_Tip,
	tab:         dagda.Object_Id,
	shapes_open: bool,
	invoked:     [dynamic]dagda.Object_Id,
}

@(private = "file")
kl_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	a := (^KL_App)(user_data)
	clear(&a.elements)
	append(&a.elements,
		dagda.Canvas_Element{info = {id = KL_TAB_HOME, role = "tab.home"}, kind = .Button, text = "Home", bounds = {x = 20, y = 40, width = 80, height = 28}},
		dagda.Canvas_Element{info = {id = KL_TAB_INSERT, role = "tab.insert"}, kind = .Button, text = "Insert", bounds = {x = 110, y = 40, width = 80, height = 28}},
	)
	if a.tab == KL_TAB_HOME {
		append(&a.elements,
			dagda.Canvas_Element{info = {id = KL_BOLD, role = "home.bold"}, kind = .Button, text = "Bold", bounds = {x = 20, y = 80, width = 80, height = 32}},
			dagda.Canvas_Element{info = {id = KL_ITALIC, role = "home.italic"}, kind = .Button, text = "Italic", bounds = {x = 110, y = 80, width = 80, height = 32}},
		)
	} else {
		append(&a.elements,
			dagda.Canvas_Element{info = {id = KL_PICTURE, role = "insert.picture"}, kind = .Button, text = "Picture", bounds = {x = 20, y = 80, width = 80, height = 32}},
			dagda.Canvas_Element{info = {id = KL_SHAPES, role = "insert.shapes"}, kind = .Button, text = "Shapes", bounds = {x = 110, y = 80, width = 80, height = 32}},
		)
		if a.shapes_open {
			append(&a.elements,
				dagda.Canvas_Element{info = {id = KL_RECT, role = "shapes.rect"}, kind = .Button, text = "Rectangle", bounds = {x = 110, y = 116, width = 100, height = 28}},
				dagda.Canvas_Element{info = {id = KL_ELLIPSE, role = "shapes.ellipse"}, kind = .Button, text = "Ellipse", bounds = {x = 110, y = 146, width = 100, height = 28}},
			)
		}
	}
	return {size = {width = 520, height = 240}, elements = a.elements[:]}
}

@(private = "file")
kl_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	a := (^KL_App)(user_data)
	if action != .Activate {
		return false
	}
	append(&a.invoked, id)
	switch id {
	case KL_TAB_HOME, KL_TAB_INSERT:
		a.tab = id
		a.shapes_open = false
	case KL_SHAPES:
		a.shapes_open = true
	case KL_RECT, KL_ELLIPSE:
		a.shapes_open = false
	}
	return true
}

@(private = "file")
kl_setup :: proc(t: ^testing.T, a: ^KL_App) -> (h: Host, ok: bool) {
	a.tab = KL_TAB_HOME
	a.file_items = {
		{info = {id = KL_ITEM_NEW, role = "file.new"}, text = "&New", enabled = true},
	}
	a.menus = {
		{text = "&File", items = a.file_items[:]},
	}
	a.key_tips = {
		{id = KL_TAB_HOME, keys = "H", opens = KL_HOME},
		{id = KL_TAB_INSERT, keys = "N", opens = KL_INSERT},
		{id = KL_BOLD, keys = "B", level = KL_HOME},
		{id = KL_ITALIC, keys = "I", level = KL_HOME},
		{id = KL_PICTURE, keys = "P", level = KL_INSERT},
		{id = KL_SHAPES, keys = "SH", level = KL_INSERT, opens = KL_SHAPE_LIST},
		{id = KL_RECT, keys = "R", level = KL_SHAPE_LIST},
		{id = KL_ELLIPSE, keys = "E", level = KL_SHAPE_LIST},
	}
	h.viewport = {520, 240}
	h.menu.highlighted = -1
	h.keytips.platform_override = .Linux_Windows
	h.keytips.always_show_override = .Force_Off
	h.app = App{
		title     = "KeyTip Levels Test",
		width     = 520,
		height    = 240,
		user_data = a,
		canvas    = kl_canvas,
		handle    = kl_handle,
		menus     = a.menus[:],
		key_tips  = a.key_tips[:],
	}
	if !testing.expect(t, font_init(&h.font)) {
		return {}, false
	}
	if !testing.expect(t, host_rebuild_frame(&h)) {
		font_destroy(&h.font)
		return {}, false
	}
	return h, true
}

@(private = "file")
kl_destroy :: proc(h: ^Host, a: ^KL_App) {
	delete(a.invoked)
	delete(a.elements)
	font_destroy_textures(&h.font)
	font_destroy(&h.font)
	text_edit_destroy(&h.text_edit)
	delete(h.menu_walk_levels)
	menu_submenu_index_destroy(&h.submenu_index)
	delete(h.driver_menu_labels)
	delete(h.driver_menu_access_keys)
	delete(h.driver_menu_tree)
	delete(h.driver_menu_checks)
	dagda.frame_destroy(&h.driver_frame)
	dagda.frame_destroy(&h.frame)
}

@(private = "file")
kl_key :: proc(h: ^Host, key: sdl.Keycode, mod: sdl.Keymod = {}, down := true) {
	ev: sdl.Event
	ev.type = down ? .KEY_DOWN : .KEY_UP
	ev.key.key = key
	ev.key.mod = mod
	ev.key.down = down
	rebuild, _, _ := host_dispatch_key_event(h, &ev)
	if rebuild {
		_ = host_rebuild_frame(h)
	}
}

@(private = "file")
kl_tap_alt :: proc(h: ^Host) {
	kl_key(h, sdl.K_LALT, sdl.KMOD_LALT, true)
	kl_key(h, sdl.K_LALT, {}, false)
}

@(private = "file")
kl_op :: proc(h: ^Host, op: driver.Host_Op_Proc, line: string) -> (reply: string, applied: bool) {
	req, rok := driver.parse_request(line)
	if !rok {
		return "", false
	}
	defer driver.request_destroy(&req)
	reply, applied = op(h, host_driver_frame(h)^, req)
	if applied {
		_ = host_rebuild_frame(h)
	}
	return
}

@(test)
test_keytip_level_opens_and_shows_only_that_level :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: KL_App
	h, ok := kl_setup(t, &a)
	if !ok { return }
	defer kl_destroy(&h, &a)
	defer free_all(context.temp_allocator)

	kl_tap_alt(&h)
	testing.expect(t, h.keytips.active)
	testing.expect_value(t, h.keytips.level, 0)
	testing.expect_value(t, h.keytips.bar_focus, 0)

	// Level 0 offers the tabs and the menu bar, not the commands of a tab.
	r0, _ := kl_op(&h, host_hints_op, `{"op":"hints"}`)
	defer delete(r0)
	testing.expect(t, strings.contains(r0, `"level":0`), r0)
	testing.expect(t, strings.contains(r0, `"role":"tab.insert"`) && strings.contains(r0, `"opens":2`), r0)
	testing.expect(t, strings.contains(r0, `"kind":"menu"`), r0)
	testing.expect(t, !strings.contains(r0, `"role":"home.bold"`), r0)

	// N runs the Insert tab and stays in KeyTip mode at its level, with no
	// second Alt. The tab's commands are in the frame now.
	kl_key(&h, sdl.K_N)
	testing.expect(t, h.keytips.active)
	testing.expect_value(t, h.keytips.level, KL_INSERT)
	testing.expect_value(t, h.keytips.prefix_len, 0)
	testing.expect_value(t, h.keytips.bar_focus, -1)
	testing.expect_value(t, len(a.invoked), 1)
	testing.expect_value(t, a.tab, KL_TAB_INSERT)

	r1, _ := kl_op(&h, host_hints_op, `{"op":"hints"}`)
	defer delete(r1)
	testing.expect(t, strings.contains(r1, `"level":2`), r1)
	testing.expect(t, strings.contains(r1, `"role":"insert.picture"`) && strings.contains(r1, `"role":"insert.shapes"`), r1)
	testing.expect(t, !strings.contains(r1, `"role":"tab.home"`), r1)
	testing.expect(t, !strings.contains(r1, `"kind":"menu"`), "menu mnemonics are level 0 only")

	// A level-0 key means nothing here: F does not open the File menu and H
	// does not switch tab. Arrows and Enter do not reach the menu bar.
	kl_key(&h, sdl.K_F)
	kl_key(&h, sdl.K_H)
	kl_key(&h, sdl.K_DOWN)
	kl_key(&h, sdl.K_RIGHT)
	testing.expect(t, !menu_is_open(&h.menu))
	testing.expect(t, h.keytips.active)
	testing.expect_value(t, h.keytips.level, KL_INSERT)
	testing.expect_value(t, len(a.invoked), 1)

	// A command of the level runs and leaves KeyTip mode, as a plain tip does.
	kl_key(&h, sdl.K_P)
	testing.expect(t, !h.keytips.active)
	testing.expect_value(t, h.keytips.level, 0)
	testing.expect_value(t, a.invoked[len(a.invoked) - 1], KL_PICTURE)
}

@(test)
test_keytip_level_escape_steps_back_then_leaves :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: KL_App
	h, ok := kl_setup(t, &a)
	if !ok { return }
	defer kl_destroy(&h, &a)
	defer free_all(context.temp_allocator)

	// Alt, N, S, H: tab, then the collapsed group's list.
	kl_tap_alt(&h)
	kl_key(&h, sdl.K_N)
	kl_key(&h, sdl.K_S)
	testing.expect_value(t, h.keytips.level, KL_INSERT)
	testing.expect_value(t, h.keytips.prefix_len, 1)
	kl_key(&h, sdl.K_H)
	testing.expect_value(t, h.keytips.level, KL_SHAPE_LIST)
	testing.expect_value(t, h.keytips.prefix_len, 0)
	testing.expect(t, a.shapes_open)

	// Escape: list level -> tab level -> level 0 -> out. Nothing is invoked.
	ran := len(a.invoked)
	kl_key(&h, sdl.K_ESCAPE)
	testing.expect(t, h.keytips.active)
	testing.expect_value(t, h.keytips.level, KL_INSERT)
	kl_key(&h, sdl.K_S)
	kl_key(&h, sdl.K_BACKSPACE)
	testing.expect_value(t, h.keytips.level, KL_INSERT)
	testing.expect_value(t, h.keytips.prefix_len, 0)
	kl_key(&h, sdl.K_BACKSPACE)
	testing.expect(t, h.keytips.active)
	testing.expect_value(t, h.keytips.level, 0)
	testing.expect_value(t, h.keytips.bar_focus, 0)
	kl_key(&h, sdl.K_ESCAPE)
	testing.expect(t, !h.keytips.active)
	testing.expect_value(t, len(a.invoked), ran)

	// Back at level 0 the menu bar answers again.
	kl_tap_alt(&h)
	kl_key(&h, sdl.K_N)
	kl_key(&h, sdl.K_ESCAPE)
	kl_key(&h, sdl.K_F)
	testing.expect(t, menu_is_open(&h.menu))
	_ = menu_close(&h)

	// A click leaves at once from any level, and so does losing focus.
	kl_tap_alt(&h)
	kl_key(&h, sdl.K_H)
	testing.expect_value(t, h.keytips.level, KL_HOME)
	_ = keytips_leave(&h)
	testing.expect(t, !h.keytips.active)
	testing.expect_value(t, h.keytips.level, 0)
	testing.expect_value(t, h.keytips.stack_len, 0)

	kl_tap_alt(&h)
	kl_key(&h, sdl.K_H)
	ev: sdl.Event
	ev.type = .WINDOW_FOCUS_LOST
	_, _ = keytips_handle_key_event(&h, &ev)
	testing.expect(t, !h.keytips.active)

	// The next Alt starts at level 0 again.
	kl_tap_alt(&h)
	testing.expect_value(t, h.keytips.level, 0)
	testing.expect_value(t, h.keytips.stack_len, 0)
}

@(test)
test_keytip_level_stack_returns_to_a_level_already_open :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: KL_App
	h, ok := kl_setup(t, &a)
	if !ok { return }
	defer kl_destroy(&h, &a)
	defer free_all(context.temp_allocator)

	_ = keytips_enter(&h)
	keytips_open_level(&h, 1)
	keytips_open_level(&h, 2)
	keytips_open_level(&h, 3)
	testing.expect_value(t, h.keytips.stack_len, 3)
	// Reopening level 1 returns to it: Escape then goes to level 0, not 3.
	keytips_open_level(&h, 1)
	testing.expect_value(t, h.keytips.level, 1)
	testing.expect_value(t, h.keytips.stack_len, 1)
	keytips_step_back(&h)
	testing.expect_value(t, h.keytips.level, 0)

	// More levels than the stack holds forget the oldest and never overrun.
	for level in 1 ..= KEYTIP_MAX_LEVELS + 4 {
		keytips_open_level(&h, level)
	}
	testing.expect_value(t, h.keytips.stack_len, KEYTIP_MAX_LEVELS)
	testing.expect_value(t, h.keytips.level, KEYTIP_MAX_LEVELS + 4)
	for _ in 0 ..< KEYTIP_MAX_LEVELS {
		keytips_step_back(&h)
		testing.expect(t, h.keytips.active)
	}
	keytips_step_back(&h)
	testing.expect(t, !h.keytips.active)
}

@(test)
test_driver_hint_type_crosses_levels_in_one_call :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: KL_App
	h, ok := kl_setup(t, &a)
	if !ok { return }
	defer kl_destroy(&h, &a)
	defer free_all(context.temp_allocator)

	// Insert's Picture is not in the frame until N has run, so the second key
	// can only be checked against the frame the first one lands on.
	_, in_frame := dagda.find(h.frame, KL_PICTURE)
	testing.expect(t, !in_frame)
	r1, app1 := kl_op(&h, host_hint_type_op, `{"op":"hint-type","open":true,"keys":"NP"}`)
	defer delete(r1)
	testing.expect(t, app1)
	testing.expect(t, strings.contains(r1, `"ok":true`) && strings.contains(r1, `"invoked":true`), r1)
	testing.expect(t, strings.contains(r1, `"active":false`) && strings.contains(r1, `"id":30`), r1)
	testing.expect_value(t, len(a.invoked), 2)
	testing.expect_value(t, a.invoked[0], KL_TAB_INSERT)
	testing.expect_value(t, a.invoked[1], KL_PICTURE)

	// Three levels in one call.
	r2, _ := kl_op(&h, host_hint_type_op, `{"op":"hint-type","open":true,"keys":"NSHE"}`)
	defer delete(r2)
	testing.expect(t, strings.contains(r2, `"invoked":true`) && strings.contains(r2, `"id":41`), r2)
	testing.expect_value(t, a.invoked[len(a.invoked) - 1], KL_ELLIPSE)
	testing.expect(t, !h.keytips.active)

	// Stopping on a tip that opens a level leaves hints active at that level.
	r3, _ := kl_op(&h, host_hint_type_op, `{"op":"hint-type","open":true,"keys":"H"}`)
	defer delete(r3)
	testing.expect(t, strings.contains(r3, `"active":true`) && strings.contains(r3, `"level":1`), r3)
	testing.expect_value(t, a.tab, KL_TAB_HOME)
	// The next call types at the level it finds, and "back" steps out of it.
	r4, _ := kl_op(&h, host_hint_type_op, `{"op":"hint-type","step":"back"}`)
	defer delete(r4)
	testing.expect(t, strings.contains(r4, `"active":true`) && strings.contains(r4, `"level":0`), r4)
	r5, _ := kl_op(&h, host_hint_type_op, `{"op":"hint-type","keys":"HI"}`)
	defer delete(r5)
	testing.expect(t, strings.contains(r5, `"invoked":true`) && strings.contains(r5, `"id":21`), r5)

	// A first level that does not match changes nothing.
	ran := len(a.invoked)
	r6, app6 := kl_op(&h, host_hint_type_op, `{"op":"hint-type","open":true,"keys":"ZP"}`)
	defer delete(r6)
	testing.expect(t, !app6)
	testing.expect(t, strings.contains(r6, `"error":"Hint_Not_Found"`), r6)
	testing.expect(t, !h.keytips.active)
	testing.expect_value(t, len(a.invoked), ran)

	// A later level that does not match: its own keys run nothing, the tab
	// before it has run, and the error says where the sequence stopped. B is
	// a Home command, so it is not a tip on Insert.
	r7, app7 := kl_op(&h, host_hint_type_op, `{"op":"hint-type","open":true,"keys":"NB"}`)
	defer delete(r7)
	testing.expect(t, app7)
	testing.expect(t, strings.contains(r7, `"error":"Hint_Not_Found"`) && strings.contains(r7, `at level 2`), r7)
	testing.expect_value(t, len(a.invoked), ran + 1)
	testing.expect_value(t, a.tab, KL_TAB_INSERT)
	testing.expect(t, h.keytips.active)
	testing.expect_value(t, h.keytips.level, KL_INSERT)

	// Extra keys after the command that ends a later level are refused before
	// that command runs.
	rc, _ := kl_op(&h, host_hint_type_op, `{"op":"hint-type","step":"cancel"}`)
	defer delete(rc)
	ran = len(a.invoked)
	r8, _ := kl_op(&h, host_hint_type_op, `{"op":"hint-type","open":true,"keys":"NPX"}`)
	defer delete(r8)
	testing.expect(t, strings.contains(r8, `"error":"Hint_Extra_Keys"`), r8)
	testing.expect_value(t, len(a.invoked), ran + 1)
	testing.expect_value(t, a.invoked[len(a.invoked) - 1], KL_TAB_INSERT)
}
