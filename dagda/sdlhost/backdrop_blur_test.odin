#+test
package sdlhost

import "core:c"
import "core:fmt"
import "core:math"
import "core:os"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

@(private = "file")
BB_Test_App :: struct {
	elements:      [14]dagda.Canvas_Element,
	graphics:      [14]Graphic,
	opacities:     [1]dagda.Element_Opacity,
	use_opacity:   bool,
	panel_opacity: f32,
	panel_blur:    dagda.Backdrop_Blur,
	panel_corner:  dagda.Corner_Style,
	panel_radius:  f32,
	bg_bar_color:  dagda.Color,
	halo_color:    dagda.Color,
	counter:       int,
	counter_buf:   [32]u8,
	use_surface:   bool,
}

@(private = "file")
bb_test_canvas :: proc(data: rawptr) -> dagda.Canvas {
	a := (^BB_Test_App)(data)
	// High-frequency background stripes behind the blurred panel (220..400, 100..240)
	// plus a halo strip just outside its left edge (206..216, 110..230) and an
	// unrelated counter in the far bottom-left (16..140, 356..390).
	a.elements = {
		{info = {id = 1, role = "bb.bg"}, kind = .Rectangle, bounds = {0, 0, 640, 420}},
		{info = {id = 2, role = "bb.stripe.0"}, kind = .Rectangle, bounds = {216, 80, 18, 180}},
		{info = {id = 3, role = "bb.stripe.1"}, kind = .Rectangle, bounds = {234, 80, 18, 180}},
		{info = {id = 4, role = "bb.stripe.2"}, kind = .Rectangle, bounds = {252, 80, 18, 180}},
		{info = {id = 5, role = "bb.stripe.3"}, kind = .Rectangle, bounds = {270, 80, 18, 180}},
		{info = {id = 6, role = "bb.stripe.4"}, kind = .Rectangle, bounds = {288, 80, 18, 180}},
		{info = {id = 7, role = "bb.stripe.5"}, kind = .Rectangle, bounds = {306, 80, 18, 180}},
		{info = {id = 8, role = "bb.stripe.6"}, kind = .Rectangle, bounds = {324, 80, 18, 180}},
		{info = {id = 9, role = "bb.stripe.7"}, kind = .Rectangle, bounds = {342, 80, 18, 180}},
		{info = {id = 10, role = "bb.stripe.8"}, kind = .Rectangle, bounds = {360, 80, 44, 180}},
		// Mutable background bar directly behind the panel
		{info = {id = 11, role = "bb.bg.bar"}, kind = .Rectangle, bounds = {240, 145, 130, 50}},
		// Mutable strip ONLY inside the blur halo (outside panel bounds x=220)
		{info = {id = 12, role = "bb.halo.bar"}, kind = .Rectangle, bounds = {206, 120, 10, 100}},
		// Unrelated counter far away from panel + halo
		{info = {id = 13, role = "bb.counter"}, kind = .Label, text = fmt.bprintf(a.counter_buf[:], "Tick %d", a.counter), bounds = {16, 356, 120, 32}},
		// Blurred floating glass panel
		{info = {id = 14, role = "bb.panel"}, kind = .Rectangle, bounds = {220, 100, 180, 140}},
	}
	red := dagda.Color{235, 45, 55, 255}
	cyan := dagda.Color{30, 215, 235, 255}
	blue := dagda.Color{35, 85, 235, 255}
	a.graphics = {
		{id = 1, fill = {22, 26, 36, 255}},
		{id = 2, fill = red},
		{id = 3, fill = cyan},
		{id = 4, fill = red},
		{id = 5, fill = cyan},
		{id = 6, fill = red},
		{id = 7, fill = cyan},
		{id = 8, fill = blue},
		{id = 9, fill = {245, 220, 40, 255}},
		{id = 10, fill = blue},
		{id = 11, fill = a.bg_bar_color},
		{id = 12, fill = a.halo_color},
		{id = 13},
		{
			id            = 14,
			corner_radius = a.panel_radius,
			corner_style  = a.panel_corner,
			stroke        = {255, 255, 255, 90},
			stroke_width  = 1,
		},
	}
	if a.use_surface {
		a.graphics[13].surface = dagda.Surface{
			backdrop_blur = a.panel_blur,
			shadow        = dagda.Shadow{offset = {0, 6}, blur = 12, color = {0, 0, 0, 80}},
		}
	} else {
		a.graphics[13].backdrop_blur = a.panel_blur
	}
	a.opacities = {{id = 14, opacity = a.panel_opacity}}
	return {size = {640, 420}, elements = a.elements[:]}
}

@(private = "file")
bb_make_host :: proc(t: ^testing.T, a: ^BB_Test_App, force_live: bool) -> (h: Host, surf: ^sdl.Surface, ok: bool) {
	surf = sdl.CreateSurface(640, 420, .RGBA32)
	if !testing.expect(t, surf != nil) { return }
	r := sdl.CreateSoftwareRenderer(surf)
	if !testing.expect(t, r != nil) {
		sdl.DestroySurface(surf)
		return
	}
	h.renderer = r
	h.viewport = {640, 420}
	h.app = App{
		title     = "backdrop-blur-test",
		width     = 640,
		height    = 420,
		user_data = a,
		canvas    = bb_test_canvas,
		graphics  = a.graphics[:],
		opacities = a.use_opacity ? a.opacities[:] : nil,
	}
	// Blur damage tests place text relative to the panel by DEFAULT_FONT_PATHS
	// metrics (Liberation Sans): its ink pad decides which tiles are dirty.
	if !testing.expect(t, font_init_ex(&h.font, false, ui_font = .System)) {
		sdl.DestroyRenderer(r)
		sdl.DestroySurface(surf)
		return
	}
	host_init_window_resources(&h, true, driven_clock = true, video_driver = "dummy")
	h.damage.check_enabled = true
	h.damage.check_record_only = true
	h.backdrop_blur.force_live_for_test = force_live
	appearance_init(&h, true)
	if !testing.expect(t, host_rebuild_frame(&h)) {
		host_destroy_window_resources(&h)
		font_destroy(&h.font)
		sdl.DestroySurface(surf)
		return
	}
	return h, surf, true
}

