#+test
package sdlhost

import "core:encoding/json"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:unicode/utf8"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

@(private = "file")
KT_FIELD :: dagda.Object_Id(10)
@(private = "file")
KT_BTN_BOLD :: dagda.Object_Id(20)
@(private = "file")
KT_BTN_ITALIC :: dagda.Object_Id(21)
@(private = "file")
KT_BTN_UNDERLINE :: dagda.Object_Id(22)
@(private = "file")
KT_BTN_DISABLED :: dagda.Object_Id(23)
@(private = "file")
KT_ITEM_NEW :: dagda.Object_Id(100)
@(private = "file")
KT_ITEM_SAVE_AS :: dagda.Object_Id(101)
@(private = "file")
KT_ITEM_DISABLED :: dagda.Object_Id(102)
@(private = "file")
KT_ITEM_EXPORT :: dagda.Object_Id(103)
@(private = "file")
KT_ITEM_EXPORT_PDF :: dagda.Object_Id(104)
@(private = "file")
KT_ITEM_DUP1 :: dagda.Object_Id(200)
@(private = "file")
KT_ITEM_DUP2 :: dagda.Object_Id(201)
@(private = "file")
KT_ITEM_CUT_PASTE :: dagda.Object_Id(202)

@(private = "file")
KT_App :: struct {
	elements:         [5]dagda.Canvas_Element,
	editable:         [1]dagda.Object_Id,
	file_items:       [4]Menu_Item,
	export_sub_items: [1]Menu_Item,
	edit_items:       [3]Menu_Item,
	menus:            [2]Menu,
	submenus:         [1]Submenu,
	access_keys:      [2]Menu_Access_Key,
	actions:          [2]dagda.Named_Action,
	action_controls:  [1]Action_Control,
	key_tips:         [4]Key_Tip,
	invoked_ids:      [dynamic]dagda.Object_Id,
	invoked_actions:  [dynamic]string,
	last_origin:      Action_Origin,
}

@(private = "file")
kt_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	a := (^KT_App)(user_data)
	a.elements = {
		{info = {id = KT_FIELD, role = "doc.title"}, kind = .Label, text = "Hello", bounds = {x = 20, y = 48, width = 260, height = 36}},
		{info = {id = KT_BTN_BOLD, role = "toolbar.bold"}, kind = .Button, text = "Bold", bounds = {x = 20, y = 100, width = 80, height = 32}},
		{info = {id = KT_BTN_ITALIC, role = "toolbar.italic"}, kind = .Button, text = "Italic", bounds = {x = 110, y = 100, width = 80, height = 32}},
		{info = {id = KT_BTN_UNDERLINE, role = "toolbar.underline"}, kind = .Button, text = "Underline", bounds = {x = 200, y = 100, width = 100, height = 32}},
		{info = {id = KT_BTN_DISABLED, role = "toolbar.disabled"}, kind = .Button, text = "Disabled", bounds = {x = 310, y = 100, width = 90, height = 32}, disabled = true},
	}
	return {size = {width = 520, height = 240}, elements = a.elements[:]}
}

@(private = "file")
kt_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	a := (^KT_App)(user_data)
	if action == .Activate {
		append(&a.invoked_ids, id)
		a.last_origin = current_action_origin()
		return true
	}
	return false
}

@(private = "file")
kt_on_action :: proc(user_data: rawptr, inv: Action_Invocation) -> bool {
	a := (^KT_App)(user_data)
	append(&a.invoked_actions, inv.name)
	a.last_origin = inv.origin
	return true
}

