#+test
package sdlhost

import "core:math"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

@(private = "file")
Shortcut_Action_Entry :: struct {
	id:     dagda.Object_Id,
	action: dagda.Action,
	origin: Action_Origin,
}

@(private = "file")
Shortcut_Test_App :: struct {
	elements:          [2]dagda.Canvas_Element,
	editable:          [1]dagda.Object_Id,
	text:              string,
	text_buf:          [64]u8,
	file_items:        [4]Menu_Item,
	view_items:        [2]Menu_Item,
	menus:             [2]Menu,
	ctx_items:         [1]Menu_Item,
	contexts:          [1]Context_Menu,
	shortcuts:         [4]Menu_Shortcut,
	actions:           [dynamic]Shortcut_Action_Entry,
	accept_handle:     bool,
	rebuilds:          int,
	commits:           int,
	comp_starts:       int,
	comp_ends:         int,
	comp_end_after_cm: bool,
}

@(private = "file")
SC_FIELD_ID :: dagda.Object_Id(10)
@(private = "file")
SC_PRINT_ID :: dagda.Object_Id(100)
@(private = "file")
SC_SAVE_ID :: dagda.Object_Id(101)
@(private = "file")
SC_FIND_ID :: dagda.Object_Id(102)
@(private = "file")
SC_PLAIN_ID :: dagda.Object_Id(103)
@(private = "file")
SC_EXTRA_ID :: dagda.Object_Id(104)

@(private = "file")
shortcut_test_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	app := (^Shortcut_Test_App)(user_data)
	app.rebuilds += 1
	app.elements = {
		{info = {id = SC_FIELD_ID, role = "doc.title"}, kind = .Label, text = app.text, bounds = {x = 40, y = 60, width = 380, height = 56}},
		{info = {id = 11, role = "doc.status"}, kind = .Label, text = "Ready", bounds = {x = 40, y = 160, width = 380, height = 48}},
	}
	return {size = {width = 480, height = 300}, elements = app.elements[:]}
}

@(private = "file")
shortcut_test_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	app := (^Shortcut_Test_App)(user_data)
	append(&app.actions, Shortcut_Action_Entry{
		id     = id,
		action = action,
		origin = current_action_origin(),
	})
	return app.accept_handle
}

@(private = "file")
shortcut_test_commit :: proc(user_data: rawptr, id: dagda.Object_Id, new_text: string) -> bool {
	app := (^Shortcut_Test_App)(user_data)
	if id != SC_FIELD_ID || len(new_text) > len(app.text_buf) {
		return false
	}
	n := copy(app.text_buf[:], new_text)
	app.text = string(app.text_buf[:n])
	app.commits += 1
	return true
}

@(private = "file")
shortcut_test_observe_comp :: proc(user_data: rawptr, field_id: dagda.Object_Id, composing: bool) {
	app := (^Shortcut_Test_App)(user_data)
	if field_id != SC_FIELD_ID {
		return
	}
	if composing {
		app.comp_starts += 1
	} else {
		app.comp_ends += 1
		if app.commits > 0 {
			app.comp_end_after_cm = true
		}
	}
}

@(private = "file")
shortcut_test_setup :: proc(
	t: ^testing.T,
	state: ^Shortcut_Test_App,
	viewport: dagda.Size,
	renderer: ^sdl.Renderer = nil,
) -> (h: Host, ok: bool) {
	state^ = {}
	state.accept_handle = true
	n := copy(state.text_buf[:], "abcd")
	state.text = string(state.text_buf[:n])
	state.editable = {SC_FIELD_ID}
	state.file_items = {
		{info = {id = SC_PRINT_ID, role = "cmd.print"}, text = "Print...", enabled = true},
		{info = {id = SC_SAVE_ID, role = "cmd.save"}, text = "Save", enabled = true},
		{info = {id = SC_PLAIN_ID, role = "cmd.plain"}, text = "Plain", enabled = true},
		{info = {id = SC_EXTRA_ID, role = "cmd.extra"}, text = "Extra", enabled = true},
	}
	state.view_items = {
		{info = {id = SC_FIND_ID, role = "cmd.find"}, text = "Find...", enabled = true},
		{info = {id = 105, role = "cmd.zoom"}, text = "Zoom", enabled = true},
	}
	state.menus = {
		{text = "File", items = state.file_items[:3]},
		{text = "View", items = state.view_items[:1]},
	}
	state.ctx_items = {
		{info = {id = 200, role = "ctx.inspect"}, text = "Inspect", enabled = true},
	}
	state.contexts = {
		{target_id = SC_FIELD_ID, items = state.ctx_items[:]},
	}
	state.shortcuts = {
		{item_id = SC_PRINT_ID, shortcut = .Print},
		{item_id = SC_SAVE_ID, shortcut = .Save},
		{item_id = SC_FIND_ID, shortcut = .Find},
		{},
	}

	h.app = App{
		title                 = "Shortcuts Test",
		width                 = i32(viewport.width),
		height                = i32(viewport.height),
		user_data             = state,
		canvas                = shortcut_test_canvas,
		handle                = shortcut_test_handle,
		text_edit             = {enabled = true, on_commit = shortcut_test_commit},
		editable_text_targets = state.editable[:],
		on_composition        = shortcut_test_observe_comp,
		menus                 = state.menus[:],
		context_menus         = state.contexts[:],
		menu_shortcuts        = state.shortcuts[:],
	}
	h.viewport = viewport
	h.renderer = renderer
	h.menu.highlighted = -1
	if renderer != nil {
		if !testing.expect(t, font_init(&h.font)) {
			return {}, false
		}
	}
	if !testing.expect(t, host_rebuild_frame(&h)) {
		if renderer != nil {
			font_destroy(&h.font)
		}
		return {}, false
	}
	// Reset initial setup rebuild count so assertions measure only event-driven rebuilds.
	state.rebuilds = 0
	return h, true
}

@(private = "file")
shortcut_test_teardown :: proc(h: ^Host, state: ^Shortcut_Test_App) {
	if h.font.loaded {
		font_destroy_textures(&h.font)
		font_destroy(&h.font)
	}
	text_edit_destroy(&h.text_edit)
	dagda.frame_destroy(&h.driver_frame)
	dagda.frame_destroy(&h.frame)
	delete(state.actions)
}

@(private = "file")
shortcut_dispatch_key :: proc(t: ^testing.T, h: ^Host, ev_type: sdl.EventType, key: sdl.Keycode, mod: sdl.Keymod = {}, repeat := false) -> bool {
	ev: sdl.Event
	ev.type = ev_type
	ev.key.key = key
	ev.key.mod = mod
	ev.key.down = ev_type == .KEY_DOWN
	ev.key.repeat = repeat
	needs_rebuild, has_pending, pending := host_dispatch_key_event(h, &ev)
	if needs_rebuild {
		if !testing.expect(t, host_rebuild_frame(h)) {
			if has_pending {
				dagda.edit_destroy(&h.text_edit.session, &pending)
			}
			return false
		}
		if has_pending {
			text_edit_apply_committed(&h.text_edit, h.ime_window, &h.font, h.frame, h.app.text_edit, &pending, h.app.editable_text_targets, h.app.multiline_text_targets)
		}
	}
	return needs_rebuild
}

@(private = "file")
shortcut_read_px :: proc(surface: ^sdl.Surface, x, y: i32) -> [4]u8 {
	r, g, b, a: u8
	_ = sdl.ReadSurfacePixel(surface, x, y, &r, &g, &b, &a)
	return {r, g, b, a}
}

@(private = "file")
shortcut_max_luminance_in_rect :: proc(surface: ^sdl.Surface, x0, y0, x1, y1: i32) -> int {
	best := 0
	for y in y0 ..< y1 {
		for x in x0 ..< x1 {
			p := shortcut_read_px(surface, x, y)
			lum := int(p[0]) + int(p[1]) + int(p[2])
			if lum > best {
				best = lum
			}
		}
	}
	return best
}

