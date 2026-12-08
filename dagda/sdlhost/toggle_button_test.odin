#+test
package sdlhost

import "core:mem"
import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

@(private = "file")
TB_BOLD_ID  :: dagda.Object_Id(0)
@(private = "file")
TB_PLAIN_ID :: dagda.Object_Id(1)
@(private = "file")
TB_FIELD_ID :: dagda.Object_Id(2)

@(private = "file")
Toggle_Test_App :: struct {
	text:         string,
	bold_state:   Maybe(dagda.Toggle_State),
	activates:    int,
	last_id:      dagda.Object_Id,
	last_origin:  Action_Origin,
	editable_ids: [1]dagda.Object_Id,
	toggles:      [3]dagda.Toggle_Button,
	elements:     [3]dagda.Canvas_Element,
}

@(private = "file")
tb_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	a := (^Toggle_Test_App)(user_data)
	// Slot 0 is an unbound zeroed slot to prove it never shadows id=0 in slot 1.
	a.toggles = {
		{id = 0, state = nil},
		{id = TB_BOLD_ID, state = a.bold_state},
		{id = TB_FIELD_ID, state = .On}, // non-button must be ignored
	}
	a.elements = {
		{info = {id = TB_BOLD_ID, role = "fmt.bold"}, kind = .Button, text = "B", bounds = {x = 20, y = 20, width = 80, height = 40}},
		{info = {id = TB_PLAIN_ID, role = "btn.plain"}, kind = .Button, text = "OK", bounds = {x = 120, y = 20, width = 80, height = 40}},
		{info = {id = TB_FIELD_ID, role = "doc.body"}, kind = .Label, text = a.text, bounds = {x = 20, y = 80, width = 200, height = 48}},
	}
	return {size = {width = 240, height = 160}, elements = a.elements[:]}
}

@(private = "file")
tb_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	a := (^Toggle_Test_App)(user_data)
	if action != .Activate { return false }
	a.activates += 1
	a.last_id = id
	a.last_origin = current_action_origin()
	if id == TB_BOLD_ID {
		if st, ok := a.bold_state.?; ok {
			a.bold_state = st == .On ? dagda.Toggle_State.Off : dagda.Toggle_State.On
		}
		return true
	}
	return id == TB_PLAIN_ID
}

@(private = "file")
tb_keep_focus :: proc(user_data: rawptr, hit: Hover_Event) -> bool {
	_ = user_data
	return hit.has_target && hit.target_id == TB_BOLD_ID
}

@(test)
test_toggle_button_resolution_and_state_only_rebuild :: proc(t: ^testing.T) {
	a := Toggle_Test_App{
		text         = "abcd",
		bold_state   = .Off,
		editable_ids = {TB_FIELD_ID},
	}
	h := Host{
		app = App{
			title                 = "Toggle Test",
			width                 = 240,
			height                = 160,
			user_data             = &a,
			canvas                = tb_canvas,
			handle                = tb_handle,
			text_edit             = {enabled = true},
			editable_text_targets = a.editable_ids[:],
			toggle_buttons        = a.toggles[:],
		},
		viewport = {width = 240, height = 160},
	}
	defer {
		delete(h.toggle_buttons)
		delete(h.label_styles)
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}

	// State-only rebuilds transition Off -> Mixed -> On -> nil with zero activations.
	for want in ([?]Maybe(dagda.Toggle_State){.Off, .Mixed, .On, nil}) {
		a.bold_state = want
		testing.expect(t, host_rebuild_frame(&h))
		testing.expect_value(t, a.activates, 0)

		st, ok := dagda.toggle_state_of(h.frame, TB_BOLD_ID)
		if w, has := want.?; has {
			testing.expect(t, ok)
			testing.expect_value(t, st, w)
			// driver_frame carries the same resolved state.
			dst, dok := dagda.toggle_state_of(host_driver_frame(&h)^, TB_BOLD_ID)
			testing.expect(t, dok)
			testing.expect_value(t, dst, w)
		} else {
			testing.expect(t, !ok)
		}
		// Ordinary button and non-button never resolve as toggle buttons.
		_, plain_ok := dagda.toggle_state_of(h.frame, TB_PLAIN_ID)
		_, field_ok := dagda.toggle_state_of(h.frame, TB_FIELD_ID)
		testing.expect(t, !plain_ok)
		testing.expect(t, !field_ok)
	}
}

