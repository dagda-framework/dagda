#+test
package sdlhost

import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Unit tests for #455 (wheel event coalescing) and #456 (indexed lookup for
// large frames, scroll containers, label/button styles, and graphics).

@(test)
test_wheel_coalescing_merges_consecutive_events :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO})) {
		return
	}
	defer sdl.Quit()

	// Drain any pre-existing events.
	drain: sdl.Event
	for sdl.PollEvent(&drain) {}

	ev: sdl.Event
	ev.type = .MOUSE_WHEEL
	ev.wheel.windowID = 7
	ev.wheel.which = 1
	ev.wheel.direction = .NORMAL
	ev.wheel.x = 0.5
	ev.wheel.y = -1.0
	ev.wheel.mouse_x = 100
	ev.wheel.mouse_y = 200

	for i in 1 ..= 3 {
		w: sdl.Event
		w.type = .MOUSE_WHEEL
		w.wheel.windowID = 7
		w.wheel.which = 1
		w.wheel.direction = .NORMAL
		w.wheel.x = 0.5
		w.wheel.y = -1.0
		w.wheel.mouse_x = f32(100 + i * 10)
		w.wheel.mouse_y = f32(200 + i * 5)
		testing.expect(t, sdl.PushEvent(&w))
	}

	k: sdl.Event
	k.type = .KEY_DOWN
	k.key.key = sdl.K_A
	testing.expect(t, sdl.PushEvent(&k))

	next: sdl.Event
	has_next := host_coalesce_queued_wheel_event(&ev, &next)
	testing.expect(t, has_next)
	testing.expect_value(t, next.type, sdl.EventType.KEY_DOWN)
	testing.expect_value(t, next.key.key, sdl.K_A)
	testing.expect_value(t, ev.wheel.x, f32(2.0))
	testing.expect_value(t, ev.wheel.y, f32(-4.0))
	testing.expect_value(t, ev.wheel.mouse_x, f32(130))
	testing.expect_value(t, ev.wheel.mouse_y, f32(215))
}

@(test)
test_wheel_coalescing_stops_on_direction_change :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO})) {
		return
	}
	defer sdl.Quit()

	drain: sdl.Event
	for sdl.PollEvent(&drain) {}

	ev: sdl.Event
	ev.type = .MOUSE_WHEEL
	ev.wheel.windowID = 7
	ev.wheel.which = 1
	ev.wheel.direction = .NORMAL
	ev.wheel.y = -1.0

	flipped: sdl.Event
	flipped.type = .MOUSE_WHEEL
	flipped.wheel.windowID = 7
	flipped.wheel.which = 1
	flipped.wheel.direction = .FLIPPED
	flipped.wheel.y = -2.0
	testing.expect(t, sdl.PushEvent(&flipped))

	next: sdl.Event
	has_next := host_coalesce_queued_wheel_event(&ev, &next)
	testing.expect(t, has_next)
	testing.expect_value(t, next.type, sdl.EventType.MOUSE_WHEEL)
	testing.expect_value(t, next.wheel.direction, sdl.MouseWheelDirection.FLIPPED)
	testing.expect_value(t, ev.wheel.y, f32(-1.0))
}

