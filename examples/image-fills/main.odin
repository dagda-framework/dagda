package main

import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

// Tile and nine-slice image fills (#311): a checker texture tiled at its
// natural size (and the same texture as an @2x asset), a framed image
// nine-sliced with a stretched and a tiled centre, a frame smaller than
// its corners, a rounded tiled panel and a rotated tiled panel.

A :: dagda.Color{230, 220, 190, 255}
B :: dagda.Color{50, 120, 110, 255}
CORNER :: dagda.Color{190, 60, 50, 255}
EDGE :: dagda.Color{210, 170, 60, 255}

State :: struct {
	elements:  [8]dagda.Canvas_Element,
	graphics:  [8]sdlhost.Graphic,
	rotations: [1]dagda.Element_Rotation,
	images:    [3]sdlhost.Image_Source,
	checker:   [8 * 8 * 4]u8,
	checker2x: [16 * 16 * 4]u8,
	frame:     [24 * 24 * 4]u8,
}

set :: proc(pix: []u8, w, x, y: int, col: dagda.Color) {
	off := (y * w + x) * 4
	pix[off + 0] = col.r
	pix[off + 1] = col.g
	pix[off + 2] = col.b
	pix[off + 3] = col.a
}

canvas :: proc(data: rawptr) -> dagda.Canvas {
	s := (^State)(data)
	return {size = {800, 520}, elements = s.elements[:]}
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		os.exit(2)
	}
	s: State
	for y in 0 ..< 8 {
		for x in 0 ..< 8 {
			set(s.checker[:], 8, x, y, (x + y) % 2 == 0 ? A : B)
		}
	}
	for y in 0 ..< 16 {
		for x in 0 ..< 16 {
			set(s.checker2x[:], 16, x, y, (x / 2 + y / 2) % 2 == 0 ? A : B)
		}
	}
	for y in 0 ..< 24 {
		for x in 0 ..< 24 {
			cx := x < 8 || x >= 16
			cy := y < 8 || y >= 16
			col: dagda.Color
			switch {
			case cx && cy:
				col = CORNER
			case cx || cy:
				col = EDGE
			case:
				col = {u8(40 + (x - 8) * 24), 90, 160, 255}
			}
			set(s.frame[:], 24, x, y, col)
		}
	}
	s.elements = {
		{info = {1, "slide.bg"}, kind = .Rectangle, bounds = {0, 0, 800, 520}},
		{info = {2, "fill.tile"}, kind = .Image, bounds = {40, 40, 224, 160}},
		{info = {3, "fill.tile2x"}, kind = .Image, bounds = {288, 40, 224, 160}},
		{info = {4, "fill.frame"}, kind = .Image, bounds = {536, 40, 224, 160}},
		{info = {5, "fill.frame_tiled"}, kind = .Image, bounds = {40, 232, 224, 160}},
		{info = {6, "fill.frame_small"}, kind = .Image, bounds = {288, 232, 12, 12}},
		{info = {7, "fill.rounded"}, kind = .Image, bounds = {536, 232, 224, 160}},
		{info = {8, "fill.rotated"}, kind = .Image, bounds = {288, 280, 120, 80}},
	}
	s.graphics = {
		{id = 1, fill = {24, 26, 32, 255}},
		{id = 2, image_id = 1, image_fit = .Tile},
		{id = 3, image_id = 2, image_fit = .Tile},
		{id = 4, image_id = 3, image_fit = .Nine_Slice, slice_left = 8, slice_top = 8, slice_right = 8, slice_bottom = 8},
		{id = 5, image_id = 3, image_fit = .Nine_Slice, slice_left = 8, slice_top = 8, slice_right = 8, slice_bottom = 8, slice_tile_center = true},
		{id = 6, image_id = 3, image_fit = .Nine_Slice, slice_left = 8, slice_top = 8, slice_right = 8, slice_bottom = 8},
		{id = 7, image_id = 1, image_fit = .Tile, corner_radius = 24},
		{id = 8, image_id = 1, image_fit = .Tile},
	}
	s.rotations = {{id = 8, angle_degrees = 25}}
	s.images = {
		{id = 1, format = .RGBA, width = 8, height = 8, bytes = s.checker[:]},
		{id = 2, format = .RGBA, width = 16, height = 16, bytes = s.checker2x[:], scale = 2},
		{id = 3, format = .RGBA, width = 24, height = 24, bytes = s.frame[:]},
	}
	os.exit(sdlhost.run({
		title     = "Image fills",
		width     = 800,
		height    = 520,
		user_data = &s,
		canvas    = canvas,
		graphics  = s.graphics[:],
		images    = s.images[:],
		rotations = s.rotations[:],
	}, opts))
}
