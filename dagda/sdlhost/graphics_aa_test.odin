#+test
package sdlhost

import "core:image"
import "core:image/png"
import "core:sync"
import "core:testing"
import "dagda:dagda"

// Anti-aliased filled curves (#300): a switch track (38 x 22, radius 11)
// and knob (18 x 18 ellipse) rendered with render_png at output scale 1 and
// 2, so both the device-scale conversion and the edge coverage are covered.

@(private = "file")
AA_BG :: dagda.Color{28, 30, 36, 255}
@(private = "file")
AA_TRACK :: dagda.Color{40, 110, 220, 255}
@(private = "file")
AA_KNOB :: dagda.Color{245, 246, 250, 255}
@(private = "file")
AA_SLIVER :: dagda.Color{255, 255, 255, 255}

@(private = "file")
AA_App :: struct {
	elements: [4]dagda.Canvas_Element,
	graphics: [4]Graphic,
}

@(private = "file")
aa_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	a := (^AA_App)(user_data)
	a.elements = {
		{info = {id = 1, role = "bg"}, kind = .Rectangle, bounds = {0, 0, 80, 50}},
		{info = {id = 2, role = "track"}, kind = .Rectangle, bounds = {20, 14, 38, 22}},
		{info = {id = 3, role = "knob"}, kind = .Ellipse, bounds = {22, 16, 18, 18}},
		// 0.4 px wide: no pixel centre lies inside it.
		{info = {id = 4, role = "sliver"}, kind = .Ellipse, bounds = {66.3, 2, 0.4, 12}},
	}
	a.graphics = {
		{id = 1, fill = AA_BG},
		{id = 2, fill = AA_TRACK, corner_radius = 11},
		{id = 3, fill = AA_KNOB},
		{id = 4, fill = AA_SLIVER},
	}
	return {size = {80, 50}, elements = a.elements[:]}
}

@(private = "file")
aa_pixel :: proc(img: ^image.Image, x, y: int) -> dagda.Color {
	i := (y * img.width + x) * 4
	p := img.pixels[i:]
	return {p[0], p[1], p[2], p[3]}
}

// strictly_between: every channel lies strictly between a and b where they
// differ, so the pixel is a blend of the two and equals neither.
@(private = "file")
strictly_between :: proc(c, a, b: dagda.Color) -> bool {
	chans := [3][3]u8{{c.r, a.r, b.r}, {c.g, a.g, b.g}, {c.b, a.b, b.b}}
	moved := false
	for ch in chans {
		lo, hi := min(ch[1], ch[2]), max(ch[1], ch[2])
		if ch[0] < lo || ch[0] > hi { return false }
		if lo != hi && ch[0] != lo && ch[0] != hi { moved = true }
	}
	return moved && c != a && c != b
}

// first_change scans row y from x0 to the right and returns the first pixel
// that is not `from`.
@(private = "file")
first_change :: proc(img: ^image.Image, x0, y: int, from: dagda.Color) -> (dagda.Color, int) {
	for x in x0 ..< img.width {
		c := aa_pixel(img, x, y)
		if c != from { return c, x }
	}
	return from, -1
}

