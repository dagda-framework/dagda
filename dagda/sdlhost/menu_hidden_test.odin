#+test
package sdlhost

import "core:sync"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// Canvas sheet color painted by host_draw for the fitted canvas.
@(private = "file")
SHEET_RGB :: [3]u8{26, 31, 42}

@(private = "file")
Hidden_Test_App :: struct {
	elements: [1]dagda.Canvas_Element,
	editable: [1]dagda.Object_Id,
	text:     string,
	file_it:  [2]Menu_Item,
	view_it:  [1]Menu_Item,
	menus:    [2]Menu,
	hidden:   bool,
	// Activations seen by the app, with the origin the host reported.
	exit_calls:  int,
	exit_origin: Action_Origin,
}

// hidden_test_handle is the app's command handler: Exit Present (102) shows
// the menu bar again and asks for a rebuild.
@(private = "file")
hidden_test_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	app := (^Hidden_Test_App)(user_data)
	if id == 102 && action == .Activate {
		app.exit_calls += 1
		app.exit_origin = current_action_origin()
		app.hidden = false
		return true
	}
	return false
}

@(private = "file")
hidden_test_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	app := (^Hidden_Test_App)(user_data)
	app.elements = {
		{info = {id = 10, role = "slide.title"}, kind = .Label, text = app.text, bounds = {x = 40, y = 120, width = 380, height = 56}},
	}
	return {size = {width = 480, height = 300}, elements = app.elements[:]}
}

