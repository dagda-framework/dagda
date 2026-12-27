#+test
package sdlhost

import "core:log"
import "core:math"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

@(private = "file")
fill_set :: proc(pix: []u8, w, x, y: int, col: dagda.Color) {
	off := (y * w + x) * 4
	pix[off + 0] = col.r
	pix[off + 1] = col.g
	pix[off + 2] = col.b
	pix[off + 3] = col.a
}

@(private = "file")
fill_get :: proc(pix: []u8, w, x, y: int) -> dagda.Color {
	off := (y * w + x) * 4
	return {pix[off + 0], pix[off + 1], pix[off + 2], pix[off + 3]}
}

RED :: dagda.Color{200, 30, 30, 255}
BLU :: dagda.Color{30, 30, 200, 255}
GRN :: dagda.Color{30, 180, 30, 255}

// 4x4 checker: red where (x+y) is even, blue otherwise.
@(private = "file")
checker_pixels :: proc(pix: []u8) {
	for y in 0 ..< 4 {
		for x in 0 ..< 4 {
			fill_set(pix, 4, x, y, (x + y) % 2 == 0 ? RED : BLU)
		}
	}
}

// 12x12 frame: 4px corners red, edges green, centre shades by column.
@(private = "file")
frame_pixels :: proc(pix: []u8) {
	for y in 0 ..< 12 {
		for x in 0 ..< 12 {
			cx := x < 4 || x >= 8
			cy := y < 4 || y >= 8
			col: dagda.Color
			switch {
			case cx && cy:
				col = RED
			case cx || cy:
				col = GRN
			case:
				col = {u8(40 + (x - 4) * 40), u8(40 + (y - 4) * 40), 90, 255}
			}
			fill_set(pix, 12, x, y, col)
		}
	}
}

@(test)
test_image_fill_scale_and_natural_size :: proc(t: ^testing.T) {
	testing.expect_value(t, image_effective_scale(0), f32(1))
	testing.expect_value(t, image_effective_scale(-2), f32(1))
	testing.expect_value(t, image_effective_scale(2), f32(2))
	w, h := image_natural_size(Cached_Image{width = 16, height = 8, scale = 2})
	testing.expect_value(t, w, f32(8))
	testing.expect_value(t, h, f32(4))
	w1, _ := image_natural_size(Cached_Image{width = 16, height = 8})
	testing.expect_value(t, w1, f32(16))
}

@(test)
test_image_fill_slice_axis_insets_scale_and_shrink :: proc(t: ^testing.T) {
	// Insets in pixels, divided by scale: 8px at 2x is 4 points.
	axis := slice_axis(20, 24, 8, 8, 2)
	testing.expect_value(t, axis.dest_left, f32(4))
	testing.expect_value(t, axis.dest_right, f32(4))
	src, region := slice_axis_src(axis, 2, false)
	testing.expect_value(t, region, 0)
	testing.expect_value(t, src, f32(4)) // half-way through the 8px corner

	// Element (6pt) smaller than corners (4+4pt): corners scale to 3pt each.
	small := slice_axis(6, 12, 4, 4, 1)
	testing.expect_value(t, small.dest_left, f32(3))
	testing.expect_value(t, small.dest_right, f32(3))
	src2, region2 := slice_axis_src(small, 1.5, false)
	testing.expect_value(t, region2, 0)
	testing.expect_value(t, src2, f32(2))

	// Invalid and oversized insets clamp into the image.
	bad := slice_axis(10, 12, -4, 99, 1)
	testing.expect(t, bad.src_left == 0 && bad.src_right > 0 && bad.src_left + bad.src_right <= 12.001)
}

@(test)
test_image_fill_tile_raster_at_scales_and_fractional_origin :: proc(t: ^testing.T) {
	pix: [4 * 4 * 4]u8
	checker_pixels(pix[:])
	item := Cached_Image{width = 4, height = 4, pixels = pix[:], scale = 1}
	g := Graphic{id = 1, image_id = 1, image_fit = .Tile}

	for scale in ([?]f32{1, 1.5, 2}) {
		// Element 6pt wide at this scale, fractional origin.
		w := int(6 * scale)
		out := make([]u8, w * w * 4)
		defer delete(out)
		rasterize_image_fill(out, w, w, 0, 0, item, g, {0.5, 0.25, f32(w), f32(w)}, 0, 0, scale, scale, 0, 1)
		// No gaps: every pixel is one of the checker colours (no seams).
		for y in 0 ..< w {
			for x in 0 ..< w {
				col := fill_get(out, w, x, y)
				testing.expect(t, col == RED || col == BLU)
			}
		}
		// Anchored top-left: the first source pixel covers the first tile.
		testing.expect_value(t, fill_get(out, w, 0, 0), RED)
	}
	// Exact 1x pattern: row 0 is R B R B R B repeating every 4.
	w := 10
	out := make([]u8, w * w * 4)
	defer delete(out)
	rasterize_image_fill(out, w, w, 0, 0, item, g, {0, 0, 10, 10}, 0, 0, 1, 1, 0, 1)
	expect_row := [10]dagda.Color{RED, BLU, RED, BLU, RED, BLU, RED, BLU, RED, BLU}
	for x in 0 ..< w {
		testing.expect_value(t, fill_get(out, w, x, 0), expect_row[x])
		testing.expect_value(t, fill_get(out, w, x, 1), x % 2 == 0 ? BLU : RED)
	}
}

