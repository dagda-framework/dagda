#+test
package sdlhost

import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

@(private = "file")
Box_Input_Test :: struct {
	elements: [1]dagda.Canvas_Element,
	events: [dynamic]Pointer_Event,
	hovers: [dynamic]Hover_Event,
}

@(private = "file")
box_test_canvas :: proc(ctx: rawptr) -> dagda.Canvas {
	s := (^Box_Input_Test)(ctx)
	s.elements[0] = {info={id=7, role="body"}, kind=.Label, text="abcd", bounds={40, 30, 120, 80}}
	return {size={200, 140}, elements=s.elements[:]}
}

@(private = "file")
box_test_host :: proc(t: ^testing.T, h: ^Host, s: ^Box_Input_Test) -> bool {
	h^ = Host{viewport = {400, 280}}
	h.app = {user_data = s, canvas = box_test_canvas, text_edit = {enabled=true, target_id=7}}
	if !testing.expect(t, font_init(&h.font)) { h^ = {}; return false }
	if !testing.expect(t, host_rebuild_frame(h)) {
		font_destroy(&h.font)
		h^ = {}
		return false
	}
	return true
}

@(private = "file")
box_test_destroy :: proc(h: ^Host, s: ^Box_Input_Test) {
	delete(s.events)
	delete(s.hovers)
	text_edit_destroy(&h.text_edit)
	dagda.frame_destroy(&h.frame)
	dagda.frame_destroy(&h.driver_frame)
	font_destroy(&h.font)
}

@(private = "file")
box_test_pointer :: proc(ctx: rawptr, ev: Pointer_Event) -> bool {
	append(&(^Box_Input_Test)(ctx).events, ev)
	return false
}

@(private = "file")
box_test_hover :: proc(ctx: rawptr, ev: Hover_Event) {
	append(&(^Box_Input_Test)(ctx).hovers, ev)
}

@(private = "file")
box_test_mouse :: proc(h: ^Host, kind: sdl.EventType, p: dagda.Point) -> bool {
	win := dagda.canvas_point_to_window(h.frame.transform, p)
	ev: sdl.Event
	ev.type = kind
	if kind == .MOUSE_MOTION {
		ev.motion.x, ev.motion.y = win.x, win.y
	} else {
		ev.button.button = sdl.BUTTON_LEFT
		ev.button.x, ev.button.y = win.x, win.y
	}
	return host_dispatch_mouse_event(h, &ev)
}

@(test)
test_editable_cursor_changes_only_on_transition :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	s: Box_Input_Test
	h: Host
	ok := box_test_host(t, &h, &s)
	if !ok { return }
	defer box_test_destroy(&h, &s)

	// No callbacks or edge zones. Flush each motion separately so coalescing
	// cannot hide redundant cursor changes across frames.
	changes := 0
	for x in 50 ..< 80 {
		testing.expect(t, box_test_mouse(&h, .MOUSE_MOTION, {f32(x), 52}))
		if hover_flush(&h) { changes += 1 }
	}
	testing.expect_value(t, changes, 1)
	testing.expect_value(t, h.hover.shape, Pointer_Shape.Text)
	testing.expect(t, box_test_mouse(&h, .MOUSE_MOTION, {10, 10}))
	testing.expect(t, hover_flush(&h))
	testing.expect_value(t, h.hover.shape, Pointer_Shape.Default)

}