// Main regression: two independent Host instances A and B share the exact same
// Print item ID with separate action logs. Caret sits at ab|cd in B; sending
// the platform Print chord to B fires one .Local Print activation in B, zero
// in A, and one rebuild when B's handler accepts. Typing X then yields abXcd
// in B (proving both window-scoped dispatch and focus/caret preservation).
@(test)
test_menu_shortcuts_two_hosts_isolation_and_caret :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	viewport := dagda.Size{width = 480, height = 300}
	state_a, state_b: Shortcut_Test_App
	host_a, ok_a := shortcut_test_setup(t, &state_a, viewport)
	if !ok_a { return }
	defer shortcut_test_teardown(&host_a, &state_a)

	host_b, ok_b := shortcut_test_setup(t, &state_b, viewport)
	if !ok_b { return }
	defer shortcut_test_teardown(&host_b, &state_b)

	// Focus doc.title in both hosts, place caret at ab|cd in B.
	testing.expect(t, text_edit_focus_id(&host_a.text_edit, nil, nil, host_a.frame, host_a.app.text_edit, SC_FIELD_ID, host_a.app.editable_text_targets))
	testing.expect(t, text_edit_focus_id(&host_b.text_edit, nil, nil, host_b.frame, host_b.app.text_edit, SC_FIELD_ID, host_b.app.editable_text_targets))
	host_b.text_edit.session.anchor = 2
	host_b.text_edit.session.caret = 2

	primary := primary_modifier()

	// Send platform Print chord to B.
	rebuilt := shortcut_dispatch_key(t, &host_b, .KEY_DOWN, sdl.K_P, primary)
	testing.expect(t, rebuilt)
	testing.expect_value(t, len(state_b.actions), 1)
	testing.expect_value(t, state_b.actions[0].id, SC_PRINT_ID)
	testing.expect_value(t, state_b.actions[0].action, dagda.Action.Activate)
	testing.expect_value(t, state_b.actions[0].origin, Action_Origin.Local)
	testing.expect_value(t, state_b.rebuilds, 1)

	// Host A received zero activations and zero rebuilds.
	testing.expect_value(t, len(state_a.actions), 0)
	testing.expect_value(t, state_a.rebuilds, 0)

	// Focus and caret remain intact in B; typing X produces abXcd in B only.
	testing.expect(t, host_b.text_edit.focused)
	testing.expect_value(t, host_b.text_edit.active_id, SC_FIELD_ID)
	testing.expect_value(t, host_b.text_edit.session.anchor, 2)
	testing.expect_value(t, host_b.text_edit.session.caret, 2)

	type_x: sdl.Event
	type_x.type = .TEXT_INPUT
	type_x.text.text = "X"
	testing.expect(t, host_dispatch_text_event(&host_b, &type_x))
	testing.expect_value(t, state_b.text, "abXcd")
	testing.expect_value(t, state_a.text, "abcd")

	// When B's handler returns false, zero rebuild is requested and selection is preserved.
	state_b.accept_handle = false
	rebuilds_before := state_b.rebuilds
	host_b.text_edit.session.anchor = 1
	host_b.text_edit.session.caret = 4
	rebuilt = shortcut_dispatch_key(t, &host_b, .KEY_DOWN, sdl.K_P, primary)
	testing.expect(t, !rebuilt)
	testing.expect_value(t, len(state_b.actions), 2)
	testing.expect_value(t, state_b.rebuilds, rebuilds_before)
	testing.expect_value(t, host_b.text_edit.session.anchor, 1)
	testing.expect_value(t, host_b.text_edit.session.caret, 4)

	// Typing Y replaces the preserved selection "bXc" -> "aYd".
	type_y: sdl.Event
	type_y.type = .TEXT_INPUT
	type_y.text.text = "Y"
	testing.expect(t, host_dispatch_text_event(&host_b, &type_y))
	testing.expect_value(t, state_b.text, "aYd")
}

// Covers Save, Find, keyboard vs menu activation sharing the exact same
// App.handle, Object_Id(0), disabled Print item, and driver origin/error.
@(test)
test_menu_shortcuts_save_find_disabled_and_driver :: proc(t: ^testing.T) {
	sync.mutex_lock(&sdl_test_mu)
	defer sync.mutex_unlock(&sdl_test_mu)

	viewport := dagda.Size{width = 480, height = 300}
	surface := sdl.CreateSurface(480, 300, .RGBA8888)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	renderer := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, renderer != nil) { return }
	defer sdl.DestroyRenderer(renderer)

	state: Shortcut_Test_App
	h, ok := shortcut_test_setup(t, &state, viewport, renderer)
	if !ok { return }
	defer shortcut_test_teardown(&h, &state)

	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, SC_FIELD_ID, h.app.editable_text_targets))
	h.text_edit.session.anchor = 2
	h.text_edit.session.caret = 2

	primary := primary_modifier()

	// Save and Find activate through App.handle with .Local origin.
	testing.expect(t, shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_S, primary))
	testing.expect(t, shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_F, primary))
	testing.expect_value(t, len(state.actions), 2)
	testing.expect_value(t, state.actions[0], Shortcut_Action_Entry{id = SC_SAVE_ID, action = .Activate, origin = .Local})
	testing.expect_value(t, state.actions[1], Shortcut_Action_Entry{id = SC_FIND_ID, action = .Activate, origin = .Local})
	testing.expect_value(t, state.rebuilds, 2)

	// Menu click on Print exercises the exact same handler and .Local origin as keyboard Print.
	testing.expect(t, shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_P, primary))
	menu_open_bar(&h, 0, false)
	popup := menu_popup_rect(&h)
	r0 := menu_popup_item_rect(&h, popup, 0)
	click_ev: sdl.Event
	click_ev.type = .MOUSE_BUTTON_DOWN
	click_ev.button.button = sdl.BUTTON_LEFT
	click_ev.button.down = true
	click_ev.button.x = r0.x + r0.width * 0.5
	click_ev.button.y = r0.y + r0.height * 0.5
	testing.expect(t, host_dispatch_mouse_event(&h, &click_ev))
	testing.expect(t, !menu_is_open(&h.menu))
	testing.expect_value(t, len(state.actions), 4)
	testing.expect_value(t, state.actions[2], Shortcut_Action_Entry{id = SC_PRINT_ID, action = .Activate, origin = .Local})
	testing.expect_value(t, state.actions[3], Shortcut_Action_Entry{id = SC_PRINT_ID, action = .Activate, origin = .Local})

	// Driver invocation retains .Driver origin and keeps exact label text.
	df := host_driver_frame(&h)^
	print_el, print_found := dagda.find(df, SC_PRINT_ID)
	testing.expect(t, print_found)
	testing.expect_value(t, print_el.text, "Print...")
	testing.expect_value(t, print_el.info.role, "cmd.print")

	driver_action := Action_Dispatch{handler = h.app.handle, user_data = h.app.user_data, origin = .Driver}
	save_reply, save_applied := driver.dispatch(df, action_dispatch_trampoline, &driver_action, `{"op":"invoke","id":101,"action":"activate"}`)
	defer delete(save_reply)
	testing.expect(t, save_applied)
	testing.expect_value(t, save_reply, `{"ok":true,"id":101,"action":"activate"}`)
	testing.expect_value(t, len(state.actions), 5)
	testing.expect_value(t, state.actions[4], Shortcut_Action_Entry{id = SC_SAVE_ID, action = .Activate, origin = .Driver})

	// Disabled Print item: zero callbacks on keyboard, Unsupported_Action on driver invoke,
	// and shortcut label still resolves for trailing-edge display.
	state.file_items[0].enabled = false
	testing.expect(t, host_rebuild_frame(&h))
	rebuilds_before := state.rebuilds
	actions_before := len(state.actions)

	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_P, primary))
	testing.expect_value(t, len(state.actions), actions_before)
	testing.expect_value(t, state.rebuilds, rebuilds_before)
	testing.expect_value(t, menu_item_shortcut_label(&h, SC_PRINT_ID), menu_shortcut_label(.Print))

	dis_reply, dis_applied := driver.dispatch(host_driver_frame(&h)^, action_dispatch_trampoline, &driver_action, `{"op":"invoke","id":100,"action":"activate"}`)
	defer delete(dis_reply)
	testing.expect(t, !dis_applied)
	testing.expect_value(t, dis_reply, `{"ok":false,"error":"Unsupported_Action"}`)
	testing.expect_value(t, len(state.actions), actions_before)

	// Object_Id(0) is a valid shortcut target.
	state.file_items[0].info.id = 0
	state.file_items[0].enabled = true
	state.shortcuts[0] = {item_id = 0, shortcut = .Print}
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_P, primary))
	testing.expect_value(t, len(state.actions), actions_before + 1)
	testing.expect_value(t, state.actions[actions_before], Shortcut_Action_Entry{id = 0, action = .Activate, origin = .Local})
}

