#+test
package sdlhost

import "core:fmt"
import "core:image"
import "core:image/png"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Level and upright lines (#320): a .Line with zero-height or zero-width
// bounds paints its stroke band, the same pixels as a filled rectangle of
// the bounds' length and the stroke's width centred on the line, at output
// scale 1 and 2, solid and dashed, and stays inside its parent clip.

@(private = "file")
LA_BG :: dagda.Color{20, 22, 28, 255}
@(private = "file")
LA_INK :: dagda.Color{255, 64, 32, 255}

@(private = "file")
LA_App :: struct {
	size:      dagda.Size,
	elements:  [3]dagda.Canvas_Element,
	n:         int,
	graphics:  [3]Graphic,
	rotations: [1]dagda.Element_Rotation,
}

@(private = "file")
la_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	a := (^LA_App)(user_data)
	return {size = a.size, elements = a.elements[:a.n]}
}

// la_render paints a background and one element (kind, bounds, graphic) on
// a 120 x 80 canvas into a window of `window` logical points.
@(private = "file")
la_render :: proc(t: ^testing.T, kind: dagda.Element_Kind, bounds: dagda.Rect, g: Graphic, scale: f32,
	window: dagda.Size = {120, 80}, angle: f32 = 0) -> (^image.Image, bool) {
	a: LA_App
	a.size = {120, 80}
	a.elements[0] = {info = {id = 1, role = "bg"}, kind = .Rectangle, bounds = {0, 0, 120, 80}}
	a.elements[1] = {info = {id = 2, role = "shape"}, kind = kind, bounds = bounds}
	a.n = 2
	a.graphics[0] = {id = 1, fill = LA_BG}
	a.graphics[1] = g
	a.graphics[1].id = 2
	a.rotations[0] = {id = 2, angle_degrees = angle}
	tables := Render_Png_Tables{graphics = a.graphics[:2]}
	if angle != 0 { tables.rotations = a.rotations[:] }
	png_bytes, ok := render_png(la_canvas, &a, window, tables, scale = scale)
	if !testing.expect(t, ok, "render_png failed") { return nil, false }
	defer delete(png_bytes)
	img, err := png.load_from_bytes(png_bytes, {.alpha_add_if_missing})
	if !testing.expect(t, err == nil, "png decode failed") { return nil, false }
	return img, true
}

@(private = "file")
la_pixel :: proc(img: ^image.Image, x, y: int) -> dagda.Color {
	i := (y * img.width + x) * 4
	p := img.pixels[i:]
	return {p[0], p[1], p[2], p[3]}
}

@(private = "file")
la_count :: proc(img: ^image.Image, c: dagda.Color) -> int {
	n := 0
	for y in 0 ..< img.height {
		for x in 0 ..< img.width {
			if la_pixel(img, x, y) == c { n += 1 }
		}
	}
	return n
}

// la_same reports whether two images have identical pixels.
@(private = "file")
la_same :: proc(a, b: ^image.Image) -> bool {
	if a.width != b.width || a.height != b.height { return false }
	for i in 0 ..< len(a.pixels) {
		if a.pixels[i] != b.pixels[i] { return false }
	}
	return true
}

@(test)
test_line_clip_box_grows_only_zero_axes :: proc(t: ^testing.T) {
	g := Graphic{stroke = LA_INK, stroke_width = 3}
	// Any non-zero extent is left alone: existing lines are unchanged.
	testing.expect_value(t, line_clip_box({10, 20, 100, 0.5}, g, 1, 1), sdl.FRect{10, 20, 100, 0.5})
	// Level: half the stroke each side, in device pixels.
	testing.expect_value(t, line_clip_box({10, 20, 100, 0}, g, 1, 1), sdl.FRect{10, 18.5, 100, 3})
	testing.expect_value(t, line_clip_box({20, 40, 200, 0}, g, 2, 2), sdl.FRect{20, 37, 200, 6})
	// Upright.
	testing.expect_value(t, line_clip_box({10, 20, 0, 50}, g, 1, 1), sdl.FRect{8.5, 20, 3, 50})
	// A point grows both ways (a square dot).
	testing.expect_value(t, line_clip_box({10, 20, 0, 0}, g, 1, 1), sdl.FRect{8.5, 18.5, 3, 3})
	// No visible stroke, no growth.
	testing.expect_value(t, line_clip_box({10, 20, 100, 0}, Graphic{stroke_width = 3}, 1, 1), sdl.FRect{10, 20, 100, 0})
	testing.expect_value(t, line_clip_box({10, 20, 100, 0}, Graphic{stroke = LA_INK}, 1, 1), sdl.FRect{10, 20, 100, 0})
	testing.expect(t, line_draws_at({0, 0, 0, 5}) && line_draws_at({0, 0, 5, 0}))
	testing.expect(t, !line_draws_at({0, 0, -1, 5}) && !line_draws_at({0, 0, max(f32), 0}))
}

