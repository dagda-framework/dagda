#+test
package sdlhost

import "core:math"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

// #312 edges. A rasterized surface's edge pixels carry coverage in their
// alpha at 1x and 2x; interior pixels stay opaque; an axis-aligned shape
// with integer bounds has no partial pixel.

@(private = "file")
EDGE_G0 :: dagda.Color{255, 90, 40, 255}
@(private = "file")
EDGE_G1 :: dagda.Color{40, 70, 210, 255}

@(private = "file")
Edge_Count :: struct {
	opaque, partial, empty: int,
}

@(private = "file")
edge_raster :: proc(t: ^testing.T, ras: ^Surface_Raster, area: sdl.Rect) -> (pixels: []u8, edges: bool) {
	pixels = make([]u8, int(area.w) * int(area.h) * 4)
	edges = surface_raster_pixels(ras, pixels, area)
	return
}

@(private = "file")
edge_count :: proc(pixels: []u8) -> (c: Edge_Count) {
	for i := 3; i < len(pixels); i += 4 {
		switch pixels[i] {
		case 0:
			c.empty += 1
		case 255:
			c.opaque += 1
		case:
			c.partial += 1
		}
	}
	return
}

@(private = "file")
edge_alpha :: proc(pixels: []u8, area: sdl.Rect, x, y: int) -> u8 {
	return pixels[((y - int(area.y)) * int(area.w) + (x - int(area.x))) * 4 + 3]
}

@(private = "file")
edge_rgb :: proc(pixels: []u8, area: sdl.Rect, x, y: int) -> [3]u8 {
	off := ((y - int(area.y)) * int(area.w) + (x - int(area.x))) * 4
	return {pixels[off], pixels[off + 1], pixels[off + 2]}
}

@(test)
test_surface_edge_gradient_ellipse_coverage :: proc(t: ^testing.T) {
	stops := [2]dagda.Gradient_Stop{{0, EDGE_G0}, {1, EDGE_G1}}
	buf: [dagda.SURFACE_MAX_STOPS]dagda.Gradient_Stop
	grad, ok := dagda.gradient_normalize(dagda.Gradient{kind = .Linear, angle_degrees = 90, stops = stops[:]}, buf[:])
	if !testing.expect(t, ok) { return }
	for scale in 1 ..= 2 {
		s := f32(scale)
		b := sdl.FRect{10 * s, 10 * s, 80 * s, 64 * s}
		ras := Surface_Raster{
			kind = .Ellipse, b = b, rx = b.w / 2, ry = b.h / 2,
			surf = {gradient = dagda.Gradient{kind = .Linear, angle_degrees = 90, stops = stops[:]}},
			grad = grad, has_grad = true, sx = s, sy = s, opacity = 1,
		}
		area := canvas_outer_rect(b)
		pixels, edges := edge_raster(t, &ras, area)
		defer delete(pixels)
		testing.expectf(t, edges, "%dx: edge coverage reported", scale)
		c := edge_count(pixels)
		testing.expectf(t, c.partial > 0 && c.opaque > c.partial, "%dx: %v", scale, c)
		// The 45-degree point of the outline cuts its pixel: partial.
		cx, cy := b.x + b.w / 2, b.y + b.h / 2
		ex := int(cx - b.w / 2 * 0.70710678)
		ey := int(cy - b.h / 2 * 0.70710678)
		a := edge_alpha(pixels, area, ex, ey)
		testing.expectf(t, a > 0 && a < 255, "%dx: edge pixel (%d,%d) alpha %d", scale, ex, ey, a)
		// The centre is opaque and the box corner is empty.
		testing.expect_value(t, edge_alpha(pixels, area, int(cx), int(cy)), 255)
		testing.expect_value(t, edge_alpha(pixels, area, int(area.x), int(area.y)), 0)
		// The leftmost pixel of the middle row is the ellipse's own colour,
		// not a stair-step: its alpha is its coverage.
		mid := int(cy)
		left := int(b.x)
		testing.expectf(t, edge_alpha(pixels, area, left, mid) > 0, "%dx: left edge painted", scale)
	}
}