// Covers open popup precedence, live IME preedit precedence (with single final
// commit), key-up, repeat, and extra modifiers (Shift, Alt, non-primary).
@(test)
test_menu_shortcuts_precedence_and_modifiers :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	viewport := dagda.Size{width = 480, height = 300}
	state: Shortcut_Test_App
	h, ok := shortcut_test_setup(t, &state, viewport)
	if !ok { return }
	defer shortcut_test_teardown(&h, &state)

	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, nil, h.frame, h.app.text_edit, SC_FIELD_ID, h.app.editable_text_targets))
	h.text_edit.session.anchor = 2
	h.text_edit.session.caret = 2

	primary := primary_modifier()
	other := non_primary_modifier()

	// 1. Key-up, repeat, extra Shift/Alt/non-primary, non-primary alone, and unmodified are all ignored.
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_UP, sdl.K_P, primary))
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_P, primary, repeat = true))
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_S, primary, repeat = true))
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_F, primary, repeat = true))
	for bad_mod in ([?]sdl.Keymod{
		{},
		other,
		primary | sdl.KMOD_LSHIFT,
		primary | sdl.KMOD_LALT,
		primary | other,
		primary | sdl.KMOD_LSHIFT | sdl.KMOD_LALT,
	}) {
		testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_P, bad_mod))
		testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_S, bad_mod))
		testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_F, bad_mod))
	}
	testing.expect_value(t, len(state.actions), 0)
	testing.expect_value(t, state.rebuilds, 0)

	// Lock modifiers like NumLock do not block a valid primary shortcut.
	testing.expect(t, shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_P, primary | sdl.KMOD_NUM))
	testing.expect_value(t, len(state.actions), 1)

	// 2. Open menu bar popup and context popup retain keyboard precedence.
	menu_open_bar(&h, 0, true)
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_P, primary))
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_S, primary))
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_F, primary))
	testing.expect(t, menu_is_open(&h.menu))
	testing.expect_value(t, len(state.actions), 1)
	_ = shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_ESCAPE)
	testing.expect(t, !menu_is_open(&h.menu))

	menu_open_context(&h, 0, {x = 120, y = 120}, false)
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_P, primary))
	testing.expect(t, menu_is_open(&h.menu))
	testing.expect_value(t, len(state.actions), 1)
	_ = shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_ESCAPE)
	testing.expect(t, !menu_is_open(&h.menu))

	// 3. Active IME composition retains precedence and subsequently commits once.
	pre_ev: sdl.Event
	pre_ev.type = .TEXT_EDITING
	pre_ev.edit.text = "하"
	pre_ev.edit.start = 0
	pre_ev.edit.length = 1
	testing.expect(t, host_dispatch_text_event(&h, &pre_ev))
	testing.expect(t, dagda.is_composing(&h.text_edit.session))
	testing.expect_value(t, state.comp_starts, 1)
	testing.expect_value(t, state.comp_ends, 0)

	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_P, primary))
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_S, primary))
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_F, primary))
	testing.expect_value(t, len(state.actions), 1)
	testing.expect(t, dagda.is_composing(&h.text_edit.session))
	testing.expect_value(t, state.commits, 0)

	fin_ev: sdl.Event
	fin_ev.type = .TEXT_INPUT
	fin_ev.text.text = "한"
	testing.expect(t, host_dispatch_text_event(&h, &fin_ev))
	testing.expect_value(t, state.text, "ab한cd")
	testing.expect_value(t, state.commits, 1)
	testing.expect_value(t, state.comp_ends, 1)
	testing.expect(t, state.comp_end_after_cm)
	testing.expect(t, !dagda.is_composing(&h.text_edit.session))

	// After composition ends, Print fires again once and preserves caret.
	testing.expect(t, shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_P, primary))
	testing.expect_value(t, len(state.actions), 2)
}

// Covers binding changes across host-thread rebuilds: moving an item preserves
// its binding, removing an item removes its shortcut, replacing an item at the
// same index never transfers the shortcut, clearing a slot with .None unbinds
// it, and two different items claiming the same chord activates neither.
@(test)
test_menu_shortcuts_rebuild_and_conflicts :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	viewport := dagda.Size{width = 480, height = 300}
	state: Shortcut_Test_App
	h, ok := shortcut_test_setup(t, &state, viewport)
	if !ok { return }
	defer shortcut_test_teardown(&h, &state)

	primary := primary_modifier()

	// 1. Move Print (SC_PRINT_ID) from File[0] into View[1] across a rebuild: binding follows the ID.
	print_item := state.file_items[0]
	state.file_items[0] = state.file_items[1] // Save
	state.file_items[1] = state.file_items[2] // Plain
	state.menus[0].items = state.file_items[:2]
	state.view_items[1] = print_item
	state.menus[1].items = state.view_items[:2]
	testing.expect(t, host_rebuild_frame(&h))

	testing.expect(t, shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_P, primary))
	testing.expect_value(t, len(state.actions), 1)
	testing.expect_value(t, state.actions[0].id, SC_PRINT_ID)

	// 2. Remove Print (SC_PRINT_ID) from View on rebuild: shortcut stops firing.
	state.menus[1].items = state.view_items[:1]
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_P, primary))
	testing.expect_value(t, len(state.actions), 1)

	// 3. Replace Save (SC_SAVE_ID) at File[0] with a new enabled ID (999) on rebuild:
	//    Save shortcut must NEVER transfer to 999.
	state.file_items[0] = {info = {id = 999, role = "cmd.export"}, text = "Export...", enabled = true}
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_S, primary))
	testing.expect_value(t, len(state.actions), 1)
	testing.expect_value(t, menu_item_shortcut_label(&h, 999), "")

	// 4. Conflict: two different menu-bar items (SC_PRINT_ID and SC_PLAIN_ID) claim .Print ->
	//    neither activates and neither displays a shortcut label (even if one is disabled).
	state.file_items[0] = print_item // SC_PRINT_ID at File[0]
	state.shortcuts[3] = {item_id = SC_PLAIN_ID, shortcut = .Print}
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_P, primary))
	testing.expect_value(t, len(state.actions), 1)
	testing.expect_value(t, menu_item_shortcut_label(&h, SC_PRINT_ID), "")
	testing.expect_value(t, menu_item_shortcut_label(&h, SC_PLAIN_ID), "")

	state.file_items[1].enabled = false // disable SC_PLAIN_ID; still a conflict!
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_P, primary))
	testing.expect_value(t, len(state.actions), 1)

	// Clearing the conflicting slot with .None restores SC_PRINT_ID's unique binding.
	state.shortcuts[3] = {}
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_P, primary))
	testing.expect_value(t, len(state.actions), 2)
	testing.expect_value(t, state.actions[1].id, SC_PRINT_ID)
	testing.expect_value(t, menu_item_shortcut_label(&h, SC_PRINT_ID), menu_shortcut_label(.Print))

	// Duplicate entries pointing to the SAME item_id do not self-conflict.
	state.shortcuts[3] = {item_id = SC_PRINT_ID, shortcut = .Print}
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_P, primary))
	testing.expect_value(t, len(state.actions), 3)
	testing.expect_value(t, state.actions[2].id, SC_PRINT_ID)
}

