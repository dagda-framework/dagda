#+test
package sdlhost

import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

// App.context_menu_target (#265): Shift+F10 and the Menu key open the
// context menu of an element the app selected, such as a picture on a
// canvas, when keyboard focus has no context menu of its own.

@(private = "file") CANVAS_ID :: dagda.Object_Id(1)
@(private = "file") PICTURE_ID :: dagda.Object_Id(30)
@(private = "file") TEXTBOX_ID :: dagda.Object_Id(31)
@(private = "file") FIELD_ID :: dagda.Object_Id(40)
@(private = "file") OWN_MENU_BTN_ID :: dagda.Object_Id(50)
@(private = "file") PLAIN_BTN_ID :: dagda.Object_Id(51)
@(private = "file") NO_MENU_ID :: dagda.Object_Id(32) // on the canvas, no Context_Menu

@(private = "file") PIC_CUT :: dagda.Object_Id(300)
@(private = "file") PIC_LOCKED :: dagda.Object_Id(301)
@(private = "file") PIC_ARRANGE :: dagda.Object_Id(302)
@(private = "file") PIC_FRONT :: dagda.Object_Id(303)
@(private = "file") PIC_BACK :: dagda.Object_Id(304)
@(private = "file") BOX_EDIT :: dagda.Object_Id(310)
@(private = "file") FIELD_CMD :: dagda.Object_Id(400)
@(private = "file") BTN_CMD :: dagda.Object_Id(500)

@(private = "file")
Target_App :: struct {
	elements:      [7]dagda.Canvas_Element,
	editable:      [1]dagda.Object_Id,
	field_text:    string,
	show_picture:  bool,
	// The app's own selection, and whether it names a keyboard menu target.
	selected:      dagda.Object_Id,
	has_selection: bool,
	opt_out:       bool,
	// What the host asked.
	asks:          int,
	asked_focus:   dagda.Object_Id,
	asked_has:     bool,
	activations:   int,
	last_id:       dagda.Object_Id,
	last_origin:   Action_Origin,
	pic_items:     [3]Menu_Item,
	arrange_items: [2]Menu_Item,
	box_items:     [1]Menu_Item,
	field_items:   [1]Menu_Item,
	btn_items:     [1]Menu_Item,
	contexts:      [4]Context_Menu,
	submenus:      [1]Submenu,
}

@(private = "file")
target_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	app := (^Target_App)(user_data)
	n := 0
	add :: proc(app: ^Target_App, n: ^int, el: dagda.Canvas_Element) {
		app.elements[n^] = el
		n^ += 1
	}
	// The canvas surface takes keyboard focus; the objects drawn on it do not.
	add(app, &n, {info = {id = CANVAS_ID, role = "deck.canvas"}, kind = .Button, text = "", bounds = {x = 0, y = 40, width = 480, height = 260}})
	if app.show_picture {
		add(app, &n, {info = {id = PICTURE_ID, role = "deck.picture"}, kind = .Label, text = "Picture", bounds = {x = 220, y = 90, width = 160, height = 100}})
	}
	add(app, &n, {info = {id = TEXTBOX_ID, role = "deck.textbox"}, kind = .Label, text = "Text box", bounds = {x = 20, y = 90, width = 160, height = 60}})
	add(app, &n, {info = {id = NO_MENU_ID, role = "deck.shape"}, kind = .Label, text = "Shape", bounds = {x = 20, y = 200, width = 80, height = 40}})
	add(app, &n, {info = {id = FIELD_ID, role = "deck.notes"}, kind = .Label, text = app.field_text, bounds = {x = 200, y = 4, width = 120, height = 32}})
	add(app, &n, {info = {id = OWN_MENU_BTN_ID, role = "deck.bold"}, kind = .Button, text = "B", bounds = {x = 4, y = 4, width = 40, height = 32}})
	add(app, &n, {info = {id = PLAIN_BTN_ID, role = "deck.italic"}, kind = .Button, text = "I", bounds = {x = 50, y = 4, width = 40, height = 32}})
	return {size = {width = 480, height = 300}, elements = app.elements[:n]}
}

@(private = "file")
target_proc :: proc(user_data: rawptr, focused_id: dagda.Object_Id, has_focus: bool) -> (dagda.Object_Id, bool) {
	app := (^Target_App)(user_data)
	app.asks += 1
	app.asked_focus, app.asked_has = focused_id, has_focus
	if app.opt_out || !app.has_selection {
		return 0, false
	}
	return app.selected, true
}

