package sdlhost

import "core:math"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

@(private = "file")
CZ_CHROME_ID :: dagda.Object_Id(1)
@(private = "file")
CZ_SHAPE_ID :: dagda.Object_Id(2)
@(private = "file")
CZ_FIELD_ID :: dagda.Object_Id(3)
@(private = "file")
CZ_MENU_ITEM_ID :: dagda.Object_Id(4)

@(private = "file")
CZ_App :: struct {
	text:          string,
	buf:           [64]u8,
	zoom:          dagda.Canvas_Zoom,
	chrome_ids:    [1]dagda.Object_Id,
	editable:      [1]dagda.Object_Id,
	elements:      [3]dagda.Canvas_Element,
	menu_items:    [1]Menu_Item,
	menus:         [1]Menu,
	zoom_calls:    int,
	last_zoom:     Zoom_Event,
	pointer_calls: int,
	last_pointer:  Pointer_Event,
}

@(private = "file")
cz_canvas :: proc(data: rawptr) -> dagda.Canvas {
	a := (^CZ_App)(data)
	a.elements = {
		{info = {id = CZ_CHROME_ID, role = "chrome.btn"}, kind = .Button, text = "Chrome", bounds = {0, 0, 800, 80}},
		{info = {id = CZ_SHAPE_ID, role = "slide.shape"}, kind = .Rectangle, bounds = {200, 180, 120, 80}},
		{info = {id = CZ_FIELD_ID, role = "slide.field"}, kind = .Label, text = a.text, bounds = {360, 180, 220, 52}},
	}
	return {size = {800, 500}, elements = a.elements[:]}
}

@(private = "file")
cz_commit :: proc(data: rawptr, id: dagda.Object_Id, proposed: string) -> bool {
	a := (^CZ_App)(data)
	if id != CZ_FIELD_ID || len(proposed) > len(a.buf) { return false }
	n := copy(a.buf[:], proposed)
	a.text = string(a.buf[:n])
	return true
}

@(private = "file")
cz_on_zoom :: proc(data: rawptr, ev: Zoom_Event) -> bool {
	a := (^CZ_App)(data)
	a.zoom_calls += 1
	a.last_zoom = ev
	a.zoom.scale = clamp(a.zoom.scale * ev.scale, f32(0.25), f32(4.0))
	return true
}

@(private = "file")
cz_on_pointer :: proc(data: rawptr, ev: Pointer_Event) -> bool {
	a := (^CZ_App)(data)
	a.pointer_calls += 1
	a.last_pointer = ev
	return false
}