// Verifies trailing-edge shortcut rendering (including on disabled items),
// widened popup layout accounting for shortcut width at both 1x and 2x,
// unbound/conflicted rows showing no shortcut, and driver identity intact.
@(test)
test_menu_shortcuts_rendering_and_layout_two_scales :: proc(t: ^testing.T) {
	sync.mutex_lock(&sdl_test_mu)
	defer sync.mutex_unlock(&sdl_test_mu)

	viewport := dagda.Size{width = 480, height = 300}
	scales := [?]i32{1, 2}

	for scale in scales {
		out_w := i32(viewport.width) * scale
		out_h := i32(viewport.height) * scale
		surface := sdl.CreateSurface(out_w, out_h, .RGBA8888)
		if !testing.expect(t, surface != nil) { return }
		defer sdl.DestroySurface(surface)
		renderer := sdl.CreateSoftwareRenderer(surface)
		if !testing.expect(t, renderer != nil) { return }
		defer sdl.DestroyRenderer(renderer)

		state: Shortcut_Test_App
		h, ok := shortcut_test_setup(t, &state, viewport, renderer)
		if !ok { return }
		defer shortcut_test_teardown(&h, &state)

		// Use a long label so shortcut width visibly widens the popup past MENU_POPUP_MIN_W.
		state.file_items[0].text = "Print Current Document..."
		state.file_items[1].text = "Save Locked Copy..."
		state.file_items[1].enabled = false
		state.file_items[2].text = "Plain"
		testing.expect(t, host_rebuild_frame(&h))

		// Measure popup width without shortcuts vs with shortcuts.
		saved_shortcuts := h.app.menu_shortcuts
		h.app.menu_shortcuts = nil
		menu_open_bar(&h, 0, true)
		popup_no_sc := menu_popup_rect(&h)

		h.app.menu_shortcuts = saved_shortcuts
		menu_open_bar(&h, 0, true)
		popup := menu_popup_rect(&h)

		sc_label := menu_shortcut_label(.Print)
		sc_w := math.ceil(font_measure_width(&h.font, sc_label, MENU_FONT_PX))
		testing.expect(t, popup.width >= popup_no_sc.width + MENU_SHORTCUT_GAP + sc_w - 1,
			"popup width must account for trailing shortcut label and gap")

		// Draw at current scale (1x or 2x).
		host_draw(&h)
		testing.expect(t, sdl.FlushRenderer(renderer))

		r0 := menu_popup_item_rect(&h, popup, 0) // enabled + highlighted + .Print
		r1 := menu_popup_item_rect(&h, popup, 1) // disabled + .Save
		r2 := menu_popup_item_rect(&h, popup, 2) // enabled + unbound ("Plain")

		trail_x0 := i32(math.floor((popup.x + popup.width - MENU_ITEM_PAD_X - sc_w - 2) * f32(scale)))
		trail_x1 := i32(math.ceil((popup.x + popup.width - MENU_ITEM_PAD_X + 2) * f32(scale)))

		bg_lum := int(MENU_POPUP_BG.r) + int(MENU_POPUP_BG.g) + int(MENU_POPUP_BG.b)
		hi_lum := int(MENU_ITEM_HIGHLIGHT_BG.r) + int(MENU_ITEM_HIGHLIGHT_BG.g) + int(MENU_ITEM_HIGHLIGHT_BG.b)

		en_trail := shortcut_max_luminance_in_rect(surface, trail_x0, i32((r0.y + 4) * f32(scale)), trail_x1, i32((r0.y + r0.height - 4) * f32(scale)))
		dis_trail := shortcut_max_luminance_in_rect(surface, trail_x0, i32((r1.y + 4) * f32(scale)), trail_x1, i32((r1.y + r1.height - 4) * f32(scale)))
		plain_trail := shortcut_max_luminance_in_rect(surface, trail_x0, i32((r2.y + 4) * f32(scale)), trail_x1, i32((r2.y + r2.height - 4) * f32(scale)))

		testing.expect(t, en_trail > hi_lum + 80, "enabled row must paint shortcut glyphs at trailing edge")
		testing.expect(t, dis_trail > bg_lum + 30, "disabled row must paint shortcut glyphs at trailing edge")
		testing.expect_value(t, plain_trail, bg_lum)

		// Driver inspect keeps exact label text and reports the widened open bounds.
		df := host_driver_frame(&h)^
		el0, ok0 := dagda.find(df, SC_PRINT_ID)
		el1, ok1 := dagda.find(df, SC_SAVE_ID)
		testing.expect(t, ok0 && ok1)
		testing.expect_value(t, el0.text, "Print Current Document...")
		testing.expect_value(t, el1.text, "Save Locked Copy...")
		testing.expect_value(t, el0.actions, dagda.Action_Set{.Activate})
		testing.expect_value(t, el1.actions, dagda.Action_Set{})
		testing.expect_value(t, el0.bounds.width, r0.width)
	}
}

@(private = "file")
shortcut_copy_rect_pixels :: proc(surface: ^sdl.Surface, x0, y0, x1, y1: i32) -> [][4]u8 {
	w := max(x1 - x0, 0)
	h := max(y1 - y0, 0)
	out := make([][4]u8, int(w * h))
	idx := 0
	for y in y0 ..< y1 {
		for x in x0 ..< x1 {
			out[idx] = shortcut_read_px(surface, x, y)
			idx += 1
		}
	}
	return out
}