@(private = "file")
kt_setup :: proc(t: ^testing.T, h: ^Host, a: ^KT_App, renderer: ^sdl.Renderer = nil) -> (ok: bool) {
	a.editable = {KT_FIELD}
	a.file_items = {
		{info = {id = KT_ITEM_NEW, role = "file.new"}, text = "&New", enabled = true},
		{info = {id = KT_ITEM_SAVE_AS, role = "file.save_as"}, text = "Save &As", enabled = true},
		{info = {id = KT_ITEM_DISABLED, role = "file.locked"}, text = "&Locked", enabled = false},
		{info = {id = KT_ITEM_EXPORT, role = "file.export"}, text = "&Export", enabled = true},
	}
	a.export_sub_items = {
		{info = {id = KT_ITEM_EXPORT_PDF, role = "file.export.pdf"}, text = "Export &PDF", enabled = true},
	}
	a.edit_items = {
		{info = {id = KT_ITEM_DUP1, role = "edit.copy"}, text = "&Copy", enabled = true},
		{info = {id = KT_ITEM_DUP2, role = "edit.clear"}, text = "&Clear", enabled = true},
		{info = {id = KT_ITEM_CUT_PASTE, role = "edit.cut_paste"}, text = "Cut && &Paste", enabled = true},
	}
	a.menus = {
		{text = "&File", items = a.file_items[:]},
		{text = "&Edit", items = a.edit_items[:]},
	}
	a.submenus = {
		{item_id = KT_ITEM_EXPORT, items = a.export_sub_items[:]},
	}
	a.actions = {
		{name = "format.underline", label = "Underline"},
		{name = "format.disabled", label = "Disabled Action", disabled = true},
	}
	a.action_controls = {
		{id = KT_BTN_UNDERLINE, action = "format.underline"},
	}
	a.key_tips = {
		{id = KT_BTN_BOLD, keys = "HB"},
		{id = KT_BTN_ITALIC, keys = "HI"},
		{action = "format.underline", keys = "BF2"},
		{id = KT_BTN_DISABLED, keys = "HD"},
	}

	h.viewport = {520, 240}
	h.renderer = renderer
	h.menu.highlighted = -1
	h.keytips.platform_override = .Linux_Windows
	h.keytips.always_show_override = .Force_Off
	h.app = App{
		title                 = "KeyTips Test",
		width                 = 520,
		height                = 240,
		user_data             = a,
		canvas                = kt_canvas,
		handle                = kt_handle,
		on_action             = kt_on_action,
		text_edit             = {enabled = true},
		editable_text_targets = a.editable[:],
		menus                 = a.menus[:],
		submenus              = a.submenus[:],
		actions               = a.actions[:],
		action_controls       = a.action_controls[:],
		key_tips              = a.key_tips[:],
	}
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
kt_destroy :: proc(h: ^Host, a: ^KT_App) {
	delete(a.invoked_ids)
	delete(a.invoked_actions)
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
kt_send_key :: proc(h: ^Host, key: sdl.Keycode, mod: sdl.Keymod = {}, down := true, repeat := false) {
	ev: sdl.Event
	ev.type = down ? .KEY_DOWN : .KEY_UP
	ev.key.key = key
	ev.key.mod = mod
	ev.key.down = down
	ev.key.repeat = repeat
	rebuild, _, _ := host_dispatch_key_event(h, &ev)
	if rebuild {
		_ = host_rebuild_frame(h)
	}
}

@(private = "file")
kt_tap_alt :: proc(h: ^Host) {
	kt_send_key(h, sdl.K_LALT, sdl.KMOD_LALT, true)
	kt_send_key(h, sdl.K_LALT, {}, false)
}

@(test)
test_mnemonic_parsing_and_long_utf8 :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)

	disp, key, ul_b, ul_l, exp := menu_parse_mnemonic_alloc("&File", 0, true)
	testing.expect_value(t, disp, "File")
	testing.expect_value(t, key, u8('f'))
	testing.expect_value(t, ul_b, 0)
	testing.expect_value(t, ul_l, 1)
	testing.expect(t, exp)

	disp2, key2, ul_b2, ul_l2, exp2 := menu_parse_mnemonic_alloc("Save &As", 0, false)
	testing.expect_value(t, disp2, "Save As")
	testing.expect_value(t, key2, u8('a'))
	testing.expect_value(t, ul_b2, 5)
	testing.expect_value(t, ul_l2, 1)
	testing.expect(t, exp2)

	disp3, key3, ul_b3, _, exp3 := menu_parse_mnemonic_alloc("Cut && Paste", 0, false)
	testing.expect_value(t, disp3, "Cut & Paste")
	testing.expect_value(t, key3, u8(0))
	testing.expect_value(t, ul_b3, -1)
	testing.expect(t, !exp3)

	disp4, key4, ul_b4, _, exp4 := menu_parse_mnemonic_alloc("Cut && &Paste", 0, false)
	testing.expect_value(t, disp4, "Cut & Paste")
	testing.expect_value(t, key4, u8('p'))
	testing.expect_value(t, ul_b4, 6)
	testing.expect(t, exp4)

	// Explicit access key overrides inline '&'.
	disp5, key5, ul_b5, _, exp5 := menu_parse_mnemonic_alloc("&Export", 'x', false)
	testing.expect_value(t, disp5, "Export")
	testing.expect_value(t, key5, u8('x'))
	testing.expect_value(t, ul_b5, 1)
	testing.expect(t, exp5)

	// Long (>320 bytes) multi-byte UTF-8 label with '&&' and '&Z' at the end:
	// must NOT truncate or split UTF-8 codepoints.
	b: strings.Builder
	strings.builder_init(&b)
	defer strings.builder_destroy(&b)
	for _ in 0 ..< 12 {
		strings.write_string(&b, "Éditer — résumé 日本語 — ")
	}
	strings.write_string(&b, "A && B — &Zoom")
	long_raw := strings.to_string(b)
	testing.expect(t, len(long_raw) > 320)

	long_disp, long_key, long_ul, long_ul_len, long_exp := menu_parse_mnemonic_alloc(long_raw, 0, false)
	testing.expect(t, utf8.valid_string(long_disp))
	testing.expect(t, len(long_disp) == len(long_raw) - 2) // one '&&'->'&' and one '&Z'->'Z'
	testing.expect(t, strings.has_suffix(long_disp, "A & B — Zoom"))
	testing.expect_value(t, long_key, u8('z'))
	testing.expect_value(t, long_ul, len(long_disp) - 4)
	testing.expect_value(t, long_ul_len, 1)
	testing.expect(t, long_exp)
}