@(test)
test_image_fill_tile_2x_natural_size :: proc(t: ^testing.T) {
	// 8x8 source at scale 2 has a 4pt natural size, so it tiles like the
	// 4x4 scale-1 checker when its pixels are 2x2 blocks of that checker.
	pix: [8 * 8 * 4]u8
	for y in 0 ..< 8 {
		for x in 0 ..< 8 {
			fill_set(pix[:], 8, x, y, (x / 2 + y / 2) % 2 == 0 ? RED : BLU)
		}
	}
	item := Cached_Image{width = 8, height = 8, pixels = pix[:], scale = 2}
	g := Graphic{id = 1, image_id = 1, image_fit = .Tile}
	out := make([]u8, 9 * 9 * 4)
	defer delete(out)
	rasterize_image_fill(out, 9, 9, 0, 0, item, g, {0, 0, 9, 9}, 0, 0, 1, 1, 0, 1)
	testing.expect_value(t, fill_get(out, 9, 0, 0), RED)
	testing.expect_value(t, fill_get(out, 9, 1, 0), BLU)
	testing.expect_value(t, fill_get(out, 9, 4, 0), RED) // second tile
	testing.expect_value(t, fill_get(out, 9, 5, 0), BLU)
}

@(test)
test_image_fill_nine_slice_raster_sizes :: proc(t: ^testing.T) {
	pix: [12 * 12 * 4]u8
	frame_pixels(pix[:])
	item := Cached_Image{width = 12, height = 12, pixels = pix[:], scale = 1}
	g := Graphic{
		id = 1, image_id = 1, image_fit = .Nine_Slice,
		slice_left = 4, slice_top = 4, slice_right = 4, slice_bottom = 4,
	}
	// Large element: corners stay 4px, centre stretches.
	out := make([]u8, 24 * 20 * 4)
	defer delete(out)
	rasterize_image_fill(out, 24, 20, 0, 0, item, g, {0, 0, 24, 20}, 0, 0, 1, 1, 0, 1)
	testing.expect_value(t, fill_get(out, 24, 0, 0), RED)
	testing.expect_value(t, fill_get(out, 24, 23, 19), RED)
	testing.expect_value(t, fill_get(out, 24, 12, 0), GRN)  // top edge
	testing.expect_value(t, fill_get(out, 24, 0, 10), GRN)  // left edge
	centre := fill_get(out, 24, 12, 10)
	testing.expect(t, centre.b == 90 && centre.a == 255)

	// Element smaller than the corners (6x6 < 8): only corners, shrunk.
	small := make([]u8, 6 * 6 * 4)
	defer delete(small)
	rasterize_image_fill(small, 6, 6, 0, 0, item, g, {0, 0, 6, 6}, 0, 0, 1, 1, 0, 1)
	for y in 0 ..< 6 {
		for x in 0 ..< 6 {
			testing.expect_value(t, fill_get(small, 6, x, y), RED)
		}
	}

	// Tiled centre repeats the 4px centre instead of stretching it.
	gt := g
	gt.slice_tile_center = true
	tiled := make([]u8, 20 * 20 * 4)
	defer delete(tiled)
	rasterize_image_fill(tiled, 20, 20, 0, 0, item, gt, {0, 0, 20, 20}, 0, 0, 1, 1, 0, 1)
	// Centre starts at (4,4): source centre columns 4..7 then repeat.
	testing.expect_value(t, fill_get(tiled, 20, 4, 4), fill_get(tiled, 20, 8, 4))
	testing.expect(t, fill_get(tiled, 20, 4, 4) != fill_get(tiled, 20, 5, 4))
	testing.expect_value(t, fill_get(tiled, 20, 0, 0), RED)
	testing.expect_value(t, fill_get(tiled, 20, 4, 0), GRN)
}

