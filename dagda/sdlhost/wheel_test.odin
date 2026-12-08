#+test
package sdlhost

import "core:encoding/json"
import "core:math"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

@(private = "file")
Wheel_Test_State :: struct {
	elements:     [4]dagda.Canvas_Element,
	zoom:         dagda.Canvas_Zoom,
	chrome_ids:   [1]dagda.Object_Id,
	editable_ids: [1]dagda.Object_Id,
	scrolls:      [1]dagda.Scroll_Container,
	menus:        [1]Menu,
	menu_items:   [1]Menu_Item,
	wheel_events: [dynamic]Wheel_Event,
	zoom_events:  [dynamic]Zoom_Event,
	wheel_return: bool,
}

@(private = "file")
wheel_test_canvas :: proc(data: rawptr) -> dagda.Canvas {
	s := (^Wheel_Test_State)(data)
	return {size = {640, 360}, elements = s.elements[:]}
}

@(private = "file")
wheel_test_on_wheel :: proc(data: rawptr, ev: Wheel_Event) -> bool {
	s := (^Wheel_Test_State)(data)
	append(&s.wheel_events, ev)
	return s.wheel_return
}

@(private = "file")
wheel_test_on_zoom :: proc(data: rawptr, ev: Zoom_Event) -> bool {
	s := (^Wheel_Test_State)(data)
	append(&s.zoom_events, ev)
	return true
}

@(private = "file")
wheel_test_commit :: proc(data: rawptr, id: dagda.Object_Id, text: string) -> bool {
	return true
}

@(private = "file")
wheel_test_destroy :: proc(h: ^Host, s: ^Wheel_Test_State) {
	delete(s.wheel_events)
	delete(s.zoom_events)
	scroll_destroy(&h.scroll)
	text_edit_destroy(&h.text_edit)
	delete(h.rotations)
	delete(h.gradients)
	delete(h.gradient_stops)
	delete(h.text_paths)
	delete(h.label_styles)
	delete(h.button_styles)
	delete(h.toggle_buttons)
	delete(h.driver_menu_checks)
	delete(h.driver_menu_tree)
	delete(h.driver_menu_labels)
	delete(h.driver_menu_access_keys)
	delete(h.menu_walk_levels)
	menu_submenu_index_destroy(&h.submenu_index)
	dagda.frame_destroy(&h.driver_frame)
	dagda.frame_destroy(&h.frame)
}

@(private = "file")
make_wheel_ev :: proc(x, y, dx, dy: f32, mods: Key_Mods = {}, flipped := false) -> sdl.Event {
	ev: sdl.Event
	ev.type = .MOUSE_WHEEL
	ev.wheel.which = mods == {} ? sdl.MouseID(0) : scoped_mods_mouse_id(mods)
	ev.wheel.x = dx
	ev.wheel.y = dy
	ev.wheel.mouse_x = x
	ev.wheel.mouse_y = y
	ev.wheel.direction = flipped ? .FLIPPED : .NORMAL
	return ev
}

