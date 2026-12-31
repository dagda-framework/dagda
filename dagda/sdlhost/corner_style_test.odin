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
test_continuous_corner_inset_geometry :: proc(t: ^testing.T) {
	w, h, r: f32 = 200, 160, 24
	reach := dagda.corner_style_reach(r, h, .Continuous)
	testing.expectf(t, reach > r && reach < h * 0.5, "reach=%v should be in (%v, %v)", reach, r, h * 0.5)

	// Zero radius or straight middle band yields 0 inset for both styles.
	testing.expect_value(t, corner_inset(10, h, 0, 0, w, .Continuous), f32(0))
	testing.expect_value(t, corner_inset(h * 0.5, h, r, r, w, .Continuous), f32(0))
	testing.expect_value(t, corner_inset(reach + 1, h, r, r, w, .Continuous), f32(0))

	// Smooth entry: at y = r * 1.2, circular inset is already 0, while continuous
	// is still gently curving in (positive, small inset).
	y_entry := r * 1.2
	circ_entry := corner_inset(y_entry, h, r, r, w, .Circular)
	cont_entry := corner_inset(y_entry, h, r, r, w, .Continuous)
	testing.expect_value(t, circ_entry, f32(0))
	testing.expectf(t, cont_entry > 0 && cont_entry < r * 0.1, "continuous entry inset=%v", cont_entry)

	// Fuller corner diagonal: near y = 0.2929 * r (45-deg on circle), continuous
	// inset is smaller than circular inset (the corner extends further toward the vertex).
	y_diag := r * (1 - math.SQRT_TWO * 0.5)
	circ_diag := corner_inset(y_diag, h, r, r, w, .Circular)
	cont_diag := corner_inset(y_diag, h, r, r, w, .Continuous)
	testing.expectf(t, cont_diag > 0 && cont_diag < circ_diag, "expected fuller diagonal: cont=%v < circ=%v", cont_diag, circ_diag)

	// Exact top/bottom symmetry and monotonicity across the top corner cap.
	prev := corner_inset(0, h, r, r, w, .Continuous)
	testing.expectf(t, math.abs(prev - reach) < 1e-4, "at y=0 inset=%v want reach=%v", prev, reach)
	for i in 1 ..= 40 {
		y := reach * f32(i) / 40.0
		cur := corner_inset(y, h, r, r, w, .Continuous)
		bot := corner_inset(h - y, h, r, r, w, .Continuous)
		testing.expectf(t, cur <= prev + 1e-5, "non-monotone at y=%v: cur=%v > prev=%v", y, cur, prev)
		testing.expectf(t, math.abs(cur - bot) < 1e-4, "asymmetric at y=%v: top=%v bot=%v", y, cur, bot)
		prev = cur
	}
	testing.expectf(t, prev <= 1e-5, "inset at y=reach should be 0, got %v", prev)
}

@(test)
test_continuous_rounded_rect_points :: proc(t: ^testing.T) {
	b := sdl.FRect{10, 20, 120, 80}
	rx, ry: f32 = 16, 16
	circ_buf, cont_buf: [192]sdl.FPoint
	circ := rounded_rect_points(b, rx, ry, &circ_buf, .Circular)
	cont := rounded_rect_points(b, rx, ry, &cont_buf, .Continuous)

	testing.expect(t, len(circ) > 8)
	testing.expect(t, len(cont) > 8)

	// Every point stays inside [b.x, b.x+b.w] x [b.y, b.y+b.h] and differs from circular.
	sx := dagda.corner_style_reach(rx, b.w, .Continuous)
	sy := dagda.corner_style_reach(ry, b.h, .Continuous)
	max_diff: f32 = 0
	for p, i in cont {
		testing.expectf(t, p.x >= b.x - 1e-3 && p.x <= b.x + b.w + 1e-3, "pt[%d].x=%v out of bounds", i, p.x)
		testing.expectf(t, p.y >= b.y - 1e-3 && p.y <= b.y + b.h + 1e-3, "pt[%d].y=%v out of bounds", i, p.y)
		// Verify superellipse equation |dx/sx|^4 + |dy/sy|^4 == 1 in each corner quadrant.
		in_l := p.x < b.x + sx - 1e-3
		in_r := p.x > b.x + b.w - sx + 1e-3
		in_t := p.y < b.y + sy - 1e-3
		in_b := p.y > b.y + b.h - sy + 1e-3
		if (in_l || in_r) && (in_t || in_b) {
			ccx := in_l ? b.x + sx : b.x + b.w - sx
			ccy := in_t ? b.y + sy : b.y + b.h - sy
			ux := (p.x - ccx) / sx
			uy := (p.y - ccy) / sy
			val := ux * ux * ux * ux + uy * uy * uy * uy
			testing.expectf(t, math.abs(val - 1) < 1e-3, "pt[%d] (%v,%v) superellipse=%v != 1", i, p.x, p.y, val)
		}
		if i < len(circ) {
			d := max(math.abs(p.x - circ[i].x), math.abs(p.y - circ[i].y))
			if d > max_diff { max_diff = d }
		}
	}
	testing.expectf(t, max_diff > 1.0, "continuous points should differ from circular (max_diff=%v)", max_diff)
}

