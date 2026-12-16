// renderer-parity draws the #319 anti-aliased curved shapes (filled rounded
// rectangle, filled ellipse, stroked curves, translucent curve, dashed filled
// rounded rectangle) and the #329 fractional non-raster rectangle fills
// (x = n+0.25, n+0.5, n+0.75, and a 1px separator at x = 207.6) on a
// 420 x 280 canvas for software vs GPU parity testing at 1x and 2x (both full
// and dirty-region partial repaints).
package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

CANVAS :: dagda.Size{420, 280}

ID_BG             :: dagda.Object_Id(1)
ID_ROUNDED        :: dagda.Object_Id(2)
ID_ELLIPSE        :: dagda.Object_Id(3)
ID_STROKED_RECT   :: dagda.Object_Id(4)
ID_STROKED_ELL    :: dagda.Object_Id(5)
ID_ALPHA_ROUNDED  :: dagda.Object_Id(6)
ID_FRAC_25        :: dagda.Object_Id(7)
ID_FRAC_50        :: dagda.Object_Id(8)
ID_FRAC_75        :: dagda.Object_Id(9)
ID_FRAC_SEP       :: dagda.Object_Id(10)
ID_TOGGLE         :: dagda.Object_Id(11)
ID_DASHED_ROUNDED :: dagda.Object_Id(12)

App_State :: struct {
	toggled:       bool,
	elements:      [12]dagda.Canvas_Element,
	graphics:      [11]sdlhost.Graphic,
	button_styles: [1]dagda.Button_Style_Entry,
}

build_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	a := (^App_State)(user_data)
	a.elements = {
		{info = {id = ID_BG, role = "parity.bg"}, kind = .Rectangle, bounds = {0, 0, CANVAS.width, CANVAS.height}},
		// #319: 160x100 white rounded rect (radius 12) and ellipse on #E8ECF2
		{info = {id = ID_ROUNDED, role = "parity.rounded"}, kind = .Rectangle, bounds = {20, 16, 160, 100}},
		{info = {id = ID_ELLIPSE, role = "parity.ellipse"}, kind = .Ellipse, bounds = {220, 16, 160, 100}},
		// Stroked curves and translucent rounded rect straddling 64x64 tile edges
		{info = {id = ID_STROKED_RECT, role = "parity.stroked.rounded"}, kind = .Rectangle, bounds = {20, 134, 110, 44}},
		{info = {id = ID_STROKED_ELL, role = "parity.stroked.ellipse"}, kind = .Ellipse, bounds = {150, 134, 110, 44}},
		{info = {id = ID_ALPHA_ROUNDED, role = "parity.alpha.rounded"}, kind = .Rectangle, bounds = {280, 134, 110, 44}},
		// #329: non-raster rectangle fills at x = n+0.25, n+0.5, n+0.75 and 1px sep at x = 207.6
		{info = {id = ID_FRAC_25, role = "parity.frac.25"}, kind = .Rectangle, bounds = {20.25, 200.25, 36, 28}},
		{info = {id = ID_FRAC_50, role = "parity.frac.50"}, kind = .Rectangle, bounds = {80.5, 200.5, 36, 28}},
		{info = {id = ID_FRAC_75, role = "parity.frac.75"}, kind = .Rectangle, bounds = {140.75, 200.75, 36, 28}},
		{info = {id = ID_FRAC_SEP, role = "parity.frac.sep"}, kind = .Rectangle, bounds = {207.6, 200, 1, 30}},
		// Interactive rounded button in its own 64x64 tile to trigger partial repaints (#363)
		{info = {id = ID_TOGGLE, role = "parity.toggle"}, kind = .Button, bounds = {260, 200, 54, 32}},
		// Dashed filled rounded rectangle: ensures dashes are painted above the fill on every renderer
		{info = {id = ID_DASHED_ROUNDED, role = "parity.dashed.rounded"}, kind = .Rectangle, bounds = {328, 196, 80, 44}},
	}
	toggle_fill := a.toggled ? dagda.Color{40, 110, 220, 255} : dagda.Color{190, 65, 55, 255}
	a.graphics = {
		{id = ID_BG, fill = {0xE8, 0xEC, 0xF2, 255}},
		{id = ID_ROUNDED, fill = {255, 255, 255, 255}, corner_radius = 12},
		{id = ID_ELLIPSE, fill = {255, 255, 255, 255}},
		{id = ID_STROKED_RECT, fill = {42, 48, 59, 255}, stroke = {30, 58, 110, 255}, stroke_width = 1, corner_radius = 8},
		{id = ID_STROKED_ELL, fill = {42, 48, 59, 255}, stroke = {30, 58, 110, 255}, stroke_width = 1},
		{id = ID_ALPHA_ROUNDED, fill = {40, 110, 220, 160}, corner_radius = 10},
		{id = ID_FRAC_25, fill = {0, 0, 128, 255}},
		{id = ID_FRAC_50, fill = {30, 120, 70, 255}},
		{id = ID_FRAC_75, fill = {160, 60, 40, 255}},
		{id = ID_FRAC_SEP, fill = {52, 59, 72, 255}},
		{id = ID_DASHED_ROUNDED, fill = {16, 60, 120, 255}, stroke = {250, 240, 200, 255}, stroke_width = 3, corner_radius = 10, dash_length = 12, dash_gap = 8},
	}
	a.button_styles = {
		{id = ID_TOGGLE, style = {fill = toggle_fill, border = dagda.Color{0, 0, 0, 0}, corner_radius = 8}},
	}
	return {size = CANVAS, elements = a.elements[:]}
}

handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	a := (^App_State)(user_data)
	if id == ID_TOGGLE && action == .Activate {
		a.toggled = !a.toggled
		return true
	}
	return false
}

main :: proc() {
	state: App_State
	raw := os.args[1:]
	args := make([dynamic]string)
	defer delete(args)
	for arg in raw {
		if arg == "--on" {
			state.toggled = true
		} else {
			append(&args, arg)
		}
	}
	opts, ok := sdlhost.parse_cli_args(args[:])
	if !ok {
		fmt.eprintln("usage: renderer-parity [--on] [--size WxH] [--snap PNG] [--final-frame DIR] [--socket PATH]")
		os.exit(2)
	}
	_ = build_canvas(&state)
	code := sdlhost.run({
		title         = "Dagda — Renderer Parity",
		width         = i32(CANVAS.width),
		height        = i32(CANVAS.height),
		user_data     = &state,
		canvas        = build_canvas,
		handle        = handle,
		graphics      = state.graphics[:],
		button_styles = state.button_styles[:],
	}, opts)
	if code != 0 {
		os.exit(code)
	}
}