@(test)
test_image_fill_raster_corner_radius_opacity_rotation :: proc(t: ^testing.T) {
	pix: [4 * 4 * 4]u8
	checker_pixels(pix[:])
	item := Cached_Image{width = 4, height = 4, pixels = pix[:], scale = 1}
	g := Graphic{id = 1, image_id = 1, image_fit = .Tile, corner_radius = 6}

	out := make([]u8, 20 * 20 * 4)
	defer delete(out)
	rasterize_image_fill(out, 20, 20, 0, 0, item, g, {0, 0, 20, 20}, 6, 6, 1, 1, 0, 0.5)
	testing.expect_value(t, fill_get(out, 20, 0, 0), dagda.Color{}) // rounded corner clipped
	centre := fill_get(out, 20, 10, 10)
	testing.expect(t, centre.a == 127 || centre.a == 128) // opacity applied

	// Rotated 180 degrees, the checker pattern flips.
	rot := make([]u8, 4 * 4 * 4)
	defer delete(rot)
	gr := Graphic{id = 1, image_id = 1, image_fit = .Tile}
	rasterize_image_fill(rot, 4, 4, 0, 0, item, gr, {0, 0, 4, 4}, 0, 0, 1, 1, 180, 1)
	testing.expect_value(t, fill_get(rot, 4, 0, 0), RED)
	testing.expect_value(t, fill_get(rot, 4, 3, 0), BLU)
}

@(test)
test_image_fill_host_zoom_scales_tile :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	surface := sdl.CreateSurface(64, 64, .RGBA32)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	r := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, r != nil) { return }
	defer sdl.DestroyRenderer(r)

	checker: [4 * 4 * 4]u8
	checker_pixels(checker[:])
	elems := [1]dagda.Canvas_Element{
		{info = {1, "tile"}, kind = .Image, bounds = {0, 0, 32, 32}},
	}
	graphics := [1]Graphic{{id = 1, image_id = 10, image_fit = .Tile}}
	sources := [1]Image_Source{{id = 10, format = .RGBA, width = 4, height = 4, bytes = checker[:]}}
	zoom := dagda.Canvas_Zoom{scale = 2, pan = {0, 0}, region = {0, 0, 64, 64}}
	app := Fill_Host_App{elems = elems[:]}
	h := Host{renderer = r, viewport = {64, 64}}
	defer {
		image_fill_cache_destroy(&h.image_fill_cache)
		destroy_image_cache(&h)
		delete(h.rotations)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}
	h.app.user_data = &app
	h.app.canvas = fill_host_canvas
	h.app.canvas_zoom = &zoom
	h.app.images = sources[:]
	h.app.graphics = graphics[:]
	if !testing.expect(t, host_rebuild_frame(&h)) { return }
	host_draw(&h)
	testing.expect(t, sdl.FlushRenderer(r))
	read :: proc(surface: ^sdl.Surface, x, y: i32) -> dagda.Color {
		c: sdl.Color
		_ = sdl.ReadSurfacePixel(surface, x, y, &c.r, &c.g, &c.b, &c.a)
		return {c.r, c.g, c.b, c.a}
	}
	// At 2x zoom each 1pt source pixel is 2 device pixels, tile repeats at 8.
	testing.expect_value(t, read(surface, 0, 0), RED)
	testing.expect_value(t, read(surface, 1, 0), RED)
	testing.expect_value(t, read(surface, 2, 0), BLU)
	testing.expect_value(t, read(surface, 8, 0), RED)
}

@(test)
test_image_fill_host_translucent_blends_over_backdrop :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	surface := sdl.CreateSurface(32, 32, .RGBA32)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	r := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, r != nil) { return }
	defer sdl.DestroyRenderer(r)

	semi: [2 * 2 * 4]u8
	for i in 0 ..< 4 {
		semi[i * 4 + 0] = 0
		semi[i * 4 + 1] = 200
		semi[i * 4 + 2] = 255
		semi[i * 4 + 3] = 128
	}
	elems := [2]dagda.Canvas_Element{
		{info = {1, "bg"}, kind = .Rectangle, bounds = {0, 0, 32, 32}},
		{info = {2, "tile"}, kind = .Image, bounds = {0, 0, 32, 32}},
	}
	graphics := [2]Graphic{
		{id = 1, fill = {200, 40, 40, 255}},
		{id = 2, image_id = 10, image_fit = .Tile},
	}
	sources := [1]Image_Source{{id = 10, format = .RGBA, width = 2, height = 2, bytes = semi[:]}}
	app := Fill_Host_App{elems = elems[:]}
	h := Host{renderer = r, viewport = {32, 32}}
	defer {
		image_fill_cache_destroy(&h.image_fill_cache)
		destroy_image_cache(&h)
		delete(h.rotations)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}
	h.app.user_data = &app
	h.app.canvas = fill_host_canvas
	h.app.images = sources[:]
	h.app.graphics = graphics[:]
	// fill_host_canvas reports a 64x64 canvas; this surface is 32x32, so
	// the fitted canvas is scaled down and the tile still covers it.
	if !testing.expect(t, host_rebuild_frame(&h)) { return }
	host_draw(&h)
	testing.expect(t, sdl.FlushRenderer(r))
	c: sdl.Color
	testing.expect(t, sdl.ReadSurfacePixel(surface, 8, 8, &c.r, &c.g, &c.b, &c.a))
	// Half-alpha cyan over red: roughly (100, 120, 147).
	testing.expect(t, int(c.r) > 85 && int(c.r) < 115 && int(c.g) > 105 && int(c.g) < 135 && int(c.b) > 130 && int(c.b) < 165)
	testing.expect_value(t, c.a, u8(255))
	testing.expect(t, len(h.image_fill_cache.entries) >= 1)
}