@(private = "file")
bb_destroy_host :: proc(h: ^Host, surf: ^sdl.Surface) {
	host_destroy_window_resources(h)
	font_destroy(&h.font)
	if surf != nil {
		sdl.DestroySurface(surf)
	}
}

@(private = "file")
bb_read_rgba :: proc(r: ^sdl.Renderer) -> (pixels: []u8, w, h: int, ok: bool) {
	surf := sdl.RenderReadPixels(r, nil)
	if surf == nil {
		return nil, 0, 0, false
	}
	defer sdl.DestroySurface(surf)
	m := surf
	if surf.format != .RGBA32 {
		m = sdl.ConvertSurface(surf, .RGBA32)
		if m == nil {
			return nil, 0, 0, false
		}
	}
	defer if m != surf { sdl.DestroySurface(m) }
	w, h = int(m.w), int(m.h)
	out, err := make([]u8, w * h * 4)
	if err != nil {
		return nil, 0, 0, false
	}
	src := ([^]u8)(m.pixels)
	pitch := int(m.pitch)
	for y in 0 ..< h {
		copy(out[y * w * 4:(y + 1) * w * 4], src[y * pitch:y * pitch + w * 4])
	}
	return out, w, h, true
}

@(private = "file")
bb_pixel_at :: proc(px: []u8, w, x, y: int) -> dagda.Color {
	o := (y * w + x) * 4
	return {px[o + 0], px[o + 1], px[o + 2], px[o + 3]}
}

@(private = "file")
bb_horizontal_stats :: proc(px: []u8, w, x0, x1, y: int) -> (avg_diff: f64, max_step: int) {
	if x1 <= x0 + 1 {
		return 0, 0
	}
	sum: f64
	count := 0
	for x in x0 ..< x1 - 1 {
		a := bb_pixel_at(px, w, x, y)
		b := bb_pixel_at(px, w, x + 1, y)
		step := abs(int(a.r) - int(b.r)) + abs(int(a.g) - int(b.g)) + abs(int(a.b) - int(b.b))
		if step > max_step {
			max_step = step
		}
		sum += f64(step)
		count += 1
	}
	return sum / f64(max(count, 1)), max_step
}

@(test)
test_backdrop_blur_blurs_inside_rounded_corners_without_bleed :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	for cstyle in ([2]dagda.Corner_Style{.Circular, .Continuous}) {
		a := BB_Test_App{
			panel_blur   = {radius = 16, tint = {255, 255, 255, 50}},
			panel_corner = cstyle,
			panel_radius = 24,
			bg_bar_color = {0, 0, 0, 0}, // transparent so stripes show cleanly
			halo_color   = {22, 26, 36, 255},
		}
		h, surf, ok := bb_make_host(t, &a, force_live = true)
		if !ok { return }
		defer bb_destroy_host(&h, surf)

		testing.expect(t, host_render(&h))
		testing.expect(t, h.backdrop_blur.live_draws > 0)
		testing.expect_value(t, h.backdrop_blur.fallback_draws, u64(0))

		px, w, _, rok := bb_read_rgba(h.renderer)
		if !testing.expect(t, rok) { return }
		defer delete(px)

		// 1. High-frequency red/cyan stripe edges above the panel (y=90) vs
		//    inside the blurred panel (y=170): blur must dramatically smooth
		//    sharp step edges and reduce total variation across the stripes.
		sharp_avg, sharp_max := bb_horizontal_stats(px, w, 224, 340, 90)
		blur_avg, blur_max := bb_horizontal_stats(px, w, 224, 340, 170)
		testing.expectf(t, sharp_max >= 500, "expected sharp stripe max_step >= 500, got %d", sharp_max)
		testing.expectf(t, blur_max < sharp_max / 6,
			"style=%v expected blurred max_step (%d) < sharp_max/6 (%d)", cstyle, blur_max, sharp_max)
		testing.expectf(t, blur_avg < sharp_avg * 0.75,
			"style=%v expected blurred avg_diff (%v) < 75%% of sharp (%v)", cstyle, blur_avg, sharp_avg)

		// 2. Blur is genuinely spatial (not a flat uniform fill): left side over
		//    red/cyan stripes vs right side over blue/yellow must differ noticeably.
		left_col := bb_pixel_at(px, w, 240, 170)
		right_col := bb_pixel_at(px, w, 382, 170)
		spatial_diff := abs(int(left_col.r) - int(right_col.r)) + abs(int(left_col.g) - int(right_col.g)) + abs(int(left_col.b) - int(right_col.b))
		testing.expectf(t, spatial_diff > 25, "style=%v expected spatial variation across blurred panel, got left=%v right=%v", cstyle, left_col, right_col)

		// 3. Outside the rounded corner (top-left AABB corner (221, 101) lies
		//    strictly outside corner_radius=24), the crisp red stripe (235, 45, 55)
		//    must remain completely untouched with zero blur bleed.
		corner_out := bb_pixel_at(px, w, 221, 101)
		testing.expect_value(t, corner_out, dagda.Color{235, 45, 55, 255})
	}
}