@(test)
test_box_hover_coalescing_and_leave :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	s: Box_Input_Test
	h: Host
	ok := box_test_host(t, &h, &s)
	if !ok { return }
	defer box_test_destroy(&h, &s)

	h.app.on_hover = box_test_hover
	for x in 50 ..< 80 {
		testing.expect(t, box_test_mouse(&h, .MOUSE_MOTION, {f32(x), 52}))
	}
	testing.expect_value(t, len(s.hovers), 0)
	hover_flush(&h)
	hover_flush(&h)
	if testing.expect_value(t, len(s.hovers), 1) {
		testing.expect_value(t, s.hovers[0].point, dagda.Point{79, 52})
		testing.expect(t, s.hovers[0].has_target)
		testing.expect_value(t, s.hovers[0].target_id, dagda.Object_Id(7))
	}
	testing.expect_value(t, h.hover.shape, Pointer_Shape.Text)

	leave: sdl.Event
	leave.type = .WINDOW_MOUSE_LEAVE
	testing.expect(t, host_dispatch_mouse_event(&h, &leave))
	testing.expect(t, box_test_mouse(&h, .MOUSE_MOTION, {65, 60}))
	hover_flush(&h)
	if testing.expect_value(t, len(s.hovers), 2) {
		testing.expect(t, !s.hovers[1].has_target)
	}
	testing.expect_value(t, h.hover.shape, Pointer_Shape.Default)
	hover_flush(&h)
	if testing.expect_value(t, len(s.hovers), 3) {
		testing.expect_value(t, s.hovers[2].point, dagda.Point{65, 60})
	}
}

@(test)
test_box_handle_capture_and_escape_preserve_text_session :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	s: Box_Input_Test
	h: Host
	ok := box_test_host(t, &h, &s)
	if !ok { return }
	defer box_test_destroy(&h, &s)
	h.app.on_pointer = box_test_pointer

	// Before opting in, even an edge press places the caret and follows
	// the existing on_pointer path. The 2x canvas transform is intentional.
	testing.expect(t, box_test_mouse(&h, .MOUSE_BUTTON_DOWN, {41, 31}))
	testing.expect(t, h.text_edit.focused && h.text_edit.dragging)
	testing.expect(t, box_test_mouse(&h, .MOUSE_BUTTON_UP, {41, 31}))
	clear(&s.events)

	zones := [1]Edge_Zone{{id=7, band=5, handle_size=10}}
	h.app.edge_zones = zones[:]
	testing.expect(t, box_test_mouse(&h, .MOUSE_BUTTON_DOWN, {66, 50}))
	testing.expect(t, h.text_edit.dragging && !h.pointer.active)
	testing.expect(t, box_test_mouse(&h, .MOUSE_BUTTON_UP, {66, 50}))
	testing.expect_value(t, len(s.events), 0)

	h.text_edit.session.anchor, h.text_edit.session.caret = 2, 4
	pre: sdl.Event
	pre.type = .TEXT_EDITING
	pre.edit.text = "하"
	testing.expect(t, host_dispatch_text_event(&h, &pre))
	testing.expect(t, box_test_mouse(&h, .MOUSE_BUTTON_DOWN, {158, 108}))
	testing.expect(t, h.pointer.active && !h.text_edit.dragging)
	testing.expect(t, box_test_mouse(&h, .MOUSE_MOTION, {186, 121}))
	esc: sdl.Event
	esc.type, esc.key.key = .KEY_DOWN, sdl.K_ESCAPE
	_, _, _ = host_dispatch_key_event(&h, &esc)
	testing.expect(t, box_test_mouse(&h, .MOUSE_BUTTON_UP, {186, 121}))
	if testing.expect_value(t, len(s.events), 3) {
		for phase, i in ([?]Pointer_Phase{.Press, .Move, .Cancel}) {
			testing.expect_value(t, s.events[i].phase, phase)
			testing.expect_value(t, s.events[i].target_id, dagda.Object_Id(7))
			testing.expect_value(t, s.events[i].region, Edge_Region.SE)
		}
	}
	testing.expect(t, h.text_edit.focused && !h.pointer.active)
	testing.expect_value(t, h.text_edit.active_id, dagda.Object_Id(7))
	testing.expect_value(t, h.text_edit.session.anchor, 2)
	testing.expect_value(t, h.text_edit.session.caret, 4)
	testing.expect(t, dagda.is_composing(&h.text_edit.session))
	testing.expect_value(t, h.text_edit.session.preedit, "하")
}