@(test)
test_image_fill_lazy_pixel_copy_only_for_tiled :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	surface := sdl.CreateSurface(64, 64, .RGBA32)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	r := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, r != nil) { return }
	defer sdl.DestroyRenderer(r)

	checker: [4 * 4 * 4]u8
	checker_pixels(checker[:])
	frame: [12 * 12 * 4]u8
	frame_pixels(frame[:])
	// Stretch-only, Fit-only and Tile/Nine_Slice images share the host.
	elems := [4]dagda.Canvas_Element{
		{info = {1, "stretch"}, kind = .Image, bounds = {0, 0, 16, 16}},
		{info = {2, "fit"}, kind = .Image, bounds = {16, 0, 16, 16}},
		{info = {3, "tile"}, kind = .Image, bounds = {0, 16, 32, 16}},
		{info = {4, "slice"}, kind = .Image, bounds = {32, 16, 32, 16}},
	}
	graphics := [4]Graphic{
		{id = 1, image_id = 10, image_fit = .Stretch},
		{id = 2, image_id = 11, image_fit = .Fit},
		{id = 3, image_id = 12, image_fit = .Tile},
		{id = 4, image_id = 13, image_fit = .Nine_Slice, slice_left = 4, slice_top = 4, slice_right = 4, slice_bottom = 4},
	}
	sources := [4]Image_Source{
		{id = 10, format = .RGBA, width = 4, height = 4, bytes = checker[:]},
		{id = 11, format = .RGBA, width = 4, height = 4, bytes = checker[:]},
		{id = 12, format = .RGBA, width = 4, height = 4, bytes = checker[:]},
		{id = 13, format = .RGBA, width = 12, height = 12, bytes = frame[:]},
	}
	app := Fill_Host_App{elems = elems[:]}
	h := Host{renderer = r, viewport = {64, 64}}
	defer {
		image_fill_cache_destroy(&h.image_fill_cache)
		destroy_image_cache(&h)
		delete(h.rotations)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}
	h.app.user_data = &app
	h.app.canvas = fill_host_canvas
	h.app.images = sources[:]
	h.app.graphics = graphics[:]
	if !testing.expect(t, host_rebuild_frame(&h)) { return }
	host_draw(&h)
	testing.expect(t, sdl.FlushRenderer(r))
	if !testing.expect_value(t, len(h.image_cache), 4) { return }
	by_id := make(map[u64]Cached_Image)
	defer delete(by_id)
	for item in h.image_cache { by_id[item.id] = item }
	// Stretch and Fit hold no CPU pixel copy.
	testing.expect(t, by_id[10].pixels == nil)
	testing.expect(t, len(by_id[10].pixels) == 0)
	testing.expect(t, by_id[11].pixels == nil)
	testing.expect(t, len(by_id[11].pixels) == 0)
	// Tile and Nine_Slice created their copies lazily on first draw.
	testing.expect(t, by_id[12].pixels != nil)
	testing.expect_value(t, len(by_id[12].pixels), 4 * 4 * 4)
	testing.expect(t, by_id[13].pixels != nil)
	testing.expect_value(t, len(by_id[13].pixels), 12 * 12 * 4)
	// The tiled copy matches the source and is reused, not re-decoded, on redraw.
	tile_ptr := raw_data(by_id[12].pixels)
	testing.expect(t, by_id[12].pixels[0] == checker[0])
	host_draw(&h)
	testing.expect(t, sdl.FlushRenderer(r))
	for item in h.image_cache {
		if item.id == 12 { testing.expect(t, raw_data(item.pixels) == tile_ptr) }
	}
}