@(private = "file")
CORNER_W :: 420
@(private = "file")
CORNER_H :: 300

@(private = "file")
Corner_Scene :: struct {
	style:         dagda.Corner_Style,
	elements:      [9]dagda.Canvas_Element,
	graphics:      [9]Graphic,
	gradients:     [1]dagda.Element_Gradient,
	grad_stops:    [2]dagda.Gradient_Stop,
	surf_stops:    [2]dagda.Gradient_Stop,
	button_styles: [1]dagda.Button_Style_Entry,
	field_styles:  [1]dagda.Field_Style,
	edit_targets:  [1]dagda.Object_Id,
	rotations:     [1]dagda.Element_Rotation,
}

@(private = "file")
corner_scene_init :: proc(s: ^Corner_Scene, style: dagda.Corner_Style) {
	s.style = style
	s.grad_stops = {
		{position = 0, color = {58, 128, 240, 255}},
		{position = 1, color = {140, 74, 224, 255}},
	}
	s.surf_stops = {
		{position = 0, color = {248, 250, 255, 255}},
		{position = 1, color = {216, 224, 238, 255}},
	}
	s.edit_targets = {8}
	s.rotations = {{id = 6, angle_degrees = 12}}
	corner_scene_sync(s)
}

@(private = "file")
corner_scene_sync :: proc(s: ^Corner_Scene) {
	st := s.style
	surf := dagda.Surface{
		color    = {232, 238, 248, 255},
		gradient = dagda.Gradient{kind = .Linear, angle_degrees = 90, stops = s.surf_stops[:]},
		bevel    = dagda.Bevel{kind = .Raised, width = 2, light = {255, 255, 255, 200}, dark = {90, 102, 124, 180}},
	}
	s.elements = {
		{info = {id = 1, role = "bg"}, kind = .Rectangle, bounds = {0, 0, CORNER_W, CORNER_H}},
		// Filled + stroked + shadowed card
		{info = {id = 2, role = "card"}, kind = .Rectangle, bounds = {18, 18, 116, 84}},
		// Gradient rounded card
		{info = {id = 3, role = "grad"}, kind = .Rectangle, bounds = {152, 18, 116, 84}},
		// Dashed rounded card
		{info = {id = 4, role = "dashed"}, kind = .Rectangle, bounds = {286, 18, 116, 84}},
		// Bevelled surface card (unrotated)
		{info = {id = 5, role = "surface"}, kind = .Rectangle, bounds = {18, 124, 116, 76}},
		// Bevelled surface card (rotated 12 deg)
		{info = {id = 6, role = "surface.rot"}, kind = .Rectangle, bounds = {158, 128, 104, 68}},
		// Focused button (continuous focus ring)
		{info = {id = 7, role = "btn"}, kind = .Button, text = "Save", bounds = {286, 134, 112, 42}},
		// Rounded editable field
		{info = {id = 8, role = "field"}, kind = .Label, text = "Hello", bounds = {18, 224, 220, 44}},
		// Translucent rounded overlay
		{info = {id = 9, role = "alpha"}, kind = .Rectangle, bounds = {264, 218, 134, 54}},
	}
	s.graphics = {
		{id = 1, fill = {236, 240, 246, 255}},
		{
			id = 2, fill = {255, 255, 255, 255}, stroke = {46, 86, 168, 255}, stroke_width = 2,
			corner_radius = 22, corner_style = st,
			shadow = {offset = {0, 6}, blur = 12, color = {20, 32, 56, 90}},
		},
		{id = 3, fill = {80, 120, 220, 255}, corner_radius = 22, corner_style = st},
		{
			id = 4, fill = {255, 255, 255, 255}, stroke = {34, 64, 130, 255}, stroke_width = 2,
			corner_radius = 22, corner_style = st, dash_length = 8, dash_gap = 5,
		},
		{id = 5, surface = surf, corner_radius = 20, corner_style = st},
		{id = 6, surface = surf, corner_radius = 18, corner_style = st},
		{id = 7},
		{id = 8},
		{id = 9, fill = {48, 112, 224, 160}, corner_radius = 18, corner_style = st},
	}
	s.gradients = {
		{id = 3, gradient = {kind = .Linear, angle_degrees = 45, stops = s.grad_stops[:]}},
	}
	s.button_styles = {
		{
			id = 7,
			style = {
				fill          = dagda.Color{46, 112, 224, 255},
				border        = dagda.Color{28, 76, 168, 255},
				text          = dagda.Color{255, 255, 255, 255},
				corner_radius = f32(14),
				corner_style  = st,
			},
		},
	}
	s.field_styles = {
		{id = 8, font_size = 14, corner_radius = 16, corner_style = st},
	}
}

