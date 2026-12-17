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
test_smooth_text_subpixel_position :: proc(t: ^testing.T) {
	// Smooth 1x uses 4 horizontal subpixel phases (0, 0.25, 0.5, 0.75).
	Case :: struct {
		x, sx, sy: f32,
		px:        u32,
		legacy:    bool,
		allow:     bool,
		want_x:    i32,
		want_p:    u8,
	}
	cases := [?]Case{
		// 1x positive quarter-pixel rounding
		{10.00, 1, 1, 14, false, true, 10, 0},
		{10.12, 1, 1, 14, false, true, 10, 0},
		{10.13, 1, 1, 14, false, true, 10, 1},
		{10.37, 1, 1, 14, false, true, 10, 1},
		{10.38, 1, 1, 14, false, true, 10, 2},
		{10.62, 1, 1, 14, false, true, 10, 2},
		{10.63, 1, 1, 14, false, true, 10, 3},
		{10.87, 1, 1, 14, false, true, 10, 3},
		{10.88, 1, 1, 14, false, true, 11, 0},
		// 1x negative coordinates keep Euclidean phase in 0..3
		{-0.13, 1, 1, 14, false, true, -1, 3},
		{-0.50, 1, 1, 14, false, true, -1, 2},
		{-0.75, 1, 1, 14, false, true, -1, 1},
		{-1.00, 1, 1, 14, false, true, -1, 0},
		// Fractional 1.5x scale uses 4 phases in physical pixels
		{10.50, 1.5, 1.5, 21, false, true, 15, 3}, // 15.75 -> (15, 3)
		// 2x HiDPI rounds in physical pixels with phase 0 (no 4x atlas bloat)
		{10.60, 2, 2, 28, false, true, 21, 0}, // 21.2 -> 21 (legacy gave floor(10.6)*2 = 20!)
		{10.80, 2, 2, 28, false, true, 22, 0}, // 21.6 -> 22
		// Oversized glyph (> 48px) rounds in physical pixels with phase 0
		{10.60, 1, 1, 64, false, true, 11, 0},
		// Colour glyph (allow_subpixel=false) rounds in physical pixels with phase 0
		{10.60, 1, 1, 16, false, false, 11, 0},
		// Anisotropic scale disables subpixel phase and rounds in physical pixels
		{10.60, 1.5, 1, 14, false, true, 16, 0},
		// Legacy mode preserves exact v0.18.0 math.round(math.floor(x)*sx)
		{10.90, 1, 1, 14, true, true, 10, 0},
		{10.60, 2, 2, 28, true, true, 20, 0},
	}
	for tc in cases {
		got_x, got_p := smooth_text_subpixel_position(tc.x, tc.sx, tc.sy, tc.px, tc.legacy, tc.allow)
		testing.expectf(t, got_x == tc.want_x && got_p == tc.want_p,
			"pos(%v, sx=%v, sy=%v, px=%d, legacy=%v, allow=%v): got (%d,%d), want (%d,%d)",
			tc.x, tc.sx, tc.sy, tc.px, tc.legacy, tc.allow, got_x, got_p, tc.want_x, tc.want_p)
	}
}

@(test)
test_smooth_text_tone_luts_and_quantization :: proc(t: ^testing.T) {
	// Legacy always returns .Raw.
	testing.expect_value(t, smooth_text_tone({255, 255, 255, 255}, true), Glyph_Tone.Raw)
	testing.expect_value(t, smooth_text_tone({0, 0, 0, 255}, true), Glyph_Tone.Raw)

	// Smooth quantizes Rec. 709 luminance across the four buckets.
	testing.expect_value(t, smooth_text_tone({26, 29, 35, 255}, false), Glyph_Tone.Dark)
	testing.expect_value(t, smooth_text_tone({96, 104, 117, 255}, false), Glyph_Tone.Mid_Dark)
	testing.expect_value(t, smooth_text_tone({148, 156, 168, 255}, false), Glyph_Tone.Mid_Light)
	testing.expect_value(t, smooth_text_tone({234, 236, 239, 255}, false), Glyph_Tone.Light)
	testing.expect_value(t, smooth_text_tone({255, 255, 255, 255}, false), Glyph_Tone.Light)

	// Every LUT preserves 0 -> 0 and 255 -> 255, is monotonically non-decreasing,
	// and brighter foreground buckets lift mid-coverage more than darker ones.
	for bi in 0 ..< len(SMOOTH_TEXT_TONE_LUTS) {
		lut := SMOOTH_TEXT_TONE_LUTS[bi]
		testing.expect_value(t, lut[0], u8(0))
		testing.expect_value(t, lut[255], u8(255))
		for i in 1 ..< 256 {
			testing.expectf(t, lut[i] >= lut[i - 1], "lut %d non-monotonic at %d: %d < %d", bi, i, lut[i], lut[i - 1])
		}
	}
	// At 50% coverage (128), Light lifts clearly above linear 128, and buckets increase monotonically.
	for bi in 1 ..< len(SMOOTH_TEXT_TONE_LUTS) {
		testing.expect(t, SMOOTH_TEXT_TONE_LUTS[bi][128] > SMOOTH_TEXT_TONE_LUTS[bi - 1][128])
	}
	testing.expect(t, SMOOTH_TEXT_TONE_LUTS[3][128] >= 155)
}