@(test)
test_image_fill_alpha_flags_computed_once_and_used :: proc(t: ^testing.T) {
	// Pure flag computation.
	opaque := [8]u8{10, 20, 30, 255, 40, 50, 60, 255}
	below, above := image_alpha_flags(opaque[:])
	testing.expect(t, !below && above)
	semi := [8]u8{10, 20, 30, 128, 40, 50, 60, 255}
	below, above = image_alpha_flags(semi[:])
	testing.expect(t, below && above)
	clear := [8]u8{10, 20, 30, 0, 40, 50, 60, 0}
	below, above = image_alpha_flags(clear[:])
	testing.expect(t, below && !above)
	empty_below, empty_above := image_alpha_flags(nil)
	testing.expect(t, !empty_below && !empty_above)

	// Stored flags drive image_fill_translucent without scanning pixels.
	testing.expect(t, !image_fill_translucent(Cached_Image{has_alpha_below_255 = false, has_alpha_above_0 = true}, 1))
	testing.expect(t, image_fill_translucent(Cached_Image{has_alpha_below_255 = false, has_alpha_above_0 = true}, 0.5))
	testing.expect(t, image_fill_translucent(Cached_Image{has_alpha_below_255 = true, has_alpha_above_0 = true}, 1))
	testing.expect(t, !image_fill_translucent(Cached_Image{has_alpha_below_255 = true, has_alpha_above_0 = false}, 0.5))
	testing.expect(t, image_fill_translucent(Cached_Image{has_alpha_below_255 = true, has_alpha_above_0 = false}, 1))

	// Host path: flags are stored on the cache entry when the lazy copy is made.
	sync.mutex_guard(&sdl_test_mu)
	surface := sdl.CreateSurface(32, 32, .RGBA32)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	r := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, r != nil) { return }
	defer sdl.DestroyRenderer(r)
	semi_img: [2 * 2 * 4]u8
	for i in 0 ..< 4 {
		semi_img[i * 4 + 0] = 0
		semi_img[i * 4 + 1] = 200
		semi_img[i * 4 + 2] = 255
		semi_img[i * 4 + 3] = 128
	}
	opaque_img: [2 * 2 * 4]u8
	for i in 0 ..< 4 {
		opaque_img[i * 4 + 0] = 10
		opaque_img[i * 4 + 1] = 20
		opaque_img[i * 4 + 2] = 30
		opaque_img[i * 4 + 3] = 255
	}
	elems := [2]dagda.Canvas_Element{
		{info = {1, "semi"}, kind = .Image, bounds = {0, 0, 16, 16}},
		{info = {2, "opaque"}, kind = .Image, bounds = {16, 0, 16, 16}},
	}
	graphics := [2]Graphic{
		{id = 1, image_id = 20, image_fit = .Tile},
		{id = 2, image_id = 21, image_fit = .Tile},
	}
	sources := [2]Image_Source{
		{id = 20, format = .RGBA, width = 2, height = 2, bytes = semi_img[:]},
		{id = 21, format = .RGBA, width = 2, height = 2, bytes = opaque_img[:]},
	}
	app := Fill_Host_App{elems = elems[:]}
	h := Host{renderer = r, viewport = {32, 32}}
	defer {
		image_fill_cache_destroy(&h.image_fill_cache)
		destroy_image_cache(&h)
		delete(h.rotations)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}
	h.app.user_data = &app
	h.app.canvas = fill_host_canvas
	h.app.images = sources[:]
	h.app.graphics = graphics[:]
	if !testing.expect(t, host_rebuild_frame(&h)) { return }
	host_draw(&h)
	testing.expect(t, sdl.FlushRenderer(r))
	if !testing.expect_value(t, len(h.image_cache), 2) { return }
	for item in h.image_cache {
		switch item.id {
		case 20:
			testing.expect(t, item.has_alpha_below_255)
			testing.expect(t, item.has_alpha_above_0)
			testing.expect(t, image_fill_translucent(item, 1))
			testing.expect(t, image_fill_translucent(item, 0.5))
		case 21:
			testing.expect(t, !item.has_alpha_below_255)
			testing.expect(t, item.has_alpha_above_0)
			testing.expect(t, !image_fill_translucent(item, 1))
			testing.expect(t, image_fill_translucent(item, 0.5))
		}
	}
	// Mutating the cached pixels after the copy must not change the stored
	// decision: the second draw (a cache hit) still uses the stored flags.
	for &item in h.image_cache {
		if item.id == 21 {
			for i := 3; i < len(item.pixels); i += 4 { item.pixels[i] = 0 }
			testing.expect(t, !image_fill_translucent(item, 1))
		}
	}
}

@(private = "file")
Fill_Host_App :: struct {
	elems: []dagda.Canvas_Element,
}

@(private = "file")
fill_host_canvas :: proc(data: rawptr) -> dagda.Canvas {
	a := (^Fill_Host_App)(data)
	return {size = {64, 64}, elements = a.elems}
}

