package main

import "core:strings"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/driver"
import "dagda:dagda/sdlhost"
import sdl "vendor:sdl3"

@(test)
test_document_navigation_and_published_row_identity :: proc(t: ^testing.T) {
	o: Outline
	init_outline(&o, 10_000, true)
	defer destroy_outline(&o)
	h := sdlhost.Host{
		app = {canvas = build_rows, user_data = &o, handle = activate, on_key = navigate},
		viewport = {width = WIDTH, height = f32(o.height)},
	}
	defer dagda.frame_destroy(&h.frame)
	key :: proc(h: ^sdlhost.Host, code: sdl.Keycode) {
		ev: sdl.Event
		ev.type, ev.key.key = .KEY_DOWN, code
		rebuild, _, _ := sdlhost.host_dispatch_key_event(h, &ev)
		if rebuild { assert(sdlhost.host_rebuild_frame(h)) }
	}
	inspect :: proc(h: ^sdlhost.Host) -> string {
		reply, _ := driver.dispatch(sdlhost.host_driver_frame(h)^, activate, h.app.user_data, `{"op":"inspect"}`)
		return reply
	}
	testing.expect(t, sdlhost.host_rebuild_frame(&h))
	testing.expect_value(t, len(h.frame.elements), 12)
	key(&h, sdl.K_TAB)
	testing.expect(t, h.focus.has_focus && h.focus.focused_id == 0)
	key(&h, sdl.K_TAB)
	testing.expect_value(t, h.focus.focused_id, dagda.Object_Id(1))
	key(&h, sdl.K_RETURN)
	testing.expect_value(t, o.selected, dagda.Object_Id(1))
	key(&h, sdl.K_END)
	testing.expect_value(t, o.selected, dagda.Object_Id(9999))
	testing.expect(t, !h.focus.has_focus)
	reply := inspect(&h)
	defer delete(reply)
	testing.expect_value(t, strings.count(reply, `"role":"outline.row"`), 12)
	testing.expect(t, !strings.contains(reply, `"id":1,`))
	testing.expect(t, strings.contains(reply, `"id":9999,`))
	id, found := dagda.hit_test(sdlhost.host_driver_frame(&h)^, {x = 100, y = f32(o.height - 1)})
	testing.expect(t, found && id == 9999)
	key(&h, sdl.K_PAGEUP)
	testing.expect_value(t, o.selected, dagda.Object_Id(9987))
	// Changing document order while the rows are materialized must not move focus to another ID.
	key(&h, sdl.K_TAB)
	testing.expect_value(t, h.focus.focused_id, o.selected)
	o.order[9987], o.order[9988] = o.order[9988], o.order[9987]
	testing.expect(t, sdlhost.host_rebuild_frame(&h))
	testing.expect(t, h.focus.has_focus && h.focus.focused_id == 9987)
	first, hit := dagda.hit_test(h.frame, {x = 100, y = 1})
	testing.expect(t, hit && first == 9988)

	o.scroll_y = 16
	o.height = 70
	h.viewport.height = f32(o.height)
	testing.expect(t, sdlhost.host_rebuild_frame(&h))
	testing.expect(t, !h.focus.has_focus && o.selected == 9987)
	testing.expect_value(t, len(h.frame.elements), 3)
	cropped := inspect(&h)
	defer delete(cropped)
	testing.expect(t, strings.contains(cropped, `"visible_canvas_bounds":{"x":0,"y":0,"width":360,"height":16}`))
	last, at_edge := dagda.hit_test(h.frame, {x = 100, y = 69})
	testing.expect(t, at_edge && last == 2)
	for sample in ([?]struct { request, response: string }{
		{ `{"op":"hit-test","x":100,"y":0}`, `{"ok":true,"id":0}` },
		{ `{"op":"hit-test","x":100,"y":69}`, `{"ok":true,"id":2}` },
		{ `{"op":"hit-test","x":100,"y":70}`, `{"ok":true,"id":null}` },
	}) {
		actual, _ := driver.dispatch(sdlhost.host_driver_frame(&h)^, activate, &o, sample.request)
		testing.expect_value(t, strings.trim_space(actual), sample.response)
		delete(actual)
	}
	refused, applied := driver.dispatch(h.frame, activate, &o, `{"op":"invoke","id":9987,"action":"activate"}`)
	defer delete(refused)
	testing.expect(t, !applied && strings.contains(refused, "Unknown_Object"))
	key(&h, sdl.K_HOME)
	testing.expect_value(t, o.selected, dagda.Object_Id(0))
	testing.expect_value(t, o.scroll_y, 0)
}
