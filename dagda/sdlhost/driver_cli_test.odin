#+test
package sdlhost

import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

@(private = "file")
refuse_input_markers :: proc "c" (userdata: rawptr, event: ^sdl.Event) -> bool {
	h := (^Host)(userdata)
	return !(u32(event.type) == h.rebuild.event_type && event.user.code == DRIVER_INPUT_MARKER)
}

// The input op's acknowledgement: input_done advances only when the marker
// queued behind the input is handled, and a marker SDL refuses is reported
// ("tracked":false), never counted as handled.
@(test)
test_driver_input_marker_acknowledgement :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		testing.expect(t, false, "SDL_Init failed")
		return
	}
	defer sdl.Quit()
	h: Host
	h.window = sdl.CreateWindow("input marker", 200, 100, {.HIDDEN})
	testing.expect(t, h.window != nil)
	defer sdl.DestroyWindow(h.window)
	handle, registered := rebuild_register()
	testing.expect(t, registered)
	defer rebuild_unregister(handle)
	h.rebuild = handle
	ev: sdl.Event
	for sdl.PollEvent(&ev) {}

	send :: proc(h: ^Host) -> string {
		req, ok := driver.parse_request(`{"op":"input","kind":"key","key":"enter"}`)
		assert(ok)
		defer driver.request_destroy(&req)
		reply, _ := host_input_op(h, {}, req)
		return reply
	}

	// Tracked: queued, not yet handled; handled once the marker is consumed.
	reply := send(&h)
	defer delete(reply)
	testing.expect(t, strings.contains(reply, `"seq":1,"tracked":true`), reply)
	testing.expect_value(t, h.driver_input_queued, u64(1))
	testing.expect_value(t, h.driver_input_done, u64(0))
	saw_key, saw_marker := false, false
	for sdl.PollEvent(&ev) {
		if host_consume_input_marker(&h, &ev) {
			testing.expect(t, saw_key, "the marker follows the input")
			saw_marker = true
		} else if ev.type == .KEY_DOWN {
			saw_key = true
		}
	}
	testing.expect(t, saw_marker)
	testing.expect_value(t, h.driver_input_done, u64(1))

	// Refused marker: reported, and input_done stays behind.
	sdl.SetEventFilter(refuse_input_markers, &h)
	reply2 := send(&h)
	defer delete(reply2)
	sdl.SetEventFilter(nil, nil)
	testing.expect(t, strings.contains(reply2, `"seq":2,"tracked":false`), reply2)
	for sdl.PollEvent(&ev) {
		testing.expect(t, !host_consume_input_marker(&h, &ev), "no marker was queued")
	}
	testing.expect_value(t, h.driver_input_done, u64(1))
}
