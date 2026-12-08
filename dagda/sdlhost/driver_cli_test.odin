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

// Driver click modifiers (#259): a supplied "modifiers" that is not a valid
// string (null, a number, an array, an object, an unknown name), or that is
// sent with a kind that takes none (right-click, move, key, text), is
// refused before anything is queued, so it can never land as plain input. A valid one queues a click whose events carry
// the modifiers for that gesture only.
@(test)
test_driver_input_click_modifiers :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		testing.expect(t, false, "SDL_Init failed")
		return
	}
	defer sdl.Quit()
	h: Host
	h.window = sdl.CreateWindow("input modifiers", 200, 100, {.HIDDEN})
	testing.expect(t, h.window != nil)
	defer sdl.DestroyWindow(h.window)
	handle, registered := rebuild_register()
	testing.expect(t, registered)
	defer rebuild_unregister(handle)
	h.rebuild = handle
	ev: sdl.Event
	for sdl.PollEvent(&ev) {}

	send :: proc(h: ^Host, line: string) -> string {
		req, ok := driver.parse_request(line)
		assert(ok)
		defer driver.request_destroy(&req)
		reply, _ := host_input_op(h, {}, req)
		return reply
	}

	malformed := [?]string{
		`{"op":"input","kind":"click","x":10,"y":10,"modifiers":null}`,
		`{"op":"input","kind":"click","x":10,"y":10,"modifiers":1}`,
		`{"op":"input","kind":"click","x":10,"y":10,"modifiers":["ctrl"]}`,
		`{"op":"input","kind":"click","x":10,"y":10,"modifiers":{"ctrl":true}}`,
		`{"op":"input","kind":"click","x":10,"y":10,"modifiers":""}`,
		`{"op":"input","kind":"click","x":10,"y":10,"modifiers":"hyper"}`,
		`{"op":"input","kind":"double-click","x":10,"y":10,"modifiers":"ctrl+"}`,
		`{"op":"input","kind":"right-click","x":10,"y":10,"modifiers":"ctrl"}`,
		`{"op":"input","kind":"move","x":10,"y":10,"modifiers":"shift"}`,
		`{"op":"input","kind":"key","key":"enter","modifiers":"ctrl"}`,
		`{"op":"input","kind":"key","key":"a","modifiers":null}`,
		`{"op":"input","kind":"text","text":"x","modifiers":"shift"}`,
		`{"op":"input","kind":"text","text":"x","modifiers":["shift"]}`,
	}
	for line in malformed {
		reply := send(&h, line)
		defer delete(reply)
		testing.expectf(t, strings.contains(reply, `"error":"Malformed_Request"`), "%s -> %s", line, reply)
		testing.expect_value(t, h.driver_input_queued, u64(0))
		for sdl.PollEvent(&ev) {
			testing.expectf(t, false, "%s queued event %v", line, ev.type)
		}
	}

	reply := send(&h, `{"op":"input","kind":"click","x":12,"y":14,"modifiers":"ctrl+shift"}`)
	defer delete(reply)
	testing.expect(t, strings.contains(reply, `"seq":1,"tracked":true`), reply)
	// The modifiers ride on the click's own mouse events, scoped to that
	// gesture: no key events, so nothing a person holds is pressed or
	// released by the driver.
	n_buttons := 0
	for sdl.PollEvent(&ev) {
		#partial switch ev.type {
		case .KEY_DOWN, .KEY_UP:
			testing.expectf(t, false, "a driver click queued key event %v", ev.key.key)
		case .MOUSE_BUTTON_DOWN, .MOUSE_BUTTON_UP:
			n_buttons += 1
			testing.expect_value(t, scoped_pointer_modifiers(ev.button.which), Key_Mods{.Ctrl, .Shift})
		}
	}
	testing.expect_value(t, n_buttons, 2)
}