@(test)
test_backdrop_blur_damage_check_background_mutation :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a := BB_Test_App{
		panel_blur   = {radius = 16, tint = {24, 28, 40, 96}},
		panel_corner = .Continuous,
		panel_radius = 20,
		bg_bar_color = {240, 50, 60, 255},
		halo_color   = {20, 40, 220, 255},
		use_surface  = true,
	}
	h, surf, ok := bb_make_host(t, &a, force_live = true)
	if !ok { return }
	defer bb_destroy_host(&h, surf)

	// Frame 1: initial full repaint.
	testing.expect(t, host_render(&h))
	testing.expect_value(t, h.damage.last.full_repaint, true)
	testing.expect_value(t, h.damage.last_failure.failed, false)
	draws_after_1 := h.backdrop_blur.live_draws
	testing.expect(t, draws_after_1 > 0)

	px1, w1, _, ok1 := bb_read_rgba(h.renderer)
	if !testing.expect(t, ok1) { return }
	defer delete(px1)
	panel_before := bb_pixel_at(px1, w1, 300, 170)

	// Frame 2: identical state -> 0 dirty tiles, no redraw of blurred panel.
	testing.expect(t, host_render(&h))
	testing.expect_value(t, h.damage.last.full_repaint, false)
	testing.expect_value(t, h.damage.last.dirty_tiles, 0)
	testing.expect_value(t, h.damage.last_failure.failed, false)
	testing.expect_value(t, h.backdrop_blur.live_draws, draws_after_1)

	// Frame 3: mutate ONLY the far-away counter -> partial repaint, panel NOT re-blurred!
	a.counter = 1
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, host_render(&h))
	testing.expect_value(t, h.damage.last.full_repaint, false)
	testing.expect(t, h.damage.last.dirty_tiles > 0)
	testing.expect_value(t, h.damage.last_failure.failed, false)
	testing.expect_value(t, h.backdrop_blur.live_draws, draws_after_1)

	// Frame 4: mutate ONLY bg_bar_color BEHIND the blurred panel (panel itself unchanged!).
	// Partial repaint MUST propagate dirty tiles to the blurred panel and match full repaint pixel-for-pixel!
	a.bg_bar_color = {40, 235, 90, 255}
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, host_render(&h))
	testing.expect_value(t, h.damage.last.full_repaint, false)
	testing.expect(t, h.damage.last.dirty_tiles > 0)
	testing.expect_value(t, h.damage.last_failure.failed, false)
	testing.expect(t, h.backdrop_blur.live_draws > draws_after_1)
	draws_after_4 := h.backdrop_blur.live_draws

	px4, w4, _, ok4 := bb_read_rgba(h.renderer)
	if !testing.expect(t, ok4) { return }
	defer delete(px4)
	panel_after := bb_pixel_at(px4, w4, 300, 170)
	// Red decreased and green increased inside the blurred panel!
	testing.expectf(t, int(panel_after.g) > int(panel_before.g) + 30,
		"expected blurred panel green to rise after background mutation: before=%v after=%v", panel_before, panel_after)
	testing.expectf(t, int(panel_before.r) > int(panel_after.r) + 30,
		"expected blurred panel red to drop after background mutation: before=%v after=%v", panel_before, panel_after)

	// Frame 5: mutate ONLY halo_color (strictly OUTSIDE panel bounds x=220,
	// inside the blur halo x=206..216). Dirty propagation MUST still update the panel
	// and pass DAGDA_DAMAGE_CHECK with zero pixel mismatches!
	a.halo_color = {250, 240, 40, 255}
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, host_render(&h))
	testing.expect_value(t, h.damage.last.full_repaint, false)
	testing.expect(t, h.damage.last.dirty_tiles > 0)
	testing.expect_value(t, h.damage.last_failure.failed, false)
	testing.expect(t, h.backdrop_blur.live_draws > draws_after_4)
}

@(test)
test_backdrop_blur_software_fallback_deterministic :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	// Default software renderer (force_live = false) uses deterministic fallback.
	a1 := BB_Test_App{
		panel_blur   = {radius = 18, tint = {32, 38, 52, 160}},
		panel_corner = .Continuous,
		panel_radius = 18,
		bg_bar_color = {240, 50, 60, 255},
		halo_color   = {20, 40, 220, 255},
	}
	h1, s1, ok1 := bb_make_host(t, &a1, force_live = false)
	if !ok1 { return }
	defer bb_destroy_host(&h1, s1)
	testing.expect(t, host_render(&h1))
	testing.expect_value(t, h1.backdrop_blur.live_draws, u64(0))
	testing.expect(t, h1.backdrop_blur.fallback_draws > 0)
	px1, w1, _, r1 := bb_read_rgba(h1.renderer)
	if !testing.expect(t, r1) { return }
	defer delete(px1)

	// Second independent run must produce byte-identical pixels.
	a2 := a1
	h2, s2, ok2 := bb_make_host(t, &a2, force_live = false)
	if !ok2 { return }
	defer bb_destroy_host(&h2, s2)
	testing.expect(t, host_render(&h2))
	px2, _, _, r2 := bb_read_rgba(h2.renderer)
	if !testing.expect(t, r2) { return }
	defer delete(px2)
	testing.expect_value(t, len(px1), len(px2))
	same := true
	for i in 0 ..< min(len(px1), len(px2)) {
		if px1[i] != px2[i] {
			same = false
			break
		}
	}
	testing.expect(t, same)

	// Verify explicit fallback colour is painted verbatim inside panel and not outside rounded corners.
	a3 := BB_Test_App{
		panel_blur   = {radius = 18, tint = {32, 38, 52, 160}, fallback = dagda.Color{48, 54, 68, 255}},
		panel_corner = .Circular,
		panel_radius = 22,
		bg_bar_color = {240, 50, 60, 255},
		halo_color   = {20, 40, 220, 255},
	}
	h3, s3, ok3 := bb_make_host(t, &a3, force_live = false)
	if !ok3 { return }
	defer bb_destroy_host(&h3, s3)
	testing.expect(t, host_render(&h3))
	px3, w3, _, r3 := bb_read_rgba(h3.renderer)
	if !testing.expect(t, r3) { return }
	defer delete(px3)
	testing.expect_value(t, bb_pixel_at(px3, w3, 300, 170), dagda.Color{48, 54, 68, 255})
	testing.expect_value(t, bb_pixel_at(px3, w3, 221, 101), dagda.Color{235, 45, 55, 255})

	// High contrast forces fallback even when force_live_for_test is false / GPU.
	h3.appearance.current.contrast = .High
	testing.expect(t, backdrop_blur_should_fallback(&h3))

	// Radius <= 0 on a live path paints tint directly (no blur pass, no jump to opaque fallback)
	// so animating radius smoothly from 0 -> R has no visual pop.
	a4 := a3
	a4.panel_blur.radius = 0
	h4, s4, ok4 := bb_make_host(t, &a4, force_live = true)
	if !ok4 { return }
	defer bb_destroy_host(&h4, s4)
	testing.expect(t, host_render(&h4))
	testing.expect_value(t, h4.backdrop_blur.live_draws, u64(0))
	px4, w4, _, r4 := bb_read_rgba(h4.renderer)
	if !testing.expect(t, r4) { return }
	defer delete(px4)
	// Over red bg_bar_color (240, 50, 60) with translucent tint (32, 38, 52, 160),
	// red channel stays visibly blended (~109) rather than opaque fallback (48, 54, 68).
	live_r0 := bb_pixel_at(px4, w4, 300, 170)
	testing.expectf(t, int(live_r0.r) > 85, "expected radius=0 live path to blend tint over bg, got %v", live_r0)

	// On fallback path (software / --snap / high contrast), radius <= 0 still paints explicit fallback.
	h5, s5, ok5 := bb_make_host(t, &a4, force_live = false)
	if !ok5 { return }
	defer bb_destroy_host(&h5, s5)
	testing.expect(t, host_render(&h5))
	px5, w5, _, r5 := bb_read_rgba(h5.renderer)
	if !testing.expect(t, r5) { return }
	defer delete(px5)
	testing.expect_value(t, bb_pixel_at(px5, w5, 300, 170), dagda.Color{48, 54, 68, 255})
	_ = w1
}