@(test)
test_wheel_fractional_flipped_shift_once_and_native_horizontal :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	s := Wheel_Test_State{
		wheel_return = true,
		elements = {
			{info = {1, "slide.bg"}, kind = .Rectangle, bounds = {0, 0, 640, 360}},
			{info = {2, "chrome.bar"}, kind = .Label, text = "Bar", bounds = {0, 0, 640, 32}},
			{info = {3, "slide.title"}, kind = .Label, text = "Title", bounds = {100, 100, 200, 40}},
			{info = {4, "scroll.item"}, kind = .Label, text = "Item", bounds = {10, 40, 80, 300}},
		},
	}
	h: Host
	h.viewport = {640, 480} // letterboxed vertically (top/bottom 60px margins)
	h.app = {
		title     = "wheel-test",
		width     = 640,
		height    = 480,
		user_data = &s,
		canvas    = wheel_test_canvas,
		on_wheel  = wheel_test_on_wheel,
	}
	defer wheel_test_destroy(&h, &s)
	if !testing.expect(t, host_rebuild_frame(&h)) { return }

	// 1. Plain fractional wheel inside canvas (y=160 -> canvas y=100).
	serial_before := h.frame_serial
	ev := make_wheel_ev(200, 160, 0.25, -0.375)
	testing.expect(t, host_dispatch_wheel_event(&h, &ev))
	testing.expect_value(t, len(s.wheel_events), 1)
	testing.expect_value(t, s.wheel_events[0].dx, f32(0.25))
	testing.expect_value(t, s.wheel_events[0].dy, f32(-0.375))
	testing.expect_value(t, s.wheel_events[0].point.x, f32(200))
	testing.expect_value(t, s.wheel_events[0].point.y, f32(100))
	testing.expect_value(t, s.wheel_events[0].modifiers, Key_Mods{})
	testing.expect(t, h.frame_serial > serial_before)

	// 2. Flipped direction normalises both dx and dy.
	ev = make_wheel_ev(200, 160, 0.5, -1.25, {}, flipped = true)
	testing.expect(t, host_dispatch_wheel_event(&h, &ev))
	testing.expect_value(t, len(s.wheel_events), 2)
	testing.expect_value(t, s.wheel_events[1].dx, f32(-0.5))
	testing.expect_value(t, s.wheel_events[1].dy, f32(1.25))

	// 3. Shift + vertical wheel maps once to horizontal (dx = -dy, dy = 0).
	ev = make_wheel_ev(200, 160, 0, -1.5, {.Shift})
	testing.expect(t, host_dispatch_wheel_event(&h, &ev))
	testing.expect_value(t, len(s.wheel_events), 3)
	testing.expect_value(t, s.wheel_events[2].dx, f32(1.5))
	testing.expect_value(t, s.wheel_events[2].dy, f32(0))
	testing.expect(t, .Shift in s.wheel_events[2].modifiers)

	// 4. Shift + native horizontal wheel preserves native dx untouched (never applied twice).
	ev = make_wheel_ev(200, 160, 0.75, 0, {.Shift})
	testing.expect(t, host_dispatch_wheel_event(&h, &ev))
	testing.expect_value(t, len(s.wheel_events), 4)
	testing.expect_value(t, s.wheel_events[3].dx, f32(0.75))
	testing.expect_value(t, s.wheel_events[3].dy, f32(0))
	testing.expect(t, .Shift in s.wheel_events[3].modifiers)

	// 5. Shift + flipped vertical wheel: flipped first (-2.0), then Shift once (+2.0 horizontal).
	ev = make_wheel_ev(200, 160, 0, 2.0, {.Shift}, flipped = true)
	testing.expect(t, host_dispatch_wheel_event(&h, &ev))
	testing.expect_value(t, len(s.wheel_events), 5)
	testing.expect_value(t, s.wheel_events[4].dx, f32(2.0))
	testing.expect_value(t, s.wheel_events[4].dy, f32(0))

	// 6. Returning false does not rebuild.
	s.wheel_return = false
	serial_before = h.frame_serial
	ev = make_wheel_ev(200, 160, 0, 1.0)
	testing.expect(t, host_dispatch_wheel_event(&h, &ev))
	testing.expect_value(t, len(s.wheel_events), 6)
	testing.expect_value(t, h.frame_serial, serial_before)

	// 7. Wheel in the letterbox margin (y=10 < 60) is ignored.
	ev = make_wheel_ev(200, 10, 0, 1.0)
	testing.expect(t, host_dispatch_wheel_event(&h, &ev))
	testing.expect_value(t, len(s.wheel_events), 6)

	// 8. Pan-only app (on_zoom == nil): primary zoom gesture (Ctrl, or Cmd on macOS)
	// is still reserved and must not fall through to App.on_wheel.
	testing.expect(t, h.app.on_zoom == nil)
	ev = make_wheel_ev(200, 160, 0, 1.0, {.Ctrl})
	testing.expect(t, host_dispatch_wheel_event(&h, &ev))
	testing.expect_value(t, len(s.wheel_events), 6)
	when ODIN_OS == .Darwin {
		ev = make_wheel_ev(200, 160, 0, 1.0, {.GUI})
		testing.expect(t, host_dispatch_wheel_event(&h, &ev))
		testing.expect_value(t, len(s.wheel_events), 6)
	}
}