@(private = "file")
hidden_test_setup :: proc(t: ^testing.T, h: ^Host, state: ^Hidden_Test_App, viewport: dagda.Size, renderer: ^sdl.Renderer) -> (ok: bool) {
	state.text = "abcd"
	state.editable = {10}
	state.file_it = {
		{info = {id = 100, role = "cmd.save"}, text = "Save", enabled = true},
		{info = {id = 101, role = "cmd.locked"}, text = "Locked", enabled = false},
	}
	state.view_it = {
		{info = {id = 102, role = "cmd.exit_present"}, text = "Exit Present", enabled = true},
	}
	state.menus = {
		{text = "File", items = state.file_it[:]},
		{text = "View", items = state.view_it[:]},
	}
	h.app = App{
		title                 = "Hidden Menu Test",
		width                 = i32(viewport.width),
		height                = i32(viewport.height),
		user_data             = state,
		canvas                = hidden_test_canvas,
		handle                = hidden_test_handle,
		text_edit             = {enabled = true},
		editable_text_targets = state.editable[:],
		menus                 = state.menus[:],
		menus_hidden          = &state.hidden,
	}
	h.viewport = viewport
	h.renderer = renderer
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
hidden_test_key :: proc(h: ^Host, key: sdl.Keycode, mod: sdl.Keymod = {}) {
	ev: sdl.Event
	ev.type = .KEY_DOWN
	ev.key.key = key
	ev.key.mod = mod
	ev.key.down = true
	_, _, _ = host_dispatch_key_event(h, &ev)
}

@(private = "file")
hidden_test_click :: proc(h: ^Host, p: dagda.Point) {
	down: sdl.Event
	down.type = .MOUSE_BUTTON_DOWN
	down.button.button = sdl.BUTTON_LEFT
	down.button.down = true
	down.button.x = p.x
	down.button.y = p.y
	_ = host_dispatch_mouse_event(h, &down)
	up := down
	up.type = .MOUSE_BUTTON_UP
	up.button.down = false
	_ = host_dispatch_mouse_event(h, &up)
}

@(private = "file")
hidden_test_px :: proc(surface: ^sdl.Surface, x, y: f32, scale: i32) -> [3]u8 {
	r, g, b, a: u8
	_ = sdl.ReadSurfacePixel(surface, i32(x * f32(scale)), i32(y * f32(scale)), &r, &g, &b, &a)
	return {r, g, b}
}

@(private = "file")
hidden_test_titles :: proc(h: ^Host) -> int {
	n := 0
	for el in host_driver_frame(h).elements {
		if el.info.role == "menu.title" {
			n += 1
		}
	}
	return n
}

@(test)
test_menus_hidden_two_scales :: proc(t: ^testing.T) {
	sync.mutex_lock(&sdl_test_mu)
	defer sync.mutex_unlock(&sdl_test_mu)

	viewport := dagda.Size{width = 480, height = 300}
	scales := [?]i32{1, 2}

	for scale in scales {
		surface := sdl.CreateSurface(i32(viewport.width) * scale, i32(viewport.height) * scale, .RGBA8888)
		if !testing.expect(t, surface != nil) { return }
		defer sdl.DestroySurface(surface)
		renderer := sdl.CreateSoftwareRenderer(surface)
		if !testing.expect(t, renderer != nil) { return }
		defer sdl.DestroyRenderer(renderer)

		state: Hidden_Test_App
		h: Host
		ok := hidden_test_setup(t, &h, &state, viewport, renderer)
		if !ok { return }
		defer {
			font_destroy_textures(&h.font)
			font_destroy(&h.font)
			text_edit_destroy(&h.text_edit)
			dagda.frame_destroy(&h.driver_frame)
			dagda.frame_destroy(&h.frame)
		}

		// Caret at ab|cd in the title.
		testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, 10, h.app.editable_text_targets))
		h.text_edit.session.anchor = 2
		h.text_edit.session.caret = 2

		bar_probe := dagda.Point{x = 400, y = 16}
		file_title := menu_bar_title_rect(&h, 0)
		file_center := dagda.Point{x = file_title.x + file_title.width * 0.5, y = file_title.y + file_title.height * 0.5}

		// 1. Visible: bar is painted and drivers see two titles.
		host_draw(&h)
		testing.expect(t, sdl.FlushRenderer(renderer))
		testing.expect_value(t, hidden_test_px(surface, bar_probe.x, bar_probe.y, scale), [3]u8{MENU_BAR_BG.r, MENU_BAR_BG.g, MENU_BAR_BG.b})
		testing.expect_value(t, hidden_test_titles(&h), 2)

		// 2. F10 opens File; hiding the bar on the next rebuild closes it
		//    without moving focus or the caret.
		hidden_test_key(&h, sdl.K_F10)
		testing.expect_value(t, h.menu.kind, Menu_Popup_Kind.Menu_Bar)
		state.hidden = true
		testing.expect(t, host_rebuild_frame(&h))
		testing.expect(t, !menu_is_open(&h.menu), "hiding the bar must close an open menu-bar popup")
		testing.expect(t, h.text_edit.focused && h.text_edit.active_id == 10, "focus must stay on the title")
		testing.expect_value(t, h.text_edit.session.caret, 2)
		testing.expect_value(t, h.text_edit.session.anchor, 2)

		// 3. Hidden: the bar strip shows the canvas sheet, not the bar.
		host_draw(&h)
		testing.expect(t, sdl.FlushRenderer(renderer))
		testing.expect_value(t, hidden_test_px(surface, bar_probe.x, bar_probe.y, scale), SHEET_RGB)
		testing.expect_value(t, hidden_test_px(surface, file_center.x + 20, file_center.y, scale), SHEET_RGB)

		// 4. Hidden: F10, Alt+F, Alt+V and a click where File was open nothing.
		hidden_test_key(&h, sdl.K_F10)
		testing.expect(t, !menu_is_open(&h.menu), "F10 must not open a hidden menu bar")
		hidden_test_key(&h, sdl.K_F, sdl.KMOD_LALT)
		hidden_test_key(&h, sdl.K_V, sdl.KMOD_LALT)
		testing.expect(t, !menu_is_open(&h.menu), "Alt+letter must not open a hidden menu bar")
		testing.expect(t, menu_hit_bar_title(&h, file_center) < 0)
		hidden_test_click(&h, file_center)
		testing.expect(t, !menu_is_open(&h.menu), "a click where a title was must not open a hidden menu")

		// 5. Hidden: drivers see no titles, but every item stays listed with
		//    zero bounds, and enabled items keep their Activate action.
		testing.expect_value(t, hidden_test_titles(&h), 0)
		save, save_found := dagda.find(host_driver_frame(&h)^, 100)
		exit_item, exit_found := dagda.find(host_driver_frame(&h)^, 102)
		locked, locked_found := dagda.find(host_driver_frame(&h)^, 101)
		testing.expect(t, save_found && exit_found && locked_found, "items must stay discoverable while hidden")
		testing.expect_value(t, save.bounds, dagda.Rect{})
		testing.expect(t, .Activate in exit_item.actions, "enabled items must stay invokable while hidden")
		testing.expect(t, .Activate not_in locked.actions)

		// 6. An agent ends Present by invoking the hidden Exit Present item
		//    through driver dispatch, the way the socket server does: dispatch
		//    with .Driver origin, then rebuild because it applied. The rebuild
		//    shows the bar and restores the titles without touching focus.
		// The step 4 click landed on empty canvas, which blurs the title as
		// usual; put the caret back at ab|cd so the invoke's effect on focus
		// and the caret is measured from a known state.
		testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, 10, h.app.editable_text_targets))
		h.text_edit.session.anchor = 2
		h.text_edit.session.caret = 2
		driver_action := Action_Dispatch{handler = h.app.handle, user_data = h.app.user_data, origin = .Driver}
		reply, applied := driver.dispatch(host_driver_frame(&h)^, action_dispatch_trampoline, &driver_action, `{"op":"invoke","id":102,"action":"activate"}`)
		defer delete(reply)
		testing.expect(t, applied, "invoking a hidden item must apply")
		testing.expect_value(t, reply, `{"ok":true,"id":102,"action":"activate"}`)
		testing.expect_value(t, state.exit_calls, 1)
		testing.expect_value(t, state.exit_origin, Action_Origin.Driver)
		testing.expect(t, !state.hidden, "the app's handler must have shown the bar")
		testing.expect_value(t, hidden_test_titles(&h), 0)
		testing.expect(t, host_rebuild_frame(&h))
		testing.expect_value(t, hidden_test_titles(&h), 2)
		testing.expect(t, !menu_is_open(&h.menu), "a driver activation must not open a menu")
		testing.expect(t, h.text_edit.focused && h.text_edit.active_id == 10, "a driver activation must not move focus")
		testing.expect_value(t, h.text_edit.session.caret, 2)
		testing.expect_value(t, h.text_edit.session.anchor, 2)
		host_draw(&h)
		testing.expect(t, sdl.FlushRenderer(renderer))
		testing.expect_value(t, hidden_test_px(surface, bar_probe.x, bar_probe.y, scale), [3]u8{MENU_BAR_BG.r, MENU_BAR_BG.g, MENU_BAR_BG.b})
		when ODIN_OS == .Darwin {
			// On macOS, Option (Alt) must not steal input to open menus;
			// Ctrl+F2 focuses the restored menu bar when not editing text.
			hidden_test_key(&h, sdl.K_V, sdl.KMOD_LALT)
			testing.expect(t, !menu_is_open(&h.menu), "Option+letter must not open a menu on macOS")
			_ = text_edit_blur(&h.text_edit, nil)
			hidden_test_key(&h, sdl.K_F2, sdl.KMOD_LCTRL)
			hidden_test_key(&h, sdl.K_RIGHT)
			hidden_test_key(&h, sdl.K_RETURN)
			testing.expect_value(t, h.menu.kind, Menu_Popup_Kind.Menu_Bar)
			testing.expect_value(t, h.menu.menu_index, 1)
		} else {
			hidden_test_key(&h, sdl.K_V, sdl.KMOD_LALT)
			testing.expect_value(t, h.menu.kind, Menu_Popup_Kind.Menu_Bar)
			testing.expect_value(t, h.menu.menu_index, 1)
		}
	}
}
