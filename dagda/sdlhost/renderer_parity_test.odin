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

@(test)
test_snap_fill_rect_pixel_centre_rule :: proc(t: ^testing.T) {
	// Whole-pixel rectangles are unchanged.
	r, ok := snap_fill_rect({10, 20, 30, 40})
	testing.expectf(t, ok && r == {10, 20, 30, 40}, "whole pixels: got %v ok=%v", r, ok)

	// Fractional x = n + 0.25, n + 0.5, n + 0.75 under the pixel-centre rule.
	r, ok = snap_fill_rect({20.25, 10, 12, 8})
	testing.expectf(t, ok && r == {20, 10, 12, 8}, "n+0.25: got %v ok=%v", r, ok)

	r, ok = snap_fill_rect({20.5, 10, 12, 8})
	testing.expectf(t, ok && r == {20, 10, 12, 8}, "n+0.5: got %v ok=%v", r, ok)

	r, ok = snap_fill_rect({20.75, 10, 12, 8})
	testing.expectf(t, ok && r == {21, 10, 12, 8}, "n+0.75: got %v ok=%v", r, ok)

	// At 2x scale, n+0.25 -> 2n+0.5, n+0.5 -> 2n+1.0, n+0.75 -> 2n+1.5.
	r, ok = snap_fill_rect({40.5, 20, 24, 16})
	testing.expectf(t, ok && r == {40, 20, 24, 16}, "2x n+0.25: got %v ok=%v", r, ok)

	r, ok = snap_fill_rect({41.0, 20, 24, 16})
	testing.expectf(t, ok && r == {41, 20, 24, 16}, "2x n+0.5: got %v ok=%v", r, ok)

	r, ok = snap_fill_rect({41.5, 20, 24, 16})
	testing.expectf(t, ok && r == {41, 20, 24, 16}, "2x n+0.75: got %v ok=%v", r, ok)

	// Controls gallery toolbar separator (#329) and bevelled toggle button.
	r, ok = snap_fill_rect({167.6, 7, 1, 30})
	testing.expectf(t, ok && r == {168, 7, 1, 30}, "toolbar sep: got %v ok=%v", r, ok)

	r, ok = snap_fill_rect({174.6, 8, 66.5, 28})
	testing.expectf(t, ok && r == {175, 8, 66, 28}, "bevelled toggle: got %v ok=%v", r, ok)

	// Adjacent fractional rectangles meet without gap or overlap.
	for split in ([?]f32{50.0, 50.25, 50.5, 50.75}) {
		left, ok_l := snap_fill_rect({10, 0, split - 10, 10})
		right, ok_r := snap_fill_rect({split, 0, 90 - split, 10})
		testing.expectf(t, ok_l && ok_r && left.x + left.w == right.x,
			"seam at %v: left=%v right=%v", split, left, right)
	}

	// Sub-pixel sliver with no pixel centre returns false; one covering a centre returns 1 px.
	_, ok = snap_fill_rect({10.6, 5, 0.2, 10})
	testing.expect(t, !ok)
	r, ok = snap_fill_rect({10.4, 5, 0.2, 10})
	testing.expectf(t, ok && r == {10, 5, 1, 10}, "sliver over centre: got %v ok=%v", r, ok)

	// Non-positive or non-finite bounds return false.
	_, ok = snap_fill_rect({0, 0, 0, 10})
	testing.expect(t, !ok)
	_, ok = snap_fill_rect({0, 0, -5, 10})
	testing.expect(t, !ok)
	nan := math.nan_f32()
	inf := math.inf_f32(1)
	_, ok = snap_fill_rect({nan, 0, 10, 10})
	testing.expect(t, !ok)
	_, ok = snap_fill_rect({inf, 0, 10, 10})
	testing.expect(t, !ok)
}