@(test)
test_wheel_zoomed_canvas_and_precedence :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	s := Wheel_Test_State{
		wheel_return = true,
		chrome_ids   = {2},
		editable_ids = {3},
		zoom = {
			scale  = 2.0,
			pan    = {40, 20},
			region = {0, 0, 640, 360},
		},
		elements = {
			{info = {1, "slide.bg"}, kind = .Rectangle, bounds = {0, 0, 640, 360}},
			{info = {2, "chrome.bar"}, kind = .Label, text = "Bar", bounds = {0, 0, 640, 32}},
			{info = {3, "slide.title"}, kind = .Label, text = "Title", bounds = {200, 150, 120, 40}},
			{info = {4, "scroll.item"}, kind = .Label, text = "Item", bounds = {10, 50, 80, 400}},
		},
		scrolls = {
			{id = 10, viewport = {0, 40, 100, 200}, content_size = {100, 600}},
		},
		menu_items = {
			{info = {20, "menu.item"}, text = "Action", enabled = true},
		},
	}
	s.zoom.chrome_ids = s.chrome_ids[:]
	s.menus = {{text = "File", items = s.menu_items[:]}}

	h: Host
	h.viewport = {640, 360}
	h.app = {
		title                 = "wheel-prec-test",
		width                 = 640,
		height                = 360,
		user_data             = &s,
		canvas                = wheel_test_canvas,
		canvas_zoom           = &s.zoom,
		scroll_containers     = s.scrolls[:],
		menus                 = s.menus[:],
		editable_text_targets = s.editable_ids[:],
		text_edit             = {enabled = true, on_commit = wheel_test_commit},
		on_zoom               = wheel_test_on_zoom,
		on_wheel              = wheel_test_on_wheel,
	}
	defer wheel_test_destroy(&h, &s)
	if !testing.expect(t, host_rebuild_frame(&h)) { return }

	// 1. Zoomed canvas coordinate mapping: window (320, 180) maps through zoom_transform.
	ev := make_wheel_ev(320, 180, 0, -1.0)
	want_pt, ok_pt := dagda.window_point_to_canvas(h.frame.zoom_transform, {320, 180})
	testing.expect(t, ok_pt)
	testing.expect(t, host_dispatch_wheel_event(&h, &ev))
	testing.expect_value(t, len(s.wheel_events), 1)
	testing.expect(t, math.abs(s.wheel_events[0].point.x - want_pt.x) < 0.01)
	testing.expect(t, math.abs(s.wheel_events[0].point.y - want_pt.y) < 0.01)

	// 2. Scroll container consumes plain wheel inside its viewport (50, 100).
	ev = make_wheel_ev(50, 100, 0, -1.0)
	consumed, ok_s := scroll_handle_wheel(&h, &ev)
	testing.expect(t, ok_s && consumed)

	// 3. Ctrl+wheel routes to on_zoom (NOT scroll container, NOT on_wheel).
	zoom_mod := Key_Mods{.Ctrl}
	when ODIN_OS == .Darwin {
		zoom_mod = {.GUI}
	}
	ev = make_wheel_ev(50, 100, 0, 1.0, zoom_mod)
	consumed, ok_s = scroll_handle_wheel(&h, &ev)
	testing.expect(t, ok_s && !consumed)
	z_consumed, z_ok := host_dispatch_zoom_event_ex(&h, &ev)
	testing.expect(t, z_ok && z_consumed)
	testing.expect_value(t, len(s.zoom_events), 1)
	testing.expect_value(t, len(s.wheel_events), 1)

	// 4. Focused editable field consumes wheel over itself, while outside still reaches on_wheel.
	focus_cfg := h.app.text_edit
	focus_cfg.target_id = 3
	testing.expect(t, text_edit_focus(&h.text_edit, nil, &h.font, h.frame, focus_cfg, h.app.editable_text_targets, nil))
	fel, found := dagda.find(h.frame, 3)
	testing.expect(t, found)
	ev = make_wheel_ev(fel.bounds.x + 10, fel.bounds.y + 10, 0, -1.0)
	testing.expect(t, host_dispatch_wheel_event(&h, &ev))
	testing.expect_value(t, len(s.wheel_events), 1) // blocked by focused field

	ev = make_wheel_ev(500, 300, 0, -1.0)
	testing.expect(t, host_dispatch_wheel_event(&h, &ev))
	testing.expect_value(t, len(s.wheel_events), 2) // outside focused field reaches on_wheel

	// 5. Open menu blocks on_wheel.
	menu_open_bar(&h, 0, false)
	ev = make_wheel_ev(500, 300, 0, -1.0)
	testing.expect(t, host_dispatch_wheel_event(&h, &ev))
	testing.expect_value(t, len(s.wheel_events), 2)
	_ = menu_close(&h)
}