// 240-point width-constrained popup regression at 1x and 2x with a long Print
// label: reserves the trailing column for the shortcut, elides/clips the label
// cleanly before it, preserves full label text in driver inspect, removes the
// shortcut pixels when the binding is cleared, and activates the original item
// ID once on click.
@(test)
test_menu_shortcuts_width_constrained_240pt_two_scales :: proc(t: ^testing.T) {
	sync.mutex_lock(&sdl_test_mu)
	defer sync.mutex_unlock(&sdl_test_mu)

	viewport := dagda.Size{width = 240, height = 300}
	long_print :: "Print Complete Multi-Page Document Summary With Appendices..."
	long_constrainer :: "Another Long Command Label Holding Popup At Viewport Width..."
	scales := [?]i32{1, 2}

	for scale in scales {
		out_w := i32(viewport.width) * scale
		out_h := i32(viewport.height) * scale
		surface := sdl.CreateSurface(out_w, out_h, .RGBA8888)
		if !testing.expect(t, surface != nil) { return }
		defer sdl.DestroySurface(surface)
		renderer := sdl.CreateSoftwareRenderer(surface)
		if !testing.expect(t, renderer != nil) { return }
		defer sdl.DestroyRenderer(renderer)

		state: Shortcut_Test_App
		h, ok := shortcut_test_setup(t, &state, viewport, renderer)
		if !ok { return }
		defer shortcut_test_teardown(&h, &state)

		bg_lum := int(MENU_POPUP_BG.r) + int(MENU_POPUP_BG.g) + int(MENU_POPUP_BG.b)
		sc_label := menu_shortcut_label(.Print)
		sc_w := math.ceil(font_measure_width(&h.font, sc_label, MENU_FONT_PX))

		// 1. Capture a reference trailing-column bitmap for .Print on a short
		//    row inside a 240pt popup (held at 240pt by row 1), and verify
		//    clearing the binding removes every shortcut pixel from that column.
		state.file_items[0].text = "Print"
		state.file_items[1].text = long_constrainer
		state.file_items[2].text = "Plain"
		state.shortcuts = {
			{item_id = SC_PRINT_ID, shortcut = .Print},
			{},
			{},
			{},
		}
		testing.expect(t, host_rebuild_frame(&h))
		menu_open_bar(&h, 0, false)
		ref_popup := menu_popup_rect(&h)
		testing.expect_value(t, ref_popup.width, f32(240))
		ref_r0 := menu_popup_item_rect(&h, ref_popup, 0)

		sx := ref_popup.x + ref_popup.width - MENU_ITEM_PAD_X - sc_w
		trail_x0 := i32(math.floor((sx - 1) * f32(scale)))
		trail_x1 := i32(math.ceil((ref_popup.x + ref_popup.width - MENU_ITEM_PAD_X + 1) * f32(scale)))
		row_y0 := i32((ref_r0.y + 4) * f32(scale))
		row_y1 := i32((ref_r0.y + ref_r0.height - 4) * f32(scale))

		host_draw(&h)
		testing.expect(t, sdl.FlushRenderer(renderer))
		ref_shortcut_px := shortcut_copy_rect_pixels(surface, trail_x0, row_y0, trail_x1, row_y1)
		defer delete(ref_shortcut_px)
		testing.expect(t, shortcut_max_luminance_in_rect(surface, trail_x0, row_y0, trail_x1, row_y1) > bg_lum + 80,
			"reference shortcut must paint in trailing column")

		// Clearing the binding removes every shortcut pixel from the trailing column.
		state.shortcuts[0] = {}
		testing.expect(t, host_rebuild_frame(&h))
		host_draw(&h)
		testing.expect(t, sdl.FlushRenderer(renderer))
		testing.expect_value(t, shortcut_max_luminance_in_rect(surface, trail_x0, row_y0, trail_x1, row_y1), bg_lum)

		// 2. Now put the long Print label (> 240pt) on row 0 with .Print bound.
		state.file_items[0].text = long_print
		state.file_items[1].text = "Save"
		state.shortcuts[0] = {item_id = SC_PRINT_ID, shortcut = .Print}
		testing.expect(t, host_rebuild_frame(&h))
		menu_open_bar(&h, 0, false)
		popup := menu_popup_rect(&h)
		testing.expect_value(t, popup.width, f32(240))
		r0 := menu_popup_item_rect(&h, popup, 0)
		testing.expect(t, font_measure_width(&h.font, long_print, MENU_FONT_PX) > popup.width,
			"long Print label must overflow the 240pt popup")

		host_draw(&h)
		testing.expect(t, sdl.FlushRenderer(renderer))

		// Gap between elided/clipped label and trailing shortcut stays pure background.
		gap_x0 := i32(math.ceil((sx - MENU_SHORTCUT_GAP + 2) * f32(scale)))
		gap_x1 := i32(math.floor((sx - 2) * f32(scale)))
		testing.expect_value(t, shortcut_max_luminance_in_rect(surface, gap_x0, row_y0, gap_x1, row_y1), bg_lum)

		// Trailing column contains the exact Print shortcut pixels (byte-for-byte match with reference).
		long_bound_px := shortcut_copy_rect_pixels(surface, trail_x0, row_y0, trail_x1, row_y1)
		defer delete(long_bound_px)
		testing.expect(t, slice.equal(long_bound_px, ref_shortcut_px),
			"long Print row must render the intact platform shortcut in the trailing column")

		// Driver inspect keeps the full untruncated label text.
		df := host_driver_frame(&h)^
		el0, ok0 := dagda.find(df, SC_PRINT_ID)
		testing.expect(t, ok0)
		testing.expect_value(t, el0.text, long_print)
		inspect_reply, _ := driver.dispatch(df, nil, nil, `{"op":"inspect"}`)
		defer delete(inspect_reply)
		testing.expect(t, strings.contains(inspect_reply, long_print),
			"driver inspect JSON must expose the full untruncated Print label")

		// Clicking the width-constrained row activates the original item ID once.
		click_down: sdl.Event
		click_down.type = .MOUSE_BUTTON_DOWN
		click_down.button.button = sdl.BUTTON_LEFT
		click_down.button.down = true
		click_down.button.x = r0.x + r0.width * 0.5
		click_down.button.y = r0.y + r0.height * 0.5
		testing.expect(t, host_dispatch_mouse_event(&h, &click_down))
		click_up := click_down
		click_up.type = .MOUSE_BUTTON_UP
		click_up.button.down = false
		testing.expect(t, host_dispatch_mouse_event(&h, &click_up))
		testing.expect(t, !menu_is_open(&h.menu))
		testing.expect_value(t, len(state.actions), 1)
		testing.expect_value(t, state.actions[0], Shortcut_Action_Entry{
			id     = SC_PRINT_ID,
			action = .Activate,
			origin = .Local,
		})

		// 3. Reopen, clear the .Print binding on the long Print row, and verify
		//    the shortcut pixels are removed (label now expands through the gap
		//    and the trailing column no longer contains the shortcut bitmap).
		menu_open_bar(&h, 0, false)
		state.shortcuts[0] = {}
		testing.expect(t, host_rebuild_frame(&h))
		host_draw(&h)
		testing.expect(t, sdl.FlushRenderer(renderer))
		long_cleared_px := shortcut_copy_rect_pixels(surface, trail_x0, row_y0, trail_x1, row_y1)
		defer delete(long_cleared_px)
		testing.expect(t, !slice.equal(long_cleared_px, ref_shortcut_px),
			"clearing the shortcut binding must remove the shortcut pixels from the trailing column")
		testing.expect(t, shortcut_max_luminance_in_rect(surface, gap_x0, row_y0, gap_x1, row_y1) > bg_lum + 80,
			"clearing the shortcut binding allows the elided label to use the released space")
	}
}

