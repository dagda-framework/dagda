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
	sync.mutex_guard(&sdl_test_mu)
	prev, had := os.lookup_env(TEXT_ENV_LEGACY, context.temp_allocator)
	defer if had { _ = os.set_env(TEXT_ENV_LEGACY, prev) } else { _ = os.unset_env(TEXT_ENV_LEGACY) }

	_ = os.unset_env(TEXT_ENV_LEGACY)
	testing.expect(t, !smooth_text_resolve_legacy(false))
	testing.expect(t, smooth_text_resolve_legacy(true))

	for v in ([?]string{"1", "true", "YES", "on"}) {
		_ = os.set_env(TEXT_ENV_LEGACY, v)
		testing.expectf(t, smooth_text_resolve_legacy(false), "env %q should enable legacy", v)
	}
	for v in ([?]string{"0", "false", "no", "off", "", "unknown"}) {
		_ = os.set_env(TEXT_ENV_LEGACY, v)
		testing.expectf(t, !smooth_text_resolve_legacy(false), "env %q should keep smooth text", v)
		testing.expectf(t, smooth_text_resolve_legacy(true), "App.disable_smooth_text must win over env %q", v)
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
	surf := sdl.CreateSurface(480, 120, .RGBA32)
	if !testing.expect(t, surf != nil) { return }
	defer sdl.DestroySurface(surf)
	r := sdl.CreateSoftwareRenderer(surf)
	if !testing.expect(t, r != nil) { return }
	defer sdl.DestroyRenderer(r)

	font: Font
	if !testing.expect(t, font_init(&font)) { return }
	defer font_destroy(&font)

	// Draw ASCII UI text across multiple subpixel x offsets, sizes, and dark/light tones.
	sample := "No messages — Workspace — Find 0123456789 ABCDEFGHIJKLMNOPQRSTUVWXYZ abcdefghijklmnopqrstuvwxyz"
	tones := [2]sdl.Color{{234, 236, 239, 255}, {26, 29, 35, 255}}
	for px in ([?]f32{12, 13, 14, 15}) {
		for col in tones {
			for step in 0 ..< 4 {
				font.atlas.frame_start = font.atlas.clock
				font.atlas.in_frame = true
				_ = font_draw_text(&font, r, sample, 4.0 + f32(step) * 0.25, 16, px, col, 1, 1)
				atlas_frame_end(&font)
			}
		}
	}
	// Bounded well inside the 8-page warm budget for 12-15px UI text.
	testing.expectf(t, len(font.atlas.pages) > 0 && len(font.atlas.pages) <= ATLAS_PAGE_LIMIT,
		"expected 1..%d atlas pages for 12-15px UI text across 4 phases and 2 tones, got %d",
		ATLAS_PAGE_LIMIT, len(font.atlas.pages))
}

@(test)
test_smooth_text_gpu_parity :: proc(t: ^testing.T) {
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
		testing.expectf(t, max_diff <= 3, "%s %dx smooth text max diff = %d (want <= 3)", gpu, scale, max_diff)
		log.infof("%s %dx smooth text parity: max_diff=%d", gpu, scale, max_diff)
	}
}
