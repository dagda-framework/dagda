#+test
package sdlhost

import "core:mem"
import "core:sync"
import "core:testing"
import sdl "vendor:sdl3"

@(private = "file")
Cache_Shape :: struct {
	bounds:  sdl.FRect,
	g:       Graphic,
	ellipse: bool,
	sx, sy:  f32,
	clip:    sdl.Rect,
}

@(private = "file")
cache_shapes :: proc() -> []Cache_Shape {
	full := sdl.Rect{0, 0, 200, 160}
	shapes := [?]Cache_Shape{
		// A card, a pill button and a badge, at whole and fractional offsets.
		{{10, 10, 120, 40}, {fill = {40, 110, 220, 255}, corner_radius = 8}, false, 1, 1, full},
		{{10.25, 60.5, 120, 40}, {fill = {40, 110, 220, 255}, corner_radius = 8}, false, 1, 1, full},
		{{14.75, 104.125, 64, 24}, {fill = {250, 250, 252, 255}, stroke = {200, 200, 210, 255}, stroke_width = 1, corner_radius = 12}, false, 1, 1, full},
		{{140.5, 12.3, 18, 18}, {fill = {230, 60, 60, 255}}, true, 1, 1, full},
		// Translucent fill and stroke, at output scale 2.
		{{20.5, 20.5, 60, 30}, {fill = {255, 255, 255, 120}, stroke = {0, 0, 0, 90}, stroke_width = 1.5, corner_radius = 6}, false, 2, 2, full},
		// Continuous corners, and an ellipse with a capped radius.
		{{100, 70, 80, 50}, {fill = {20, 160, 90, 255}, corner_radius = 14, corner_style = .Continuous}, false, 1, 1, full},
		{{120.4, 120.6, 60, 30}, {fill = {90, 40, 200, 255}, corner_radius = 8}, true, 1, 1, full},
		// Cut by clips through the curve, the straight side and both.
		{{10, 10, 120, 40}, {fill = {40, 110, 220, 255}, corner_radius = 8}, false, 1, 1, {0, 0, 200, 14}},
		{{10.25, 60.5, 120, 40}, {fill = {40, 110, 220, 255}, corner_radius = 8}, false, 1, 1, {13, 63, 50, 30}},
		{{140.5, 12.3, 18, 18}, {fill = {230, 60, 60, 255}}, true, 1, 1, {146, 0, 4, 200}},
	}
	out := make([]Cache_Shape, len(shapes), context.temp_allocator)
	copy(out, shapes[:])
	return out
}

@(private = "file")
cache_paint :: proc(ren: ^sdl.Renderer, surf: ^sdl.Surface, shapes: []Cache_Shape, shift: [2]f32) -> []u8 {
	_ = sdl.SetRenderDrawColor(ren, 28, 30, 36, 255)
	_ = sdl.RenderClear(ren)
	_ = sdl.SetRenderDrawBlendMode(ren, sdl.BLENDMODE_BLEND)
	for s in shapes {
		b := s.bounds
		b.x += shift.x
		b.y += shift.y
		clip := s.clip
		clip.x += i32(shift.x)
		clip.y += i32(shift.y)
		draw_contour(ren, b, s.g, s.ellipse, s.sx, s.sy, intersect_sdl_rect(clip, canvas_outer_rect(b)))
	}
	_ = sdl.RenderPresent(ren)
	n := int(surf.pitch) * int(surf.h)
	out := make([]u8, n, context.temp_allocator)
	mem.copy(raw_data(out), surf.pixels, n)
	return out
}

// Kept contour fills paint exactly the pixels a fresh computation does,
// including when the same shape is drawn again at another whole-pixel
// position or cut by another clip.
@(test)
test_contour_cache_matches_fresh :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	surf := sdl.CreateSurface(260, 220, .RGBA32)
	if !testing.expect(t, surf != nil) { return }
	defer sdl.DestroySurface(surf)
	ren := sdl.CreateSoftwareRenderer(surf)
	if !testing.expect(t, ren != nil) { return }
	defer sdl.DestroyRenderer(ren)
	contour_cache_clear()
	defer contour_cache_disabled = false

	shapes := cache_shapes()
	shifts := [?][2]f32{{0, 0}, {0, 37}, {23, -5}, {0, 0}}
	for shift, i in shifts {
		contour_cache_disabled = true
		fresh := cache_paint(ren, surf, shapes, shift)
		contour_cache_disabled = false
		hits := contour_cache.hits
		kept := cache_paint(ren, surf, shapes, shift)
		testing.expectf(t, mem.compare(fresh, kept) == 0, "shift %v: kept fills paint other pixels than a fresh computation", shift)
		if i > 0 {
			// Every shape was kept on the first pass; moving it by whole
			// pixels or clipping it differently reuses it.
			testing.expectf(t, contour_cache.hits - hits == len(shapes), "shift %v: %d of %d shapes reused", shift, contour_cache.hits - hits, len(shapes))
		}
	}

	// Another fraction of a pixel is another shape.
	misses := contour_cache.misses
	_ = cache_paint(ren, surf, shapes[:1], {0.5, 0})
	testing.expect_value(t, contour_cache.misses, misses + 1)
}

// A shape is keyed by everything its fills depend on.
@(test)
test_contour_cache_keys_colour_and_band :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	surf := sdl.CreateSurface(80, 60, .RGBA32)
	if !testing.expect(t, surf != nil) { return }
	defer sdl.DestroySurface(surf)
	ren := sdl.CreateSoftwareRenderer(surf)
	if !testing.expect(t, ren != nil) { return }
	defer sdl.DestroyRenderer(ren)
	contour_cache_clear()

	base := Cache_Shape{{4.5, 4.5, 60, 30}, {fill = {40, 110, 220, 255}, corner_radius = 8}, false, 1, 1, {0, 0, 80, 60}}
	variants := [?]Cache_Shape{base, base, base, base}
	variants[1].g.fill = {41, 110, 220, 255}
	variants[2].g.stroke, variants[2].g.stroke_width = {0, 0, 0, 255}, 2
	variants[3].g.corner_radius = 9
	misses := contour_cache.misses
	for v in variants {
		contour_cache_disabled = true
		fresh := cache_paint(ren, surf, []Cache_Shape{v}, {})
		contour_cache_disabled = false
		kept := cache_paint(ren, surf, []Cache_Shape{v}, {})
		testing.expect(t, mem.compare(fresh, kept) == 0)
	}
	testing.expect_value(t, contour_cache.misses - misses, len(variants))
}