@(test)
test_smooth_text_env_opt_out :: proc(t: ^testing.T) {
	// Test pure parser and App-vs-env precedence without mutating process env.
	testing.expect(t, !smooth_text_parse_legacy(""))
	testing.expect(t, !smooth_text_resolve_legacy(false, ""))
	testing.expect(t, smooth_text_resolve_legacy(true, ""))

	for v in ([?]string{"1", "true", "TRUE", "YES", "on", "  true  ", "\t1\n"}) {
		testing.expectf(t, smooth_text_parse_legacy(v), "value %q should parse as legacy", v)
		testing.expectf(t, smooth_text_resolve_legacy(false, v), "env %q should enable legacy", v)
		testing.expectf(t, smooth_text_resolve_legacy(true, v), "env %q + app_disable should enable legacy", v)
	}
	for v in ([?]string{"0", "false", "no", "off", "", " ", "unknown"}) {
		testing.expectf(t, !smooth_text_parse_legacy(v), "value %q should keep smooth text", v)
		testing.expectf(t, !smooth_text_resolve_legacy(false, v), "env %q should keep smooth text", v)
		testing.expectf(t, smooth_text_resolve_legacy(true, v), "App.disable_smooth_text must win over env %q", v)
	}
}

@(test)
test_smooth_text_subpixel_phases_shift_center_of_mass :: proc(t: ^testing.T) {
	font: Font
	if !testing.expect(t, font_init(&font)) { return }
	defer font_destroy(&font)
	s := shaper_get(&font)
	if !testing.expect(t, s != nil) { return }
	line := shape_line(&font, "H", 14, {})
	if !testing.expect(t, line != nil && len(line.glyphs) == 1) { return }
	sg := line.glyphs[0]

	com: [TEXT_SUBPIXEL_PHASES]f64
	for p in u8(0) ..< u8(TEXT_SUBPIXEL_PHASES) {
		g := shaped_glyph_get(&font, s, sg.face, sg.id, 14, p, .Raw)
		if !testing.expect(t, g.width > 0 && g.height > 0 && len(g.alpha) > 0) { return }
		sum_x, sum_a: f64
		for y in 0 ..< g.height {
			for x in 0 ..< g.width {
				a := f64(g.alpha[y * g.width + x])
				sum_x += a * (f64(g.bearing_x + x) + 0.5)
				sum_a += a
			}
		}
		if !testing.expect(t, sum_a > 0) { return }
		com[p] = sum_x / sum_a
	}
	// Each phase step should shift center of mass right by ~0.25 px (within 0.10..0.40 px).
	for p in 1 ..< TEXT_SUBPIXEL_PHASES {
		delta := com[p] - com[p - 1]
		testing.expectf(t, delta > 0.10 && delta < 0.40,
			"phase %d -> %d center-of-mass shift = %.3f px (com=%v)", p - 1, p, delta, com)
	}
}