@(test)
test_menu_mnemonics_alt_letter_and_open_item_activation :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: KT_App
	h: Host
	ok := kt_setup(t, &h, &a)
	if !ok { return }
	defer kt_destroy(&h, &a)
	defer free_all(context.temp_allocator)

	// Alt+F opens &File with keyboard navigation active (underlines visible).
	kt_send_key(&h, sdl.K_LALT, sdl.KMOD_LALT, true)
	kt_send_key(&h, sdl.K_F, sdl.KMOD_LALT, true)
	kt_send_key(&h, sdl.K_F, sdl.KMOD_LALT, false)
	kt_send_key(&h, sdl.K_LALT, {}, false)
	testing.expect_value(t, h.menu.kind, Menu_Popup_Kind.Menu_Bar)
	testing.expect_value(t, h.menu.menu_index, 0)
	testing.expect(t, menu_show_underlines(&h))

	// Disabled item '&Locked' (L) does not activate or close menu.
	kt_send_key(&h, sdl.K_L, {}, true)
	testing.expect(t, menu_is_open(&h.menu))
	testing.expect_value(t, len(a.invoked_ids), 0)

	// 'A' chooses 'Save &As' and closes the menu.
	kt_send_key(&h, sdl.K_A, {}, true)
	testing.expect(t, !menu_is_open(&h.menu))
	testing.expect_value(t, len(a.invoked_ids), 1)
	testing.expect_value(t, a.invoked_ids[0], KT_ITEM_SAVE_AS)
	testing.expect_value(t, a.last_origin, Action_Origin.Local)

	// Submenu mnemonic: Alt+F -> 'E' opens Export submenu -> 'P' chooses Export PDF.
	kt_send_key(&h, sdl.K_F, sdl.KMOD_LALT, true)
	testing.expect(t, menu_is_open(&h.menu))
	kt_send_key(&h, sdl.K_E, {}, true)
	testing.expect_value(t, h.menu.depth, 1)
	kt_send_key(&h, sdl.K_P, {}, true)
	testing.expect(t, !menu_is_open(&h.menu))
	testing.expect_value(t, len(a.invoked_ids), 2)
	testing.expect_value(t, a.invoked_ids[1], KT_ITEM_EXPORT_PDF)

	// Duplicate mnemonics in &Edit ('&Copy' and '&Clear'): pressing 'C' cycles
	// highlight rather than activating immediately; Enter then activates.
	kt_send_key(&h, sdl.K_E, sdl.KMOD_LALT, true)
	testing.expect_value(t, h.menu.menu_index, 1)
	testing.expect_value(t, h.menu.highlighted, 0) // Copy highlighted initially
	kt_send_key(&h, sdl.K_C, {}, true)
	testing.expect(t, menu_is_open(&h.menu))
	testing.expect_value(t, h.menu.highlighted, 1) // cycled to Clear
	kt_send_key(&h, sdl.K_RETURN, {}, true)
	testing.expect(t, !menu_is_open(&h.menu))
	testing.expect_value(t, a.invoked_ids[len(a.invoked_ids) - 1], KT_ITEM_DUP2)

	// Host-side App.menu_access_keys overrides a menu/item mnemonic without
	// changing Menu or Menu_Item structs.
	a.access_keys = {
		{target = .Menu, menu_index = 1, key = 'd'},
		{target = .Item, item_id = KT_ITEM_CUT_PASTE, key = 't'},
	}
	h.app.menu_access_keys = a.access_keys[:]
	testing.expect(t, host_rebuild_frame(&h))
	kt_send_key(&h, sdl.K_D, sdl.KMOD_LALT, true)
	testing.expect(t, menu_is_open(&h.menu))
	testing.expect_value(t, h.menu.menu_index, 1)
	kt_send_key(&h, sdl.K_T, {}, true)
	testing.expect(t, !menu_is_open(&h.menu))
	testing.expect_value(t, a.invoked_ids[len(a.invoked_ids) - 1], KT_ITEM_CUT_PASTE)
}