@(test)
test_curved_fill_edges_blend_at_1x_and_2x :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: AA_App
	_ = aa_canvas(&a)
	for scale in ([?]int{1, 2}) {
		png_bytes, ok := render_png(aa_canvas, &a, {80, 50}, {graphics = a.graphics[:]}, scale = f32(scale))
		if !testing.expect(t, ok) { return }
		defer delete(png_bytes)
		img, err := png.load_from_bytes(png_bytes, {.alpha_add_if_missing})
		if !testing.expect(t, err == nil) { return }
		defer png.destroy(img)
		s := scale

		// Fully covered interiors keep their exact colours.
		testing.expectf(t, aa_pixel(img, 31*s, 25*s) == AA_KNOB, "%dx knob centre %v", s, aa_pixel(img, 31*s, 25*s))
		testing.expectf(t, aa_pixel(img, 50*s, 25*s) == AA_TRACK, "%dx track interior %v", s, aa_pixel(img, 50*s, 25*s))
		// Outside the declared bounds, and in the bounds' corner pixel
		// that the curve misses entirely, the background is untouched.
		testing.expectf(t, aa_pixel(img, 20*s-1, 25*s) == AA_BG, "%dx left of track %v", s, aa_pixel(img, 20*s-1, 25*s))
		testing.expectf(t, aa_pixel(img, 58*s, 25*s) == AA_BG, "%dx right of track %v", s, aa_pixel(img, 58*s, 25*s))
		testing.expectf(t, aa_pixel(img, 20*s, 14*s) == AA_BG, "%dx track corner %v", s, aa_pixel(img, 20*s, 14*s))

		// Curved edges: scanning a row through the 45-degree part of each
		// curve, the first pixel that changes colour is a blend of the two
		// sides. A solid stair-stepped outline jumps straight to the shape
		// colour and fails.
		// Track's rounded left end against the canvas (cap centre 31,25).
		ty := 17*s + s/2
		c, x := first_change(img, 18*s, ty, AA_BG)
		testing.expectf(t, x >= 0 && strictly_between(c, AA_BG, AA_TRACK), "%dx track end at (%d,%d) is %v", s, x, ty, c)
		// Track's rounded right end, scanning leftwards from outside.
		for xr := 60*s; xr > 40*s; xr -= 1 {
			cr := aa_pixel(img, xr, ty)
			if cr != AA_BG {
				testing.expectf(t, strictly_between(cr, AA_BG, AA_TRACK), "%dx track right end at (%d,%d) is %v", s, xr, ty, cr)
				break
			}
		}
		// Knob against the track (knob centre 31,25, radius 9).
		ky := 19*s + s/2
		kc, kx := first_change(img, 22*s, ky, AA_TRACK)
		testing.expectf(t, kx >= 0 && strictly_between(kc, AA_TRACK, AA_KNOB), "%dx knob edge at (%d,%d) is %v", s, kx, ky, kc)

		// A sliver narrower than half a pixel still paints its share,
		// lighter than the background but well short of the fill.
		sx := 66 * s
		sc := aa_pixel(img, sx, 8*s)
		testing.expectf(t, strictly_between(sc, AA_BG, AA_SLIVER), "%dx sliver pixel is %v", s, sc)
		testing.expectf(t, aa_pixel(img, sx-1, 8*s) == AA_BG && aa_pixel(img, sx+s, 8*s) == AA_BG, "%dx sliver spills beyond its pixels", s)
	}
}

@(test)
test_contour_edge_color_mixes_stroke_and_fill :: proc(t: ^testing.T) {
	fill := dagda.Color{0, 0, 200, 255}
	stroke := dagda.Color{200, 0, 0, 255}
	// Fully inside the inner contour: fill. Fully in the band: stroke.
	c, ok := contour_edge_color(1, 1, fill, stroke)
	testing.expect(t, ok && c == fill)
	c, ok = contour_edge_color(1, 0, fill, stroke)
	testing.expect(t, ok && c == stroke)
	// Half outside, half band: stroke at half alpha.
	c, ok = contour_edge_color(0.5, 0, fill, stroke)
	testing.expect(t, ok && c == dagda.Color{200, 0, 0, 128})
	// Whole pixel covered, half band half fill: an opaque mix.
	c, ok = contour_edge_color(1, 0.5, fill, stroke)
	testing.expect(t, ok && c == dagda.Color{100, 0, 100, 255})
	// No coverage, or transparent colours: nothing to paint.
	_, ok = contour_edge_color(0, 0, fill, stroke)
	testing.expect(t, !ok)
	_, ok = contour_edge_color(0.5, 0.5, {}, {})
	testing.expect(t, !ok)
}