@(test)
test_image_fill_host_pixels_tile_nine_slice_and_rounded :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	surface := sdl.CreateSurface(64, 64, .RGBA32)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	r := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, r != nil) { return }
	defer sdl.DestroyRenderer(r)

	checker: [4 * 4 * 4]u8
	checker_pixels(checker[:])
	frame: [12 * 12 * 4]u8
	frame_pixels(frame[:])

	elems := [3]dagda.Canvas_Element{
		{info = {1, "tile"}, kind = .Image, bounds = {0, 0, 32, 32}},
		{info = {2, "frame"}, kind = .Image, bounds = {32, 0, 32, 24}},
		{info = {3, "round"}, kind = .Image, bounds = {32, 32, 32, 32}},
	}
	graphics := [3]Graphic{
		{id = 1, image_id = 10, image_fit = .Tile},
		{id = 2, image_id = 11, image_fit = .Nine_Slice, slice_left = 4, slice_top = 4, slice_right = 4, slice_bottom = 4},
		{id = 3, image_id = 10, image_fit = .Tile, corner_radius = 10},
	}
	sources := [2]Image_Source{
		{id = 10, format = .RGBA, width = 4, height = 4, bytes = checker[:]},
		{id = 11, format = .RGBA, width = 12, height = 12, bytes = frame[:]},
	}
	app := Fill_Host_App{elems = elems[:]}
	h := Host{renderer = r, viewport = {64, 64}}
	defer {
		image_fill_cache_destroy(&h.image_fill_cache)
		destroy_image_cache(&h)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}
	h.app.user_data = &app
	h.app.canvas = fill_host_canvas
	h.app.images = sources[:]
	h.app.graphics = graphics[:]
	if !testing.expect(t, host_rebuild_frame(&h)) { return }
	host_draw(&h)
	testing.expect(t, sdl.FlushRenderer(r))
	read :: proc(surface: ^sdl.Surface, x, y: i32) -> dagda.Color {
		c: sdl.Color
		_ = sdl.ReadSurfacePixel(surface, x, y, &c.r, &c.g, &c.b, &c.a)
		return {c.r, c.g, c.b, c.a}
	}
	testing.expect_value(t, read(surface, 0, 0), RED)
	testing.expect_value(t, read(surface, 1, 0), BLU)
	testing.expect_value(t, read(surface, 4, 0), RED) // second tile, no seam
	testing.expect_value(t, read(surface, 32, 0), RED) // nine-slice corner
	testing.expect_value(t, read(surface, 48, 0), GRN) // top edge
	testing.expect(t, read(surface, 48, 12).b == 90)   // centre
	// Rounded tile: corner pixel is not the tile (background), centre is.
	testing.expect(t, read(surface, 32, 32) != RED && read(surface, 32, 32) != BLU)
	testing.expect(t, read(surface, 48, 48) == RED || read(surface, 48, 48) == BLU)
	// Cached on the second draw.
	testing.expect(t, len(h.image_fill_cache.entries) >= 2)
	host_draw(&h)
	testing.expect(t, sdl.FlushRenderer(r))
	testing.expect_value(t, read(surface, 4, 0), RED)
}

// --- Software against GPU parity (#311) ------------------------------------
//
// Modelled on the shadow parity test (#310). Helpers carry an image_fill_gpu_
// prefix so the two test files can merge without duplicate symbols.

@(private = "file")
IMAGE_FILL_GPU_W :: 480
@(private = "file")
IMAGE_FILL_GPU_H :: 320
@(private = "file")
IMAGE_FILL_GPU_BG :: dagda.Color{232, 236, 242, 255}

@(private = "file")
Image_Fill_Gpu_Case :: struct {
	name:   string,
	bounds: dagda.Rect, // logical points
}

// One element per case, each in its own region so a mismatch names it.
@(private = "file")
IMAGE_FILL_GPU_CASES := [6]Image_Fill_Gpu_Case{
	{"opaque tile", {20, 20, 100, 70}},
	{"translucent tile", {140, 20, 100, 70}},
	{"nine-slice stretched centre", {260, 20, 90, 70}},
	{"nine-slice tiled centre", {370, 20, 90, 70}},
	{"rounded tile", {20, 140, 130, 110}},
	{"rotated tile", {210, 160, 140, 90}},
}

@(private = "file")
Image_Fill_Gpu_Scene :: struct {
	checker:   [4 * 4 * 4]u8,
	frame:     [12 * 12 * 4]u8,
	semi:      [3 * 3 * 4]u8,
	elements:  [7]dagda.Canvas_Element,
	graphics:  [7]Graphic,
	sources:   [3]Image_Source,
	rotations: [1]dagda.Element_Rotation,
}