@(test)
test_alt_tap_menu_focus_and_keytip_sequences :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: KT_App
	h: Host
	ok := kt_setup(t, &h, &a)
	if !ok { return }
	defer kt_destroy(&h, &a)
	defer free_all(context.temp_allocator)

	// Lone Alt tap enters menu-bar focus + KeyTip mode.
	kt_tap_alt(&h)
	testing.expect(t, h.keytips.active)
	testing.expect_value(t, h.keytips.bar_focus, 0)
	testing.expect(t, menu_show_underlines(&h))

	// Right/Left move between top-level menus.
	kt_send_key(&h, sdl.K_RIGHT, {}, true)
	testing.expect_value(t, h.keytips.bar_focus, 1)
	kt_send_key(&h, sdl.K_LEFT, {}, true)
	testing.expect_value(t, h.keytips.bar_focus, 0)

	// Down opens the focused menu and leaves KeyTip badge mode.
	kt_send_key(&h, sdl.K_DOWN, {}, true)
	testing.expect(t, !h.keytips.active)
	testing.expect(t, menu_is_open(&h.menu))
	testing.expect_value(t, h.menu.menu_index, 0)

	// Another Alt tap closes the open menu.
	kt_tap_alt(&h)
	testing.expect(t, !menu_is_open(&h.menu))
	testing.expect(t, !h.keytips.active)

	// Alt chord (Alt+Left) must NOT trigger hints on Alt release.
	kt_send_key(&h, sdl.K_LALT, sdl.KMOD_LALT, true)
	kt_send_key(&h, sdl.K_LEFT, sdl.KMOD_LALT, true)
	kt_send_key(&h, sdl.K_LEFT, sdl.KMOD_LALT, false)
	kt_send_key(&h, sdl.K_LALT, {}, false)
	testing.expect(t, !h.keytips.active)

	// KeyTip sequence narrowing, Backspace step-back, and Escape exit.
	kt_tap_alt(&h)
	testing.expect(t, h.keytips.active)
	kt_send_key(&h, sdl.K_H, {}, true)
	testing.expect(t, h.keytips.active)
	testing.expect_value(t, string(h.keytips.prefix[:h.keytips.prefix_len]), "h")
	// Disabled button 'HD' must not invoke.
	kt_send_key(&h, sdl.K_D, {}, true)
	testing.expect(t, h.keytips.active)
	testing.expect_value(t, len(a.invoked_ids), 0)
	// Backspace steps back to root prefix.
	kt_send_key(&h, sdl.K_BACKSPACE, {}, true)
	testing.expect(t, h.keytips.active)
	testing.expect_value(t, h.keytips.prefix_len, 0)
	// Escape exits KeyTip mode.
	kt_send_key(&h, sdl.K_ESCAPE, {}, true)
	testing.expect(t, !h.keytips.active)

	// Full KeyTip sequence to element (Alt, H, B -> Bold).
	kt_tap_alt(&h)
	kt_send_key(&h, sdl.K_H, {}, true)
	kt_send_key(&h, sdl.K_B, {}, true)
	testing.expect(t, !h.keytips.active)
	testing.expect_value(t, len(a.invoked_ids), 1)
	testing.expect_value(t, a.invoked_ids[0], KT_BTN_BOLD)
	testing.expect_value(t, a.last_origin, Action_Origin.Local)

	// Full KeyTip sequence to Named_Action (Alt, B, F, 2 -> format.underline).
	kt_tap_alt(&h)
	kt_send_key(&h, sdl.K_B, {}, true)
	kt_send_key(&h, sdl.K_F, {}, true)
	kt_send_key(&h, sdl.K_2, {}, true)
	testing.expect(t, !h.keytips.active)
	testing.expect_value(t, len(a.invoked_actions), 1)
	testing.expect_value(t, a.invoked_actions[0], "format.underline")
	testing.expect_value(t, a.last_origin, Action_Origin.Local)
}

