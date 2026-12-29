#+test
package sdlhost

import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

@(private = "file")
Deferred_Wheel_App :: struct {
	elements:   [2]dagda.Canvas_Element,
	containers: [2]dagda.Scroll_Container,
	builds:     int,
}

@(private = "file")
deferred_wheel_event :: proc(x, y, dy: f32) -> sdl.Event {
	ev: sdl.Event
	ev.type = .MOUSE_WHEEL
	ev.wheel.mouse_x = x
	ev.wheel.mouse_y = y
	ev.wheel.y = dy
	return ev
}

// A run of wheel events that the host defers moves the offset by every
// event and shows them once, when the run ends (#455).
@(test)
test_deferred_wheel_events_rebuild_once :: proc(t: ^testing.T) {
	a: Deferred_Wheel_App
	h: Host
	h.viewport = {400, 200}
	h.app = {
		user_data         = &a,
		scroll_containers = a.containers[:],
		canvas            = proc(d: rawptr) -> dagda.Canvas {
			ap := (^Deferred_Wheel_App)(d)
			ap.builds += 1
			ap.elements[0] = {info = {id = 1, role = "left"}, kind = .Rectangle, bounds = {0, 0, 200, 200}}
			ap.elements[1] = {info = {id = 2, role = "right"}, kind = .Rectangle, bounds = {200, 0, 200, 200}}
			ap.containers[0] = {id = 1, viewport = {0, 0, 200, 200}, content_size = {200, 2000}}
			ap.containers[1] = {id = 2, viewport = {200, 0, 200, 200}, content_size = {200, 2000}}
			return {size = {400, 200}, elements = ap.elements[:]}
		},
	}
	defer {
		scroll_destroy(&h.scroll)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}
	testing.expect(t, host_rebuild_frame(&h))
	builds := a.builds

	ev := deferred_wheel_event(100, 100, -1) // down one step
	for _ in 0 ..< 3 {
		consumed, ok := scroll_handle_wheel(&h, &ev, defer_rebuild = true)
		testing.expect(t, consumed && ok)
	}
	testing.expect_value(t, a.builds, builds)
	testing.expect(t, h.scroll.rebuild_pending)

	// The flush moves the frame once; the builder does not run (#506).
	testing.expect(t, scroll_flush_deferred_rebuild(&h))
	testing.expect_value(t, a.builds, builds)
	testing.expect_value(t, h.scroll.moves, u64(1))
	testing.expect(t, !h.scroll.rebuild_pending)
	sc, found := dagda.scroll_container_of(h.frame, 1)
	testing.expect(t, found)
	testing.expect_value(t, sc.offset.y, 3 * SCROLL_WHEEL_STEP)

	// Nothing pending: the flush neither moves nor rebuilds.
	testing.expect(t, scroll_flush_deferred_rebuild(&h))
	testing.expect_value(t, a.builds, builds)
	testing.expect_value(t, h.scroll.moves, u64(1))
}

// A deferred event over one container, then one over another: the second
// builds the first's frame before it scrolls, so both offsets land.
@(test)
test_deferred_wheel_switching_container_flushes_first :: proc(t: ^testing.T) {
	a: Deferred_Wheel_App
	h: Host
	h.viewport = {400, 200}
	h.app = {
		user_data         = &a,
		scroll_containers = a.containers[:],
		canvas            = proc(d: rawptr) -> dagda.Canvas {
			ap := (^Deferred_Wheel_App)(d)
			ap.builds += 1
			ap.elements[0] = {info = {id = 1, role = "left"}, kind = .Rectangle, bounds = {0, 0, 200, 200}}
			ap.elements[1] = {info = {id = 2, role = "right"}, kind = .Rectangle, bounds = {200, 0, 200, 200}}
			ap.containers[0] = {id = 1, viewport = {0, 0, 200, 200}, content_size = {200, 2000}}
			ap.containers[1] = {id = 2, viewport = {200, 0, 200, 200}, content_size = {200, 2000}}
			return {size = {400, 200}, elements = ap.elements[:]}
		},
	}
	defer {
		scroll_destroy(&h.scroll)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}
	testing.expect(t, host_rebuild_frame(&h))

	left := deferred_wheel_event(100, 100, -2)
	consumed, ok := scroll_handle_wheel(&h, &left, defer_rebuild = true)
	testing.expect(t, consumed && ok)
	right := deferred_wheel_event(300, 100, -1)
	consumed, ok = scroll_handle_wheel(&h, &right, defer_rebuild = true)
	testing.expect(t, consumed && ok)
	testing.expect_value(t, h.scroll.rebuild_pending_id, dagda.Object_Id(2))
	testing.expect(t, scroll_flush_deferred_rebuild(&h))

	l, found_l := dagda.scroll_container_of(h.frame, 1)
	r, found_r := dagda.scroll_container_of(h.frame, 2)
	testing.expect(t, found_l && found_r)
	testing.expect_value(t, l.offset.y, 2 * SCROLL_WHEEL_STEP)
	testing.expect_value(t, r.offset.y, SCROLL_WHEEL_STEP)
}