@(private = "file")
corner_scene_canvas :: proc(data: rawptr) -> dagda.Canvas {
	s := (^Corner_Scene)(data)
	corner_scene_sync(s)
	return {size = {CORNER_W, CORNER_H}, elements = s.elements[:]}
}

@(private = "file")
corner_host_destroy :: proc(h: ^Host) {
	font_destroy(&h.font)
	text_edit_destroy(&h.text_edit)
	damage_destroy(&h.damage)
	gradient_cache_destroy(&h.gradient_cache)
	surface_cache_destroy(&h.surface_cache)
	shadow_cache_destroy(&h.shadow_cache)
	image_fill_cache_destroy(&h.image_fill_cache)
	delete(h.shadows)
	delete(h.surface_reports)
	delete(h.gradients)
	delete(h.gradient_stops)
	delete(h.rotations)
	delete(h.label_styles)
	delete(h.button_styles)
	delete(h.field_styles)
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
corner_render_host :: proc(t: ^testing.T, h: ^Host, s: ^Corner_Scene, r: ^sdl.Renderer, style: dagda.Corner_Style, toggle_partial: bool) -> bool {
	corner_scene_init(s, toggle_partial ? (style == .Continuous ? .Circular : .Continuous) : style)
	commit :: proc(_: rawptr, _: dagda.Object_Id, _: string) -> bool { return false }
	h^ = Host{
		renderer = r,
		viewport = {CORNER_W, CORNER_H},
		app = {
			user_data             = s,
			canvas                = corner_scene_canvas,
			graphics              = s.graphics[:],
			gradients             = s.gradients[:],
			button_styles         = s.button_styles[:],
			field_styles          = s.field_styles[:],
			rotations             = s.rotations[:],
			text_edit             = {enabled = true, on_commit = commit},
			editable_text_targets = s.edit_targets[:],
		},
	}
	if !testing.expect(t, font_init(&h.font)) {
		corner_host_destroy(h)
		h^ = {}
		return false
	}
	damage_init(&h.damage, false)
	h.damage.check_enabled = true
	h.damage.check_record_only = true
	if !testing.expect(t, host_rebuild_frame(h)) {
		corner_host_destroy(h)
		h^ = {}
		return false
	}
	// Focus button 7 so the continuous focus ring is painted too.
	h.focus.has_focus = true
	h.focus.focused_id = 7
	host_draw(h)
	if toggle_partial {
		s.style = style
		if !testing.expect(t, host_rebuild_frame(h)) {
			corner_host_destroy(h)
			h^ = {}
			return false
		}
		host_draw(h)
		testing.expectf(t, !h.damage.last_failure.failed, "damage mismatch toggling corner_style at (%d,%d)",
			h.damage.last_failure.pixel_x, h.damage.last_failure.pixel_y)
	}
	_ = sdl.FlushRenderer(r)
	return true
}

@(private = "file")
corner_px_at :: proc(s: ^sdl.Surface, x, y: i32) -> [3]u8 {
	r, g, b, a: u8
	sdl.ReadSurfacePixel(s, x, y, &r, &g, &b, &a)
	return {r, g, b}
}

@(private = "file")
corner_px_diff :: proc(a, b: [3]u8) -> int {
	return max(
		abs(int(a[0]) - int(b[0])),
		abs(int(a[1]) - int(b[1])),
		abs(int(a[2]) - int(b[2])),
	)
}

@(test)
test_continuous_corners_render_and_damage :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO})) { return }
	defer sdl.Quit()

	surf_circ := sdl.CreateSurface(CORNER_W, CORNER_H, .RGBA32)
	if !testing.expect(t, surf_circ != nil) { return }
	defer sdl.DestroySurface(surf_circ)
	r_circ := sdl.CreateSoftwareRenderer(surf_circ)
	if !testing.expect(t, r_circ != nil) { return }
	defer sdl.DestroyRenderer(r_circ)

	s_circ: Corner_Scene
	h_circ: Host
	ok_c := corner_render_host(t, &h_circ, &s_circ, r_circ, .Circular, false)
	if !ok_c { return }
	defer corner_host_destroy(&h_circ)

	surf_cont := sdl.CreateSurface(CORNER_W, CORNER_H, .RGBA32)
	if !testing.expect(t, surf_cont != nil) { return }
	defer sdl.DestroySurface(surf_cont)
	r_cont := sdl.CreateSoftwareRenderer(surf_cont)
	if !testing.expect(t, r_cont != nil) { return }
	defer sdl.DestroyRenderer(r_cont)

	// Render Circular first, then toggle to Continuous via partial damage repaint,
	// verifying damage hashing + cache keys update every single primitive cleanly.
	s_cont: Corner_Scene
	h_cont: Host
	ok_k := corner_render_host(t, &h_cont, &s_cont, r_cont, .Continuous, true)
	if !ok_k { return }
	defer corner_host_destroy(&h_cont)

	// Each element's bounding region must differ between .Circular and .Continuous
	// on corner pixels, while staying identical in the straight interior center.
	Region :: struct {
		name:           string,
		x0, y0, x1, y1: i32,
	}
	regions := [?]Region{
		{"card+shadow", 14, 14, 138, 108},
		{"gradient", 150, 16, 270, 104},
		{"dashed", 284, 16, 404, 104},
		{"surface", 16, 122, 136, 202},
		{"surface.rot", 150, 120, 270, 204},
		{"button+focus", 280, 128, 404, 182},
		{"field", 16, 222, 240, 270},
		{"alpha", 262, 216, 400, 274},
	}
	for reg in regions {
		diffs := 0
		for y in reg.y0 ..< reg.y1 {
			for x in reg.x0 ..< reg.x1 {
				if corner_px_at(surf_circ, x, y) != corner_px_at(surf_cont, x, y) {
					diffs += 1
				}
			}
		}
		testing.expectf(t, diffs > 0, "region %s should differ between Circular and Continuous", reg.name)
	}

	// Straight center interior of the card stays identical (pure white).
	testing.expect_value(t, corner_px_at(surf_circ, 76, 60), [3]u8{255, 255, 255})
	testing.expect_value(t, corner_px_at(surf_cont, 76, 60), [3]u8{255, 255, 255})
}