@(test)
test_keytips_input_precedence_editable_ime_dialog :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: KT_App
	h: Host
	ok := kt_setup(t, &h, &a)
	if !ok { return }
	defer kt_destroy(&h, &a)
	defer free_all(context.temp_allocator)

	// 1. Focused editable field: Alt-tap does not hijack text editing.
	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, KT_FIELD, h.app.editable_text_targets))
	kt_tap_alt(&h)
	testing.expect(t, !h.keytips.active, "Alt-tap must not activate hints over a focused editable field")

	// 2. Active IME composition: neither Alt-tap nor Alt+F activates menus/hints.
	h.text_edit.session.composing = true
	kt_tap_alt(&h)
	testing.expect(t, !h.keytips.active)
	kt_send_key(&h, sdl.K_F, sdl.KMOD_LALT, true)
	testing.expect(t, !menu_is_open(&h.menu))
	h.text_edit.session.composing = false
	_ = text_edit_blur(&h.text_edit, nil)

	// 3. Pending dialog: neither Alt-tap nor Alt+F activates menus/hints.
	h.file_dialog.pending = true
	kt_tap_alt(&h)
	testing.expect(t, !h.keytips.active)
	kt_send_key(&h, sdl.K_F, sdl.KMOD_LALT, true)
	testing.expect(t, !menu_is_open(&h.menu))
	h.file_dialog.pending = false
}

@(test)
test_macos_option_preserved_and_ctrl_f2_menu_focus :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: KT_App
	h: Host
	ok := kt_setup(t, &h, &a)
	if !ok { return }
	defer kt_destroy(&h, &a)
	defer free_all(context.temp_allocator)

	h.keytips.platform_override = .MacOS

	// Option (Alt) tap does NOT enter hints on macOS.
	kt_tap_alt(&h)
	testing.expect(t, !h.keytips.active)

	// Option+F does NOT open &File on macOS.
	ev: sdl.Event
	ev.type = .KEY_DOWN
	ev.key.key = sdl.K_F
	ev.key.mod = sdl.KMOD_LALT
	ev.key.down = true
	consumed, _ := menu_handle_key_event(&h, &ev)
	testing.expect(t, !consumed)
	testing.expect(t, !menu_is_open(&h.menu))

	// Ctrl+F2 toggles menu-bar focus + KeyTips on macOS.
	kt_send_key(&h, sdl.K_F2, sdl.KMOD_LCTRL, true)
	testing.expect(t, h.keytips.active)
	testing.expect_value(t, h.keytips.bar_focus, 0)

	// Right -> Enter opens &Edit menu; Ctrl+F2 again closes it.
	kt_send_key(&h, sdl.K_RIGHT, {}, true)
	kt_send_key(&h, sdl.K_RETURN, {}, true)
	testing.expect(t, menu_is_open(&h.menu))
	testing.expect_value(t, h.menu.menu_index, 1)
	kt_send_key(&h, sdl.K_F2, sdl.KMOD_LCTRL, true)
	testing.expect(t, !menu_is_open(&h.menu))
	testing.expect(t, !h.keytips.active)
}