@(test)
test_backdrop_blur_opacity_fade :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	render_with_opacity :: proc(t: ^testing.T, op: f32) -> (col: dagda.Color, ok: bool) {
		a := BB_Test_App{
			panel_blur    = {radius = 14, tint = {255, 255, 255, 180}},
			panel_corner  = .Continuous,
			panel_radius  = 16,
			bg_bar_color  = {20, 30, 180, 255},
			halo_color    = {20, 30, 180, 255},
			use_opacity   = true,
			panel_opacity = op,
		}
		h, surf, hok := bb_make_host(t, &a, force_live = true)
		if !hok { return {}, false }
		defer bb_destroy_host(&h, surf)
		if !testing.expect(t, host_render(&h)) { return {}, false }
		px, w, _, rok := bb_read_rgba(h.renderer)
		if !testing.expect(t, rok) { return {}, false }
		defer delete(px)
		return bb_pixel_at(px, w, 300, 170), true
	}

	c0, ok0 := render_with_opacity(t, 0.0)
	c5, ok5 := render_with_opacity(t, 0.5)
	c1, ok1 := render_with_opacity(t, 1.0)
	if !ok0 || !ok5 || !ok1 { return }

	// opacity=0 leaves crisp blue bar untouched; opacity=1 is bright white-tinted;
	// opacity=0.5 sits strictly between them.
	testing.expect_value(t, c0, dagda.Color{20, 30, 180, 255})
	testing.expectf(t, c0.r < c5.r && c5.r < c1.r, "expected monotonic red across opacity 0/0.5/1: %v, %v, %v", c0, c5, c1)
	testing.expectf(t, c0.g < c5.g && c5.g < c1.g, "expected monotonic green across opacity 0/0.5/1: %v, %v, %v", c0, c5, c1)
}

@(private = "file")
BB_Popover_App :: struct {
	elements: [4]dagda.Canvas_Element,
	graphics: [2]Graphic,
	popovers: [1]dagda.Popover,
	content:  [1]dagda.Object_Id,
	items:    [1]dagda.Object_Id,
	palette:  dagda.Palette,
	bg_color: dagda.Color,
}

@(private = "file")
bb_pop_canvas :: proc(data: rawptr) -> dagda.Canvas {
	a := (^BB_Popover_App)(data)
	a.elements = {
		{info = {id = 1, role = "bg.box"}, kind = .Rectangle, bounds = {0, 0, 480, 320}},
		{info = {id = 2, role = "bg.patch"}, kind = .Rectangle, bounds = {60, 70, 260, 160}},
		{info = {id = 3, role = "anchor"}, kind = .Button, text = "Open", bounds = {80, 20, 90, 32}},
		{info = {id = 4, role = "pop.item"}, kind = .Label, text = "Frosted item", bounds = {8, 8, 164, 28}},
	}
	a.graphics = {
		{id = 1, fill = {22, 26, 36, 255}},
		{id = 2, fill = a.bg_color},
	}
	a.content = {4}
	a.items = {4}
	a.popovers = {{
		info      = {id = 50, role = "pop.panel"},
		anchor    = .Element,
		anchor_id = 3,
		side      = .Below,
		size      = {180, 90},
		content   = a.content[:],
		items     = a.items[:],
	}}
	a.palette.chrome_popup_surface = dagda.Surface{
		backdrop_blur = dagda.Backdrop_Blur{
			radius   = 14,
			tint     = {30, 36, 52, 110},
			fallback = dagda.Color{30, 36, 52, 236},
		},
	}
	return {size = {480, 320}, elements = a.elements[:]}
}

@(private = "file")
bb_pop_handler :: proc(data: rawptr, ev: Popover_Event) -> bool {
	return false
}