@(test)
test_smooth_text_atlas_stays_bounded_with_phases :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	surf := sdl.CreateSurface(480, 200, .RGBA32)
	if !testing.expect(t, surf != nil) { return }
	defer sdl.DestroySurface(surf)
	r := sdl.CreateSoftwareRenderer(surf)
	if !testing.expect(t, r != nil) { return }
	defer sdl.DestroyRenderer(r)

	font: Font
	if !testing.expect(t, font_init(&font)) { return }
	defer font_destroy(&font)

	// Steady-state UI sample: realistic 12-15 px labels in dark and light tones.
	UI_Row :: struct {
		text:  string,
		x, y:  f32,
		px:    f32,
		color: sdl.Color,
	}
	rows := [?]UI_Row{
		{"Workspace", 10.25, 16, 15, {234, 236, 239, 255}},
		{"No messages", 10.50, 40, 14, {234, 236, 239, 255}},
		{"Find in Workspace", 10.75, 64, 13, {148, 156, 168, 255}},
		{"No messages  Workspace  Find", 10.00, 88, 12, {26, 29, 35, 255}},
		{"Smooth 1x UI text stays even.", 10.35, 112, 14, {26, 29, 35, 255}},
		{"Settings  Export  Help  0123456789", 10.60, 136, 13, {96, 104, 117, 255}},
	}

	draw_frame :: proc(font: ^Font, r: ^sdl.Renderer, rows: []UI_Row) {
		font.atlas.frame_start = font.atlas.clock
		font.atlas.in_frame = true
		for row in rows {
			_ = font_draw_text(font, r, row.text, row.x, row.y, row.px, row.color, 1, 1)
		}
		atlas_frame_end(font)
	}

	// Warm-up frame: should allocate 1..2 pages and evict nothing.
	draw_frame(&font, r, rows[:])
	testing.expectf(t, len(font.atlas.pages) >= 1 && len(font.atlas.pages) <= 2,
		"expected 1..2 atlas pages for steady-state UI sample, got %d", len(font.atlas.pages))
	testing.expectf(t, font.atlas.trace_created >= 1 && font.atlas.trace_created <= 2,
		"expected 1..2 pages created on warm-up, got %d", font.atlas.trace_created)
	testing.expect_value(t, font.atlas.trace_evicted, 0)

	created_warm := font.atlas.trace_created
	evicted_warm := font.atlas.trace_evicted

	// Subsequent steady-state frames must create no pages and evict nothing.
	for _ in 0 ..< 4 {
		draw_frame(&font, r, rows[:])
	}
	testing.expect_value(t, font.atlas.trace_created, created_warm)
	testing.expect_value(t, font.atlas.trace_evicted, evicted_warm)
	testing.expectf(t, len(font.atlas.pages) >= 1 && len(font.atlas.pages) <= 2,
		"steady-state pages grew to %d", len(font.atlas.pages))
}

@(test)
test_smooth_text_render_png_opt_out :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		return
	}
	defer sdl.Quit()

	Sample :: struct {
		elements:     [2]dagda.Canvas_Element,
		graphics:     [1]Graphic,
		label_styles: [1]dagda.Label_Style_Entry,
	}
	s := Sample{
		graphics = {{id = 1, fill = {24, 26, 31, 255}}},
		label_styles = {{id = 2, style = {box = .None, color = dagda.Color{234, 236, 239, 255}, font_size = 14}}},
	}
	canvas_proc :: proc(data: rawptr) -> dagda.Canvas {
		s := (^Sample)(data)
		s.elements = {
			{info = {id = 1, role = "bg"}, kind = .Rectangle, bounds = {0, 0, 200, 48}},
			{info = {id = 2, role = "label"}, kind = .Label, text = "No messages", bounds = {10, 12, 180, 24}},
		}
		return {size = {200, 48}, elements = s.elements[:]}
	}

	tables_smooth := Render_Png_Tables{
		graphics     = s.graphics[:],
		label_styles = s.label_styles[:],
	}
	tables_legacy := tables_smooth
	tables_legacy.disable_smooth_text = true

	png_smooth, ok_s := render_png(canvas_proc, &s, {200, 48}, tables_smooth, 1)
	if !testing.expect(t, ok_s && len(png_smooth) > 0) { return }
	defer delete(png_smooth)

	png_explicit, ok_e := render_png(canvas_proc, &s, {200, 48}, tables_legacy, 1)
	if !testing.expect(t, ok_e && len(png_explicit) > 0) { return }
	defer delete(png_explicit)

	testing.expect(t, string(png_smooth) != string(png_explicit),
		"render_png with disable_smooth_text=true must differ from default smooth mode")

	// Also verify inheritance from an active callback_host whose App opted out.
	outer: Host
	outer.app.disable_smooth_text = true
	prev := callback_host
	callback_host = &outer
	defer callback_host = prev

	png_inherited, ok_i := render_png(canvas_proc, &s, {200, 48}, tables_smooth, 1)
	if !testing.expect(t, ok_i && len(png_inherited) > 0) { return }
	defer delete(png_inherited)

	testing.expect(t, string(png_inherited) == string(png_explicit),
		"render_png must inherit App.disable_smooth_text from callback_host")
}