@(test)
test_surface_edge_rounded_bevel_coverage :: proc(t: ^testing.T) {
	bev := dagda.Bevel{light = {250, 240, 230, 255}, dark = {40, 20, 20, 255}, width = 4, kind = .Raised}
	fill := dagda.Color{200, 60, 50, 255}
	for scale in 1 ..= 2 {
		s := f32(scale)
		b := sdl.FRect{8 * s, 8 * s, 120 * s, 56 * s}
		ras := Surface_Raster{
			kind = .Rectangle, b = b, rx = 14 * s, ry = 14 * s,
			surf = {color = fill, bevel = bev}, bev = bev, has_bev = true,
			sx = s, sy = s, opacity = 1,
		}
		area := canvas_outer_rect(b)
		pixels, edges := edge_raster(t, &ras, area)
		defer delete(pixels)
		testing.expectf(t, edges, "%dx: edge coverage reported", scale)
		c := edge_count(pixels)
		testing.expectf(t, c.partial > 0, "%dx: %v", scale, c)
		// Every partial pixel is in a corner square: the straight sides of
		// an integer-bounded rounded rectangle are whole pixels.
		r := int(14 * s)
		x0, y0 := int(b.x), int(b.y)
		x1, y1 := int(b.x + b.w), int(b.y + b.h)
		for y in y0 ..< y1 {
			for x in x0 ..< x1 {
				a := edge_alpha(pixels, area, x, y)
				if a == 0 || a == 255 { continue }
				in_corner := (x < x0 + r || x >= x1 - r) && (y < y0 + r || y >= y1 - r)
				testing.expectf(t, in_corner, "%dx: partial pixel (%d,%d) off the corners", scale, x, y)
			}
		}
		// A top-left corner pixel on the 45-degree line is partial and lit.
		k := f32(14) * s * (1 - 0.70710678)
		cx, cy := int(b.x + k), int(b.y + k)
		a := edge_alpha(pixels, area, cx, cy)
		testing.expectf(t, a > 0 && a < 255, "%dx: corner pixel alpha %d", scale, a)
		// The band's inner boundary in the corner is smoothed too: some
		// opaque pixel there mixes the light band and the fill.
		mixed := false
		for y in y0 ..< y0 + r {
			for x in x0 ..< x0 + r {
				if edge_alpha(pixels, area, x, y) != 255 { continue }
				rgb := edge_rgb(pixels, area, x, y)
				if rgb != {bev.light.r, bev.light.g, bev.light.b} && rgb != {fill.r, fill.g, fill.b} {
					mixed = true
				}
			}
		}
		testing.expectf(t, mixed, "%dx: inner band boundary has mixed pixels", scale)
		// Middle of the left side: whole band pixel, then fill.
		my := int(b.y + b.h / 2)
		testing.expect_value(t, edge_rgb(pixels, area, x0, my), [3]u8{bev.light.r, bev.light.g, bev.light.b})
		testing.expect_value(t, edge_rgb(pixels, area, x0 + int(4 * s), my), [3]u8{fill.r, fill.g, fill.b})
	}
}

@(test)
test_surface_edge_integer_rect_has_no_partial_pixels :: proc(t: ^testing.T) {
	stops := [2]dagda.Gradient_Stop{{0, EDGE_G0}, {1, EDGE_G1}}
	buf: [dagda.SURFACE_MAX_STOPS]dagda.Gradient_Stop
	grad, ok := dagda.gradient_normalize(dagda.Gradient{kind = .Linear, angle_degrees = 30, stops = stops[:]}, buf[:])
	if !testing.expect(t, ok) { return }
	bev := dagda.Bevel{light = {250, 240, 230, 255}, dark = {40, 20, 20, 255}, width = 3, kind = .Inset}
	square := [4]sdl.FPoint{}
	for scale in 1 ..= 2 {
		s := f32(scale)
		b := sdl.FRect{6 * s, 4 * s, 50 * s, 30 * s}
		square = {{b.x, b.y}, {b.x + b.w, b.y}, {b.x + b.w, b.y + b.h}, {b.x, b.y + b.h}}
		for kind in ([2]dagda.Element_Kind{.Rectangle, .Path}) {
			ras := Surface_Raster{
				kind = kind, b = b, poly = kind == .Path ? square[:] : nil,
				surf = {bevel = bev}, grad = grad, has_grad = true, bev = bev, has_bev = true,
				sx = s, sy = s, opacity = 1,
			}
			area := canvas_outer_rect(b)
			pixels, edges := edge_raster(t, &ras, area)
			defer delete(pixels)
			c := edge_count(pixels)
			testing.expectf(t, !edges && c.partial == 0 && c.empty == 0, "%dx %v: %v", scale, kind, c)
		}
	}
}