@(test)
test_large_table_indexes_and_first_entry_wins :: proc(t: ^testing.T) {
	N :: 64 // > HOST_TABLE_LINEAR_THRESHOLD (32)
	els: [N * 2]dagda.Resolved_Element
	child_ids: [N]dagda.Object_Id
	label_styles: [N + 2]dagda.Label_Style_Entry
	button_styles: [N + 2]dagda.Button_Style_Entry
	graphics: [N + 2]Graphic

	for i in 0 ..< N {
		lid := dagda.Object_Id(100 + i)
		bid := dagda.Object_Id(1000 + i)
		els[i] = {
			info          = {id = lid, role = "lbl"},
			kind          = .Label,
			text          = "x",
			bounds        = {0, f32(i * 20), 100, 18},
			canvas_bounds = {0, f32(i * 20), 100, 18},
		}
		els[N + i] = {
			info          = {id = bid, role = "btn"},
			kind          = .Button,
			text          = "b",
			bounds        = {120, f32(i * 20), 80, 18},
			canvas_bounds = {120, f32(i * 20), 80, 18},
		}
		child_ids[i] = lid
		label_styles[i] = {id = lid, style = {font_size = f32(12 + i % 4)}}
		button_styles[i] = {id = bid, style = {font_size = f32(14 + i % 3)}}
		graphics[i] = {id = lid, fill = {u8(i), 10, 20, 255}}
	}
	// Duplicate trailing entries must lose to first entry.
	label_styles[N] = {id = 100, style = {font_size = 99}}
	label_styles[N + 1] = {id = 999999, style = {font_size = 20}} // missing element
	button_styles[N] = {id = 1000, style = {font_size = 99}}
	button_styles[N + 1] = {id = 999999, style = {font_size = 20}}
	graphics[N] = {id = 100, fill = {255, 255, 255, 255}}
	graphics[N + 1] = {id = 101, fill = {1, 2, 3, 255}}

	scroll := [1]dagda.Scroll_Container{{
		id           = 50,
		role         = "sc",
		viewport     = {10, 20, 200, 100},
		content_size = {200, f32(N * 20)},
		child_ids    = child_ids[:],
	}}

	h: Host
	h.viewport = {400, 300}
	h.frame.elements = els[:]
	h.app.scroll_containers = scroll[:]
	h.app.label_styles = label_styles[:]
	h.app.button_styles = button_styles[:]
	h.app.graphics = graphics[:]
	defer {
		scroll_destroy(&h.scroll)
		delete(h.label_styles)
		delete(h.button_styles)
		delete(h.frame_el_index)
		delete(h.graphics_index)
		delete(h.label_style_index)
		delete(h.button_style_index)
	}

	testing.expect(t, host_resolve_scroll_containers(&h))
	testing.expect_value(t, len(h.scroll.child_id_set), N)
	testing.expect(t, h.frame.elements[0].has_clip)
	testing.expect_value(t, h.frame.elements[0].bounds.x, f32(10))
	testing.expect_value(t, h.frame.elements[0].bounds.y, f32(20))
	testing.expect(t, !h.frame.elements[N].has_clip)

	host_resolve_label_styles(&h)
	testing.expect_value(t, len(h.frame.label_styles), N)
	testing.expect_value(t, len(h.label_style_index), N)
	testing.expect_value(t, host_label_style_of(&h, 100).font_size.?, f32(12))
	testing.expect_value(t, host_label_style_of(&h, 103).font_size.?, f32(15))

	host_resolve_button_styles(&h)
	testing.expect_value(t, len(h.frame.button_styles), N)
	testing.expect_value(t, h.frame.button_styles[0].style.font_size.?, f32(14))

	b0, has_b0 := host_button_style_of(&h, 1000)
	testing.expect(t, has_b0)
	testing.expect_value(t, b0.font_size.?, f32(14))
	_, has_missing := host_button_style_of(&h, 999999)
	testing.expect(t, !has_missing)

	g0, ok0 := host_graphic_of(&h, 100)
	testing.expect(t, ok0)
	testing.expect_value(t, g0.fill.r, u8(0))
	g10, ok10 := host_graphic_of(&h, 110)
	testing.expect(t, ok10)
	testing.expect_value(t, g10.fill.r, u8(10))
	_, ok_missing := host_graphic_of(&h, 999999)
	testing.expect(t, !ok_missing)
}

@(test)
test_wheel_coalescing_stops_on_reversal :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO})) {
		return
	}
	defer sdl.Quit()

	drain: sdl.Event
	for sdl.PollEvent(&drain) {}

	// Up 3 then down 2 at the top of a list must end 2 down, so the two
	// events have to stay separate.
	ev: sdl.Event
	ev.type = .MOUSE_WHEEL
	ev.wheel.windowID = 7
	ev.wheel.y = 3
	down: sdl.Event
	down.type = .MOUSE_WHEEL
	down.wheel.windowID = 7
	down.wheel.y = -2
	testing.expect(t, sdl.PushEvent(&down))

	next: sdl.Event
	testing.expect(t, host_coalesce_queued_wheel_event(&ev, &next))
	testing.expect_value(t, ev.wheel.y, f32(3))
	testing.expect_value(t, next.wheel.y, f32(-2))
}

// Showing a popover reorders h.frame.elements after the label styles built the
// element index, so the shadow lookup that follows must not use stale entries.
@(test)
test_element_index_survives_popover_reorder :: proc(t: ^testing.T) {
	h: Host
	h.viewport = {800, 600}
	h.frame.allocator = context.allocator
	els := make([]dagda.Resolved_Element, 40) // > HOST_TABLE_LINEAR_THRESHOLD
	for &el, i in els {
		b := dagda.Rect{10, f32(i * 10), 50, 8}
		el = {info = {id = dagda.Object_Id(i + 1), role = "x"}, kind = .Label, text = "x", bounds = b, canvas_bounds = b}
	}
	els[19].kind = .Rectangle // id 20 carries the shadow
	h.frame.elements = els
	content := [1]dagda.Object_Id{1}
	popovers := [1]dagda.Popover{{info = {id = 500, role = "pop"}, anchor = .Point, point = {100, 100}, size = {80, 40}, content = content[:]}}
	graphics := [1]Graphic{{id = 20, fill = {1, 2, 3, 255}, shadow = dagda.Shadow{offset = {0, 4}, blur = 8, color = {0, 0, 0, 128}}}}
	styles := [1]dagda.Label_Style_Entry{{id = 5, style = {font_size = 20}}}
	h.app.popovers = popovers[:]
	h.app.on_popover = proc(data: rawptr, ev: Popover_Event) -> bool { return false }
	h.app.graphics = graphics[:]
	h.app.label_styles = styles[:]
	defer {
		delete(h.shadows)
		delete(h.label_styles)
		delete(h.frame_el_index)
		delete(h.frame.elements)
	}

	host_resolve_label_styles(&h)
	testing.expect(t, h.frame_el_index_valid)
	testing.expect(t, host_resolve_popovers(&h))
	testing.expect(t, h.popover.shown)
	for el in h.frame.elements {
		found, ok := host_find_element(&h, el.info.id)
		testing.expect(t, ok)
		testing.expect_value(t, found.info.id, el.info.id)
	}
	testing.expect(t, host_resolve_shadows(&h))
	testing.expect_value(t, len(h.frame.shadows), 1)
}
