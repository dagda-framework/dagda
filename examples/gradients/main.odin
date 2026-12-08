package main

import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

// Gradient fills (#264): linear and radial gradients with positioned
// colour/alpha stops across full-element backgrounds, rounded rectangles,
// ellipses, closed paths, and translucent overlays.

State :: struct {
	elements:    [7]dagda.Canvas_Element,
	graphics:    [3]sdlhost.Graphic,
	paths:       [1]sdlhost.Element_Path,
	gradients:   [6]dagda.Element_Gradient,
	bg_stops:    [2]dagda.Gradient_Stop,
	tri_stops:   [3]dagda.Gradient_Stop,
	rad_stops:   [2]dagda.Gradient_Stop,
	path_stops:  [2]dagda.Gradient_Stop,
	alpha_stops: [2]dagda.Gradient_Stop,
	label_stops: [2]dagda.Gradient_Stop,
	l_points:    [6]dagda.Point,
}

canvas :: proc(data: rawptr) -> dagda.Canvas {
	s := (^State)(data)
	return {size = {1280, 720}, elements = s.elements[:]}
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		os.exit(2)
	}
	s := State{
		bg_stops = {
			{position = 0.0, color = {0x1F, 0x3A, 0x93, 255}},
			{position = 1.0, color = {0x6F, 0xA8, 0xDC, 255}},
		},
		tri_stops = {
			{position = 0.0, color = {240, 80, 40, 255}},
			{position = 0.5, color = {250, 210, 60, 255}},
			{position = 1.0, color = {40, 180, 140, 255}},
		},
		rad_stops = {
			{position = 0.0, color = {255, 245, 160, 255}},
			{position = 1.0, color = {120, 40, 170, 255}},
		},
		path_stops = {
			{position = 0.0, color = {255, 120, 80, 255}},
			{position = 1.0, color = {60, 200, 220, 255}},
		},
		alpha_stops = {
			{position = 0.0, color = {255, 255, 255, 192}},
			{position = 1.0, color = {255, 160, 60, 0}},
		},
		label_stops = {
			{position = 0.0, color = {40, 60, 120, 255}},
			{position = 1.0, color = {120, 60, 140, 255}},
		},
		l_points = {
			{0.0, 0.0}, {1.0, 0.0}, {1.0, 0.35},
			{0.35, 0.35}, {0.35, 1.0}, {0.0, 1.0},
		},
		elements = {
			{info = {1, "slide.bg"}, kind = .Rectangle, bounds = {0, 0, 1280, 720}},
			{info = {2, "grad.rounded"}, kind = .Rectangle, bounds = {60, 80, 320, 160}},
			{info = {3, "grad.ellipse"}, kind = .Ellipse, bounds = {440, 80, 320, 160}},
			{info = {4, "grad.path"}, kind = .Path, bounds = {820, 80, 260, 200}},
			{info = {5, "grad.alpha_radial"}, kind = .Rectangle, bounds = {60, 320, 360, 220}},
			{info = {6, "grad.label"}, kind = .Label, text = "Gradient Background", bounds = {480, 360, 320, 80}},
			{info = {7, "solid.default"}, kind = .Rectangle, bounds = {860, 360, 220, 120}},
		},
		graphics = {
			{id = 2, corner_radius = 28, stroke = {255, 255, 255, 255}, stroke_width = 3},
			{id = 4, stroke = {255, 255, 255, 255}, stroke_width = 2},
			{id = 7, fill = {48, 132, 86, 255}},
		},
	}
	s.paths = {
		{id = 4, points = s.l_points[:]},
	}
	s.gradients = {
		{id = 1, gradient = {kind = .Linear, angle_degrees = 90, stops = s.bg_stops[:]}},
		{id = 2, gradient = {kind = .Linear, angle_degrees = 45, stops = s.tri_stops[:]}},
		{id = 3, gradient = {kind = .Radial, center = {0.5, 0.5}, radius = 0.5, stops = s.rad_stops[:]}},
		{id = 4, gradient = {kind = .Linear, angle_degrees = 90, stops = s.path_stops[:]}},
		{id = 5, gradient = {kind = .Radial, center = {0.35, 0.5}, radius = 0.55, stops = s.alpha_stops[:]}},
		{id = 6, gradient = {kind = .Linear, angle_degrees = 0, stops = s.label_stops[:]}},
	}
	os.exit(sdlhost.run({
		title     = "Gradient fills",
		width     = 1280,
		height    = 720,
		user_data = &s,
		canvas    = canvas,
		graphics  = s.graphics[:],
		paths     = s.paths[:],
		gradients = s.gradients[:],
	}, opts))
}
