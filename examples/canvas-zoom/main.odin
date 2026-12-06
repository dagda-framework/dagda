// canvas-zoom demonstrates opt-in region-scoped canvas zoom and pan with chrome
// isolation, crisp zoomed text editing, IME geometry, shape hit-testing, and
// Ctrl+wheel / pinch zoom gestures.
package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

CHROME_BG_ID :: dagda.Object_Id(1)
BTN_50_ID :: dagda.Object_Id(2)
BTN_100_ID :: dagda.Object_Id(3)
BTN_200_ID :: dagda.Object_Id(4)
BTN_PAN_ID :: dagda.Object_Id(5)
STATUS_ID :: dagda.Object_Id(6)
SHAPE_ID :: dagda.Object_Id(10)
FIELD_ID :: dagda.Object_Id(11)
MENU_FIT_ID :: dagda.Object_Id(20)

SIZE :: dagda.Size{width = 800, height = 500}
ZOOM_REGION :: dagda.Rect{x = 0, y = 88, width = 800, height = 412}

State :: struct {
	text:       string,
	buf:        [128]u8,
	zoom:       dagda.Canvas_Zoom,
	shape_hits: int,
	zoom_ev:    int,
	last_src:   string,
	status_buf: [160]u8,
	chrome_ids: [6]dagda.Object_Id,
	editable:   [1]dagda.Object_Id,
	elements:   [8]dagda.Canvas_Element,
	graphics:   [2]sdlhost.Graphic,
	menu_items: [1]sdlhost.Menu_Item,
	menus:      [1]sdlhost.Menu,
}

canvas :: proc(data: rawptr) -> dagda.Canvas {
	s := (^State)(data)
	status := fmt.bprintf(
		s.status_buf[:],
		"zoom=%.2f pan=%.0f,%.0f hits=%d zev=%d src=%s",
		s.zoom.scale,
		s.zoom.pan.x,
		s.zoom.pan.y,
		s.shape_hits,
		s.zoom_ev,
		s.last_src,
	)
	s.elements = {
		{info = {id = SHAPE_ID, role = "zoom.shape"}, kind = .Rectangle, bounds = {200, 220, 120, 80}},
		{info = {id = FIELD_ID, role = "zoom.field"}, kind = .Label, text = s.text, bounds = {360, 220, 220, 52}},
		// Chrome bar drawn after zoomed elements so it visually stays on top;
		// zoom clipping also prevents zoomed elements from drawing or hitting here.
		{info = {id = CHROME_BG_ID, role = "chrome.bar"}, kind = .Rectangle, bounds = {0, 32, 800, 56}},
		{info = {id = BTN_50_ID, role = "chrome.zoom50"}, kind = .Button, text = "50%", bounds = {12, 42, 68, 36}},
		{info = {id = BTN_100_ID, role = "chrome.zoom100"}, kind = .Button, text = "100%", bounds = {88, 42, 76, 36}},
		{info = {id = BTN_200_ID, role = "chrome.zoom200"}, kind = .Button, text = "200%", bounds = {172, 42, 76, 36}},
		{info = {id = BTN_PAN_ID, role = "chrome.pan"}, kind = .Button, text = "Pan", bounds = {256, 42, 68, 36}},
		{info = {id = STATUS_ID, role = "chrome.status"}, kind = .Label, text = status, bounds = {336, 42, 452, 36}},
	}
	return {size = SIZE, elements = s.elements[:]}
}

handle :: proc(data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	s := (^State)(data)
	if action != .Activate { return false }
	switch id {
	case BTN_50_ID:
		s.zoom.scale = 0.5
		s.zoom.pan = {0, 0}
		return true
	case BTN_100_ID, MENU_FIT_ID:
		s.zoom.scale = 1.0
		s.zoom.pan = {0, 0}
		return true
	case BTN_200_ID:
		s.zoom.scale = 2.0
		s.zoom.pan = {0, 0}
		return true
	case BTN_PAN_ID:
		// Pan upward so the zoomed shape overlaps y < 88 behind the chrome bar.
		s.zoom.pan = {0, 120}
		return true
	}
	return false
}

on_pointer :: proc(data: rawptr, ev: sdlhost.Pointer_Event) -> bool {
	s := (^State)(data)
	if ev.phase == .Press && ev.has_target && ev.target_id == SHAPE_ID {
		s.shape_hits += 1
		return true
	}
	return false
}

on_zoom :: proc(data: rawptr, ev: sdlhost.Zoom_Event) -> bool {
	s := (^State)(data)
	s.zoom_ev += 1
	s.last_src = ev.source == .Wheel ? "wheel" : "pinch"
	s.zoom.scale = clamp(s.zoom.scale * ev.scale, f32(0.25), f32(4.0))
	return true
}

commit :: proc(data: rawptr, id: dagda.Object_Id, proposed: string) -> bool {
	s := (^State)(data)
	if id != FIELD_ID || len(proposed) > len(s.buf) { return false }
	n := copy(s.buf[:], proposed)
	s.text = string(s.buf[:n])
	return true
}

ready :: proc(_: rawptr, _: sdlhost.Rebuild_Handle) {
	fmt.println("READY")
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: canvas-zoom [--size WxH] [--control-stdin] [--socket PATH]")
		os.exit(2)
	}
	s: State
	n := copy(s.buf[:], "hello")
	s.text = string(s.buf[:n])
	s.last_src = "none"
	s.chrome_ids = {CHROME_BG_ID, BTN_50_ID, BTN_100_ID, BTN_200_ID, BTN_PAN_ID, STATUS_ID}
	s.editable = {FIELD_ID}
	s.zoom = {scale = 1.0, pan = {0, 0}, region = ZOOM_REGION, chrome_ids = s.chrome_ids[:]}
	s.graphics = {
		{id = SHAPE_ID, fill = dagda.Color{70, 140, 220, 255}, stroke = dagda.Color{220, 235, 255, 255}, stroke_width = 2},
		{id = CHROME_BG_ID, fill = dagda.Color{32, 38, 52, 255}},
	}
	s.menu_items = {{info = {id = MENU_FIT_ID, role = "cmd.fit"}, text = "Fit", enabled = true}}
	s.menus = {{text = "View", items = s.menu_items[:]}}

	os.exit(sdlhost.run({
		title                 = "Canvas zoom",
		width                 = i32(SIZE.width),
		height                = i32(SIZE.height),
		user_data             = &s,
		canvas                = canvas,
		handle                = handle,
		on_pointer            = on_pointer,
		on_zoom               = on_zoom,
		on_ready              = ready,
		canvas_zoom           = &s.zoom,
		graphics              = s.graphics[:],
		text_edit             = {enabled = true, on_commit = commit},
		editable_text_targets = s.editable[:],
		menus                 = s.menus[:],
	}, opts))
}