@(private = "file")
target_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	app := (^Target_App)(user_data)
	if action != .Activate {
		return false
	}
	app.activations += 1
	app.last_id = id
	app.last_origin = current_action_origin()
	return true
}

@(private = "file")
target_setup :: proc(t: ^testing.T, h: ^Host, state: ^Target_App) -> (ok: bool) {
	state.field_text = "notes"
	state.show_picture = true
	state.editable = {FIELD_ID}
	state.pic_items = {
		{info = {id = PIC_CUT, role = "picture.cut"}, text = "Cut", enabled = true},
		{info = {id = PIC_LOCKED, role = "picture.lock"}, text = "Lock", enabled = false},
		{info = {id = PIC_ARRANGE, role = "picture.arrange"}, text = "Arrange", enabled = true},
	}
	state.arrange_items = {
		{info = {id = PIC_FRONT, role = "picture.front"}, text = "Bring to Front", enabled = true},
		{info = {id = PIC_BACK, role = "picture.back"}, text = "Send to Back", enabled = true},
	}
	state.box_items = {{info = {id = BOX_EDIT, role = "textbox.edit"}, text = "Edit Text", enabled = true}}
	state.field_items = {{info = {id = FIELD_CMD, role = "notes.clear"}, text = "Clear Notes", enabled = true}}
	state.btn_items = {{info = {id = BTN_CMD, role = "bold.reset"}, text = "Reset Bold", enabled = true}}
	state.contexts = {
		{target_id = PICTURE_ID, items = state.pic_items[:]},
		{target_id = TEXTBOX_ID, items = state.box_items[:]},
		{target_id = FIELD_ID, items = state.field_items[:]},
		{target_id = OWN_MENU_BTN_ID, items = state.btn_items[:]},
	}
	state.submenus = {{item_id = PIC_ARRANGE, items = state.arrange_items[:]}}
	h.app = App{
		title                 = "Context menu target test",
		width                 = 480,
		height                = 300,
		user_data             = state,
		canvas                = target_canvas,
		handle                = target_handle,
		text_edit             = {enabled = true},
		editable_text_targets = state.editable[:],
		context_menus         = state.contexts[:],
		submenus              = state.submenus[:],
		context_menu_target   = target_proc,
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
target_teardown :: proc(h: ^Host) {
	// The host's own cleanup frees every per-window table (frames, text
	// session, menu and driver tables, indexes). Like run, it leaves the
	// font to the caller.
	host_destroy_window_resources(h)
	font_destroy(&h.font)
}

@(private = "file")
key_ev :: proc(key: sdl.Keycode, mod: sdl.Keymod = {}) -> sdl.Event {
	ev: sdl.Event
	ev.type = .KEY_DOWN
	ev.key.key = key
	ev.key.mod = mod
	ev.key.down = true
	return ev
}

@(private = "file")
press :: proc(h: ^Host, key: sdl.Keycode, mod: sdl.Keymod = {}) {
	ev := key_ev(key, mod)
	_, _, _ = host_dispatch_key_event(h, &ev)
}

@(private = "file")
focus_canvas :: proc(t: ^testing.T, h: ^Host) {
	_ = host_set_keyboard_focus(h, CANVAS_ID)
	id, ok := host_focused_id(h)
	testing.expect(t, ok && id == CANVAS_ID, "the canvas surface takes keyboard focus")
}

@(test)
test_context_menu_target_opens_selected_object :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	state: Target_App
	h: Host
	ok := target_setup(t, &h, &state)
	if !ok { return }
	defer target_teardown(&h)

	state.selected, state.has_selection = PICTURE_ID, true
	focus_canvas(t, &h)

	// Shift+F10 asks the app (it is told the canvas has focus) and opens the
	// picture's menu at the picture's top-left corner, first enabled item
	// highlighted, as for any keyboard-opened context menu.
	press(&h, sdl.K_F10, sdl.KMOD_LSHIFT)
	testing.expect_value(t, state.asks, 1)
	testing.expect_value(t, state.asked_focus, CANVAS_ID)
	testing.expect(t, state.asked_has)
	testing.expect_value(t, h.menu.kind, Menu_Popup_Kind.Context)
	testing.expect_value(t, h.menu.context_id, PICTURE_ID)
	testing.expect_value(t, h.menu.anchor, dagda.Point{x = 220, y = 90})
	testing.expect_value(t, h.menu.highlighted_id, PIC_CUT)
	popup := menu_popup_rect(&h)
	testing.expect_value(t, popup.x, f32(220))
	testing.expect_value(t, popup.y, f32(90))

	// Drivers see the open popup: its items have real bounds.
	df := host_driver_frame(&h)
	cut, cut_ok := dagda.find(df^, PIC_CUT)
	testing.expect(t, cut_ok && cut.bounds.width > 0 && cut.bounds.y >= 90)

	// Escape closes it; focus stays on the canvas and the selection is the
	// app's, untouched. Nothing was activated.
	press(&h, sdl.K_ESCAPE)
	testing.expect_value(t, h.menu.kind, Menu_Popup_Kind.None)
	id, has := host_focused_id(&h)
	testing.expect(t, has && id == CANVAS_ID, "Escape returns to the focused canvas")
	testing.expect_value(t, state.selected, PICTURE_ID)
	testing.expect_value(t, state.activations, 0)

	// The Menu key does the same. Keyboard navigation skips the disabled
	// row, Right opens the Arrange submenu on its first item, Down moves in
	// it, and Enter runs the command once with local origin.
	press(&h, sdl.K_APPLICATION)
	testing.expect_value(t, h.menu.kind, Menu_Popup_Kind.Context)
	testing.expect_value(t, h.menu.context_id, PICTURE_ID)
	press(&h, sdl.K_DOWN)
	testing.expect_value(t, h.menu.highlighted_id, PIC_ARRANGE)
	press(&h, sdl.K_RIGHT)
	testing.expect_value(t, h.menu.depth, 1)
	press(&h, sdl.K_DOWN)
	press(&h, sdl.K_RETURN)
	testing.expect_value(t, state.activations, 1)
	testing.expect_value(t, state.last_id, PIC_BACK)
	testing.expect_value(t, state.last_origin, Action_Origin.Local)
	testing.expect_value(t, h.menu.kind, Menu_Popup_Kind.None)
	id, has = host_focused_id(&h)
	testing.expect(t, has && id == CANVAS_ID)

	// With nothing focused the app is still asked, and told so.
	_ = focus_clear(&h.focus)
	state.selected = TEXTBOX_ID
	press(&h, sdl.K_F10, sdl.KMOD_LSHIFT)
	testing.expect(t, !state.asked_has)
	testing.expect_value(t, h.menu.context_id, TEXTBOX_ID)
	testing.expect_value(t, h.menu.anchor, dagda.Point{x = 20, y = 90})
	press(&h, sdl.K_ESCAPE)
	_, has = host_focused_id(&h)
	testing.expect(t, !has, "opening and closing never gives focus to anything")
}

@(test)
test_context_menu_target_focus_keeps_its_own_menu :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	state: Target_App
	h: Host
	ok := target_setup(t, &h, &state)
	if !ok { return }
	defer target_teardown(&h)
	state.selected, state.has_selection = PICTURE_ID, true

	// A focused editable field with its own menu keeps it: the app is not
	// asked, and the text session and caret are untouched.
	testing.expect(t, host_set_keyboard_focus(&h, FIELD_ID))
	h.text_edit.session.caret = 2
	h.text_edit.session.anchor = 2
	press(&h, sdl.K_F10, sdl.KMOD_LSHIFT)
	testing.expect_value(t, h.menu.context_id, FIELD_ID)
	testing.expect_value(t, state.asks, 0)
	press(&h, sdl.K_ESCAPE)
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == FIELD_ID)
	testing.expect_value(t, h.text_edit.session.caret, 2)

	// During an IME composition neither key opens anything or asks the app.
	h.text_edit.session.composing = true
	for k in ([?]struct{ key: sdl.Keycode, mod: sdl.Keymod }{{sdl.K_F10, sdl.KMOD_LSHIFT}, {sdl.K_APPLICATION, {}}}) {
		ev := key_ev(k.key, k.mod)
		consumed, _ := menu_handle_key_event(&h, &ev)
		testing.expect(t, !consumed, "the keyboard menu yields to a composition")
	}
	testing.expect_value(t, h.menu.kind, Menu_Popup_Kind.None)
	testing.expect_value(t, state.asks, 0)
	testing.expect(t, h.text_edit.session.composing, "the composition survives")
	h.text_edit.session.composing = false

	// A focused control with its own menu keeps it too.
	testing.expect(t, host_set_keyboard_focus(&h, OWN_MENU_BTN_ID))
	press(&h, sdl.K_APPLICATION)
	testing.expect_value(t, h.menu.context_id, OWN_MENU_BTN_ID)
	testing.expect_value(t, state.asks, 0)
	press(&h, sdl.K_ESCAPE)

	// A focused control without one defers to the app, which is told which
	// control has focus and may decide.
	testing.expect(t, host_set_keyboard_focus(&h, PLAIN_BTN_ID))
	press(&h, sdl.K_F10, sdl.KMOD_LSHIFT)
	testing.expect_value(t, state.asks, 1)
	testing.expect_value(t, state.asked_focus, PLAIN_BTN_ID)
	testing.expect_value(t, h.menu.context_id, PICTURE_ID)
	press(&h, sdl.K_ESCAPE)
	id, has := host_focused_id(&h)
	testing.expect(t, has && id == PLAIN_BTN_ID)

	// Modified keys are not the menu keys.
	focus_canvas(t, &h)
	for k in ([?]struct{ key: sdl.Keycode, mod: sdl.Keymod }{{sdl.K_F10, sdl.KMOD_LSHIFT | sdl.KMOD_LCTRL}, {sdl.K_APPLICATION, sdl.KMOD_LALT}}) {
		press(&h, k.key, k.mod)
		testing.expect_value(t, h.menu.kind, Menu_Popup_Kind.None)
	}
}