@(test)
test_driver_hints_semantics_and_utf8_no_marker_leak :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: KT_App
	h: Host
	ok := kt_setup(t, &h, &a)
	if !ok { return }
	defer kt_destroy(&h, &a)
	defer free_all(context.temp_allocator)

	// Put a >300-byte UTF-8 label with '&' and '&&' into a menu item to verify
	// driver inspect strips marker '&', preserves full UTF-8, and reports access_key.
	lb: strings.Builder
	strings.builder_init(&lb)
	defer strings.builder_destroy(&lb)
	for _ in 0 ..< 11 {
		strings.write_string(&lb, "Fichier — résumé 日本語 — ")
	}
	strings.write_string(&lb, "A && B &Quitter")
	a.file_items[0].text = strings.to_string(lb)
	testing.expect(t, host_rebuild_frame(&h))

	// 1. Driver inspect: clean display labels (no marker '&') + access_key field.
	df := host_driver_frame(&h)
	insp, _ := driver.dispatch(df^, nil, nil, `{"op":"inspect"}`)
	defer delete(insp)
	testing.expect(t, strings.contains(insp, `"text":"File"`), insp)
	testing.expect(t, !strings.contains(insp, `"text":"&File"`), insp)
	testing.expect(t, strings.contains(insp, `"text":"Save As"`), insp)
	testing.expect(t, strings.contains(insp, `"text":"Cut & Paste"`), insp)
	testing.expect(t, strings.contains(insp, `"access_key":"f"`), insp)
	testing.expect(t, strings.contains(insp, `"access_key":"a"`), insp)
	testing.expect(t, strings.contains(insp, `"access_key":"q"`), insp)
	testing.expect(t, strings.contains(insp, `A & B Quitter`), insp)
	parsed_insp, jerr := json.parse_string(insp)
	testing.expect(t, jerr == .None)
	defer json.destroy_value(parsed_insp)

	// 2. Driver hints op: inactive initially -> open -> narrow -> step back -> invoke.
	call_op :: proc(h: ^Host, op: driver.Host_Op_Proc, line: string) -> (reply: string, applied: bool) {
		req, rok := driver.parse_request(line)
		if !rok { return "", false }
		defer driver.request_destroy(&req)
		return op(h, host_driver_frame(h)^, req)
	}

	r0, _ := call_op(&h, host_hints_op, `{"op":"hints"}`)
	defer delete(r0)
	testing.expect(t, strings.contains(r0, `"active":false`) && strings.contains(r0, `"hints":[]`), r0)

	r_open, _ := call_op(&h, host_hint_type_op, `{"op":"hint-type","open":true}`)
	defer delete(r_open)
	testing.expect(t, strings.contains(r_open, `"ok":true`) && strings.contains(r_open, `"active":true`), r_open)

	r_list, _ := call_op(&h, host_hints_op, `{"op":"hints"}`)
	defer delete(r_list)
	testing.expect(t, strings.contains(r_list, `"kind":"menu"`) && strings.contains(r_list, `"keys":"F"`), r_list)
	testing.expect(t, strings.contains(r_list, `"kind":"keytip"`) && strings.contains(r_list, `"keys":"HB"`), r_list)
	testing.expect(t, !strings.contains(r_list, `"keys":"HD"`), "disabled KeyTip must not be listed")

	// Type prefix 'H' -> badges narrow to 'B' and 'I'.
	r_h, _ := call_op(&h, host_hint_type_op, `{"op":"hint-type","keys":"H"}`)
	defer delete(r_h)
	testing.expect(t, strings.contains(r_h, `"prefix":"H"`) && strings.contains(r_h, `"invoked":false`), r_h)

	r_narrow, _ := call_op(&h, host_hints_op, `{"op":"hints"}`)
	defer delete(r_narrow)
	testing.expect(t, strings.contains(r_narrow, `"remaining":"B"`) && strings.contains(r_narrow, `"remaining":"I"`), r_narrow)
	testing.expect(t, !strings.contains(r_narrow, `"keys":"BF2"`), r_narrow)

	// Step back -> root prefix.
	r_back, _ := call_op(&h, host_hint_type_op, `{"op":"hint-type","step":"back"}`)
	defer delete(r_back)
	testing.expect(t, strings.contains(r_back, `"active":true`) && strings.contains(r_back, `"prefix":""`), r_back)

	// Type full sequence 'BF2' -> invokes Named_Action with .Driver origin.
	r_inv, applied := call_op(&h, host_hint_type_op, `{"op":"hint-type","keys":"BF2"}`)
	defer delete(r_inv)
	testing.expect(t, applied)
	testing.expect(t, strings.contains(r_inv, `"invoked":true`) && strings.contains(r_inv, `"action":"format.underline"`), r_inv)
	testing.expect_value(t, len(a.invoked_actions), 1)
	testing.expect_value(t, a.invoked_actions[0], "format.underline")
	testing.expect_value(t, a.last_origin, Action_Origin.Driver)

	// Blocked when dialog is open.
	h.file_dialog.pending = true
	r_blk, _ := call_op(&h, host_hint_type_op, `{"op":"hint-type","open":true}`)
	defer delete(r_blk)
	testing.expect(t, strings.contains(r_blk, `"error":"Hints_Blocked"`), r_blk)
	h.file_dialog.pending = false
}