@(test)
test_surface_edge_rotated_and_path_coverage :: proc(t: ^testing.T) {
	fill := dagda.Color{40, 160, 90, 255}
	bev := dagda.Bevel{light = {250, 240, 230, 255}, dark = {40, 20, 20, 255}, width = 3, kind = .Raised}
	for scale in 1 ..= 2 {
		s := f32(scale)
		// A rotated sharp rectangle and a rotated ellipse.
		b := sdl.FRect{40 * s, 40 * s, 60 * s, 30 * s}
		for kind in ([2]dagda.Element_Kind{.Rectangle, .Ellipse}) {
			ras := Surface_Raster{
				kind = kind, b = b, surf = {color = fill, bevel = bev}, bev = bev, has_bev = true,
				sx = s, sy = s, angle = 25, opacity = 1,
			}
			if kind == .Ellipse {
				ras.rx, ras.ry = b.w / 2, b.h / 2
			}
			aabb := dagda.rotated_aabb({b.x, b.y, b.w, b.h}, 25)
			area := canvas_outer_rect({aabb.x, aabb.y, aabb.width, aabb.height})
			pixels, edges := edge_raster(t, &ras, area)
			defer delete(pixels)
			c := edge_count(pixels)
			testing.expectf(t, edges && c.partial > 0 && c.opaque > 0, "%dx rotated %v: %v", scale, kind, c)
		}
		// A triangle path.
		tb := sdl.FRect{10 * s, 10 * s, 70 * s, 56 * s}
		tri := [3]sdl.FPoint{{tb.x + tb.w / 2, tb.y}, {tb.x + tb.w, tb.y + tb.h}, {tb.x, tb.y + tb.h}}
		ras := Surface_Raster{
			kind = .Path, b = tb, poly = tri[:], surf = {color = fill, bevel = bev}, bev = bev, has_bev = true,
			sx = s, sy = s, opacity = 1,
		}
		area := canvas_outer_rect(tb)
		pixels, edges := edge_raster(t, &ras, area)
		defer delete(pixels)
		c := edge_count(pixels)
		testing.expectf(t, edges && c.partial > 0 && c.opaque > 0, "%dx triangle: %v", scale, c)
		// The bottom edge lies on a pixel boundary: whole pixels there.
		testing.expect_value(t, edge_alpha(pixels, area, int(tb.x + tb.w / 2), int(tb.y + tb.h) - 1), 255)
	}
}

// An opaque rounded surface is drawn as an interior blit plus an exact
// composite of its edge rectangles (surface_draw_split). The window
// pixels equal the raster composited over the backdrop with the exact
// blend, on the first paint and from the cache, at 1x and 2x.
@(test)
test_surface_edge_split_draw_is_exact :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	BACK :: dagda.Color{30, 40, 50, 255}
	bev := dagda.Bevel{light = {250, 240, 230, 255}, dark = {40, 20, 20, 255}, width = 4, kind = .Raised}
	surf := dagda.Surface{color = {200, 60, 50, 255}, bevel = bev}
	for scale in 1 ..= 2 {
		s := f32(scale)
		target := sdl.CreateSurface(i32(200 * scale), i32(120 * scale), .RGBA8888)
		if !testing.expect(t, target != nil) { return }
		defer sdl.DestroySurface(target)
		renderer := sdl.CreateSoftwareRenderer(target)
		if !testing.expect(t, renderer != nil) { return }
		defer sdl.DestroyRenderer(renderer)
		h: Host
		h.renderer = renderer
		defer surface_cache_destroy(&h.surface_cache)
		el := dagda.Resolved_Element{info = {id = 7}, kind = .Rectangle}
		bounds := sdl.FRect{10 * s, 12 * s, 150 * s, 80 * s}
		radius: f32 = 16
		rx, ry := radius * s, radius * s
		area := canvas_outer_rect(bounds)
		ras := Surface_Raster{
			kind = .Rectangle, b = bounds, rx = rx, ry = ry, surf = surf, bev = bev, has_bev = true,
			sx = s, sy = s, opacity = 1,
		}
		want, _ := edge_raster(t, &ras, area)
		defer delete(want)
		for pass in 0 ..< 2 {
			sdl.SetRenderDrawColor(renderer, BACK.r, BACK.g, BACK.b, 255)
			_ = sdl.RenderClear(renderer)
			full := sdl.Rect{0, 0, i32(200 * scale), i32(120 * scale)}
			testing.expect(t, draw_surface_fill(&h, el, bounds, surf, radius, nil, s, s, 0, 1, full))
			_ = sdl.FlushRenderer(renderer)
			entry_ok := false
			for _, e in h.surface_cache.entries {
				entry_ok = e.edge_count > 0 && e.texture != nil
			}
			testing.expectf(t, entry_ok, "%dx pass %d: split cache entry", scale, pass)
			bad := 0
			for y in 0 ..< int(area.h) {
				for x in 0 ..< int(area.w) {
					o := (y * int(area.w) + x) * 4
					sa := f32(want[o + 3]) / 255
					exp := [3]u8{BACK.r, BACK.g, BACK.b}
					for c in 0 ..< 3 {
						exp[c] = u8(clamp(math.floor(f32(want[o + c]) * sa + f32(exp[c]) * (1 - sa) + 0.5), 0, 255))
					}
					r, g, b, a: u8
					_ = sdl.ReadSurfacePixel(target, area.x + i32(x), area.y + i32(y), &r, &g, &b, &a)
					got := [3]u8{r, g, b}
					if got != exp {
						bad += 1
					}
				}
			}
			testing.expectf(t, bad == 0, "%dx pass %d: %d pixels differ from the exact composite", scale, pass, bad)
		}
	}
}