@(test)
test_toggle_button_pixels_distinguish_states_and_transient_press :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	surface := sdl.CreateSurface(240, 160, .RGBA32)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	r := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, r != nil) { return }
	defer sdl.DestroyRenderer(r)

	a := Toggle_Test_App{
		text         = "abcd",
		bold_state   = .Off,
		editable_ids = {TB_FIELD_ID},
	}
	h := Host{
		renderer = r,
		app = App{
			title                 = "Toggle Pixels",
			width                 = 240,
			height                = 160,
			user_data             = &a,
			canvas                = tb_canvas,
			handle                = tb_handle,
			toggle_buttons        = a.toggles[:],
		},
		viewport = {width = 240, height = 160},
	}
	defer {
		delete(h.toggle_buttons)
		delete(h.label_styles)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}

	pixel :: proc(surface: ^sdl.Surface, x, y: i32) -> sdl.Color {
		c: sdl.Color
		_ = sdl.ReadSurfacePixel(surface, x, y, &c.r, &c.g, &c.b, &c.a)
		return c
	}

	// Bold button is at x=20..100, y=20..60.
	// Sample interior (x=30, y=30), bottom bar left edge (x=24, y=56), bottom bar center (x=60, y=56).
	// Ordinary button is at x=120..200, y=20..60; sample interior (x=130, y=30).
	a.bold_state = .Off
	testing.expect(t, host_rebuild_frame(&h))
	host_draw(&h)
	sdl.FlushRenderer(r)
	ordinary_fill := pixel(surface, 130, 30)
	off_fill := pixel(surface, 30, 30)
	off_bar_left := pixel(surface, 24, 56)
	off_bar_mid := pixel(surface, 60, 56)
	// An ordinary (unstyled) button paints the platform default (#171).
	pd_fill := platform_defaults(host_platform_kind(), false).button_fill
	testing.expect_value(t, ordinary_fill, sdl.Color{pd_fill.r, pd_fill.g, pd_fill.b, pd_fill.a})
	testing.expect_value(t, off_fill, sdl.Color{42, 49, 64, 255})
	testing.expect_value(t, off_bar_left, off_fill)
	testing.expect_value(t, off_bar_mid, off_fill)

	// Transient mouse press on .Off changes fill while keeping state .Off in frame.
	h.has_pressed = true
	h.pressed_id = TB_BOLD_ID
	host_draw(&h)
	sdl.FlushRenderer(r)
	off_pressed := pixel(surface, 30, 30)
	testing.expect(t, off_pressed != off_fill)
	st_while_pressed, ok_p := dagda.toggle_state_of(h.frame, TB_BOLD_ID)
	testing.expect(t, ok_p && st_while_pressed == .Off)
	h.has_pressed = false

	// .On: distinct fill + full-width bottom indicator bar (both left and center lit).
	a.bold_state = .On
	testing.expect(t, host_rebuild_frame(&h))
	host_draw(&h)
	sdl.FlushRenderer(r)
	on_fill := pixel(surface, 30, 30)
	on_bar_left := pixel(surface, 24, 56)
	on_bar_mid := pixel(surface, 60, 56)
	testing.expect(t, on_fill != off_fill && on_fill != ordinary_fill && on_fill != off_pressed)
	testing.expect_value(t, on_bar_left, sdl.Color{146, 224, 255, 255})
	testing.expect_value(t, on_bar_mid, sdl.Color{146, 224, 255, 255})

	// .Mixed: distinct fill + centered half-width dash (center lit, left edge is fill).
	a.bold_state = .Mixed
	testing.expect(t, host_rebuild_frame(&h))
	host_draw(&h)
	sdl.FlushRenderer(r)
	mixed_fill := pixel(surface, 30, 30)
	mixed_bar_left := pixel(surface, 24, 56)
	mixed_bar_mid := pixel(surface, 60, 56)
	testing.expect(t, mixed_fill != off_fill && mixed_fill != on_fill && mixed_fill != ordinary_fill)
	testing.expect_value(t, mixed_bar_left, mixed_fill)
	testing.expect_value(t, mixed_bar_mid, sdl.Color{222, 200, 255, 255})
}