@(test)
test_menu_shortcuts_control_stdin_keys :: proc(t: ^testing.T) {
	when ODIN_OS == .Darwin {
		expected_primary := sdl.KMOD_LGUI
	} else {
		expected_primary := sdl.KMOD_LCTRL
	}

	Case :: struct {
		name:   string,
		ok:     bool,
		key:    sdl.Keycode,
		mod:    sdl.Keymod,
		repeat: bool,
	}
	cases := [?]Case{
		{"ctrl+p", true, sdl.K_P, sdl.KMOD_LCTRL, false},
		{"ctrl+s", true, sdl.K_S, sdl.KMOD_LCTRL, false},
		{"ctrl+f", true, sdl.K_F, sdl.KMOD_LCTRL, false},
		{"cmd+p", true, sdl.K_P, sdl.KMOD_LGUI, false},
		{"cmd+s", true, sdl.K_S, sdl.KMOD_LGUI, false},
		{"cmd+f", true, sdl.K_F, sdl.KMOD_LGUI, false},
		{"primary+p", true, sdl.K_P, expected_primary, false},
		{"primary+s", true, sdl.K_S, expected_primary, false},
		{"primary+f", true, sdl.K_F, expected_primary, false},
		{"primary+p+repeat", true, sdl.K_P, expected_primary, true},
		{"ctrl+shift+p", true, sdl.K_P, sdl.KMOD_LCTRL | sdl.KMOD_LSHIFT, false},
		{"ctrl+alt+s", true, sdl.K_S, sdl.KMOD_LCTRL | sdl.KMOD_LALT, false},
		{"ctrl+super+f", true, sdl.K_F, sdl.KMOD_LCTRL | sdl.KMOD_LGUI, false},
		{"cmd+ctrl+p", true, sdl.K_P, sdl.KMOD_LGUI | sdl.KMOD_LCTRL, false},
		{"ctrl+n", true, sdl.K_N, sdl.KMOD_LCTRL, false},
		{"ctrl+o", true, sdl.K_O, sdl.KMOD_LCTRL, false},
		{"ctrl+shift+s", true, sdl.K_S, sdl.KMOD_LCTRL | sdl.KMOD_LSHIFT, false},
		{"cmd+n", true, sdl.K_N, sdl.KMOD_LGUI, false},
		{"cmd+o", true, sdl.K_O, sdl.KMOD_LGUI, false},
		{"cmd+shift+s", true, sdl.K_S, sdl.KMOD_LGUI | sdl.KMOD_LSHIFT, false},
		{"primary+n", true, sdl.K_N, expected_primary, false},
		{"primary+o", true, sdl.K_O, expected_primary, false},
		{"primary+shift+s", true, sdl.K_S, expected_primary | sdl.KMOD_LSHIFT, false},
		{"primary+shift+s+repeat", true, sdl.K_S, expected_primary | sdl.KMOD_LSHIFT, true},
		{"ctrl+b", true, sdl.K_B, sdl.KMOD_LCTRL, false},
		{"ctrl+i", true, sdl.K_I, sdl.KMOD_LCTRL, false},
		{"ctrl+u", true, sdl.K_U, sdl.KMOD_LCTRL, false},
		{"cmd+b", true, sdl.K_B, sdl.KMOD_LGUI, false},
		{"cmd+i", true, sdl.K_I, sdl.KMOD_LGUI, false},
		{"cmd+u", true, sdl.K_U, sdl.KMOD_LGUI, false},
		{"primary+b", true, sdl.K_B, expected_primary, false},
		{"primary+i", true, sdl.K_I, expected_primary, false},
		{"primary+u", true, sdl.K_U, expected_primary, false},
		{"primary+b+repeat", true, sdl.K_B, expected_primary, true},
		{"primary+shift+b", true, sdl.K_B, expected_primary | sdl.KMOD_LSHIFT, false},
		{"primary+alt+i", true, sdl.K_I, expected_primary | sdl.KMOD_LALT, false},
		{"ctrl+super+u", true, sdl.K_U, sdl.KMOD_LCTRL | sdl.KMOD_LGUI, false},
		// Rejected by menu-shortcut parser (handled elsewhere or invalid):
		{"alt+f", false, 0, {}, false},
		{"p", false, 0, {}, false},
		{"ctrl+q", false, 0, {}, false},
		{"ctrl++p", false, 0, {}, false},
		{"ctrl+p+repeat+repeat", false, 0, {}, false},
		{"shift+p", false, 0, {}, false},
		{"shift+s", false, 0, {}, false},
		{"n", false, 0, {}, false},
		{"b", false, 0, {}, false},
		{"i", false, 0, {}, false},
		{"u", false, 0, {}, false},
		{"shift+b", false, 0, {}, false},
	}

	for tc in cases {
		k, m, rep, ok := parse_menu_shortcut_control_key(tc.name)
		testing.expect_value(t, ok, tc.ok)
		if tc.ok {
			testing.expect_value(t, k, tc.key)
			testing.expect_value(t, m, tc.mod)
			testing.expect_value(t, rep, tc.repeat)
		}
	}
}

@(private = "file")
SC_NEW_ID :: dagda.Object_Id(110)
@(private = "file")
SC_OPEN_ID :: dagda.Object_Id(111)
@(private = "file")
SC_SAVE_AS_ID :: dagda.Object_Id(112)