// Solid level and upright lines paint exactly the equivalent rectangle.
@(test)
test_axis_lines_match_rectangles_at_1x_and_2x :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	for scale in ([?]f32{1, 2}) {
		for width in ([?]f32{1, 2, 3}) {
			for upright in ([?]bool{false, true}) {
				line_b := dagda.Rect{20, 40, 80, 0}
				end := dagda.Point{1, 0}
				rect_b := dagda.Rect{20, 40 - width / 2, 80, width}
				if upright {
					line_b = {60, 10, 0, 60}
					end = {0, 1}
					rect_b = {60 - width / 2, 10, width, 60}
				}
				ctx := fmt.tprintf("scale %v width %v upright %v", scale, width, upright)
				line_img, lok := la_render(t, .Line, line_b, {stroke = LA_INK, stroke_width = width, end = end}, scale)
				if !lok { return }
				defer png.destroy(line_img)
				rect_img, rok := la_render(t, .Rectangle, rect_b, {fill = LA_INK}, scale)
				if !rok { return }
				defer png.destroy(rect_img)
				painted := la_count(line_img, LA_INK)
				// Odd widths at 1x straddle a pixel centre on one edge:
				// one row (or column) per stroke unit either way.
				want := int((upright ? f32(60) : f32(80)) * scale) * int(width * scale)
				testing.expectf(t, painted == want, "%s: %d ink pixels, want %d", ctx, painted, want)
				testing.expectf(t, la_same(line_img, rect_img), "%s: line differs from its rectangle", ctx)
			}
		}
	}
}

// Dashed level and upright lines paint dashes inside the solid band and
// leave the gaps clear.
@(test)
test_axis_lines_dashed_at_1x_and_2x :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	for scale in ([?]f32{1, 2}) {
		for width in ([?]f32{1, 2, 3}) {
			for upright in ([?]bool{false, true}) {
				// Start 0 runs 80 units from the canvas edge. Start 3 moves
				// the line off the edge and runs 74 units, so its last dash
				// ends at the line's end (#336).
				for start in ([?]int{0, 3}) {
					// Dashes at 0-10, 16-26, 32-42, 48-58, 64-74 from the start.
					line_b := dagda.Rect{f32(20 + start), 40, f32(80 - 2 * start), 0}
					end := dagda.Point{1, 0}
					if upright {
						line_b = {60, f32(start), 0, f32(80 - 2 * start)}
						end = {0, 1}
					}
					ctx := fmt.tprintf("scale %v width %v upright %v start %v", scale, width, upright, start)
					solid, sok := la_render(t, .Line, line_b, {stroke = LA_INK, stroke_width = width, end = end}, scale)
					if !sok { return }
					defer png.destroy(solid)
					dashed, dok := la_render(t, .Line, line_b, {stroke = LA_INK, stroke_width = width, end = end, dash_length = 10, dash_gap = 6}, scale)
					if !dok { return }
					defer png.destroy(dashed)
					// Every dashed pixel is either untouched or as the solid line.
					inside := true
					for y in 0 ..< dashed.height {
						for x in 0 ..< dashed.width {
							d := la_pixel(dashed, x, y)
							if d != LA_BG && d != la_pixel(solid, x, y) { inside = false }
						}
					}
					testing.expectf(t, inside, "%s: dashed paints outside the solid band", ctx)
					// The band across the line, in device pixels, from the solid line.
					s := int(scale)
					band := int(width * scale)
					along0 := (upright ? 0 : 20) + start
					ink :: proc(img: ^image.Image, upright: bool, along, across: int) -> dagda.Color {
						return upright ? la_pixel(img, across, along) : la_pixel(img, along, across)
					}
					lo := -1
					across_n := upright ? solid.width : solid.height
					for j in 0 ..< across_n {
						if ink(solid, upright, (along0 + 5) * s, j) == LA_INK { lo = j; break }
					}
					centre := (upright ? 60 : 40) * s
					testing.expectf(t, lo >= centre - band && lo <= centre, "%s: band starts at %d", ctx, lo)
					for k in 0 ..< 5 {
						dash_mid := (along0 + k * 16 + 5) * s
						gap_mid := (along0 + k * 16 + 13) * s
						for j in 0 ..< band {
							testing.expectf(t, ink(dashed, upright, dash_mid, lo + j) == LA_INK,
								"%s: dash %d at across %d is %v", ctx, k, lo + j, ink(dashed, upright, dash_mid, lo + j))
							if k * 16 + 13 < 80 - 2 * start { // the gap is on the line
								testing.expectf(t, ink(dashed, upright, gap_mid, lo + j) == LA_BG,
									"%s: gap %d at across %d is %v", ctx, k, lo + j, ink(dashed, upright, gap_mid, lo + j))
							}
						}
						testing.expectf(t, ink(dashed, upright, dash_mid, lo - 1) == LA_BG && ink(dashed, upright, dash_mid, lo + band) == LA_BG,
							"%s: dash %d is wider than the stroke", ctx, k)
						// Whole-pixel dashes (#320): every dash, the first one
						// included, is exactly 10 units long on every row of the
						// band, so each renderer covers the same pixels.
						for j in 0 ..< band {
							d0 := (along0 + k * 16) * s
							run := 0
							for p in max(d0 - s, 0) ..< d0 + 12 * s {
								if ink(dashed, upright, p, lo + j) == LA_INK { run += 1 }
							}
							testing.expectf(t, run == 10 * s, "%s: dash %d row %d is %d pixels long", ctx, k, j, run)
						}
					}
				}
			}
		}
	}
}