@(test)
test_smooth_text_color_fallback_folds_phase_and_tone :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	ttf := ttf_build_emoji_font(nil)
	defer delete(ttf)

	with_synthetic_emoji_font(t, "smooth_color_fb.ttf", ttf, proc(t: ^testing.T, font: ^Font) {
		surf := sdl.CreateSurface(120, 64, .RGBA32)
		if !testing.expect(t, surf != nil) { return }
		defer sdl.DestroySurface(surf)
		r := sdl.CreateSoftwareRenderer(surf)
		if !testing.expect(t, r != nil) { return }
		defer sdl.DestroyRenderer(r)
		defer font_destroy_textures(font)

		// U+1F1EF (Regional Indicator J) is absent from DejaVuSans and skipped by
		// emoji_collect_cluster (no emoji_presentation), so shaping resolves it
		// through s.fallbacks[0] rather than s.emoji.face.
		font.lcd_order = .RGB
		ri := "\U0001F1EF"
		colors := [4]sdl.Color{
			{20, 20, 20, 255},
			{96, 104, 117, 255},
			{160, 168, 178, 255},
			{240, 242, 245, 255},
		}

		// 1) Shaped path across all 4 subpixel x offsets and all 4 tones.
		for col in colors {
			for step in 0 ..< 4 {
				_ = font_draw_text(font, r, ri, 10.0 + f32(step) * 0.25, 8, 16, col, 1, 1)
			}
		}
		if testing.expect(t, font.shaper != nil) {
			rgba_entries := 0
			for key, g in font.shaper.glyphs {
				if len(g.rgba) > 0 {
					rgba_entries += 1
					testing.expect(t, !key.lcd && !g.lcd)
					testing.expect_value(t, key.phase, u8(0))
					testing.expect_value(t, key.tone, Glyph_Tone.Raw)
				}
			}
			testing.expectf(t, rgba_entries == 1,
				"colour fallback glyph should cache 1 RGBA entry (phase=0, tone=.Raw), got %d", rgba_entries)

			// Direct shaped_glyph_get with non-zero phase and non-Raw tone must also fold.
			line := shape_line(font, ri, 16, {})
			if testing.expect(t, line != nil && len(line.glyphs) == 1) {
				sg := line.glyphs[0]
				g0 := shaped_glyph_get(font, font.shaper, sg.face, sg.id, 16, 0, .Raw)
				g3 := shaped_glyph_get(font, font.shaper, sg.face, sg.id, 16, 3, .Light)
				testing.expect(t, g0 == g3, "colour fallback shaped_glyph_get must fold phase and tone to same entry")
			}
		}

		// Verify placement of colour fallback at x=10.75 rounds to phys_x=11 (not 10).
		_ = sdl.SetRenderDrawColor(r, 0, 0, 0, 255)
		_ = sdl.RenderClear(r)
		_ = font_draw_text(font, r, ri, 10.0, 8, 16, {255, 255, 255, 255}, 1, 1)
		_ = sdl.FlushRenderer(r)
		first_x_at_10 := i32(-1)
		outer10: for x in i32(0) ..< surf.w {
			for y in i32(0) ..< surf.h {
				pr, pg, pb, pa: u8
				_ = sdl.ReadSurfacePixel(surf, x, y, &pr, &pg, &pb, &pa)
				if pr > 0 || pg > 0 || pb > 0 { first_x_at_10 = x; break outer10 }
			}
		}
		_ = sdl.SetRenderDrawColor(r, 0, 0, 0, 255)
		_ = sdl.RenderClear(r)
		_ = font_draw_text(font, r, ri, 10.75, 8, 16, {255, 255, 255, 255}, 1, 1)
		_ = sdl.FlushRenderer(r)
		first_x_at_1075 := i32(-1)
		outer1075: for x in i32(0) ..< surf.w {
			for y in i32(0) ..< surf.h {
				pr, pg, pb, pa: u8
				_ = sdl.ReadSurfacePixel(surf, x, y, &pr, &pg, &pb, &pa)
				if pr > 0 || pg > 0 || pb > 0 { first_x_at_1075 = x; break outer1075 }
			}
		}
		testing.expectf(t, first_x_at_10 >= 0 && first_x_at_1075 == first_x_at_10 + 1,
			"colour fallback at x=10.75 should land 1 px right of x=10.0 (got %d vs %d)",
			first_x_at_1075, first_x_at_10)

		// 2) Unshaped fallback path across all 4 phases and all 4 tones.
		font.shaper.failed = true
		for col in colors {
			for step in 0 ..< 4 {
				_ = font_draw_text_baseline_face(font, r, ri, 10.0 + f32(step) * 0.25, 24, 16, {}, col, 1, 1)
			}
		}
		// Direct font_get_glyph_face with non-zero phase/tone must fold too.
		u0 := font_get_glyph_face(font, 0x1F1EF, 16, {}, 0, .Raw)
		u2 := font_get_glyph_face(font, 0x1F1EF, 16, {}, 2, .Dark)
		testing.expect(t, u0 == u2, "colour fallback font_get_glyph_face must fold phase and tone")
		unshaped_rgba := 0
		for key, g in font.glyphs {
			if len(g.rgba) > 0 {
				unshaped_rgba += 1
				testing.expect_value(t, key.phase, u8(0))
				testing.expect_value(t, key.tone, Glyph_Tone.Raw)
			}
		}
		testing.expectf(t, unshaped_rgba == 1,
			"unshaped colour fallback should cache 1 RGBA entry, got %d", unshaped_rgba)
	})
}