@(private = "file")
image_fill_gpu_scene_init :: proc(s: ^Image_Fill_Gpu_Scene) {
	checker_pixels(s.checker[:])
	frame_pixels(s.frame[:])
	// 3x3 image with several partial alphas, so the translucent tile takes
	// the gradient_blend_exact path and every blend weight is exercised.
	alphas := [9]u8{128, 64, 200, 255, 0, 153, 32, 180, 99}
	for i in 0 ..< 9 {
		s.semi[i * 4 + 0] = u8(20 + i * 25)
		s.semi[i * 4 + 1] = u8(200 - i * 17)
		s.semi[i * 4 + 2] = u8(90 + i * 13)
		s.semi[i * 4 + 3] = alphas[i]
	}
	c := IMAGE_FILL_GPU_CASES
	s.elements = {
		{info = {1, "bg"}, kind = .Rectangle, bounds = {0, 0, IMAGE_FILL_GPU_W, IMAGE_FILL_GPU_H}},
		{info = {2, "fill.opaque"}, kind = .Image, bounds = c[0].bounds},
		{info = {3, "fill.translucent"}, kind = .Image, bounds = c[1].bounds},
		{info = {4, "fill.slice"}, kind = .Image, bounds = c[2].bounds},
		{info = {5, "fill.slice_tiled"}, kind = .Image, bounds = c[3].bounds},
		{info = {6, "fill.rounded"}, kind = .Image, bounds = c[4].bounds},
		{info = {7, "fill.rotated"}, kind = .Image, bounds = c[5].bounds},
	}
	s.graphics = {
		{id = 1, fill = IMAGE_FILL_GPU_BG},
		{id = 2, image_id = 10, image_fit = .Tile},
		{id = 3, image_id = 12, image_fit = .Tile},
		{id = 4, image_id = 11, image_fit = .Nine_Slice, slice_left = 4, slice_top = 4, slice_right = 4, slice_bottom = 4},
		{id = 5, image_id = 11, image_fit = .Nine_Slice, slice_left = 4, slice_top = 4, slice_right = 4, slice_bottom = 4, slice_tile_center = true},
		{id = 6, image_id = 10, image_fit = .Tile, corner_radius = 18},
		{id = 7, image_id = 10, image_fit = .Tile},
	}
	s.sources = {
		{id = 10, format = .RGBA, width = 4, height = 4, bytes = s.checker[:]},
		{id = 11, format = .RGBA, width = 12, height = 12, bytes = s.frame[:]},
		{id = 12, format = .RGBA, width = 3, height = 3, bytes = s.semi[:]},
	}
	s.rotations = {{id = 7, angle_degrees = 25}}
}

@(private = "file")
image_fill_gpu_canvas :: proc(data: rawptr) -> dagda.Canvas {
	s := (^Image_Fill_Gpu_Scene)(data)
	return {size = {IMAGE_FILL_GPU_W, IMAGE_FILL_GPU_H}, elements = s.elements[:]}
}

@(private = "file")
image_fill_gpu_destroy :: proc(h: ^Host) {
	image_fill_cache_destroy(&h.image_fill_cache)
	destroy_image_cache(h)
	gradient_cache_destroy(&h.gradient_cache)
	delete(h.gradients)
	delete(h.gradient_stops)
	delete(h.rotations)
	delete(h.label_styles)
	delete(h.button_styles)
	delete(h.toggle_buttons)
	delete(h.driver_menu_checks)
	delete(h.driver_menu_tree)
	delete(h.driver_menu_labels)
	delete(h.driver_menu_access_keys)
	delete(h.menu_walk_levels)
	menu_submenu_index_destroy(&h.submenu_index)
	dagda.frame_destroy(&h.driver_frame)
	dagda.frame_destroy(&h.frame)
}

// image_fill_gpu_render paints the scene on renderer under a 480 x 320
// logical viewport and returns the host, which the caller destroys.
@(private = "file")
image_fill_gpu_render :: proc(t: ^testing.T, h: ^Host, s: ^Image_Fill_Gpu_Scene, renderer: ^sdl.Renderer) -> bool {
	h.renderer = renderer
	h.viewport = {IMAGE_FILL_GPU_W, IMAGE_FILL_GPU_H}
	h.app = {
		title     = "image-fill-gpu",
		width     = IMAGE_FILL_GPU_W,
		height    = IMAGE_FILL_GPU_H,
		user_data = s,
		canvas    = image_fill_gpu_canvas,
		graphics  = s.graphics[:],
		images    = s.sources[:],
		rotations = s.rotations[:],
	}
	if !testing.expect(t, host_rebuild_frame(h)) {
		image_fill_gpu_destroy(h)
		return false
	}
	host_draw(h)
	testing.expect(t, sdl.FlushRenderer(renderer))
	return true
}

@(private = "file")
image_fill_gpu_px :: proc(surface: ^sdl.Surface, x, y: i32) -> dagda.Color {
	r, g, b, a: u8
	_ = sdl.ReadSurfacePixel(surface, x, y, &r, &g, &b, &a)
	return {r, g, b, 255}
}