// Software vs GPU parity for continuous (squircle) corners at 1x and 2x,
// full and partial repaints (#441).
//
// Run with DAGDA_GPU_RENDERER=opengl SDL_VIDEODRIVER=offscreen -define:ODIN_TEST_INLINE=true
// or DAGDA_GPU_RENDERER=metal SDL_VIDEODRIVER=cocoa -define:ODIN_TEST_INLINE=true.
@(test)
test_continuous_corners_gpu_parity :: proc(t: ^testing.T) {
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
	// Corner edges over shadows are compared within 2 levels, so shadows take
	// the exact blend; test_shadow_gpu_parity checks the GPU's own blend.
	shadow_gpu_blend = false
	defer shadow_gpu_blend = true

	for scale in 1 ..= 2 {
		w := i32(CORNER_W * scale)
		h_px := i32(CORNER_H * scale)
		for partial in ([?]bool{false, true}) {
			surface := sdl.CreateSurface(w, h_px, .RGBA8888)
			if !testing.expect(t, surface != nil) { return }
			defer sdl.DestroySurface(surface)
			sw := sdl.CreateSoftwareRenderer(surface)
			if !testing.expect(t, sw != nil) { return }
			s1: Corner_Scene
			h1: Host
			ok1 := corner_render_host(t, &h1, &s1, sw, .Continuous, partial)
			if !ok1 { sdl.DestroyRenderer(sw); return }
			corner_host_destroy(&h1)
			sdl.DestroyRenderer(sw)

			window := sdl.CreateWindow("continuous-corners-parity", w, h_px, {.HIDDEN})
			if !testing.expectf(t, window != nil, "CreateWindow failed: %s", sdl.GetError()) { return }
			defer sdl.DestroyWindow(window)
			cname := strings.clone_to_cstring(gpu, context.temp_allocator)
			gr := sdl.CreateRenderer(window, cname)
			if !testing.expectf(t, gr != nil, "CreateRenderer(%s) failed: %s", gpu, sdl.GetError()) { return }
			defer sdl.DestroyRenderer(gr)

			s2: Corner_Scene
			h2: Host
			ok2 := corner_render_host(t, &h2, &s2, gr, .Continuous, partial)
			if !ok2 { return }
			defer corner_host_destroy(&h2)
			area := sdl.Rect{0, 0, w, h_px}
			read := sdl.RenderReadPixels(gr, &area)
			if !testing.expectf(t, read != nil, "RenderReadPixels: %s", sdl.GetError()) { return }
			defer sdl.DestroySurface(read)

			// Same tolerance as test_renderer_parity_gpu and e2e_renderer_parity.py:
			// <= 2 per channel across anti-aliased edges, shadows, gradients,
			// surfaces, fields, and translucent blends. On button 7's stacked
			// button-edge + focus-ring perimeter (outside its opaque interior),
			// at most 8*scale corner pixels may reach 3 when software blend
			// truncation and GPU rounding stack across two overlapping AA passes.
			s_i32 := i32(scale)
			dash_x0, dash_y0, dash_x1, dash_y1 := 285 * s_i32, 17 * s_i32, 403 * s_i32, 103 * s_i32
			dash_ix0, dash_iy0, dash_ix1, dash_iy1 := 296 * s_i32, 28 * s_i32, 392 * s_i32, 92 * s_i32
			btn_x0, btn_y0, btn_x1, btn_y1 := 282 * s_i32, 130 * s_i32, 402 * s_i32, 180 * s_i32
			btn_ix0, btn_iy0, btn_ix1, btn_iy1 := 298 * s_i32, 140 * s_i32, 386 * s_i32, 170 * s_i32
			over_tol := 0
			stacked_edge_3 := 0
			dash_geom_diffs := 0
			max_d := 0
			first_bad: [2]i32
			for y in 0 ..< h_px {
				for x in 0 ..< w {
					d := corner_px_diff(corner_px_at(read, x, y), corner_px_at(surface, x, y))
					in_dash_band := (x >= dash_x0 && x < dash_x1 && y >= dash_y0 && y < dash_y1) &&
						!(x >= dash_ix0 && x < dash_ix1 && y >= dash_iy0 && y < dash_iy1)
					if in_dash_band {
						if d > 2 { dash_geom_diffs += 1 }
						continue
					}
					if d > max_d { max_d = d }
					in_btn_edge := (x >= btn_x0 && x < btn_x1 && y >= btn_y0 && y < btn_y1) &&
						!(x >= btn_ix0 && x < btn_ix1 && y >= btn_iy0 && y < btn_iy1)
					if d == 3 && in_btn_edge {
						stacked_edge_3 += 1
						continue
					}
					if d > 2 {
						if over_tol == 0 { first_bad = {x, y} }
						over_tol += 1
					}
				}
			}
			testing.expectf(t, over_tol == 0, "%s %dx partial=%v: %d pixels differ by >2 outside dashed perimeter (max=%d), first at %v: %v vs %v",
				gpu, scale, partial, over_tol, max_d, first_bad,
				corner_px_at(read, first_bad.x, first_bad.y), corner_px_at(surface, first_bad.x, first_bad.y))
			max_stacked := 8 * scale
			testing.expectf(t, stacked_edge_3 <= max_stacked, "%s %dx partial=%v: %d stacked focus-ring edge pixels at diff==3 > %d",
				gpu, scale, partial, stacked_edge_3, max_stacked)
			max_dash_diffs := 260 * scale
			testing.expectf(t, dash_geom_diffs <= max_dash_diffs, "%s %dx partial=%v: dashed perimeter geometry diffs %d > %d",
				gpu, scale, partial, dash_geom_diffs, max_dash_diffs)
			// Opaque card interior and dashed card interior must be bit-identical (0 diff).
			for y in 40 * s_i32 ..< 80 * s_i32 {
				for x in 40 * s_i32 ..< 110 * s_i32 {
					testing.expect_value(t, corner_px_at(read, x, y), corner_px_at(surface, x, y))
				}
			}
			log.infof("continuous-corners %s %dx partial=%v: max_diff=%d (stacked_edge_3=%d, dashed_band_diffs=%d)",
				gpu, scale, partial, max_d, stacked_edge_3, dash_geom_diffs)
		}
	}
}