// New, Open, Save and Save As bound together to distinct item IDs: each
// chord activates only its own item, once, with .Local origin, through the
// same App.handle path a click uses. primary+S stays Save and primary+Shift+S
// is only Save As. The focused field keeps its caret and selection, so typing
// afterwards replaces the same selection. Repeat, key-up, Shift on N/O, Alt
// and the non-primary modifier are ignored; an unbound or disabled Save As
// never falls back to Save; an open menu and an IME composition keep
// precedence; labels use the platform's chord text.
@(test)
test_menu_shortcuts_file_commands_new_open_save_as :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	viewport := dagda.Size{width = 480, height = 300}
	state: Shortcut_Test_App
	h, ok := shortcut_test_setup(t, &state, viewport)
	if !ok { return }
	defer shortcut_test_teardown(&h, &state)

	items := [?]Menu_Item{
		{info = {id = SC_NEW_ID, role = "cmd.new"}, text = "New", enabled = true},
		{info = {id = SC_OPEN_ID, role = "cmd.open"}, text = "Open...", enabled = true},
		{info = {id = SC_SAVE_ID, role = "cmd.save"}, text = "Save", enabled = true},
		{info = {id = SC_SAVE_AS_ID, role = "cmd.save_as"}, text = "Save As...", enabled = true},
		{info = {id = SC_PRINT_ID, role = "cmd.print"}, text = "Print...", enabled = true},
	}
	menus := [?]Menu{{text = "File", items = items[:]}}
	shortcuts := [?]Menu_Shortcut{
		{item_id = SC_NEW_ID, shortcut = .New},
		{item_id = SC_OPEN_ID, shortcut = .Open},
		{item_id = SC_SAVE_ID, shortcut = .Save},
		{item_id = SC_SAVE_AS_ID, shortcut = .Save_As},
		{item_id = SC_PRINT_ID, shortcut = .Print},
	}
	h.app.menus = menus[:]
	h.app.menu_shortcuts = shortcuts[:]
	testing.expect(t, host_rebuild_frame(&h))
	state.rebuilds = 0

	// Existing values keep their numbers; the new ones are appended.
	testing.expect_value(t, int(Standard_Shortcut.None), 0)
	testing.expect_value(t, int(Standard_Shortcut.Print), 1)
	testing.expect_value(t, int(Standard_Shortcut.Save), 2)
	testing.expect_value(t, int(Standard_Shortcut.Find), 3)
	testing.expect_value(t, int(Standard_Shortcut.New), 4)
	testing.expect_value(t, int(Standard_Shortcut.Open), 5)
	testing.expect_value(t, int(Standard_Shortcut.Save_As), 6)

	// Selection "bc" in "abcd" (anchor 1, caret 3).
	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, nil, h.frame, h.app.text_edit, SC_FIELD_ID, h.app.editable_text_targets))
	h.text_edit.session.anchor = 1
	h.text_edit.session.caret = 3

	primary := primary_modifier()
	shift_s := primary | sdl.KMOD_LSHIFT

	// 1. Each chord activates exactly its own item, once, locally.
	testing.expect(t, shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_N, primary))
	testing.expect(t, shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_O, primary))
	testing.expect(t, shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_S, primary))
	testing.expect(t, shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_S, shift_s))
	want := [?]Shortcut_Action_Entry{
		{id = SC_NEW_ID, action = .Activate, origin = .Local},
		{id = SC_OPEN_ID, action = .Activate, origin = .Local},
		{id = SC_SAVE_ID, action = .Activate, origin = .Local},
		{id = SC_SAVE_AS_ID, action = .Activate, origin = .Local},
	}
	testing.expect_value(t, len(state.actions), len(want))
	for got, i in state.actions[:min(len(state.actions), len(want))] {
		testing.expectf(t, got == want[i], "action %d = %v, want %v", i, got, want[i])
	}
	testing.expect_value(t, state.rebuilds, 4)

	// Clicking Save As in the open menu reaches the same ID the same way.
	menu_open_bar(&h, 0, false)
	popup := menu_popup_rect(&h)
	click_rect := menu_popup_item_rect(&h, popup, 3)
	down: sdl.Event
	down.type = .MOUSE_BUTTON_DOWN
	down.button.button = sdl.BUTTON_LEFT
	down.button.down = true
	down.button.x = click_rect.x + 10
	down.button.y = click_rect.y + click_rect.height * 0.5
	testing.expect(t, host_dispatch_mouse_event(&h, &down))
	up := down
	up.type = .MOUSE_BUTTON_UP
	up.button.down = false
	testing.expect(t, host_dispatch_mouse_event(&h, &up))
	testing.expect_value(t, len(state.actions), 5)
	if len(state.actions) == 5 {
		testing.expect_value(t, state.actions[4], Shortcut_Action_Entry{id = SC_SAVE_AS_ID, action = .Activate, origin = .Local})
	}
	testing.expect(t, !menu_is_open(&h.menu))

	// 2. Focus, caret and selection survive: typing replaces "bc".
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == SC_FIELD_ID)
	testing.expect_value(t, h.text_edit.session.anchor, 1)
	testing.expect_value(t, h.text_edit.session.caret, 3)
	typed: sdl.Event
	typed.type = .TEXT_INPUT
	typed.text.text = "X"
	testing.expect(t, host_dispatch_text_event(&h, &typed))
	testing.expect_value(t, state.text, "aXd")

	// 3. Ignored: key-up, repeat, Shift on N and O, Alt, the non-primary modifier.
	before := len(state.actions)
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_UP, sdl.K_N, primary))
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_N, primary, repeat = true))
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_O, primary, repeat = true))
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_S, shift_s, repeat = true))
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_N, shift_s))
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_O, shift_s))
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_S, shift_s | sdl.KMOD_LALT))
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_S, shift_s | non_primary_modifier()))
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_N, non_primary_modifier()))
	testing.expect_value(t, len(state.actions), before)

	// 4. Save As unbound: primary+Shift+S does nothing and never becomes Save.
	shortcuts[3].shortcut = .None
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_S, shift_s))
	testing.expect_value(t, len(state.actions), before)
	testing.expect_value(t, menu_item_shortcut_label(&h, SC_SAVE_AS_ID), "")
	testing.expect(t, shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_S, primary))
	testing.expect_value(t, state.actions[len(state.actions) - 1].id, SC_SAVE_ID)
	shortcuts[3].shortcut = .Save_As
	testing.expect(t, host_rebuild_frame(&h))

	// 5. Disabled Save As: no callback and no rebuild; its label still shows;
	//    Save is unaffected.
	items[3].enabled = false
	testing.expect(t, host_rebuild_frame(&h))
	before = len(state.actions)
	rebuilds_before := state.rebuilds
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_S, shift_s))
	testing.expect_value(t, len(state.actions), before)
	testing.expect_value(t, state.rebuilds, rebuilds_before)
	testing.expect_value(t, menu_item_shortcut_label(&h, SC_SAVE_AS_ID), menu_shortcut_label(.Save_As))
	testing.expect(t, shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_S, primary))
	testing.expect_value(t, state.actions[len(state.actions) - 1].id, SC_SAVE_ID)
	items[3].enabled = true
	testing.expect(t, host_rebuild_frame(&h))

	// 6. An open menu keeps precedence over all four.
	menu_open_bar(&h, 0, true)
	before = len(state.actions)
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_N, primary))
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_O, primary))
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_S, primary))
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_S, shift_s))
	testing.expect(t, menu_is_open(&h.menu))
	testing.expect_value(t, len(state.actions), before)
	_ = shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_ESCAPE)
	testing.expect(t, !menu_is_open(&h.menu))

	// 7. An IME composition keeps precedence and then commits once.
	pre: sdl.Event
	pre.type = .TEXT_EDITING
	pre.edit.text = "か"
	pre.edit.start = 1
	pre.edit.length = 0
	testing.expect(t, host_dispatch_text_event(&h, &pre))
	testing.expect(t, dagda.is_composing(&h.text_edit.session))
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_N, primary))
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_O, primary))
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_S, shift_s))
	testing.expect_value(t, len(state.actions), before)
	testing.expect(t, dagda.is_composing(&h.text_edit.session))
	commits_before := state.commits
	fin: sdl.Event
	fin.type = .TEXT_INPUT
	fin.text.text = "か"
	testing.expect(t, host_dispatch_text_event(&h, &fin))
	testing.expect_value(t, state.commits, commits_before + 1)
	testing.expect(t, !dagda.is_composing(&h.text_edit.session))
	testing.expect(t, shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_S, shift_s))
	testing.expect_value(t, state.actions[len(state.actions) - 1].id, SC_SAVE_AS_ID)

	// 8. Labels for the trailing shortcut column.
	when ODIN_OS == .Darwin {
		testing.expect_value(t, menu_shortcut_label(.New), "Cmd+N")
		testing.expect_value(t, menu_shortcut_label(.Open), "Cmd+O")
		testing.expect_value(t, menu_shortcut_label(.Save_As), "Cmd+Shift+S")
	} else {
		testing.expect_value(t, menu_shortcut_label(.New), "Ctrl+N")
		testing.expect_value(t, menu_shortcut_label(.Open), "Ctrl+O")
		testing.expect_value(t, menu_shortcut_label(.Save_As), "Ctrl+Shift+S")
	}
	testing.expect_value(t, menu_item_shortcut_label(&h, SC_NEW_ID), menu_shortcut_label(.New))
	testing.expect_value(t, menu_item_shortcut_label(&h, SC_OPEN_ID), menu_shortcut_label(.Open))
	testing.expect_value(t, menu_item_shortcut_label(&h, SC_SAVE_ID), menu_shortcut_label(.Save))
	testing.expect_value(t, menu_item_shortcut_label(&h, SC_SAVE_AS_ID), menu_shortcut_label(.Save_As))
}

@(private = "file")
SC_BOLD_ID :: dagda.Object_Id(120)
@(private = "file")
SC_ITALIC_ID :: dagda.Object_Id(121)
@(private = "file")
SC_UNDERLINE_ID :: dagda.Object_Id(122)
@(private = "file")
SC_CLASH_ID :: dagda.Object_Id(123)