@(test)
test_fill_and_stroke_rect_snapped :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		testing.fail_now(t, "SDL_Init(VIDEO) failed")
	}
	defer sdl.Quit()

	surf := sdl.CreateSurface(64, 32, .RGBA32)
	if !testing.expect(t, surf != nil) { return }
	defer sdl.DestroySurface(surf)
	r := sdl.CreateSoftwareRenderer(surf)
	if !testing.expect(t, r != nil) { return }
	defer sdl.DestroyRenderer(r)

	bg := [3]u8{20, 30, 40}
	sdl.SetRenderDrawColor(r, bg[0], bg[1], bg[2], 255)
	sdl.RenderClear(r)

	// Fractional opaque fill at x=10.6, w=4 -> [11, 15).
	fill_col := [3]u8{200, 100, 50}
	sdl.SetRenderDrawColor(r, fill_col[0], fill_col[1], fill_col[2], 255)
	fill_rect_snapped(r, {10.6, 4.4, 4, 8})

	// Sub-pixel sliver with no pixel centre ([20.6, 20.8)) paints nothing.
	sdl.SetRenderDrawColor(r, 255, 0, 0, 255)
	fill_rect_snapped(r, {20.6, 4, 0.2, 8})

	// Fractional border at x=30.6, y=4.6, w=10, h=8 -> [31, 41) x [5, 13).
	border_col := [3]u8{240, 240, 255}
	sdl.SetRenderDrawColor(r, border_col[0], border_col[1], border_col[2], 255)
	stroke_rect_snapped(r, {30.6, 4.6, 10, 8})

	// Translucent snapped fill uses RenderFillRect with normal blending.
	_ = sdl.SetRenderDrawBlendMode(r, sdl.BLENDMODE_BLEND)
	sdl.SetRenderDrawColor(r, 255, 255, 255, 128)
	fill_rect_snapped(r, {48.75, 4.25, 6, 8})

	sdl.RenderPresent(r)

	// Check opaque snapped fill boundaries [11, 15).
	testing.expect_value(t, parity_px_at(surf, 10, 8), bg)
	testing.expect_value(t, parity_px_at(surf, 11, 8), fill_col)
	testing.expect_value(t, parity_px_at(surf, 14, 8), fill_col)
	testing.expect_value(t, parity_px_at(surf, 15, 8), bg)

	// Check sub-pixel sliver painted nothing.
	testing.expect_value(t, parity_px_at(surf, 20, 8), bg)
	testing.expect_value(t, parity_px_at(surf, 21, 8), bg)

	// Check snapped border [31, 41) x [5, 13).
	testing.expect_value(t, parity_px_at(surf, 30, 8), bg)
	testing.expect_value(t, parity_px_at(surf, 31, 5), border_col)
	testing.expect_value(t, parity_px_at(surf, 40, 12), border_col)
	testing.expect_value(t, parity_px_at(surf, 35, 8), bg)
	testing.expect_value(t, parity_px_at(surf, 41, 8), bg)

	// Check translucent snapped fill [49, 55).
	testing.expect_value(t, parity_px_at(surf, 48, 8), bg)
	blended := parity_px_at(surf, 49, 8)
	testing.expectf(t, blended[0] > bg[0] && blended[0] < 255, "translucent fill not blended: %v", blended)
	testing.expect_value(t, parity_px_at(surf, 55, 8), bg)
}

@(private = "file")
PARITY_W :: 360
@(private = "file")
PARITY_H :: 240

@(private = "file")
Parity_Scene :: struct {
	toggled:  bool,
	elements: [12]dagda.Canvas_Element,
	graphics: [12]Graphic,
}