@(test)
test_backdrop_blur_popover_chrome_damage_check :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a := BB_Popover_App{bg_color = {230, 50, 50, 255}}
	surf := sdl.CreateSurface(480, 320, .RGBA32)
	if !testing.expect(t, surf != nil) { return }
	defer sdl.DestroySurface(surf)
	r := sdl.CreateSoftwareRenderer(surf)
	if !testing.expect(t, r != nil) { return }

	h: Host
	h.renderer = r
	h.viewport = {480, 320}
	h.app = App{
		title      = "bb-popover-test",
		width      = 480,
		height     = 320,
		user_data  = &a,
		canvas     = bb_pop_canvas,
		graphics   = a.graphics[:],
		popovers   = a.popovers[:],
		on_popover = bb_pop_handler,
		palette    = &a.palette,
	}
	if !testing.expect(t, font_init_ex(&h.font, false, ui_font = .System)) {
		sdl.DestroyRenderer(r)
		return
	}
	defer font_destroy(&h.font)
	host_init_window_resources(&h, true, driven_clock = true, video_driver = "dummy")
	defer host_destroy_window_resources(&h)
	h.damage.check_enabled = true
	h.damage.check_record_only = true
	h.backdrop_blur.force_live_for_test = true
	appearance_init(&h, true)
	if !testing.expect(t, host_rebuild_frame(&h)) { return }

	// Frame 1: full repaint with blurred popover over red patch.
	testing.expect(t, host_render(&h))
	testing.expect_value(t, h.damage.last_failure.failed, false)
	testing.expect(t, h.backdrop_blur.live_draws > 0)

	// Frame 2: mutate background behind popover from red to bright green.
	// Popover chrome_popup_surface backdrop blur must re-blur and pass DAGDA_DAMAGE_CHECK!
	a.bg_color = {40, 230, 80, 255}
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, host_render(&h))
	testing.expect_value(t, h.damage.last_failure.failed, false)
}

@(test)
test_backdrop_blur_opengl_live :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	gpu_buf: [32]u8
	gpu_want, err := os.lookup_env_buf(gpu_buf[:], "DAGDA_GPU_RENDERER")
	if err != nil || len(gpu_want) == 0 {
		return // opt-in GPU test, run with SDL_VIDEODRIVER=offscreen DAGDA_GPU_RENDERER=opengl
	}
	if !sdl.Init({.VIDEO}) {
		testing.fail_now(t, "SDL_Init(.VIDEO) failed")
	}
	defer sdl.Quit()

	win := sdl.CreateWindow("bb-gpu-test", 640, 420, {.HIDDEN})
	if !testing.expect(t, win != nil) { return }
	defer sdl.DestroyWindow(win)

	cname := make([]u8, len(gpu_want) + 1)
	defer delete(cname)
	copy(cname, gpu_want)
	r := sdl.CreateRenderer(win, cstring(raw_data(cname)))
	if !testing.expect(t, r != nil) { return }

	a := BB_Test_App{
		panel_blur   = {radius = 16, tint = {255, 255, 255, 60}},
		panel_corner = .Continuous,
		panel_radius = 24,
		bg_bar_color = {235, 50, 60, 255},
		halo_color   = {22, 26, 36, 255},
	}
	h: Host
	h.window = win
	h.renderer = r
	h.viewport = {640, 420}
	h.app = App{
		title     = "bb-gpu-test",
		width     = 640,
		height    = 420,
		user_data = &a,
		canvas    = bb_test_canvas,
		graphics  = a.graphics[:],
	}
	if !testing.expect(t, font_init_ex(&h.font, false, ui_font = .System)) {
		sdl.DestroyRenderer(r)
		return
	}
	defer font_destroy(&h.font)
	host_init_window_resources(&h, true, driven_clock = true, video_driver = "offscreen")
	defer {
		// Prevent host_destroy_window_resources from double-destroying win (deferred above).
		h.window = nil
		host_destroy_window_resources(&h)
	}
	h.damage.check_enabled = true
	h.damage.check_record_only = true
	appearance_init(&h, true)
	if !testing.expect(t, host_rebuild_frame(&h)) { return }

	// Frame 1: live GPU blur runs automatically (NO force_live_for_test needed!).
	testing.expect(t, host_render(&h))
	testing.expect(t, h.backdrop_blur.live_draws > 0)
	testing.expect_value(t, h.backdrop_blur.fallback_draws, u64(0))
	testing.expect_value(t, h.damage.last_failure.failed, false)

	px, w, _, rok := bb_read_rgba(h.renderer)
	if !testing.expect(t, rok) { return }
	defer delete(px)
	// High-frequency stripe edges above vs inside blurred panel on OpenGL.
	sharp_avg, sharp_max := bb_horizontal_stats(px, w, 224, 340, 90)
	blur_avg, blur_max := bb_horizontal_stats(px, w, 224, 340, 120)
	testing.expectf(t, sharp_max >= 500 && blur_max < sharp_max / 10,
		"opengl expected blurred max_step (%d) < sharp_max/10 (%d)", blur_max, sharp_max)
	testing.expectf(t, blur_avg < sharp_avg * 0.5,
		"opengl expected blurred avg_diff (%v) < 50%% of sharp (%v)", blur_avg, sharp_avg)
	// Outside continuous corner: untouched red stripe.
	testing.expect_value(t, bb_pixel_at(px, w, 221, 101), dagda.Color{235, 45, 55, 255})

	// Frame 2: mutate background behind panel -> partial repaint + DAGDA_DAMAGE_CHECK clean on GPU!
	a.bg_bar_color = {40, 235, 90, 255}
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, host_render(&h))
	testing.expect_value(t, h.damage.last.full_repaint, false)
	testing.expect_value(t, h.damage.last_failure.failed, false)
}