@(test)
test_toggle_button_activations_origins_and_selection_retention :: proc(t: ^testing.T) {
	a := Toggle_Test_App{
		text         = "abcd",
		bold_state   = .Mixed,
		editable_ids = {TB_FIELD_ID},
	}
	h := Host{
		app = App{
			title                    = "Toggle Activations",
			width                    = 240,
			height                   = 160,
			user_data                = &a,
			canvas                   = tb_canvas,
			handle                   = tb_handle,
			text_edit                = {enabled = true},
			editable_text_targets    = a.editable_ids[:],
			toggle_buttons           = a.toggles[:],
			keep_text_focus_on_press = tb_keep_focus,
		},
		viewport = {width = 240, height = 160},
	}
	defer {
		delete(h.toggle_buttons)
		delete(h.label_styles)
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}

	testing.expect(t, host_rebuild_frame(&h))

	// Focus editable field with backward selection anchor=3, caret=1.
	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, nil, h.frame, h.app.text_edit, TB_FIELD_ID, h.app.editable_text_targets))
	dagda.set_caret(&h.text_edit.session, a.text, 3, false)
	dagda.set_caret(&h.text_edit.session, a.text, 1, true)

	// 1. Driver inspect reads "mixed" without touching selection or firing activation.
	rep, _ := driver.dispatch(host_driver_frame(&h)^, nil, nil, `{"op":"inspect","role":"fmt.bold"}`)
	defer delete(rep)
	testing.expect(t, strings.contains(rep, `"toggle":"mixed"`))
	testing.expect_value(t, a.activates, 0)
	testing.expect_value(t, h.text_edit.session.anchor, 3)
	testing.expect_value(t, h.text_edit.session.caret, 1)

	// 2. Pointer click on Bold button activates once locally, transitions Mixed -> On, and keeps backward selection.
	down: sdl.Event
	down.type = .MOUSE_BUTTON_DOWN
	down.button.button = sdl.BUTTON_LEFT
	down.button.x = 50
	down.button.y = 40
	testing.expect(t, host_dispatch_mouse_event(&h, &down))
	up := down
	up.type = .MOUSE_BUTTON_UP
	testing.expect(t, host_dispatch_mouse_event(&h, &up))
	testing.expect_value(t, a.activates, 1)
	testing.expect_value(t, a.last_id, TB_BOLD_ID)
	testing.expect_value(t, a.last_origin, Action_Origin.Local)
	testing.expect(t, h.text_edit.focused)
	testing.expect_value(t, h.text_edit.session.anchor, 3)
	testing.expect_value(t, h.text_edit.session.caret, 1)
	st1, ok1 := dagda.toggle_state_of(h.frame, TB_BOLD_ID)
	testing.expect(t, ok1 && st1 == .On)

	// 3. Driver invoke activates once with .Driver origin, transitions On -> Off, selection still intact.
	driver_action := Action_Dispatch{handler = h.app.handle, user_data = h.app.user_data, origin = .Driver}
	inv_rep, inv_applied := driver.dispatch(host_driver_frame(&h)^, action_dispatch_trampoline, &driver_action, `{"op":"invoke","id":0,"action":"activate"}`)
	defer delete(inv_rep)
	testing.expect(t, inv_applied)
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, a.activates, 2)
	testing.expect_value(t, a.last_origin, Action_Origin.Driver)
	testing.expect_value(t, h.text_edit.session.anchor, 3)
	testing.expect_value(t, h.text_edit.session.caret, 1)
	st2, ok2 := dagda.toggle_state_of(h.frame, TB_BOLD_ID)
	testing.expect(t, ok2 && st2 == .Off)

	// 4. Keyboard Tab to Bold button + Enter activates once with .Local origin (Off -> On).
	tab: sdl.Event
	tab.type = .KEY_DOWN
	tab.key.key = sdl.K_TAB
	_, _, _ = host_dispatch_key_event(&h, &tab)
	testing.expect(t, h.focus.has_focus && h.focus.focused_id == TB_BOLD_ID)
	enter: sdl.Event
	enter.type = .KEY_DOWN
	enter.key.key = sdl.K_RETURN
	needs_rebuild, _, _ := host_dispatch_key_event(&h, &enter)
	testing.expect(t, needs_rebuild)
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, a.activates, 3)
	testing.expect_value(t, a.last_origin, Action_Origin.Local)
	st3, ok3 := dagda.toggle_state_of(h.frame, TB_BOLD_ID)
	testing.expect(t, ok3 && st3 == .On)
}

@(test)
test_toggle_button_resolve_alloc_failure_fails_rebuild :: proc(t: ^testing.T) {
	a := Toggle_Test_App{
		text         = "abcd",
		bold_state   = .Mixed,
		editable_ids = {TB_FIELD_ID},
	}
	h := Host{
		app = App{
			title          = "Toggle Alloc Failure",
			width          = 240,
			height         = 160,
			user_data      = &a,
			canvas         = tb_canvas,
			handle         = tb_handle,
			toggle_buttons = a.toggles[:],
		},
		viewport = {width = 240, height = 160},
	}
	h.toggle_buttons.allocator = mem.nil_allocator()
	defer {
		delete(h.label_styles)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}

	// Allocation failure while resolving one valid Mixed button (ID 0) must fail
	// the rebuild instead of silently degrading the toggle into an ordinary button.
	testing.expect(t, !host_rebuild_frame(&h))
	testing.expect_value(t, len(h.toggle_buttons), 0)
	testing.expect(t, h.frame.toggle_buttons == nil)
}