@(test)
test_smooth_text_glyph_cache_trim :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	surf := sdl.CreateSurface(480, 64, .RGBA32)
	if !testing.expect(t, surf != nil) { return }
	defer sdl.DestroySurface(surf)
	r := sdl.CreateSoftwareRenderer(surf)
	if !testing.expect(t, r != nil) { return }
	defer sdl.DestroyRenderer(r)

	font: Font
	if !testing.expect(t, font_init(&font)) { return }
	defer font_destroy(&font)

	full_text := "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"

	// Full frame 0: populate shaped glyphs onto a valid atlas page, plus unslotted CPU glyphs.
	font.atlas.frame_start = font.atlas.clock
	font.atlas.in_frame = true
	_ = font_draw_text(&font, r, full_text, 4, 10, 14, {234, 236, 239, 255}, 1, 1)
	for ch in "abcdefghijklmnop" {
		_ = font_get_glyph(&font, ch, 14) // unslotted CPU masks (no atlas slot)
	}
	atlas_frame_end(&font)

	before_shaped := len(font.shaper.glyphs)
	testing.expect(t, before_shaped >= 30)
	testing.expect_value(t, len(font.glyphs), 16)

	// Warm the partial-frame caret glyph once, then record raster count.
	font.atlas.frame_start = font.atlas.clock
	font.atlas.in_frame = true
	_ = font_draw_text(&font, r, "|", 4, 34, 14, {234, 236, 239, 255}, 1, 1)
	atlas_frame_end(&font)
	rasters_before_partials := font.atlas.trace_rasters

	// Run 80 partial frames (exceeding GLYPH_CACHE_STALE_FRAMES) with a trim cap
	// far below the resident working set. Resident glyphs with valid atlas slots
	// must NEVER be trimmed, while unslotted stale entries trim with hysteresis
	// down to limit/2 (= 4).
	for _ in 0 ..< 80 {
		font.atlas.frame_start = font.atlas.clock
		font.atlas.in_frame = true
		_ = font_draw_text(&font, r, "|", 4, 34, 14, {234, 236, 239, 255}, 1, 1)
		atlas_frame_end(&font)
		glyph_cache_trim(&font, 8, 10)
	}

	// Unslotted stale entries trimmed with hysteresis to limit/2 (4), not 0.
	testing.expect_value(t, len(font.glyphs), 4)
	// Valid-slot shaped glyphs stayed intact despite 80 partial frames over the cap.
	testing.expect(t, len(font.shaper.glyphs) >= before_shaped)

	// Next full frame must cause ZERO re-rasterisations.
	font.atlas.frame_start = font.atlas.clock
	font.atlas.in_frame = true
	_ = font_draw_text(&font, r, full_text, 4, 10, 14, {234, 236, 239, 255}, 1, 1)
	atlas_frame_end(&font)
	testing.expect_value(t, font.atlas.trace_rasters, rasters_before_partials)

	// Now simulate page eviction (invalid slots) followed by a short burst of
	// partial frames (< min_age): hysteresis age protects recently used evicted
	// entries so the next full frame still causes ZERO re-rasterisations.
	atlas_clear_pages(&font)
	for _ in 0 ..< 4 {
		font.atlas.frame_start = font.atlas.clock
		font.atlas.in_frame = true
		_ = font_draw_text(&font, r, "|", 4, 34, 14, {234, 236, 239, 255}, 1, 1)
		atlas_frame_end(&font)
		glyph_cache_trim(&font, 8, 10)
	}
	font.atlas.frame_start = font.atlas.clock
	font.atlas.in_frame = true
	_ = font_draw_text(&font, r, full_text, 4, 10, 14, {234, 236, 239, 255}, 1, 1)
	atlas_frame_end(&font)
	testing.expect_value(t, font.atlas.trace_rasters, rasters_before_partials)

	// Finally, once evicted entries age past min_age, trim reclaims them down to
	// limit/2 while keeping entries on the current valid page.
	atlas_clear_pages(&font)
	for _ in 0 ..< 12 {
		font.atlas.frame_start = font.atlas.clock
		font.atlas.in_frame = true
		_ = font_draw_text(&font, r, "|", 4, 34, 14, {234, 236, 239, 255}, 1, 1)
		atlas_frame_end(&font)
	}
	glyph_cache_trim(&font, 8, 10)
	testing.expectf(t, len(font.shaper.glyphs) == 4,
		"expected aged evicted shaped glyphs to trim to limit/2 (4), got %d", len(font.shaper.glyphs))
}