@(private = "file")
parity_build_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	s := (^Parity_Scene)(user_data)
	s.elements = {
		// Background (#E8ECF2, from #319)
		{info = {id = 1, role = "bg"}, kind = .Rectangle, bounds = {0, 0, PARITY_W, PARITY_H}},
		// Filled rounded rect (160x100, radius 12, white on #E8ECF2 — #319)
		{info = {id = 2, role = "rounded"}, kind = .Rectangle, bounds = {12, 12, 160, 100}},
		// Filled ellipse (160x100, white on #E8ECF2 — #319)
		{info = {id = 3, role = "ellipse"}, kind = .Ellipse, bounds = {184, 12, 160, 100}},
		// Stroked rounded rect straddling tile edge x=64, y=128
		{info = {id = 4, role = "stroked.rounded"}, kind = .Rectangle, bounds = {20, 122, 80, 36}},
		// Translucent rounded rect overlapping rounded rect and background
		{info = {id = 5, role = "alpha.rounded"}, kind = .Rectangle, bounds = {112, 100, 96, 58}},
		// Fractional non-raster rectangle fills at n+0.25, n+0.5, n+0.75 (#329)
		{info = {id = 6, role = "frac.25"}, kind = .Rectangle, bounds = {20.25, 174.25, 30, 24}},
		{info = {id = 7, role = "frac.50"}, kind = .Rectangle, bounds = {60.5, 174.5, 30, 24}},
		{info = {id = 8, role = "frac.75"}, kind = .Rectangle, bounds = {100.75, 174.75, 30, 24}},
		// 1px fractional toolbar separator (#329: x=167.6, w=1)
		{info = {id = 9, role = "frac.sep"}, kind = .Rectangle, bounds = {167.6, 174, 1, 30}},
		// Translucent sharp scrim overlapping ellipse and translucent rounded rect
		{info = {id = 10, role = "alpha.scrim"}, kind = .Rectangle, bounds = {180.25, 92.75, 70, 68}},
		// Unstyled fractional button with snapped fill and border (#329)
		{info = {id = 11, role = "frac.btn"}, kind = .Button, bounds = {196.6, 174.4, 58.5, 28}},
		// Small toggleable badge for partial-repaint verification (#363)
		{info = {id = 12, role = "badge"}, kind = .Rectangle, bounds = {270, 174, 48, 28}},
	}
	badge_fill := s.toggled ? dagda.Color{40, 110, 220, 255} : dagda.Color{190, 65, 55, 255}
	s.graphics = {
		{id = 1, fill = {0xE8, 0xEC, 0xF2, 255}},
		{id = 2, fill = {255, 255, 255, 255}, corner_radius = 12},
		{id = 3, fill = {255, 255, 255, 255}},
		{id = 4, fill = {42, 48, 59, 255}, stroke = {30, 58, 110, 255}, stroke_width = 1, corner_radius = 8},
		{id = 5, fill = {40, 110, 220, 160}, corner_radius = 10},
		{id = 6, fill = {0, 0, 128, 255}},
		{id = 7, fill = {30, 120, 70, 255}},
		{id = 8, fill = {160, 60, 40, 255}},
		{id = 9, fill = {52, 59, 72, 255}},
		{id = 10, fill = {0, 0, 0, 128}},
		{id = 11},
		{id = 12, fill = badge_fill, corner_radius = 8},
	}
	return {size = {PARITY_W, PARITY_H}, elements = s.elements[:]}
}