@(test)
test_hidden_cursor_restores_sdl_visibility :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO})) { return }
	defer sdl.Quit()
	h := Host{fullscreen = true}
	h.window = sdl.CreateWindow("hidden cursor", 120, 80, {})
	if !testing.expect(t, h.window != nil) { return }
	defer sdl.DestroyWindow(h.window)

	requested := Pointer_Shape.Hidden
	h.app.user_data = &requested
	h.app.pointer_shape = proc(data: rawptr, ev: Hover_Event) -> Pointer_Shape {
		return (^Pointer_Shape)(data)^
	}
	h.hover.refresh_cursor = true
	testing.expect(t, hover_flush(&h)) // no mouse event has reached this window
	testing.expect(t, !sdl.CursorVisible())
	testing.expect(t, !hover_set_cursor(&h, .Hidden)) // idempotent
	host_sync_fullscreen_state(&h, false)
	testing.expect(t, sdl.CursorVisible())
	hover_flush(&h) // old app state still requests Hidden
	testing.expect(t, sdl.CursorVisible())

	requested = .Text
	testing.expect(t, hover_set_cursor(&h, hover_shape(&h, {})))
	requested = .Hidden
	testing.expect(t, hover_set_cursor(&h, hover_shape(&h, {})))
	testing.expect(t, !sdl.CursorVisible())
	hover_destroy(&h.hover)
	testing.expect(t, sdl.CursorVisible())
}

@(test)
test_tool_cursor_shapes_mapping_and_driver_op :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		return
	}
	defer sdl.Quit()
	// SDL mapping, including the Copy fallback (no SDL system cursor).
	testing.expect_value(t, pointer_shape_system_cursor(.Hand), sdl.SystemCursor.POINTER)
	testing.expect_value(t, pointer_shape_system_cursor(.Crosshair), sdl.SystemCursor.CROSSHAIR)
	testing.expect_value(t, pointer_shape_system_cursor(.Wait), sdl.SystemCursor.WAIT)
	testing.expect_value(t, pointer_shape_system_cursor(.Progress), sdl.SystemCursor.PROGRESS)
	testing.expect_value(t, pointer_shape_system_cursor(.Not_Allowed), sdl.SystemCursor.NOT_ALLOWED)
	testing.expect_value(t, pointer_shape_system_cursor(.Copy), sdl.SystemCursor.DEFAULT)
	testing.expect_value(t, pointer_shape_name(.Not_Allowed), "not-allowed")
	testing.expect_value(t, pointer_shape_name(.Copy), "copy")

	s: Box_Input_Test
	h: Host
	ok := box_test_host(t, &h, &s)
	if !ok { return }
	defer box_test_destroy(&h, &s)
	h.app.pointer_shape = proc(_: rawptr, ev: Hover_Event) -> Pointer_Shape {
		return ev.has_target ? .Crosshair : .Auto
	}
	// Over the canvas target the armed tool shape wins via the callback;
	// off it the default returns. The current shape is driver-readable.
	testing.expect(t, box_test_mouse(&h, .MOUSE_MOTION, {60, 52}))
	hover_flush(&h)
	testing.expect_value(t, h.hover.shape, Pointer_Shape.Crosshair)
	reply, _ := host_driver_cursor_op(&h, h.frame, {})
	defer delete(reply)
	testing.expect_value(t, reply, `{"ok":true,"shape":"crosshair"}`)

	// Every new tool shape is at least recorded (dummy backends cannot
	// create every system cursor, but the tracked shape is current).
	for shape in ([?]Pointer_Shape{.Hand, .Wait, .Progress, .Not_Allowed, .Copy}) {
		testing.expect(t, hover_set_cursor(&h, shape))
		testing.expect_value(t, h.hover.shape, shape)
	}

	// Per-window state: a second host tracks its own shape.
	h2: Host
	testing.expect(t, hover_set_cursor(&h2, .Wait))
	reply2, _ := host_driver_cursor_op(&h2, h2.frame, {})
	defer delete(reply2)
	testing.expect_value(t, reply2, `{"ok":true,"shape":"wait"}`)
	testing.expect_value(t, h.hover.shape, Pointer_Shape.Copy)
}