@(test)
test_smooth_text_path_extent_close_to_legacy :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	surf := sdl.CreateSurface(400, 240, .RGBA32)
	if !testing.expect(t, surf != nil) { return }
	defer sdl.DestroySurface(surf)
	r := sdl.CreateSoftwareRenderer(surf)
	if !testing.expect(t, r != nil) { return }
	defer sdl.DestroyRenderer(r)

	resolve_once :: proc(t: ^testing.T, r: ^sdl.Renderer, legacy: bool) -> (arc_ext, bez_ext, arc_bounds, bez_bounds: dagda.Rect) {
		h: Host
		h.renderer = r
		h.viewport = {400, 240}
		if !testing.expect(t, font_init(&h.font)) { return }
		defer {
			text_path_cache_destroy(&h.text_path_cache)
			delete(h.text_paths)
			font_destroy(&h.font)
		}
		h.font.legacy_text = legacy

		els := [2]dagda.Resolved_Element{
			{info = {id = 1, role = "path.arc_up"}, kind = .Label, text = "DAGDA ARC TOP"},
			{info = {id = 2, role = "path.bezier"}, kind = .Label, text = "Smooth Curve"},
		}
		entries := [2]Text_Path_Entry{
			{id = 1, path = dagda.Path_Arc{center = {200, 140}, radii = {100, 80}, start = 200, sweep = 140}, options = {align = .Center}},
			{id = 2, path = dagda.Path_Cubic{p0 = {40, 200}, p1 = {140, 150}, p2 = {260, 230}, p3 = {360, 190}}, options = {align = .Center}},
		}
		lstyles := [2]dagda.Label_Style_Entry{
			{id = 1, style = {color = dagda.Color{234, 236, 239, 255}, font_size = 18}},
			{id = 2, style = {color = dagda.Color{234, 236, 239, 255}, font_size = 16}},
		}
		h.app.text_paths = entries[:]
		h.frame.has_canvas = true
		h.frame.transform = {scale = 1}
		h.frame.elements = els[:]
		h.frame.label_styles = lstyles[:]
		if !testing.expect(t, host_resolve_text_paths(&h)) { return }
		tp1, ok1 := dagda.text_path_of(h.frame, 1)
		tp2, ok2 := dagda.text_path_of(h.frame, 2)
		testing.expect(t, ok1 && ok2)
		return tp1.extent_window, tp2.extent_window, h.frame.elements[0].bounds, h.frame.elements[1].bounds
	}

	s_arc, s_bez, s_ab, s_bb := resolve_once(t, r, false)
	l_arc, l_bez, l_ab, l_bb := resolve_once(t, r, true)
	testing.expect(t, s_arc.width > 50 && s_bez.width > 50)
	// Smooth extents come from light-hinted bitmaps: within 2 px of legacy.
	close :: proc(a, b: dagda.Rect) -> bool {
		return abs(a.x - b.x) <= 2 && abs(a.y - b.y) <= 2 &&
		       abs((a.x + a.width) - (b.x + b.width)) <= 2 &&
		       abs((a.y + a.height) - (b.y + b.height)) <= 2
	}
	testing.expectf(t, close(s_arc, l_arc), "arc smooth %v legacy %v", s_arc, l_arc)
	testing.expectf(t, close(s_bez, l_bez), "bezier smooth %v legacy %v", s_bez, l_bez)
	testing.expectf(t, close(s_ab, l_ab), "arc bounds smooth %v legacy %v", s_ab, l_ab)
	testing.expectf(t, close(s_bb, l_bb), "bezier bounds smooth %v legacy %v", s_bb, l_bb)
}