@(test)
test_backdrop_blur_exiting_styled_button_opengl_live :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	gpu_buf: [32]u8
	gpu_want, err := os.lookup_env_buf(gpu_buf[:], "DAGDA_GPU_RENDERER")
	if err != nil || len(gpu_want) == 0 {
		return // opt-in GPU test, run with SDL_VIDEODRIVER=offscreen DAGDA_GPU_RENDERER=opengl
	}
	if !sdl.Init({.VIDEO}) {
		testing.fail_now(t, "SDL_Init(.VIDEO) failed")
	}
	defer sdl.Quit()

	win := sdl.CreateWindow("bb-exit-btn-gpu", 480, 320, {.HIDDEN})
	if !testing.expect(t, win != nil) { return }
	defer sdl.DestroyWindow(win)

	cname := make([]u8, len(gpu_want) + 1)
	defer delete(cname)
	copy(cname, gpu_want)
	r := sdl.CreateRenderer(win, cstring(raw_data(cname)))
	if !testing.expect(t, r != nil) { return }

	a := BB_Exit_Button_App{
		show_button  = true,
		bg_bar_color = {235, 50, 60, 255},
	}
	h: Host
	h.window = win
	h.renderer = r
	h.viewport = {480, 320}
	h.app = App{
		title         = "bb-exit-btn-gpu",
		width         = 480,
		height        = 320,
		user_data     = &a,
		canvas        = bb_exit_btn_canvas,
		graphics      = a.graphics[:],
		button_styles = a.btn_styles[:],
		transitions   = a.transitions[:],
	}
	if !testing.expect(t, font_init_ex(&h.font, false, ui_font = .System)) {
		sdl.DestroyRenderer(r)
		return
	}
	defer font_destroy(&h.font)
	host_init_window_resources(&h, true, driven_clock = true, video_driver = "offscreen")
	defer {
		h.window = nil
		host_destroy_window_resources(&h)
	}
	h.damage.check_enabled = true
	h.damage.check_record_only = true
	appearance_init(&h, true)
	if !testing.expect(t, host_rebuild_frame(&h)) { return }

	testing.expect(t, host_render(&h))
	testing.expect_value(t, h.damage.last_failure.failed, false)
	testing.expect(t, h.backdrop_blur.live_draws > 0)

	a.show_button = false
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, len(h.transitions.exiting_order) == 1)

	for col in ([3]dagda.Color{{40, 230, 80, 255}, {40, 120, 240, 255}, {240, 210, 40, 255}}) {
		_ = transition_advance(&h, 50.0)
		a.bg_bar_color = col
		testing.expect(t, host_rebuild_frame(&h))
		testing.expect(t, host_render(&h))
		testing.expect_value(t, h.damage.last.full_repaint, false)
		testing.expect_value(t, h.damage.last_failure.failed, false)
	}
}

// Regression test for PR #469 review finding #1:
// An exiting styled .Button with surface.backdrop_blur must record its expanded
// blur footprint in damage.odin AND keep backdrop_blur_frame_needs_live true
// during the entire exit fade while background content behind it mutates.
@(private = "file")
BB_Exit_Button_App :: struct {
	elements:     [3]dagda.Canvas_Element,
	graphics:     [2]Graphic,
	btn_styles:   [1]dagda.Button_Style_Entry,
	transitions:  [1]dagda.Element_Transition,
	show_button:  bool,
	bg_bar_color: dagda.Color,
}

@(private = "file")
bb_exit_btn_canvas :: proc(data: rawptr) -> dagda.Canvas {
	a := (^BB_Exit_Button_App)(data)
	// Place the exiting blurred button (no text so its own ink-extent pad stays
	// strictly inside tile row 2, cols 2..3: y = 128..191) and the mutating
	// background bar strictly outside the button's own tiles in tile (2, 3)
	// (y = 192..255), just 6px below the button's bottom edge so it sits deep
	// inside the radius=24 blur halo (reach_px=35). Without the exiting-button
	// blur footprint in damage.odin, tile (2, 3) is painted in a separate dirty
	// rect AFTER the button's tiles (2..3, 2), causing the button to sample
	// stale bar pixels on every exit frame.
	a.elements[0] = {info = {id = 1, role = "eb.bg"}, kind = .Rectangle, bounds = {0, 0, 480, 320}}
	a.elements[1] = {info = {id = 2, role = "eb.bar"}, kind = .Rectangle, bounds = {136, 194, 48, 28}}
	a.elements[2] = {info = {id = 3, role = "eb.btn"}, kind = .Button, bounds = {136, 148, 112, 40}}
	a.graphics = {
		{id = 1, fill = {22, 26, 36, 255}},
		{id = 2, fill = a.bg_bar_color},
	}
	a.btn_styles = {{
		id = 3,
		style = {
			corner_radius = 12,
			corner_style  = .Continuous,
			surface = dagda.Surface{
				backdrop_blur = dagda.Backdrop_Blur{
					radius   = 24,
					tint     = {30, 38, 56, 90},
					fallback = dagda.Color{30, 38, 56, 240},
				},
			},
		},
	}}
	a.transitions = {{
		id   = 3,
		exit = dagda.transition_exit(curve = dagda.transition_ease_out(240)),
	}}
	count := a.show_button ? 3 : 2
	return {size = {480, 320}, elements = a.elements[:count]}
}

@(test)
test_backdrop_blur_exiting_styled_button_damage_check :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a := BB_Exit_Button_App{
		show_button  = true,
		bg_bar_color = {235, 50, 60, 255},
	}
	surf := sdl.CreateSurface(480, 320, .RGBA32)
	if !testing.expect(t, surf != nil) { return }
	defer sdl.DestroySurface(surf)
	r := sdl.CreateSoftwareRenderer(surf)
	if !testing.expect(t, r != nil) { return }

	h: Host
	h.renderer = r
	h.viewport = {480, 320}
	h.app = App{
		title         = "bb-exit-btn-test",
		width         = 480,
		height        = 320,
		user_data     = &a,
		canvas        = bb_exit_btn_canvas,
		graphics      = a.graphics[:],
		button_styles = a.btn_styles[:],
		transitions   = a.transitions[:],
	}
	if !testing.expect(t, font_init_ex(&h.font, false, ui_font = .System)) {
		sdl.DestroyRenderer(r)
		return
	}
	defer font_destroy(&h.font)
	host_init_window_resources(&h, true, driven_clock = true, video_driver = "dummy")
	defer host_destroy_window_resources(&h)
	h.damage.check_enabled = true
	h.damage.check_record_only = true
	h.backdrop_blur.force_live_for_test = true
	appearance_init(&h, true)
	if !testing.expect(t, host_rebuild_frame(&h)) { return }

	// Frame 1: button visible over red bar.
	testing.expect(t, host_render(&h))
	testing.expect_value(t, h.damage.last_failure.failed, false)
	testing.expect(t, h.backdrop_blur.live_draws > 0)

	// Remove the button (starts exit fade) and mutate the background behind it
	// across multiple exit frames. Partial and full repaints must match pixel-for-pixel!
	a.show_button = false
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, len(h.transitions.exiting_order) == 1)
	testing.expect(t, backdrop_blur_frame_needs_live(&h))

	colors := [3]dagda.Color{{40, 230, 80, 255}, {40, 120, 240, 255}, {240, 210, 40, 255}}
	for col in colors {
		_ = transition_advance(&h, 50.0)
		a.bg_bar_color = col
		testing.expect(t, host_rebuild_frame(&h))
		testing.expect(t, backdrop_blur_frame_needs_live(&h))
		testing.expect(t, host_render(&h))
		testing.expect_value(t, h.damage.last.full_repaint, false)
		testing.expect_value(t, h.damage.last_failure.failed, false)
	}

	// Verify full-repaint mode (DAGDA_FULL_REPAINT=1) also keeps live blur active
	// when the exiting button is the ONLY blurred element in the scene!
	h.damage.disabled = true
	draws_before := h.backdrop_blur.live_draws
	fb_before := h.backdrop_blur.fallback_draws
	_ = transition_advance(&h, 30.0)
	testing.expect(t, backdrop_blur_frame_needs_live(&h))
	testing.expect(t, host_render(&h))
	testing.expect(t, h.backdrop_blur.live_draws > draws_before)
	testing.expect_value(t, h.backdrop_blur.fallback_draws, fb_before)
}