@(private = "file")
parity_host_destroy :: proc(h: ^Host) {
	damage_destroy(&h.damage)
	gradient_cache_destroy(&h.gradient_cache)
	surface_cache_destroy(&h.surface_cache)
	shadow_cache_destroy(&h.shadow_cache)
	delete(h.shadows)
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

@(private = "file")
parity_px_at :: proc(s: ^sdl.Surface, x, y: i32) -> [3]u8 {
	r, g, b, a: u8
	sdl.ReadSurfacePixel(s, x, y, &r, &g, &b, &a)
	return {r, g, b}
}

@(private = "file")
parity_px_diff :: proc(a, b: [3]u8) -> int {
	return max(
		abs(int(a[0]) - int(b[0])),
		abs(int(a[1]) - int(b[1])),
		abs(int(a[2]) - int(b[2])),
	)
}

@(private = "file")
parity_render_host :: proc(t: ^testing.T, h: ^Host, s: ^Parity_Scene, r: ^sdl.Renderer, partial: bool) -> bool {
	_ = parity_build_canvas(s)
	h^ = Host{
		renderer = r,
		viewport = {PARITY_W, PARITY_H},
		app = {
			user_data = s,
			canvas    = parity_build_canvas,
			graphics  = s.graphics[:],
		},
	}
	damage_init(&h.damage, false)
	h.damage.check_enabled = true
	h.damage.check_record_only = true
	if !testing.expect(t, host_rebuild_frame(h)) {
		parity_host_destroy(h)
		h^ = {}
		return false
	}
	host_draw(h)
	if partial {
		s.toggled = !s.toggled
		if !testing.expect(t, host_rebuild_frame(h)) {
			parity_host_destroy(h)
			h^ = {}
			return false
		}
		host_draw(h)
		testing.expectf(t, !h.damage.last_failure.failed, "damage check mismatch at (%d,%d)",
			h.damage.last_failure.pixel_x, h.damage.last_failure.pixel_y)
	}
	return true
}

// Software vs GPU parity for fractional rectangle snapping (#329) and bounded
// anti-aliased edge / translucent fill tolerance (#319), at 1x and 2x, for
// both full and partial dirty-region repaints (#363).
//
// Asserts:
//   - 0 differing pixels in every opaque snapped rectangle interior and its
//     snapped-edge boundary columns (frac.25, frac.50, frac.75, frac.sep,
//     frac.btn) and in opaque shape interiors (rounded, ellipse, stroked, badge).
//   - At most 1 level per channel difference elsewhere over the whole frame
//     (anti-aliased contour edges and translucent fills).
//   - Fails explicitly when DAGDA_GPU_RENDERER is set and no renderer can be made.
//
// Run with DAGDA_GPU_RENDERER=metal (macOS: SDL_VIDEODRIVER=cocoa -define:ODIN_TEST_INLINE=true)
// or DAGDA_GPU_RENDERER=opengl (Linux: SDL_VIDEODRIVER=offscreen -define:ODIN_TEST_INLINE=true).
@(test)
test_renderer_parity_gpu :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	gpu := os.get_env("DAGDA_GPU_RENDERER", context.temp_allocator)
	if len(gpu) == 0 {
		log.infof("skipped: set DAGDA_GPU_RENDERER (and SDL_VIDEODRIVER) to compare a GPU renderer")
		return
	}
	if !sdl.Init({.VIDEO}) {
		testing.expectf(t, false, "DAGDA_GPU_RENDERER=%s set, but SDL_Init(VIDEO) failed: %s", gpu, sdl.GetError())
		return
	}
	defer sdl.Quit()

	for scale in 1 ..= 2 {
		s_i32 := i32(scale)
		w := i32(PARITY_W * scale)
		h_px := i32(PARITY_H * scale)
		for partial in ([?]bool{false, true}) {
			surface := sdl.CreateSurface(w, h_px, .RGBA8888)
			if !testing.expect(t, surface != nil) { return }
			defer sdl.DestroySurface(surface)
			sw := sdl.CreateSoftwareRenderer(surface)
			if !testing.expect(t, sw != nil) { return }
			s1: Parity_Scene
			h1: Host
			ok1 := parity_render_host(t, &h1, &s1, sw, partial)
			if !ok1 { sdl.DestroyRenderer(sw); return }
			parity_host_destroy(&h1)
			sdl.DestroyRenderer(sw)

			window := sdl.CreateWindow("renderer-parity-gpu", w, h_px, {.HIDDEN})
			if !testing.expectf(t, window != nil, "DAGDA_GPU_RENDERER=%s: CreateWindow failed: %s", gpu, sdl.GetError()) {
				return
			}
			defer sdl.DestroyWindow(window)
			cname := strings.clone_to_cstring(gpu, context.temp_allocator)
			gr := sdl.CreateRenderer(window, cname)
			if !testing.expectf(t, gr != nil, "DAGDA_GPU_RENDERER=%s: CreateRenderer failed: %s", gpu, sdl.GetError()) {
				return
			}
			defer sdl.DestroyRenderer(gr)
			ow, oh: i32
			testing.expect(t, sdl.GetCurrentRenderOutputSize(gr, &ow, &oh))
			if !testing.expectf(t, ow == w && oh == h_px, "GPU output %dx%d, want %dx%d", ow, oh, w, h_px) { return }

			s2: Parity_Scene
			h2: Host
			ok2 := parity_render_host(t, &h2, &s2, gr, partial)
			if !ok2 { return }
			defer parity_host_destroy(&h2)
			area := sdl.Rect{0, 0, w, h_px}
			read := sdl.RenderReadPixels(gr, &area)
			if !testing.expectf(t, read != nil, "RenderReadPixels: %s", sdl.GetError()) { return }
			defer sdl.DestroySurface(read)

			// 1. Exact 0-diff regions: all opaque snapped rectangles including
			//    a 1px margin outside every snapped edge, plus opaque shape interiors.
			Exact_Box :: struct {
				name:       string,
				x0, y0, x1, y1: i32,
			}
			exact_boxes := [?]Exact_Box{
				// Snapped rects + 1px outside every edge (covers snapped-edge columns & interiors)
				{"frac.25", 19 * s_i32, 173 * s_i32, 52 * s_i32, 200 * s_i32},
				{"frac.50", 59 * s_i32, 173 * s_i32, 92 * s_i32, 200 * s_i32},
				{"frac.75", 99 * s_i32, 173 * s_i32, 133 * s_i32, 201 * s_i32},
				{"frac.sep", 166 * s_i32, 173 * s_i32, 170 * s_i32, 205 * s_i32},
				{"frac.btn", 195 * s_i32, 173 * s_i32, 257 * s_i32, 204 * s_i32},
				// Opaque shape interiors (clear of AA edges and translucent overlays)
				{"rounded.interior", 26 * s_i32, 26 * s_i32, 108 * s_i32, 96 * s_i32},
				{"ellipse.interior", 256 * s_i32, 36 * s_i32, 316 * s_i32, 84 * s_i32},
				{"stroked.interior", 30 * s_i32, 132 * s_i32, 90 * s_i32, 148 * s_i32},
				{"badge.interior", 280 * s_i32, 184 * s_i32, 308 * s_i32, 192 * s_i32},
			}
			for box in exact_boxes {
				box_diffs := 0
				first: [2]i32
				for y in box.y0 ..< box.y1 {
					for x in box.x0 ..< box.x1 {
						if parity_px_at(read, x, y) != parity_px_at(surface, x, y) {
							if box_diffs == 0 { first = {x, y} }
							box_diffs += 1
						}
					}
				}
				testing.expectf(t, box_diffs == 0, "%s %dx partial=%v exact region %s: %d diffs, first at %v: %v vs %v",
					gpu, scale, partial, box.name, box_diffs, first,
					parity_px_at(read, first.x, first.y), parity_px_at(surface, first.x, first.y))
			}

			// Verify snapped separator column is actually painted at the pixel-centre column.
			sep_x := i32(scale == 1 ? 168 : 335)
			sep_y := i32(188 * scale)
			testing.expect_value(t, parity_px_at(read, sep_x, sep_y), [3]u8{52, 59, 72})
			testing.expect_value(t, parity_px_at(read, sep_x - 1, sep_y), [3]u8{0xE8, 0xEC, 0xF2})

			// 2. Whole-frame tolerance: anti-aliased edges and translucent fills
			//    may differ by at most 2 levels per channel (SDL3 software truncates
			//    both terms of (src*a)/255 + (dst*(255-a))/255, whereas GPU blends
			//    round the sum in floating point: <= 1 when src is 0 or 255, <= 2
			//    for general colours). White rounded/ellipse edges (src = 255) stay <= 1.
			over_tol := 0
			max_d := 0
			diff1 := 0
			diff2 := 0
			first_bad: [2]i32
			for y in 0 ..< h_px {
				for x in 0 ..< w {
					d := parity_px_diff(parity_px_at(read, x, y), parity_px_at(surface, x, y))
					if d > 0 {
						if d > max_d { max_d = d }
						if d == 1 {
							diff1 += 1
						} else if d == 2 {
							diff2 += 1
						} else {
							if over_tol == 0 { first_bad = {x, y} }
							over_tol += 1
						}
					}
				}
			}
			testing.expectf(t, over_tol == 0, "%s %dx partial=%v: %d pixels differ by >2 (max=%d), first at %v: %v vs %v",
				gpu, scale, partial, over_tol, max_d, first_bad,
				parity_px_at(read, first_bad.x, first_bad.y), parity_px_at(surface, first_bad.x, first_bad.y))
			// White rounded rect and white ellipse (clear of translucent overlays): src=255 -> diff <= 1.
			white_boxes := [?]Exact_Box{
				{"rounded.white", 11 * s_i32, 11 * s_i32, 111 * s_i32, 113 * s_i32},
				{"ellipse.white", 252 * s_i32, 11 * s_i32, 345 * s_i32, 113 * s_i32},
			}
			for box in white_boxes {
				for y in box.y0 ..< box.y1 {
					for x in box.x0 ..< box.x1 {
						d := parity_px_diff(parity_px_at(read, x, y), parity_px_at(surface, x, y))
						if d > 1 {
							testing.expectf(t, false, "%s %dx partial=%v %s at (%d,%d): diff=%d (%v vs %v)",
								gpu, scale, partial, box.name, x, y, d,
								parity_px_at(read, x, y), parity_px_at(surface, x, y))
							break
						}
					}
				}
			}
			log.infof("%s %dx partial=%v: exact regions 0 diff; whole frame max_diff=%d (%d px at diff=1, %d px at diff=2)",
				gpu, scale, partial, max_d, diff1, diff2)
		}
	}
}