@(test)
test_context_menu_target_missing_removed_and_opt_out :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	state: Target_App
	h: Host
	ok := target_setup(t, &h, &state)
	if !ok { return }
	defer target_teardown(&h)
	focus_canvas(t, &h)

	not_consumed :: proc(t: ^testing.T, h: ^Host, key: sdl.Keycode, mod: sdl.Keymod, what: string) {
		ev := key_ev(key, mod)
		consumed, _ := menu_handle_key_event(h, &ev)
		testing.expect(t, !consumed, what)
		testing.expect_value(t, h.menu.kind, Menu_Popup_Kind.None)
	}

	// No selection, or the app opts out: nothing opens and the key is free.
	not_consumed(t, &h, sdl.K_F10, sdl.KMOD_LSHIFT, "no selection")
	state.selected, state.has_selection = PICTURE_ID, true
	state.opt_out = true
	not_consumed(t, &h, sdl.K_F10, sdl.KMOD_LSHIFT, "app opts out")
	not_consumed(t, &h, sdl.K_APPLICATION, {}, "app opts out of the Menu key")
	state.opt_out = false

	// A target with no Context_Menu, or one absent from the frame.
	state.selected = NO_MENU_ID
	not_consumed(t, &h, sdl.K_F10, sdl.KMOD_LSHIFT, "target without a menu")
	state.selected = 999
	not_consumed(t, &h, sdl.K_F10, sdl.KMOD_LSHIFT, "unknown target")
	state.selected = PICTURE_ID
	state.show_picture = false
	testing.expect(t, host_rebuild_frame(&h))
	not_consumed(t, &h, sdl.K_F10, sdl.KMOD_LSHIFT, "target not in the frame")

	// Without the callback, the keys do what they did before.
	saved := h.app.context_menu_target
	h.app.context_menu_target = nil
	state.show_picture = true
	testing.expect(t, host_rebuild_frame(&h))
	asks := state.asks
	not_consumed(t, &h, sdl.K_F10, sdl.KMOD_LSHIFT, "no callback")
	testing.expect_value(t, state.asks, asks)
	h.app.context_menu_target = saved

	// An open menu closes when its target leaves the frame, and when its
	// binding goes; focus stays on the canvas.
	press(&h, sdl.K_F10, sdl.KMOD_LSHIFT)
	testing.expect_value(t, h.menu.context_id, PICTURE_ID)
	state.show_picture = false
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, h.menu.kind, Menu_Popup_Kind.None)
	state.show_picture = true
	testing.expect(t, host_rebuild_frame(&h))
	press(&h, sdl.K_APPLICATION)
	testing.expect_value(t, h.menu.context_id, PICTURE_ID)
	state.contexts[0].target_id = 998
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, h.menu.kind, Menu_Popup_Kind.None)
	id, has := host_focused_id(&h)
	testing.expect(t, has && id == CANVAS_ID)
	testing.expect_value(t, state.activations, 0)
}