// Regression test for PR #469 review finding #3:
// Sub-pixel motion of a blurred rounded panel must reuse the cached mask texture
// instead of thrashing on fractional x/y screen coordinates.
@(private = "file")
BB_Slide_App :: struct {
	elements: [3]dagda.Canvas_Element,
	graphics: [3]Graphic,
	panel_x:  f32,
	panel_y:  f32,
}

@(private = "file")
bb_slide_canvas :: proc(data: rawptr) -> dagda.Canvas {
	a := (^BB_Slide_App)(data)
	a.elements = {
		{info = {id = 1, role = "sl.bg"}, kind = .Rectangle, bounds = {0, 0, 480, 320}},
		{info = {id = 2, role = "sl.stripe"}, kind = .Rectangle, bounds = {180, 40, 120, 240}},
		{info = {id = 3, role = "sl.panel"}, kind = .Rectangle, bounds = {a.panel_x, a.panel_y, 140, 96}},
	}
	a.graphics = {
		{id = 1, fill = {22, 26, 36, 255}},
		{id = 2, fill = {230, 60, 70, 255}},
		{
			id            = 3,
			corner_radius = 18,
			corner_style  = .Continuous,
			backdrop_blur = dagda.Backdrop_Blur{radius = 12, tint = {255, 255, 255, 50}},
		},
	}
	return {size = {480, 320}, elements = a.elements[:]}
}

@(test)
test_backdrop_blur_mask_cache_subpixel_motion :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a := BB_Slide_App{panel_x = 120.0, panel_y = 80.0}
	surf := sdl.CreateSurface(480, 320, .RGBA32)
	if !testing.expect(t, surf != nil) { return }
	defer sdl.DestroySurface(surf)
	r := sdl.CreateSoftwareRenderer(surf)
	if !testing.expect(t, r != nil) { return }

	h: Host
	h.renderer = r
	h.viewport = {480, 320}
	h.app = App{
		title     = "bb-slide-test",
		width     = 480,
		height    = 320,
		user_data = &a,
		canvas    = bb_slide_canvas,
		graphics  = a.graphics[:],
	}
	if !testing.expect(t, font_init_ex(&h.font, false, ui_font = .System)) {
		sdl.DestroyRenderer(r)
		return
	}
	defer font_destroy(&h.font)
	host_init_window_resources(&h, true, driven_clock = true, video_driver = "dummy")
	defer host_destroy_window_resources(&h)
	h.damage.check_enabled = true
	h.damage.check_record_only = true
	h.backdrop_blur.force_live_for_test = true
	appearance_init(&h, true)

	for step in 0 ..< 20 {
		a.panel_x = 120.0 + f32(step) * 2.37
		a.panel_y = 80.0 + f32(step) * 1.23
		if !testing.expect(t, host_rebuild_frame(&h)) { return }
		testing.expect(t, host_render(&h))
		testing.expect_value(t, h.damage.last_failure.failed, false)
	}
	// Constant size/radius sliding across 20 fractional positions -> exactly 1 cached mask!
	testing.expect_value(t, len(h.backdrop_blur.masks), 1)
}

@(test)
test_backdrop_blur_pyramid_pool_aging_and_unused_graphics :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a := BB_Test_App{
		panel_blur   = {radius = 16, tint = {255, 255, 255, 50}},
		panel_corner = .Continuous,
		panel_radius = 16,
		bg_bar_color = {200, 40, 40, 255},
		halo_color   = {22, 26, 36, 255},
	}
	h, surf, ok := bb_make_host(t, &a, force_live = true)
	if !ok { return }
	defer bb_destroy_host(&h, surf)

	// Render once to allocate a pyramid in the pool.
	testing.expect(t, host_render(&h))
	testing.expect_value(t, len(h.backdrop_blur.pyramids), 1)
	testing.expect(t, h.backdrop_blur.pyramid_bytes > 0)
	testing.expect(t, h.backdrop_blur.pyramid_bytes <= BACKDROP_BLUR_POOL_MAX_BYTES)

	// Verify Graphic.backdrop_blur is also reported in driver surface_reports (#443).
	rep, has_rep := dagda.surface_report_of(h.frame, 14)
	testing.expect(t, has_rep && rep.has_surface)
	bb_rep, has_bb_rep := dagda.surface_backdrop_blur(rep.surface)
	testing.expect(t, has_bb_rep)
	testing.expect_value(t, dagda.backdrop_blur_clamped_radius(bb_rep), f32(16))

	// Advance frame_index past BACKDROP_BLUR_POOL_MAX_IDLE without using the pyramid -> pruned!
	for _ in 0 ..= int(BACKDROP_BLUR_POOL_MAX_IDLE) + 1 {
		backdrop_blur_frame_begin(&h)
		backdrop_blur_frame_end(&h)
	}
	testing.expect_value(t, len(h.backdrop_blur.pyramids), 0)
	testing.expect_value(t, h.backdrop_blur.pyramid_bytes, i64(0))

	// Verify backdrop_blur_frame_needs_live ignores unused graphics not in h.frame.elements.
	a.panel_blur.radius = 0
	testing.expect(t, host_rebuild_frame(&h))
	unused_g := [2]Graphic{
		{id = 1, fill = {22, 26, 36, 255}},
		{id = 9999, backdrop_blur = dagda.Backdrop_Blur{radius = 18, tint = {255, 255, 255, 60}}},
	}
	h.app.graphics = unused_g[:]
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, !backdrop_blur_frame_needs_live(&h))
}