// Bold, Italic and Underline bound to app-owned menu commands: each chord
// activates only its own item, once, with .Local origin, through the same
// App.handle path a menu click uses. Focused text keeps its directional
// selection (anchor > caret) and caret so typing replaces the selection.
// Unbound, disabled, colliding, repeat, key-up, Shift, Alt, non-primary
// modifier, open menu, and active IME composition all produce zero activations,
// and chord labels follow the active platform binding.
@(test)
test_menu_shortcuts_format_commands_bold_italic_underline :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	viewport := dagda.Size{width = 480, height = 300}
	state: Shortcut_Test_App
	h, ok := shortcut_test_setup(t, &state, viewport)
	if !ok { return }
	defer shortcut_test_teardown(&h, &state)

	items := [?]Menu_Item{
		{info = {id = SC_BOLD_ID, role = "cmd.bold"}, text = "Bold", enabled = true},
		{info = {id = SC_ITALIC_ID, role = "cmd.italic"}, text = "Italic", enabled = true},
		{info = {id = SC_UNDERLINE_ID, role = "cmd.underline"}, text = "Underline", enabled = true},
		{info = {id = SC_CLASH_ID, role = "cmd.clash"}, text = "Extra", enabled = true},
	}
	menus := [?]Menu{{text = "Format", items = items[:]}}
	shortcuts := [?]Menu_Shortcut{
		{item_id = SC_BOLD_ID, shortcut = .Bold},
		{item_id = SC_ITALIC_ID, shortcut = .Italic},
		{item_id = SC_UNDERLINE_ID, shortcut = .Underline},
		{item_id = SC_CLASH_ID, shortcut = .None},
	}
	h.app.menus = menus[:]
	h.app.menu_shortcuts = shortcuts[:]
	testing.expect(t, host_rebuild_frame(&h))
	state.rebuilds = 0

	// New enum values are appended after Save_As without renumbering.
	testing.expect_value(t, int(Standard_Shortcut.Bold), 7)
	testing.expect_value(t, int(Standard_Shortcut.Italic), 8)
	testing.expect_value(t, int(Standard_Shortcut.Underline), 9)

	// Backward selection "bc" in "abcd" (anchor 3, caret 1).
	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, nil, h.frame, h.app.text_edit, SC_FIELD_ID, h.app.editable_text_targets))
	h.text_edit.session.anchor = 3
	h.text_edit.session.caret = 1

	primary := primary_modifier()

	// 1. Bold, Italic, Underline each activate once locally via App.handle.
	testing.expect(t, shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_B, primary))
	testing.expect(t, shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_I, primary))
	testing.expect(t, shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_U, primary))
	want := [?]Shortcut_Action_Entry{
		{id = SC_BOLD_ID, action = .Activate, origin = .Local},
		{id = SC_ITALIC_ID, action = .Activate, origin = .Local},
		{id = SC_UNDERLINE_ID, action = .Activate, origin = .Local},
	}
	testing.expect_value(t, len(state.actions), len(want))
	for got, i in state.actions[:min(len(state.actions), len(want))] {
		testing.expectf(t, got == want[i], "action %d = %v, want %v", i, got, want[i])
	}
	testing.expect_value(t, state.rebuilds, 3)

	// Clicking Bold in the open Format menu reaches the same command ID.
	menu_open_bar(&h, 0, false)
	popup := menu_popup_rect(&h)
	click_rect := menu_popup_item_rect(&h, popup, 0)
	down: sdl.Event
	down.type = .MOUSE_BUTTON_DOWN
	down.button.button = sdl.BUTTON_LEFT
	down.button.down = true
	down.button.x = click_rect.x + 10
	down.button.y = click_rect.y + click_rect.height * 0.5
	testing.expect(t, host_dispatch_mouse_event(&h, &down))
	up := down
	up.type = .MOUSE_BUTTON_UP
	up.button.down = false
	testing.expect(t, host_dispatch_mouse_event(&h, &up))
	testing.expect_value(t, len(state.actions), 4)
	if len(state.actions) == 4 {
		testing.expect_value(t, state.actions[3], Shortcut_Action_Entry{id = SC_BOLD_ID, action = .Activate, origin = .Local})
	}
	testing.expect(t, !menu_is_open(&h.menu))

	// 2. Focus, directional selection (anchor=3, caret=1) survive: typing replaces "bc".
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == SC_FIELD_ID)
	testing.expect_value(t, h.text_edit.session.anchor, 3)
	testing.expect_value(t, h.text_edit.session.caret, 1)
	typed: sdl.Event
	typed.type = .TEXT_INPUT
	typed.text.text = "X"
	testing.expect(t, host_dispatch_text_event(&h, &typed))
	testing.expect_value(t, state.text, "aXd")

	// 3. Ignored: key-up, repeat, Shift, Alt, non-primary modifier.
	before := len(state.actions)
	rebuilds_before := state.rebuilds
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_UP, sdl.K_B, primary))
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_UP, sdl.K_I, primary))
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_UP, sdl.K_U, primary))
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_B, primary, repeat = true))
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_I, primary, repeat = true))
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_U, primary, repeat = true))
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_B, primary | sdl.KMOD_LSHIFT))
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_I, primary | sdl.KMOD_LSHIFT))
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_U, primary | sdl.KMOD_LSHIFT))
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_B, primary | sdl.KMOD_LALT))
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_I, primary | non_primary_modifier()))
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_U, non_primary_modifier()))
	testing.expect_value(t, len(state.actions), before)
	testing.expect_value(t, state.rebuilds, rebuilds_before)

	// 4. Unbound shortcut: clearing Underline produces zero callbacks and hides its label.
	shortcuts[2].shortcut = .None
	testing.expect(t, host_rebuild_frame(&h))
	rebuilds_before = state.rebuilds
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_U, primary))
	testing.expect_value(t, len(state.actions), before)
	testing.expect_value(t, state.rebuilds, rebuilds_before)
	testing.expect_value(t, menu_item_shortcut_label(&h, SC_UNDERLINE_ID), "")
	testing.expect(t, shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_B, primary))
	testing.expect_value(t, state.actions[len(state.actions) - 1].id, SC_BOLD_ID)
	shortcuts[2].shortcut = .Underline
	testing.expect(t, host_rebuild_frame(&h))

	// 5. Disabled command: Italic receives zero callbacks and zero rebuilds, while keeping its label.
	items[1].enabled = false
	testing.expect(t, host_rebuild_frame(&h))
	before = len(state.actions)
	rebuilds_before = state.rebuilds
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_I, primary))
	testing.expect_value(t, len(state.actions), before)
	testing.expect_value(t, state.rebuilds, rebuilds_before)
	testing.expect_value(t, menu_item_shortcut_label(&h, SC_ITALIC_ID), menu_shortcut_label(.Italic))
	items[1].enabled = true
	testing.expect(t, host_rebuild_frame(&h))

	// 6. Collision suppression: two items claiming Bold suppress activation and labels for both.
	shortcuts[3].shortcut = .Bold
	testing.expect(t, host_rebuild_frame(&h))
	before = len(state.actions)
	rebuilds_before = state.rebuilds
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_B, primary))
	testing.expect_value(t, len(state.actions), before)
	testing.expect_value(t, state.rebuilds, rebuilds_before)
	testing.expect_value(t, menu_item_shortcut_label(&h, SC_BOLD_ID), "")
	testing.expect_value(t, menu_item_shortcut_label(&h, SC_CLASH_ID), "")
	testing.expect(t, shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_I, primary))
	testing.expect_value(t, state.actions[len(state.actions) - 1].id, SC_ITALIC_ID)
	shortcuts[3].shortcut = .None
	testing.expect(t, host_rebuild_frame(&h))

	// 7. Open menu popup retains precedence over Bold, Italic, and Underline.
	menu_open_bar(&h, 0, true)
	before = len(state.actions)
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_B, primary))
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_I, primary))
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_U, primary))
	testing.expect(t, menu_is_open(&h.menu))
	testing.expect_value(t, len(state.actions), before)
	_ = shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_ESCAPE)
	testing.expect(t, !menu_is_open(&h.menu))

	// 8. Active IME composition retains precedence and commits once.
	pre: sdl.Event
	pre.type = .TEXT_EDITING
	pre.edit.text = "か"
	pre.edit.start = 1
	pre.edit.length = 0
	testing.expect(t, host_dispatch_text_event(&h, &pre))
	testing.expect(t, dagda.is_composing(&h.text_edit.session))
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_B, primary))
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_I, primary))
	testing.expect(t, !shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_U, primary))
	testing.expect_value(t, len(state.actions), before)
	testing.expect(t, dagda.is_composing(&h.text_edit.session))
	commits_before := state.commits
	fin: sdl.Event
	fin.type = .TEXT_INPUT
	fin.text.text = "か"
	testing.expect(t, host_dispatch_text_event(&h, &fin))
	testing.expect_value(t, state.commits, commits_before + 1)
	testing.expect(t, !dagda.is_composing(&h.text_edit.session))
	testing.expect(t, shortcut_dispatch_key(t, &h, .KEY_DOWN, sdl.K_U, primary))
	testing.expect_value(t, state.actions[len(state.actions) - 1].id, SC_UNDERLINE_ID)

	// 9. Platform chord labels reflect the active binding.
	when ODIN_OS == .Darwin {
		testing.expect_value(t, menu_shortcut_label(.Bold), "Cmd+B")
		testing.expect_value(t, menu_shortcut_label(.Italic), "Cmd+I")
		testing.expect_value(t, menu_shortcut_label(.Underline), "Cmd+U")
	} else {
		testing.expect_value(t, menu_shortcut_label(.Bold), "Ctrl+B")
		testing.expect_value(t, menu_shortcut_label(.Italic), "Ctrl+I")
		testing.expect_value(t, menu_shortcut_label(.Underline), "Ctrl+U")
	}
	testing.expect_value(t, menu_item_shortcut_label(&h, SC_BOLD_ID), menu_shortcut_label(.Bold))
	testing.expect_value(t, menu_item_shortcut_label(&h, SC_ITALIC_ID), menu_shortcut_label(.Italic))
	testing.expect_value(t, menu_item_shortcut_label(&h, SC_UNDERLINE_ID), menu_shortcut_label(.Underline))
	testing.expect_value(t, menu_item_shortcut_label(&h, SC_CLASH_ID), "")
}