// A level line rotated 90 degrees paints as the upright line; one at 30
// degrees paints a band. Lines with zero height and width (a point) paint a
// square dot.
@(test)
test_axis_lines_rotated_and_point :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	for scale in ([?]f32{1, 2}) {
		rotated, rok := la_render(t, .Line, {20, 40, 80, 0}, {stroke = LA_INK, stroke_width = 4, end = {1, 0}}, scale, angle = 90)
		if !rok { return }
		defer png.destroy(rotated)
		upright, uok := la_render(t, .Line, {60, 0, 0, 80}, {stroke = LA_INK, stroke_width = 4, end = {0, 1}}, scale)
		if !uok { return }
		defer png.destroy(upright)
		testing.expectf(t, la_same(rotated, upright), "%vx: level line at 90 degrees differs from the upright line", scale)

		slanted, sok := la_render(t, .Line, {20, 40, 80, 0}, {stroke = LA_INK, stroke_width = 4, end = {1, 0}}, scale, angle = 30)
		if !sok { return }
		defer png.destroy(slanted)
		n := la_count(slanted, LA_INK)
		// About 80 x 4 units of band, minus whatever the box cuts at the ends.
		lo := int(0.9 * 80 * 4 * scale * scale)
		hi := int(1.05 * 80 * 4 * scale * scale)
		testing.expectf(t, n >= lo && n <= hi, "%vx: 30-degree line paints %d pixels, want %d..%d", scale, n, lo, hi)

		dot, dok := la_render(t, .Line, {60, 40, 0, 0}, {stroke = LA_INK, stroke_width = 4}, scale)
		if !dok { return }
		defer png.destroy(dot)
		testing.expectf(t, la_count(dot, LA_INK) == int(16 * scale * scale), "%vx: dot paints %d pixels", scale, la_count(dot, LA_INK))
	}
}

// A level line on the canvas's top edge keeps only the half of its stroke
// inside the canvas: the letterbox above it is untouched.
@(test)
test_axis_line_at_canvas_edge_keeps_parent_clip :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	for scale in ([?]f32{1, 2}) {
		// A 120 x 100 window fits the 120 x 80 canvas at scale 1 with a
		// 10-point letterbox above and below.
		img, ok := la_render(t, .Line, {0, 0, 120, 0}, {stroke = LA_INK, stroke_width = 6, end = {1, 0}}, scale, window = {120, 100})
		if !ok { return }
		defer png.destroy(img)
		s := int(scale)
		top := 10 * s
		// The letterbox colour follows the system appearance (light on the
		// Linux and Windows CI runners), so read it from the window's first
		// row, 10 points clear of the line, instead of assuming the dark one.
		letterbox := la_pixel(img, 60 * s, 0)
		testing.expectf(t, letterbox != LA_INK && letterbox != LA_BG, "%vx: the first row is not letterbox: %v", scale, letterbox)
		for row in 0 ..< top {
			testing.expectf(t, la_pixel(img, 60 * s, row) == letterbox, "%vx: stroke spills into the letterbox at row %d: %v", scale, row, la_pixel(img, 60 * s, row))
		}
		testing.expectf(t, la_pixel(img, 60 * s, top) == LA_INK && la_pixel(img, 60 * s, top + 3 * s - 1) == LA_INK,
			"%vx: the inner half of the stroke is missing", scale)
		testing.expectf(t, la_pixel(img, 60 * s, top + 3 * s) == LA_BG, "%vx: stroke too thick inside: %v", scale, la_pixel(img, 60 * s, top + 3 * s))
		testing.expectf(t, la_count(img, LA_INK) == 120 * 3 * s * s, "%vx: %d ink pixels", scale, la_count(img, LA_INK))
	}
}