@(test)
test_keytips_and_underlines_render_pixels :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	surface := sdl.CreateSurface(520, 240, .RGBA8888)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	renderer := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, renderer != nil) { return }
	defer sdl.DestroyRenderer(renderer)

	a: KT_App
	h: Host
	ok := kt_setup(t, &h, &a, renderer)
	if !ok { return }
	defer kt_destroy(&h, &a)
	defer free_all(context.temp_allocator)

	// Draw idle frame (no underlines, no KeyTip badges).
	host_draw(&h)
	testing.expect(t, sdl.FlushRenderer(renderer))
	idle_bytes := make([]u8, int(surface.h * surface.pitch))
	defer delete(idle_bytes)
	copy(idle_bytes, ([^]u8)(surface.pixels)[:len(idle_bytes)])

	// Alt-tap: underlines + focused menu bar title + KeyTip badges must paint.
	kt_tap_alt(&h)
	host_draw(&h)
	testing.expect(t, sdl.FlushRenderer(renderer))
	diff_count := 0
	live_pixels := ([^]u8)(surface.pixels)[:len(idle_bytes)]
	for i in 0 ..< len(idle_bytes) {
		if live_pixels[i] != idle_bytes[i] {
			diff_count += 1
		}
	}
	testing.expect(t, diff_count > 100, "Alt-tap must paint visible underlines and KeyTip badges")
}

@(test)
test_driver_hint_type_atomic_no_side_effects_on_malformed_or_overlong :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: KT_App
	h: Host
	ok := kt_setup(t, &h, &a)
	if !ok { return }
	defer kt_destroy(&h, &a)
	defer free_all(context.temp_allocator)

	call_op :: proc(h: ^Host, line: string) -> (reply: string, applied: bool) {
		req, rok := driver.parse_request(line)
		if !rok { return "", false }
		defer driver.request_destroy(&req)
		return host_hint_type_op(h, host_driver_frame(h)^, req)
	}

	// 1. Invalid byte after a complete KeyTip sequence: zero side effects, hints stay closed.
	r1, app1 := call_op(&h, `{"op":"hint-type","open":true,"keys":"HB!"}`)
	defer delete(r1)
	testing.expect(t, !app1)
	testing.expect(t, strings.contains(r1, `"error":"Malformed_Request"`), r1)
	testing.expect_value(t, len(a.invoked_ids), 0)
	testing.expect(t, !h.keytips.active)

	// 2. Extra key after a complete element KeyTip sequence: zero side effects.
	r2, app2 := call_op(&h, `{"op":"hint-type","open":true,"keys":"HBX"}`)
	defer delete(r2)
	testing.expect(t, !app2)
	testing.expect(t, strings.contains(r2, `"error":"Hint_Extra_Keys"`), r2)
	testing.expect_value(t, len(a.invoked_ids), 0)
	testing.expect(t, !h.keytips.active)

	// 3. Extra key after a complete Named_Action KeyTip sequence: zero side effects.
	r3, app3 := call_op(&h, `{"op":"hint-type","open":true,"keys":"BF29"}`)
	defer delete(r3)
	testing.expect(t, !app3)
	testing.expect(t, strings.contains(r3, `"error":"Hint_Extra_Keys"`), r3)
	testing.expect_value(t, len(a.invoked_actions), 0)
	testing.expect(t, !h.keytips.active)

	// 4. Extra key after a menu + item mnemonic sequence ("FAX"): zero side effects.
	r4, app4 := call_op(&h, `{"op":"hint-type","open":true,"keys":"FAX"}`)
	defer delete(r4)
	testing.expect(t, !app4)
	testing.expect(t, strings.contains(r4, `"error":"Hint_Extra_Keys"`), r4)
	testing.expect_value(t, len(a.invoked_ids), 0)
	testing.expect(t, !menu_is_open(&h.menu))
	testing.expect(t, !h.keytips.active)

	// 5. Unmatched second key ("HZ"): zero side effects, prefix unchanged.
	r5, app5 := call_op(&h, `{"op":"hint-type","open":true,"keys":"HZ"}`)
	defer delete(r5)
	testing.expect(t, !app5)
	testing.expect(t, strings.contains(r5, `"error":"Hint_Not_Found"`), r5)
	testing.expect_value(t, len(a.invoked_ids), 0)
	testing.expect(t, !h.keytips.active)
	testing.expect_value(t, h.keytips.prefix_len, 0)

	// 6. Clean retry with valid sequence "HB" applies exactly once.
	r6, app6 := call_op(&h, `{"op":"hint-type","open":true,"keys":"HB"}`)
	defer delete(r6)
	testing.expect(t, app6)
	testing.expect(t, strings.contains(r6, `"ok":true`) && strings.contains(r6, `"invoked":true`), r6)
	testing.expect_value(t, len(a.invoked_ids), 1)
	testing.expect_value(t, a.invoked_ids[0], KT_BTN_BOLD)
}