@(test)
test_smooth_text_path_uses_tone_lut :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	surf := sdl.CreateSurface(240, 100, .RGBA32)
	if !testing.expect(t, surf != nil) { return }
	defer sdl.DestroySurface(surf)
	r := sdl.CreateSoftwareRenderer(surf)
	if !testing.expect(t, r != nil) { return }
	defer sdl.DestroyRenderer(r)

	run_once :: proc(t: ^testing.T, r: ^sdl.Renderer, legacy: bool) -> (has_light_tone: bool, has_raw_tone: bool) {
		h: Host
		h.renderer = r
		h.viewport = {240, 100}
		if !testing.expect(t, font_init(&h.font)) { return }
		defer {
			text_path_cache_destroy(&h.text_path_cache)
			delete(h.text_paths)
			font_destroy(&h.font)
		}
		h.font.legacy_text = legacy

		el := dagda.Resolved_Element{
			info   = {id = 1, role = "curved"},
			kind   = .Label,
			text   = "Arc",
			bounds = {10, 10, 220, 80},
		}
		entry := Text_Path_Entry{
			id   = 1,
			path = dagda.Path_Arc{center = {120, 80}, radii = {70, 50}, start = 180, sweep = 180},
		}
		lstyles := [1]dagda.Label_Style_Entry{{
			id    = 1,
			style = {color = dagda.Color{234, 236, 239, 255}, font_size = 16},
		}}
		h.app.text_paths = []Text_Path_Entry{entry}
		h.frame.has_canvas = true
		h.frame.transform = {scale = 1}
		h.frame.elements = []dagda.Resolved_Element{el}
		h.frame.label_styles = lstyles[:]
		if !testing.expect(t, host_resolve_text_paths(&h)) { return }
		_ = draw_text_path(&h, h.frame.elements[0], 1, 1, 1)
		if h.font.shaper != nil {
			for k in h.font.shaper.glyphs {
				if k.tone == .Light { has_light_tone = true }
				if k.tone == .Raw { has_raw_tone = true }
			}
		}
		return
	}

	s_light, s_raw := run_once(t, r, false)
	testing.expect(t, s_light && !s_raw, "smooth text-on-path should use .Light tone LUT for light ink")

	l_light, l_raw := run_once(t, r, true)
	testing.expect(t, !l_light && l_raw, "legacy text-on-path should use .Raw tone")
}

@(test)
test_smooth_text_gpu_parity :: proc(t: ^testing.T) {
	text_gpu_parity(t, .Gray)
}

@(test)
test_lcd_text_gpu_parity :: proc(t: ^testing.T) {
	text_gpu_parity(t, .RGB)
	text_gpu_parity(t, .BGR)
}

