package main

import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

// Dashed strokes (#240): one canvas element per dashed shape instead of a
// block of individual .Line elements. Patterns that are unset, zero,
// negative or non-finite stay solid; tiny phases are clamped to bounded,
// legible work. Level and upright lines (zero-height or zero-width
// bounds, #320) paint their full stroke, solid or dashed.

State :: struct {
	elements:  [14]dagda.Canvas_Element,
	graphics:  [14]sdlhost.Graphic,
	rotations: [1]dagda.Element_Rotation,
}

canvas :: proc(data: rawptr) -> dagda.Canvas {
	s := (^State)(data)
	return {size = {480, 360}, elements = s.elements[:]}
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok { os.exit(2) }
	s := State{
		elements = {
			{info = {1, "dash.rect"}, kind = .Rectangle, bounds = {20, 20, 150, 84}},
			{info = {2, "dash.radius"}, kind = .Rectangle, bounds = {210, 20, 150, 84}},
			{info = {3, "dash.clip"}, kind = .Rectangle, bounds = {400, 20, 120, 84}},
			{info = {4, "dash.under"}, kind = .Rectangle, bounds = {35, 145, 120, 54}},
			{info = {5, "dash.frame"}, kind = .Frame, bounds = {20, 130, 150, 84}},
			{info = {6, "dash.line"}, kind = .Line, bounds = {200, 130, 170, 70}},
			{info = {7, "dash.rot"}, kind = .Rectangle, bounds = {300, 235, 140, 64}},
			{info = {8, "dash.ellipse"}, kind = .Ellipse, bounds = {20, 235, 140, 90}},
			{info = {9, "dash.solid"}, kind = .Rectangle, bounds = {190, 320, 120, 32}},
			{info = {10, "dash.tiny"}, kind = .Rectangle, bounds = {340, 320, 120, 32}},
			{info = {11, "dash.level"}, kind = .Line, bounds = {180, 230, 100, 0}},
			{info = {12, "dash.level_dashed"}, kind = .Line, bounds = {180, 270, 100, 0}},
			{info = {13, "dash.upright"}, kind = .Line, bounds = {400, 115, 0, 80}},
			{info = {14, "dash.upright_dashed"}, kind = .Line, bounds = {440, 115, 0, 80}},
		},
		graphics = {
			{id = 1, fill = {16, 60, 120, 255}, stroke = {250, 240, 200, 255}, stroke_width = 3, corner_radius = 12, dash_length = 14, dash_gap = 9},
			{id = 2, fill = {40, 40, 60, 255}, stroke = {255, 120, 120, 255}, stroke_width = 4, corner_radius = 2, dash_length = 10, dash_gap = 6},
			{id = 3, fill = {60, 30, 90, 255}, stroke = {200, 200, 255, 255}, stroke_width = 3, dash_length = 12, dash_gap = 8},
			{id = 4, fill = {90, 40, 140, 255}},
			{id = 5, stroke = {120, 220, 255, 255}, stroke_width = 3, dash_length = 9, dash_gap = 7},
			{id = 6, start = {0, 0}, end = {1, 1}, stroke = {255, 180, 80, 255}, stroke_width = 5, dash_length = 12, dash_gap = 8},
			{id = 7, fill = {20, 100, 60, 255}, stroke = {255, 255, 120, 255}, stroke_width = 3, dash_length = 11, dash_gap = 7},
			{id = 8, fill = {30, 50, 30, 255}, stroke = {180, 255, 160, 255}, stroke_width = 3, dash_length = 16, dash_gap = 11},
			{id = 9, fill = {70, 20, 20, 255}, stroke = {255, 90, 90, 255}, stroke_width = 3, dash_length = 10, dash_gap = 0},
			{id = 10, fill = {20, 40, 50, 255}, stroke = {120, 240, 255, 255}, stroke_width = 0.5, dash_length = 0.04, dash_gap = 0.03},
			{id = 11, start = {0, 0}, end = {1, 0}, stroke = {255, 0, 0, 255}, stroke_width = 4},
			{id = 12, start = {0, 0}, end = {1, 0}, stroke = {0, 200, 255, 255}, stroke_width = 3, dash_length = 10, dash_gap = 6},
			{id = 13, start = {0, 0}, end = {0, 1}, stroke = {255, 0, 255, 255}, stroke_width = 4},
			{id = 14, start = {0, 0}, end = {0, 1}, stroke = {0, 255, 0, 255}, stroke_width = 3, dash_length = 10, dash_gap = 6},
		},
		rotations = {{id = 7, angle_degrees = 25}},
	}
	os.exit(sdlhost.run({
		title = "Dashed strokes", width = 480, height = 360, user_data = &s,
		canvas = canvas, graphics = s.graphics[:], rotations = s.rotations[:],
	}, opts))
}