@(test)
test_keytips_undeclared_action_modal_and_post_enter_focus_change :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: KT_App
	h: Host
	ok := kt_setup(t, &h, &a)
	if !ok { return }
	defer kt_destroy(&h, &a)
	defer free_all(context.temp_allocator)

	call_op :: proc(h: ^Host, op: driver.Host_Op_Proc, line: string) -> (reply: string, applied: bool) {
		req, rok := driver.parse_request(line)
		if !rok { return "", false }
		defer driver.request_destroy(&req)
		return op(h, host_driver_frame(h)^, req)
	}

	// 1. Undeclared Named_Action must neither be listed nor invoked via keyboard or driver.
	a.key_tips[0] = {keys = "Z", action = "undeclared.review"}
	kt_tap_alt(&h)
	r_list, _ := call_op(&h, host_hints_op, `{"op":"hints"}`)
	defer delete(r_list)
	testing.expect(t, !strings.contains(r_list, `"undeclared.review"`), r_list)
	kt_send_key(&h, sdl.K_Z, {}, true)
	testing.expect_value(t, len(a.invoked_actions), 0)
	r_drv_undec, app_undec := call_op(&h, host_hint_type_op, `{"op":"hint-type","keys":"Z"}`)
	defer delete(r_drv_undec)
	testing.expect(t, !app_undec)
	testing.expect(t, strings.contains(r_drv_undec, `"error":"Hint_Not_Found"`), r_drv_undec)
	testing.expect_value(t, len(a.invoked_actions), 0)
	_ = keytips_leave(&h)

	// 2. Named_Action whose only mapped control is disabled must not be available.
	a.action_controls[0] = {id = KT_BTN_DISABLED, action = "format.underline"}
	a.key_tips[0] = {keys = "Z", action = "format.underline"}
	kt_tap_alt(&h)
	kt_send_key(&h, sdl.K_Z, {}, true)
	testing.expect_value(t, len(a.invoked_actions), 0)
	r_drv_dis, app_dis := call_op(&h, host_hint_type_op, `{"op":"hint-type","keys":"Z"}`)
	defer delete(r_drv_dis)
	testing.expect(t, !app_dis)
	testing.expect_value(t, len(a.invoked_actions), 0)
	_ = keytips_leave(&h)
	a.action_controls[0] = {id = KT_BTN_UNDERLINE, action = "format.underline"}

	// 3. Resolved .Modal focus scope (without a file dialog) blocks hints via keyboard and driver.
	members := [1]dagda.Object_Id{KT_BTN_ITALIC}
	scopes := [1]dagda.Focus_Scope{{id = 501, role = "app.dialog", kind = .Modal, members = members[:]}}
	h.frame.focus_scopes = scopes[:]
	a.key_tips[0] = {keys = "Z", id = KT_BTN_BOLD}
	kt_tap_alt(&h)
	testing.expect(t, !h.keytips.active, "Alt-tap must be blocked during a modal scope")
	kt_send_key(&h, sdl.K_Z, {}, true)
	testing.expect_value(t, len(a.invoked_ids), 0)
	r_modal, app_modal := call_op(&h, host_hint_type_op, `{"op":"hint-type","open":true,"keys":"Z"}`)
	defer delete(r_modal)
	testing.expect(t, !app_modal)
	testing.expect(t, strings.contains(r_modal, `"error":"Hints_Blocked"`), r_modal)
	testing.expect_value(t, len(a.invoked_ids), 0)
	h.frame.focus_scopes = nil

	// 4. Focus/modal change AFTER entering hint mode cannot bypass checks.
	kt_tap_alt(&h)
	testing.expect(t, h.keytips.active)
	// Focus moves into editable field while hints were already active.
	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, KT_FIELD, h.app.editable_text_targets))
	kt_send_key(&h, sdl.K_Z, {}, true)
	testing.expect(t, !h.keytips.active, "focus moving to editable field must exit hint mode")
	testing.expect_value(t, len(a.invoked_ids), 0)
	_ = text_edit_blur(&h.text_edit, nil)

	// Modal opens after entering hint mode: driver hint-type must block and leave hint mode.
	kt_tap_alt(&h)
	testing.expect(t, h.keytips.active)
	h.frame.focus_scopes = scopes[:]
	r_post_modal, app_post_modal := call_op(&h, host_hint_type_op, `{"op":"hint-type","keys":"Z"}`)
	defer delete(r_post_modal)
	testing.expect(t, !app_post_modal)
	testing.expect(t, strings.contains(r_post_modal, `"error":"Hints_Blocked"`), r_post_modal)
	testing.expect(t, !h.keytips.active)
	testing.expect_value(t, len(a.invoked_ids), 0)
	h.frame.focus_scopes = nil
}