// Regression test for PR #469 follow-up #2:
// Two live blurred elements in the same frame whose combined pyramid memory
// exceeds BACKDROP_BLUR_POOL_MAX_BYTES (32 MB) must never evict each other
// mid-frame (zero per-frame thrash after frame 1), while resizing to a smaller
// panel still reclaims the stale oversized pyramid once unused.
@(private = "file")
BB_Large_Pool_App :: struct {
	elements:     [3]dagda.Canvas_Element,
	graphics:     [2]Graphic,
	btn_styles:   [1]dagda.Button_Style_Entry,
	bg_color:     dagda.Color,
	panel_bounds: dagda.Rect,
}

@(private = "file")
bb_large_pool_canvas :: proc(data: rawptr) -> dagda.Canvas {
	a := (^BB_Large_Pool_App)(data)
	a.elements = {
		{info = {id = 1, role = "lp.bg"}, kind = .Rectangle, bounds = {0, 0, 2200, 1900}},
		{info = {id = 2, role = "lp.panel"}, kind = .Rectangle, bounds = a.panel_bounds},
		{info = {id = 3, role = "lp.btn"}, kind = .Button, text = "Glass", bounds = {40, 40, 140, 56}},
	}
	a.graphics = {
		{id = 1, fill = a.bg_color},
		{
			id            = 2,
			backdrop_blur = dagda.Backdrop_Blur{radius = 12, tint = {30, 40, 60, 80}},
		},
	}
	a.btn_styles = {{
		id = 3,
		style = {
			corner_radius = 10,
			surface = dagda.Surface{
				backdrop_blur = dagda.Backdrop_Blur{radius = 10, tint = {255, 255, 255, 60}},
			},
		},
	}}
	return {size = {2200, 1900}, elements = a.elements[:]}
}

@(test)
test_backdrop_blur_pyramid_pool_no_current_frame_eviction :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a := BB_Large_Pool_App{
		bg_color     = {220, 50, 60, 255},
		panel_bounds = {20, 20, 2100, 1800},
	}
	surf := sdl.CreateSurface(2200, 1900, .RGBA32)
	if !testing.expect(t, surf != nil) { return }
	defer sdl.DestroySurface(surf)
	r := sdl.CreateSoftwareRenderer(surf)
	if !testing.expect(t, r != nil) { return }

	h: Host
	h.renderer = r
	h.viewport = {2200, 1900}
	h.app = App{
		title         = "bb-large-pool-test",
		width         = 2200,
		height        = 1900,
		user_data     = &a,
		canvas        = bb_large_pool_canvas,
		graphics      = a.graphics[:],
		button_styles = a.btn_styles[:],
	}
	if !testing.expect(t, font_init_ex(&h.font, false, ui_font = .System)) {
		sdl.DestroyRenderer(r)
		return
	}
	defer font_destroy(&h.font)
	host_init_window_resources(&h, true, driven_clock = true, video_driver = "dummy")
	defer host_destroy_window_resources(&h)
	h.backdrop_blur.force_live_for_test = true
	appearance_init(&h, true)
	if !testing.expect(t, host_rebuild_frame(&h)) { return }

	// Frame 1: allocates both pyramids; combined working set exceeds 32 MB.
	testing.expect(t, host_render(&h))
	testing.expect_value(t, len(h.backdrop_blur.pyramids), 2)
	testing.expect_value(t, h.backdrop_blur.pyramid_allocs, u64(2))
	testing.expect(t, h.backdrop_blur.pyramid_bytes > BACKDROP_BLUR_POOL_MAX_BYTES)

	// Frames 2..5: mutate background so both blurred elements repaint every
	// frame. Both pyramids must stay resident with zero new allocations.
	colors := [4]dagda.Color{{40, 200, 80, 255}, {40, 110, 230, 255}, {230, 190, 40, 255}, {180, 60, 220, 255}}
	for col in colors {
		a.bg_color = col
		testing.expect(t, host_rebuild_frame(&h))
		testing.expect(t, host_render(&h))
		testing.expect_value(t, len(h.backdrop_blur.pyramids), 2)
		testing.expect_value(t, h.backdrop_blur.pyramid_allocs, u64(2))
	}

	// Frame 6: resize the large panel down; the stale >32 MB pyramid from
	// earlier frames must be reclaimed immediately.
	a.panel_bounds = {20, 20, 320, 200}
	a.bg_color = {80, 160, 200, 255}
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, host_render(&h))
	testing.expect_value(t, len(h.backdrop_blur.pyramids), 2)
	testing.expect_value(t, h.backdrop_blur.pyramid_allocs, u64(3))
	testing.expect(t, h.backdrop_blur.pyramid_bytes <= BACKDROP_BLUR_POOL_MAX_BYTES)

	// Frame 7: steady state again -> zero additional allocations.
	a.bg_color = {120, 140, 180, 255}
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, host_render(&h))
	testing.expect_value(t, h.backdrop_blur.pyramid_allocs, u64(3))
}