@(test)
test_canvas_zoom_crisp_text_pointer_driver_and_gestures :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: CZ_App
	n := copy(a.buf[:], "hello")
	a.text = string(a.buf[:n])
	a.chrome_ids = {CZ_CHROME_ID}
	a.editable = {CZ_FIELD_ID}
	a.menu_items = {{info = {id = CZ_MENU_ITEM_ID, role = "cmd.fit"}, text = "Fit", enabled = true}}
	a.menus = {{text = "View", items = a.menu_items[:]}}
	a.zoom = {scale = 1.0, pan = {0, 0}, region = {0, 80, 800, 420}, chrome_ids = a.chrome_ids[:]}

	h: Host
	h.viewport = {800, 500}
	h.app = App{
		title                 = "Zoom test",
		width                 = 800,
		height                = 500,
		user_data             = &a,
		canvas                = cz_canvas,
		canvas_zoom           = &a.zoom,
		on_zoom               = cz_on_zoom,
		on_pointer            = cz_on_pointer,
		text_edit             = {enabled = true, on_commit = cz_commit},
		editable_text_targets = a.editable[:],
		menus                 = a.menus[:],
	}
	if !font_init(&h.font) {
		testing.expect(t, false, "font_init failed")
		return
	}
	defer {
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
		font_destroy(&h.font)
	}

	// 1. Crisp text font size scales directly at 50%, 100%, 200%, and driver_frame propagates zoom with menus present.
	pxs: [3]f32
	for scale, i in ([?]f32{0.5, 1.0, 2.0}) {
		a.zoom.scale = scale
		testing.expect(t, host_rebuild_frame(&h))
		testing.expect(t, h.driver_frame.has_zoom)
		testing.expect_value(t, h.driver_frame.zoom_transform.scale, scale)
		el, ok := dagda.find(h.frame, CZ_FIELD_ID)
		testing.expect(t, ok)
		_, _, px := text_edit_layout(h.frame, el.bounds, el.zoomed)
		pxs[i] = px
	}
	testing.expect(t, pxs[0] < pxs[1] && pxs[1] < pxs[2])
	testing.expect(t, math.abs(pxs[2] - pxs[1] * 2.0) < 0.01)
	testing.expect(t, math.abs(pxs[0] - pxs[1] * 0.5) < 0.01)

	// 2. Pointer press on zoomed shape at 200% with pan reports exact document canvas coordinates.
	a.zoom.scale = 2.0
	a.zoom.pan = {20, -10}
	testing.expect(t, host_rebuild_frame(&h))
	shape_el, sok := dagda.find(h.frame, CZ_SHAPE_ID)
	testing.expect(t, sok)
	down: sdl.Event
	down.type = .MOUSE_BUTTON_DOWN
	down.button.button = sdl.BUTTON_LEFT
	down.button.down = true
	down.button.x = shape_el.bounds.x + shape_el.bounds.width * 0.5
	down.button.y = shape_el.bounds.y + shape_el.bounds.height * 0.5
	testing.expect(t, host_dispatch_mouse_event(&h, &down))
	testing.expect_value(t, a.pointer_calls, 1)
	testing.expect(t, a.last_pointer.has_target && a.last_pointer.target_id == CZ_SHAPE_ID)
	// Document centre of shape {200, 180, 120, 80} is (260, 220).
	testing.expect(t, math.abs(a.last_pointer.point.x - 260) < 0.5)
	testing.expect(t, math.abs(a.last_pointer.point.y - 220) < 0.5)
	up := down
	up.type = .MOUSE_BUTTON_UP
	up.button.down = false
	testing.expect(t, host_dispatch_mouse_event(&h, &up))

	// 3. Ctrl+wheel and Pinch dispatch to App.on_zoom; wheel without Ctrl or with open menu does not.
	a.zoom.scale = 1.0
	a.zoom.pan = {0, 0}
	testing.expect(t, host_rebuild_frame(&h))

	wheel: sdl.Event
	wheel.type = .MOUSE_WHEEL
	wheel.wheel.y = 2.0
	wheel.wheel.mouse_x = 400
	wheel.wheel.mouse_y = 250
	// Without Ctrl: ignored.
	testing.expect(t, host_dispatch_zoom_event(&h, &wheel, sdl.Keymod{}))
	testing.expect_value(t, a.zoom_calls, 0)
	// With Ctrl: fires .Wheel with scale > 1 and rebuilds.
	testing.expect(t, host_dispatch_zoom_event(&h, &wheel, sdl.KMOD_LCTRL))
	testing.expect_value(t, a.zoom_calls, 1)
	testing.expect_value(t, a.last_zoom.source, Zoom_Source.Wheel)
	testing.expect(t, a.last_zoom.scale > 1.0)
	testing.expect_value(t, a.last_zoom.delta, f32(2.0))

	// Pinch update: fires .Pinch.
	pinch: sdl.Event
	pinch.type = .PINCH_UPDATE
	pinch.pinch.scale = 0.5
	testing.expect(t, host_dispatch_zoom_event(&h, &pinch))
	testing.expect_value(t, a.zoom_calls, 2)
	testing.expect_value(t, a.last_zoom.source, Zoom_Source.Pinch)
	testing.expect_value(t, a.last_zoom.scale, f32(0.5))

	// Open menu retains precedence over Ctrl+wheel and Pinch.
	menu_open_bar(&h, 0, true)
	testing.expect(t, host_dispatch_zoom_event(&h, &wheel, sdl.KMOD_LCTRL))
	testing.expect(t, host_dispatch_zoom_event(&h, &pinch))
	testing.expect_value(t, a.zoom_calls, 2)
	_ = menu_close(&h)
}