text_gpu_parity :: proc(t: ^testing.T, order: LCD_Order) {
	sync.mutex_guard(&sdl_test_mu)
	gpu := os.get_env("DAGDA_GPU_RENDERER", context.temp_allocator)
	if len(gpu) == 0 {
		log.infof("skipped: set DAGDA_GPU_RENDERER (and SDL_VIDEODRIVER) to compare smooth text on a GPU renderer")
		return
	}
	if !sdl.Init({.VIDEO}) {
		testing.expectf(t, false, "SDL_Init(VIDEO) failed: %s", sdl.GetError())
		return
	}
	defer sdl.Quit()

	W :: 360
	H :: 140
	draw_sample :: proc(font: ^Font, r: ^sdl.Renderer, scale: f32) {
		// Dark half left, light half right.
		_ = sdl.SetRenderDrawColor(r, 24, 26, 31, 255)
		left := sdl.FRect{0, 0, f32(W / 2) * scale, f32(H) * scale}
		_ = sdl.RenderFillRect(r, &left)
		_ = sdl.SetRenderDrawColor(r, 247, 248, 250, 255)
		right := sdl.FRect{f32(W / 2) * scale, 0, f32(W / 2) * scale, f32(H) * scale}
		_ = sdl.RenderFillRect(r, &right)
		for sz, i in ([?]f32{12, 13, 14, 15}) {
			y := f32(14 + i * 28)
			_ = font_draw_text(font, r, "No messages  Find", 10.25, y, sz, {234, 236, 239, 255}, scale, scale)
			_ = font_draw_text(font, r, "Workspace  Find", f32(W / 2) + 10.75, y, sz, {26, 29, 35, 255}, scale, scale)
		}
	}

	for scale in 1 ..= 2 {
		w, h := i32(W * scale), i32(H * scale)
		surf := sdl.CreateSurface(w, h, .RGBA8888)
		if !testing.expect(t, surf != nil) { return }
		defer sdl.DestroySurface(surf)
		sw := sdl.CreateSoftwareRenderer(surf)
		if !testing.expect(t, sw != nil) { return }
		defer sdl.DestroyRenderer(sw)

		f_sw: Font
		if !testing.expect(t, font_init(&f_sw)) { return }
		defer font_destroy(&f_sw)
		f_sw.lcd_order = order
		draw_sample(&f_sw, sw, f32(scale))
		_ = sdl.FlushRenderer(sw)

		win := sdl.CreateWindow("smooth-text-parity", w, h, {.HIDDEN})
		if !testing.expectf(t, win != nil, "CreateWindow failed: %s", sdl.GetError()) { return }
		defer sdl.DestroyWindow(win)
		cname := strings.clone_to_cstring(gpu, context.temp_allocator)
		gr := sdl.CreateRenderer(win, cname)
		if !testing.expectf(t, gr != nil, "CreateRenderer(%s) failed: %s", gpu, sdl.GetError()) { return }
		defer sdl.DestroyRenderer(gr)

		f_gpu: Font
		if !testing.expect(t, font_init(&f_gpu)) { return }
		defer font_destroy(&f_gpu)
		f_gpu.lcd_order = order
		draw_sample(&f_gpu, gr, f32(scale))
		_ = sdl.FlushRenderer(gr)

		area := sdl.Rect{0, 0, w, h}
		read := sdl.RenderReadPixels(gr, &area)
		if !testing.expect(t, read != nil) { return }
		defer sdl.DestroySurface(read)

		max_diff := 0
		for y in i32(0) ..< h {
			for x in i32(0) ..< w {
				ar, ag, ab, aa, br, bg, bb, ba: u8
				_ = sdl.ReadSurfacePixel(surf, x, y, &ar, &ag, &ab, &aa)
				_ = sdl.ReadSurfacePixel(read, x, y, &br, &bg, &bb, &ba)
				d := max(abs(int(ar) - int(br)), abs(int(ag) - int(bg)), abs(int(ab) - int(bb)))
				if d > max_diff { max_diff = d }
			}
		}
		if order != .Gray {
			testing.expect(t, !f_gpu.atlas.lcd_unavailable && !f_sw.atlas.lcd_unavailable)
			lcd_pages := 0
			for page in f_gpu.atlas.pages { if page.channels == 3 { lcd_pages += 1 } }
			testing.expect_value(t, lcd_pages > 0, scale == 1)
			if scale == 1 { testing.expect_value(t, max_diff, 0) }
		}
		testing.expectf(t, max_diff <= 3, "%s %dx smooth text max diff = %d (want <= 3)", gpu, scale, max_diff)
		log.infof("%s %dx text order=%v max_diff=%d", gpu, scale, order, max_diff)
	}
}