@(test)
test_driver_input_wheel_validation :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		return
	}
	defer sdl.Quit()
	win := sdl.CreateWindow("wheel-drv", 320, 200, {.HIDDEN})
	if !testing.expect(t, win != nil) { return }
	defer sdl.DestroyWindow(win)

	h: Host
	h.window = win
	h.rebuild.event_type = sdl.RegisterEvents(1)
	h.rebuild.id = 1

	call :: proc(h: ^Host, raw: string) -> string {
		v, err := json.parse_string(raw)
		if err != nil { return "" }
		defer json.destroy_value(v)
		req := driver.Request{op = "input", obj = v.(json.Object)}
		reply, _ := host_input_op(h, {}, req)
		return reply
	}

	// Missing dx/dy -> Malformed_Request, nothing queued.
	r1 := call(&h, `{"op":"input","kind":"wheel","x":100,"y":80}`)
	defer delete(r1)
	testing.expect_value(t, h.driver_input_queued, u64(0))

	// Bad modifiers -> Malformed_Request, nothing queued.
	r2 := call(&h, `{"op":"input","kind":"wheel","x":100,"y":80,"dy":-1,"modifiers":"bogus"}`)
	defer delete(r2)
	testing.expect_value(t, h.driver_input_queued, u64(0))

	// Non-boolean flipped -> Malformed_Request, nothing queued.
	r3 := call(&h, `{"op":"input","kind":"wheel","x":100,"y":80,"dy":-1,"flipped":"yes"}`)
	defer delete(r3)
	testing.expect_value(t, h.driver_input_queued, u64(0))

	// Non-finite x/y/dx/dy after f32 conversion (1e300 overflows f32 to +Inf) -> rejected, nothing queued.
	r_inf_x := call(&h, `{"op":"input","kind":"wheel","x":1e300,"y":80,"dy":-1}`)
	defer delete(r_inf_x)
	testing.expect_value(t, h.driver_input_queued, u64(0))
	r_inf_y := call(&h, `{"op":"input","kind":"wheel","x":100,"y":-1e300,"dy":-1}`)
	defer delete(r_inf_y)
	testing.expect_value(t, h.driver_input_queued, u64(0))
	r_inf_dx := call(&h, `{"op":"input","kind":"wheel","x":100,"y":80,"dx":1e300}`)
	defer delete(r_inf_dx)
	testing.expect_value(t, h.driver_input_queued, u64(0))
	r_inf_dy := call(&h, `{"op":"input","kind":"wheel","x":100,"y":80,"dy":-1e300}`)
	defer delete(r_inf_dy)
	testing.expect_value(t, h.driver_input_queued, u64(0))

	// Large finite f32 (16777216, where v == v + 1 in float32) -> accepted!
	r_big := call(&h, `{"op":"input","kind":"wheel","x":100,"y":80,"dx":16777216,"dy":0}`)
	defer delete(r_big)
	testing.expect_value(t, h.driver_input_queued, u64(1))

	// Valid fractional wheel with Shift modifier -> queued, host held_modifiers untouched.
	r4 := call(&h, `{"op":"input","kind":"wheel","x":100,"y":80,"dy":-0.5,"modifiers":"shift","flipped":true}`)
	defer delete(r4)
	testing.expect_value(t, h.driver_input_queued, u64(2))
	testing.expect(t, !h.lshift_held && !h.rshift_held)
}
