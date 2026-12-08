package main

import "core:fmt"
import "core:os"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

// Plain and Shift wheel over a zoomed canvas (#283).
//
// Demonstrates App.on_wheel alongside App.on_zoom (Ctrl/Cmd+wheel), a scroll
// container (sidebar.scroll), and an editable field (slide.title) on a zoomed
// 640x360 canvas. Plain and Shift wheel over the canvas pan the zoomed slide;
// Ctrl/Cmd+wheel zooms; wheel over the scroll container scrolls the sidebar;
// wheel over the focused title field does not pan the canvas.

State :: struct {
	elements:     [5]dagda.Canvas_Element,
	graphics:     [2]sdlhost.Graphic,
	zoom:         dagda.Canvas_Zoom,
	chrome_ids:   [2]dagda.Object_Id,
	editable_ids: [1]dagda.Object_Id,
	scrolls:      [1]dagda.Scroll_Container,
	status_buf:   [256]u8,
	title_buf:    [128]u8,
	title_len:    int,
	last_dx:      f32,
	last_dy:      f32,
	last_px:      f32,
	last_py:      f32,
	last_mods:    sdlhost.Key_Mods,
	wheel_count:  int,
	zoom_count:   int,
}

format_mods :: proc(m: sdlhost.Key_Mods, buf: []u8) -> string {
	b := strings.builder_from_bytes(buf)
	add :: proc(b: ^strings.Builder, name: string) {
		if strings.builder_len(b^) > 0 { strings.write_byte(b, '+') }
		strings.write_string(b, name)
	}
	if .Shift in m { add(&b, "shift") }
	if .Ctrl in m  { add(&b, "ctrl") }
	if .Alt in m   { add(&b, "alt") }
	if .GUI in m   { add(&b, "gui") }
	if strings.builder_len(b) == 0 {
		return "none"
	}
	return strings.to_string(b)
}

canvas :: proc(data: rawptr) -> dagda.Canvas {
	s := (^State)(data)
	mod_buf: [32]u8
	status := fmt.bprintf(
		s.status_buf[:],
		"zoom=%.2f pan=%.1f,%.1f wheel=%d zoom_n=%d d=%.2f,%.2f pt=%.1f,%.1f mods=%s",
		s.zoom.scale, s.zoom.pan.x, s.zoom.pan.y,
		s.wheel_count, s.zoom_count,
		s.last_dx, s.last_dy, s.last_px, s.last_py,
		format_mods(s.last_mods, mod_buf[:]),
	)
	s.elements = {
		{info = {1, "slide.bg"},      kind = .Rectangle, bounds = {0, 0, 640, 360}},
		{info = {2, "slide.card"},    kind = .Rectangle, bounds = {180, 100, 280, 160}},
		{info = {3, "slide.title"},   kind = .Label, text = string(s.title_buf[:s.title_len]), bounds = {210, 125, 220, 40}},
		{info = {4, "pan.status"},    kind = .Label, text = status, bounds = {120, 8, 512, 28}},
		{info = {5, "sidebar.item"},  kind = .Label, text = "Scrollable sidebar", bounds = {8, 48, 96, 420}},
	}
	return {size = {640, 360}, elements = s.elements[:]}
}

on_wheel :: proc(data: rawptr, ev: sdlhost.Wheel_Event) -> bool {
	s := (^State)(data)
	PAN_STEP :: f32(24)
	s.zoom.pan.x += ev.dx * PAN_STEP
	s.zoom.pan.y -= ev.dy * PAN_STEP
	s.last_dx = ev.dx
	s.last_dy = ev.dy
	s.last_px = ev.point.x
	s.last_py = ev.point.y
	s.last_mods = ev.modifiers
	s.wheel_count += 1
	return true
}

on_zoom :: proc(data: rawptr, ev: sdlhost.Zoom_Event) -> bool {
	s := (^State)(data)
	s.zoom.scale = clamp(s.zoom.scale * ev.scale, f32(0.5), f32(4.0))
	s.zoom_count += 1
	return true
}

on_commit :: proc(data: rawptr, id: dagda.Object_Id, text: string) -> bool {
	s := (^State)(data)
	if id != 3 { return false }
	n := min(len(text), len(s.title_buf))
	copy(s.title_buf[:n], text[:n])
	s.title_len = n
	return true
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		os.exit(2)
	}
	s := State{
		chrome_ids   = {4, 5},
		editable_ids = {3},
		zoom = {
			scale  = 2.0,
			pan    = {0, 0},
			region = {120, 40, 520, 320},
		},
		graphics = {
			{id = 1, fill = {30, 38, 56, 255}},
			{id = 2, fill = {54, 72, 110, 255}, stroke = {140, 180, 240, 255}, stroke_width = 2, corner_radius = 10},
		},
		scrolls = {
			{id = 10, viewport = {0, 40, 112, 312}, content_size = {112, 600}},
		},
	}
	init_title := "Zoomed Slide"
	copy(s.title_buf[:len(init_title)], init_title)
	s.title_len = len(init_title)
	s.zoom.chrome_ids = s.chrome_ids[:]

	os.exit(sdlhost.run({
		title                 = "Canvas Wheel Pan",
		width                 = 640,
		height                = 360,
		user_data             = &s,
		canvas                = canvas,
		canvas_zoom           = &s.zoom,
		graphics              = s.graphics[:],
		scroll_containers     = s.scrolls[:],
		editable_text_targets = s.editable_ids[:],
		text_edit             = {enabled = true, on_commit = on_commit},
		on_wheel              = on_wheel,
		on_zoom               = on_zoom,
	}, opts))
}