// Software against a GPU renderer: every pixel equal at 1x and 2x, with the
// difference count reported per case. Runs when DAGDA_GPU_RENDERER names an
// SDL render driver (metal, opengl, vulkan, direct3d11, ...) and
// SDL_VIDEODRIVER can open a window for it, for example
// SDL_VIDEODRIVER=cocoa DAGDA_GPU_RENDERER=metal on macOS (with
// -define:ODIN_TEST_INLINE=true, since Cocoa windows open on the main
// thread only) or SDL_VIDEODRIVER=offscreen DAGDA_GPU_RENDERER=opengl on
// Linux. Otherwise it logs why it did not run. 2x is a 2x output under the
// same logical viewport, as on a high-density display.
@(test)
test_image_fill_gpu_parity :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	gpu := os.get_env("DAGDA_GPU_RENDERER", context.temp_allocator)
	if len(gpu) == 0 {
		log.infof("skipped: set DAGDA_GPU_RENDERER (and SDL_VIDEODRIVER) to compare a GPU renderer")
		return
	}
	if !sdl.Init({.VIDEO}) {
		// macOS opens windows on the main thread only: add
		// -define:ODIN_TEST_INLINE=true there.
		log.warnf("skipped: SDL_Init(VIDEO) failed: %s", sdl.GetError())
		return
	}
	defer sdl.Quit()
	s: Image_Fill_Gpu_Scene
	image_fill_gpu_scene_init(&s)
	for scale in 1 ..= 2 {
		w := i32(IMAGE_FILL_GPU_W * scale)
		h_px := i32(IMAGE_FILL_GPU_H * scale)
		// Software reference.
		surface := sdl.CreateSurface(w, h_px, .RGBA8888)
		if !testing.expect(t, surface != nil) { return }
		defer sdl.DestroySurface(surface)
		sw := sdl.CreateSoftwareRenderer(surface)
		if !testing.expect(t, sw != nil) { return }
		h1: Host
		ok1 := image_fill_gpu_render(t, &h1, &s, sw)
		if !ok1 { sdl.DestroyRenderer(sw); return }
		image_fill_gpu_destroy(&h1)
		sdl.DestroyRenderer(sw)

		// The GPU renderer on a hidden window of the same pixel size.
		window := sdl.CreateWindow("image-fill-gpu", w, h_px, {.HIDDEN})
		if window == nil {
			log.warnf("skipped: CreateWindow: %s", sdl.GetError())
			return
		}
		defer sdl.DestroyWindow(window)
		cname := strings.clone_to_cstring(gpu, context.temp_allocator)
		gr := sdl.CreateRenderer(window, cname)
		if gr == nil {
			log.warnf("skipped: CreateRenderer(%s): %s", gpu, sdl.GetError())
			return
		}
		defer sdl.DestroyRenderer(gr)
		ow, oh: i32
		testing.expect(t, sdl.GetCurrentRenderOutputSize(gr, &ow, &oh))
		if !testing.expectf(t, ow == w && oh == h_px, "GPU output %dx%d, want %dx%d", ow, oh, w, h_px) { return }
		h2: Host
		ok2 := image_fill_gpu_render(t, &h2, &s, gr)
		if !ok2 { return }
		defer image_fill_gpu_destroy(&h2)
		area := sdl.Rect{0, 0, w, h_px}
		read := sdl.RenderReadPixels(gr, &area)
		if !testing.expectf(t, read != nil, "RenderReadPixels: %s", sdl.GetError()) { return }
		defer sdl.DestroySurface(read)

		// Per case: compare the device-pixel box around its (rotated) bounds.
		for c in IMAGE_FILL_GPU_CASES {
			b := c.bounds
			pad: f32 = c.name == "rotated tile" ? 40 : 0
			x0 := i32(max(math.floor((b.x - pad) * f32(scale)), 0))
			y0 := i32(max(math.floor((b.y - pad) * f32(scale)), 0))
			x1 := min(i32(math.ceil((b.x + b.width + pad) * f32(scale))), w)
			y1 := min(i32(math.ceil((b.y + b.height + pad) * f32(scale))), h_px)
			diffs := 0
			painted := 0
			first: [2]i32
			for y in y0 ..< y1 {
				for x in x0 ..< x1 {
					if image_fill_gpu_px(surface, x, y) != IMAGE_FILL_GPU_BG { painted += 1 }
					if image_fill_gpu_px(read, x, y) != image_fill_gpu_px(surface, x, y) {
						if diffs == 0 { first = {x, y} }
						diffs += 1
					}
				}
			}
			// The software reference painted the fill, so equality is not two
			// empty frames agreeing.
			testing.expectf(t, painted * 4 > int((x1 - x0) * (y1 - y0)), "%s %dx %s: software painted only %d pixels",
				gpu, scale, c.name, painted)
			testing.expectf(t, diffs == 0, "%s %dx %s: %d pixels differ from software, first at %v: %v vs %v",
				gpu, scale, c.name, diffs, first, image_fill_gpu_px(read, first.x, first.y), image_fill_gpu_px(surface, first.x, first.y))
			log.infof("%s %dx %s: %d of %d pixels differ (%d painted)", gpu, scale, c.name, diffs, (x1 - x0) * (y1 - y0), painted)
		}
		// And the whole frame.
		diffs := 0
		first: [2]i32
		for y in 0 ..< h_px {
			for x in 0 ..< w {
				if image_fill_gpu_px(read, x, y) != image_fill_gpu_px(surface, x, y) {
					if diffs == 0 { first = {x, y} }
					diffs += 1
				}
			}
		}
		testing.expectf(t, diffs == 0, "%s %dx: %d pixels differ from software, first at %v: %v vs %v",
			gpu, scale, diffs, first, image_fill_gpu_px(read, first.x, first.y), image_fill_gpu_px(surface, first.x, first.y))
		log.infof("%s %dx: whole frame, %d of %d pixels differ", gpu, scale, diffs, w * h_px)
	}
}