@(private = "file")
LA_Shadow_App :: struct {
	elements: [4]dagda.Canvas_Element,
	n:        int,
}

@(private = "file")
la_shadow_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	a := (^LA_Shadow_App)(user_data)
	return {size = {120, 80}, elements = a.elements[:a.n]}
}

// A level line between two shadowed cards (#310): the first card's shadow
// lies under the line, the second card's shadow over it. Shadows of
// consecutive cards may be composited together, but the line's painted
// rectangle must stop the second shadow from joining the first, so it
// still darkens the line drawn before it.
@(test)
test_axis_line_between_shadows :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	SOFT :: dagda.Color{0, 0, 0, 160}
	for scale in ([?]f32{1, 2}) {
		a: LA_Shadow_App
		a.elements = {
			{info = {id = 1, role = "bg"}, kind = .Rectangle, bounds = {0, 0, 120, 80}},
			{info = {id = 2, role = "upper"}, kind = .Rectangle, bounds = {20, 10, 80, 20}},
			{info = {id = 3, role = "line"}, kind = .Line, bounds = {10, 40, 100, 0}},
			{info = {id = 4, role = "lower"}, kind = .Rectangle, bounds = {20, 50, 80, 20}},
		}
		graphics := [?]Graphic{
			{id = 1, fill = LA_BG},
			{id = 2, fill = {240, 240, 240, 255}, shadow = {offset = {0, 6}, blur = 8, color = SOFT}},
			{id = 3, stroke = LA_INK, stroke_width = 2, end = {1, 0}},
			{id = 4, fill = {240, 240, 240, 255}, shadow = {offset = {0, -14}, blur = 2, color = SOFT}},
		}
		render :: proc(t: ^testing.T, a: ^LA_Shadow_App, n: int, graphics: []Graphic, scale: f32) -> (^image.Image, bool) {
			a.n = n
			png_bytes, ok := render_png(la_shadow_canvas, a, {120, 80}, {graphics = graphics}, scale = scale)
			if !testing.expect(t, ok) { return nil, false }
			defer delete(png_bytes)
			img, err := png.load_from_bytes(png_bytes, {.alpha_add_if_missing})
			if !testing.expect(t, err == nil) { return nil, false }
			return img, true
		}
		with_line, ok := render(t, &a, 4, graphics[:], scale)
		if !ok { return }
		defer png.destroy(with_line)
		s := int(scale)
		// Outside the lower card's shadow (x 15..18) the line is pure ink.
		testing.expectf(t, la_pixel(with_line, 12 * s, 40 * s) == LA_INK, "%vx: line end %v", scale, la_pixel(with_line, 12 * s, 40 * s))
		// Under the lower card's upward shadow the ink is darkened.
		mid := la_pixel(with_line, 60 * s, 40 * s)
		testing.expectf(t, mid != LA_INK && mid.r < LA_INK.r && mid.r > 0, "%vx: shadow over the line %v", scale, mid)
		// Without the line, the shadows are the same away from its band.
		a.elements[2] = a.elements[3]
		graphics[2] = graphics[3]
		without, wok := render(t, &a, 3, graphics[:3], scale)
		if !wok { return }
		defer png.destroy(without)
		same := true
		for y in 0 ..< with_line.height {
			if y >= 39 * s && y < 41 * s { continue }
			for x in 0 ..< with_line.width {
				if la_pixel(with_line, x, y) != la_pixel(without, x, y) { same = false }
			}
		}
		testing.expectf(t, same, "%vx: the line changed pixels outside its stroke band", scale)
	}
}
