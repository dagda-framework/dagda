// smooth-curves draws the switch from #300 on a 320 x 200 logical canvas: a
// 38 x 22 filled rounded track with an 18 x 18 filled ellipse for the knob.
// Off has a dark track with the knob at the left; on has a blue track with
// the knob moved 16 logical pixels.
//
//	smooth-curves --export <dir>   write off/on at output scale 1 and 2
//	                                with sdlhost.render_png, then exit
//	smooth-curves [--on] [--snap <png>] [--socket <path>] ...
//	                                the same canvas in a window
package main

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

CANVAS :: dagda.Size{320, 200}

BACKGROUND :: dagda.Color{28, 30, 36, 255}
TRACK_OFF  :: dagda.Color{60, 64, 76, 255}
TRACK_ON   :: dagda.Color{40, 110, 220, 255}
KNOB_FILL  :: dagda.Color{245, 246, 250, 255}

TRACK  :: dagda.Rect{141, 89, 38, 22}
KNOB_X :: f32(143) // off; on is KNOB_X + TRAVEL
KNOB_Y :: f32(91)
KNOB   :: f32(18)
TRAVEL :: f32(16)

ID_BACKGROUND :: dagda.Object_Id(1)
ID_TRACK      :: dagda.Object_Id(2)
ID_KNOB       :: dagda.Object_Id(3)

Fixture :: struct {
	on:       bool,
	elements: [3]dagda.Canvas_Element,
	graphics: [3]sdlhost.Graphic,
}

build_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	f := (^Fixture)(user_data)
	knob_x := KNOB_X + (f.on ? TRAVEL : 0)
	f.elements = {
		{info = {id = ID_BACKGROUND, role = "fixture.background"}, kind = .Rectangle, bounds = {0, 0, CANVAS.width, CANVAS.height}},
		{info = {id = ID_TRACK, role = "switch.track"}, kind = .Rectangle, bounds = TRACK},
		{info = {id = ID_KNOB, role = "switch.knob"}, kind = .Ellipse, bounds = {knob_x, KNOB_Y, KNOB, KNOB}},
	}
	f.graphics = {
		{id = ID_BACKGROUND, fill = BACKGROUND},
		{id = ID_TRACK, fill = f.on ? TRACK_ON : TRACK_OFF, corner_radius = TRACK.height / 2},
		{id = ID_KNOB, fill = KNOB_FILL},
	}
	return {size = CANVAS, elements = f.elements[:]}
}

export :: proc(dir: string) -> bool {
	f: Fixture
	for on in ([?]bool{false, true}) {
		for scale in ([?]f32{1, 2}) {
			f.on = on
			_ = build_canvas(&f) // fill the graphics table before it is borrowed
			png, ok := sdlhost.render_png(build_canvas, &f, CANVAS, {graphics = f.graphics[:]}, scale = scale)
			if !ok {
				fmt.eprintln("smooth-curves: render_png failed")
				return false
			}
			defer delete(png)
			name := fmt.tprintf("switch-%s-%dx.png", on ? "on" : "off", int(scale))
			path, _ := filepath.join({dir, name}, context.temp_allocator)
			if err := os.write_entire_file(path, png); err != nil {
				fmt.eprintf("smooth-curves: cannot write %s: %v\n", path, err)
				return false
			}
			fmt.println(path)
		}
	}
	return true
}

main :: proc() {
	fixture: Fixture
	args := make([dynamic]string)
	defer delete(args)
	raw := os.args[1:]
	for i := 0; i < len(raw); i += 1 {
		switch raw[i] {
		case "--export":
			if i + 1 >= len(raw) {
				fmt.eprintln("smooth-curves: --export needs a directory")
				os.exit(2)
			}
			os.exit(export(raw[i + 1]) ? 0 : 1)
		case "--on":
			fixture.on = true
		case:
			append(&args, raw[i])
		}
	}
	opts, ok := sdlhost.parse_cli_args(args[:])
	if !ok {
		fmt.eprintln("usage: smooth-curves [--export <dir>] [--on] [--snap <png>] [--socket <path>]")
		os.exit(2)
	}
	code := sdlhost.run({
		title     = "Dagda — Smooth Curves",
		width     = i32(CANVAS.width),
		height    = i32(CANVAS.height),
		user_data = &fixture,
		canvas    = build_canvas,
		graphics  = fixture.graphics[:],
	}, opts)
	if code != 0 {
		os.exit(code)
	}
}
