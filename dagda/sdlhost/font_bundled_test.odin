#+test
package sdlhost

import "core:c"
import "core:log"
import "core:math"
import "core:slice"
import "core:sync"
import "core:testing"
import "core:unicode/utf8"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Bundled Inter (font_bundled.odin) and the Medium/Semibold weights.

@(private = "file")
bundled_font :: proc(t: ^testing.T, font: ^Font) -> bool {
	if !testing.expect(t, font_init(font)) { return false }
	when DAGDA_BUNDLED_FONT {
		if font.primary_source != .Bundled {
			// DAGDA_FONT is set in this environment: it wins, as documented.
			testing.expect_value(t, font.primary_source, Font_Primary_Source.Env)
			font_destroy(font)
			return false
		}
		return true
	} else {
		font_destroy(font)
		return false
	}
}

@(private = "file")
default_font_path_listed :: proc(path: string) -> bool {
	for p in DEFAULT_FONT_PATHS {
		if p == path { return true }
	}
	return false
}

@(test)
test_bundled_inter_is_the_default_ui_font :: proc(t: ^testing.T) {
	font: Font
	when !DAGDA_BUNDLED_FONT {
		// Built with -define:DAGDA_BUNDLED_FONT=false: no bytes, and the
		// default falls back to DEFAULT_FONT_PATHS.
		_, has := font_bundled_bytes(BUNDLED_UI_FONT_PATH)
		testing.expect(t, !has)
		testing.expect(t, !font_bundled_available())
		if !testing.expect(t, font_init(&font)) { return }
		defer font_destroy(&font)
		testing.expect(t, font.primary_source != .Bundled)
		testing.expect(t, default_font_path_listed(font.font_path) || font.primary_source == .Env, font.font_path)
		return
	}
	if !bundled_font(t, &font) { return }
	defer font_destroy(&font)
	testing.expect_value(t, font.font_path, BUNDLED_UI_FONT_PATH)
	testing.expect_value(t, string(font.face.family_name), "Inter Variable")
	testing.expect(t, font.face.face_flags & FT_FACE_FLAG_MULTIPLE_MASTERS != 0)

	// The roman file has no italic axis: italic comes from the bundled
	// italic file, and bold italic is its wght 700 instance.
	font_ensure_styled_faces(&font, .Bold)
	font_ensure_styled_faces(&font, .Italic)
	it := font.styled_faces[.Italic]
	testing.expect_value(t, it.path, BUNDLED_UI_FONT_ITALIC_PATH)
	testing.expect(t, it.face != nil && it.face.style_flags & 1 != 0, "FT_STYLE_FLAG_ITALIC")
	bi := font.styled_faces[.Bold_Italic]
	testing.expect_value(t, bi.path, BUNDLED_UI_FONT_ITALIC_PATH)
	for style in ([?]Font_Style_Face{.Bold, .Medium, .Semibold}) {
		sf := font.styled_faces[style]
		if !testing.expectf(t, sf.face != nil, "%v face", style) { continue }
		testing.expect_value(t, sf.path, BUNDLED_UI_FONT_PATH)
		testing.expect_value(t, font_weight_style(&font, style == .Medium ? .Medium : style == .Semibold ? .Semibold : .Bold), style)
	}

	// The shaper parses the compiled-in bytes in place.
	line := shape_line(&font, "Inter", 20, {style = .Semibold})
	if testing.expect(t, line != nil && len(line.glyphs) > 0) {
		sf := line.glyphs[0].face
		testing.expect(t, sf.static_data)
		testing.expect_value(t, sf.styled, Font_Style_Face.Semibold)
	}
}

@(test)
test_ui_font_source_selection :: proc(t: ^testing.T) {
	// DAGDA_UI_FONT overrides the app; follow_desktop_font implies .System.
	testing.expect_value(t, ui_font_source_pick(.Bundled, false, "", false), Ui_Font_Source.Bundled)
	testing.expect_value(t, ui_font_source_pick(.System, false, "", false), Ui_Font_Source.System)
	testing.expect_value(t, ui_font_source_pick(.Bundled, true, "", false), Ui_Font_Source.System)
	testing.expect_value(t, ui_font_source_pick(.Bundled, false, " System ", true), Ui_Font_Source.System)
	testing.expect_value(t, ui_font_source_pick(.System, false, "bundled", true), Ui_Font_Source.Bundled)
	testing.expect_value(t, ui_font_source_pick(.Bundled, true, "bundled", true), Ui_Font_Source.Bundled)
	testing.expect_value(t, ui_font_source_pick(.System, false, "inter", true), Ui_Font_Source.System)

	// App.ui_font = .System restores the platform path: headless, that is
	// DEFAULT_FONT_PATHS, the face these runs loaded before Inter.
	font: Font
	if !testing.expect(t, font_init_ex(&font, false, ui_font = .System)) { return }
	defer font_destroy(&font)
	if font.primary_source != .Env {
		testing.expect_value(t, font.primary_source, Font_Primary_Source.Default_Paths)
		testing.expect(t, default_font_path_listed(font.font_path), font.font_path)
	}
}

@(test)
test_weights_measure_and_cache_apart :: proc(t: ^testing.T) {
	font: Font
	if !bundled_font(t, &font) { return }
	defer font_destroy(&font)
	text := "Settings and Preferences"
	px := f32(15)
	w: [dagda.Font_Weight]f32
	m: [dagda.Font_Weight]Text_Metrics
	for weight in dagda.Font_Weight {
		w[weight] = font_measure_width(&font, text, px, weight)
		ok: bool
		m[weight], ok = measure_text_metrics_with_font(&font, text, px, weight = weight)
		testing.expect(t, ok)
		testing.expect_value(t, m[weight].size.width, w[weight])
	}
	testing.expect(t, w[.Regular] < w[.Medium], "Medium is wider than Regular")
	testing.expect(t, w[.Medium] < w[.Semibold], "Semibold is wider than Medium")
	testing.expect(t, w[.Semibold] < w[.Bold], "Bold is wider than Semibold")

	// Cached lookups (A, B, A) return each weight's own entry.
	for _ in 0 ..< 2 {
		for weight in dagda.Font_Weight {
			got, _ := measure_text_metrics_with_font(&font, text, px, weight = weight)
			testing.expect_value(t, got, m[weight])
			testing.expect_value(t, font_measure_width(&font, text, px, weight), w[weight])
		}
	}

	// The unshaped path (per-code-point advances) agrees with the shaped
	// one per weight. Single characters have no kerning to differ by.
	for weight in dagda.Font_Weight {
		style := font_weight_style(&font, weight)
		for ch in "HamburgefontsivQ" {
			buf, n := utf8.encode_rune(ch)
			s := string(buf[:n])
			line := shape_line(&font, s, px, {style = style})
			if !testing.expect(t, line != nil) { continue }
			adv := font_logical_advance(&font, ch, px, {style = style})
			testing.expectf(t, math.abs(line.width - adv) < 0.75, "%v %v: shaped %v, unshaped %v", weight, ch, line.width, adv)
		}
	}
}

@(test)
test_weights_render_apart_without_cache_bleed :: proc(t: ^testing.T) {
	sync.mutex_lock(&sdl_test_mu)
	defer sync.mutex_unlock(&sdl_test_mu)
	font: Font
	if !bundled_font(t, &font) { return }
	defer font_destroy(&font)
	surface := sdl.CreateSurface(320, 48, .RGBA8888)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	renderer := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, renderer != nil) { return }
	defer sdl.DestroyRenderer(renderer)
	defer font_destroy_textures(&font)

	draw := proc(font: ^Font, renderer: ^sdl.Renderer, surface: ^sdl.Surface, weight: dagda.Font_Weight) -> (ink: int, pixels: []u8) {
		sdl.SetRenderDrawColor(renderer, 0, 0, 0, 255)
		sdl.RenderClear(renderer)
		_ = font_draw_text(font, renderer, "Medium Semibold", 4, 8, 22, {255, 255, 255, 255}, weight = weight)
		sdl.FlushRenderer(renderer)
		bytes := ([^]u8)(surface.pixels)[:int(surface.pitch) * int(surface.h)]
		pixels = slice.clone(bytes)
		for b in pixels { ink += int(b) }
		return
	}
	order := [?]dagda.Font_Weight{.Regular, .Semibold, .Regular, .Medium, .Bold, .Semibold, .Medium}
	first: [dagda.Font_Weight][]u8
	ink: [dagda.Font_Weight]int
	defer for p in first { delete(p) }
	for weight in order {
		n, px := draw(&font, renderer, surface, weight)
		if first[weight] == nil {
			first[weight], ink[weight] = px, n
			continue
		}
		testing.expectf(t, slice.equal(first[weight], px), "%v drew differently after other weights", weight)
		delete(px)
	}
	testing.expect(t, ink[.Regular] < ink[.Medium] && ink[.Medium] < ink[.Semibold] && ink[.Semibold] < ink[.Bold], "ink grows with weight")
	testing.expect(t, !slice.equal(first[.Medium], first[.Semibold]))

	// Rasterized glyphs are cached per style.
	for style in ([?]Font_Style_Face{.Regular, .Medium, .Semibold, .Bold}) {
		g := font_get_glyph_styled(&font, 'm', 22, style)
		testing.expectf(t, g != nil && len(g.alpha) > 0, "%v glyph", style)
	}
	reg := font_get_glyph_styled(&font, 'm', 22, .Regular)
	semi := font_get_glyph_styled(&font, 'm', 22, .Semibold)
	testing.expect(t, reg != semi && reg.advance_x < semi.advance_x)
}

@(test)
test_bundled_inter_keeps_script_and_emoji_fallbacks :: proc(t: ^testing.T) {
	font: Font
	if !bundled_font(t, &font) { return }
	defer font_destroy(&font)
	cjk := '漢'
	if face, id := font_resolve_glyph(&font, cjk, 20); id != 0 {
		testing.expect(t, face != font.face, "a CJK fallback face draws 漢")
		testing.expect_value(t, FT_Get_Char_Index(font.face, c.ulong(cjk)), u32(0))
	} else {
		log.infof("skipped CJK: no fallback face from DEFAULT_FALLBACK_FONT_PATHS is installed")
	}
	emoji := rune(0x1F600)
	if face, id := font_resolve_glyph(&font, emoji, 20); id != 0 {
		testing.expect(t, font_is_color(face), "the colour emoji face draws U+1F600")
	} else {
		log.infof("skipped emoji: no COLOR_FONT_PATHS face is installed")
	}
	// The shaped path takes the same fallbacks with a Semibold run.
	if line := shape_line(&font, "Aa 漢字", 20, {style = .Semibold}); testing.expect(t, line != nil) {
		testing.expect(t, line.width > 0)
	}
}

@(test)
test_text_scale_scales_bundled_inter :: proc(t: ^testing.T) {
	h: Host
	if !bundled_font(t, &h.font) { return }
	defer font_destroy(&h.font)
	h.app.chrome_font = {size = 13}
	base := font_measure_width(&h.font, "File Edit View", chrome_font_px(&h))
	h.appearance.initialized = true
	h.appearance.current.text_scale = 1.5
	px := chrome_font_px(&h)
	testing.expect_value(t, px, f32(19.5))
	scaled := font_measure_width(&h.font, "File Edit View", px)
	testing.expectf(t, math.abs(scaled / base - 1.5) < 0.05, "Inter scales with the text scale: %v -> %v", base, scaled)
}

// A missing inline image leaves U+FFFC in the text. Inter has no glyph for
// it, but drawing it must not open the system fallback faces (about 60 MB):
// not when it is measured, resolved, shaped (Regular and Semibold) or culled.
// The character stays in the text, so the line keeps its byte length.
@(test)
test_object_replacement_does_not_open_fallbacks :: proc(t: ^testing.T) {
	font: Font
	if !testing.expect(t, font_init_ex(&font, false, lazy = true)) { return }
	defer font_destroy(&font)
	if font.primary_source != .Bundled {
		log.infof("skipped: the primary face is %v, not bundled Inter", font.primary_source)
		return
	}
	testing.expect_value(t, FT_Get_Char_Index(font.face, c.ulong(0xFFFC)), u32(0))
	testing.expect(t, font.fallbacks_pending)

	text := "Before \uFFFC after"
	testing.expect(t, font_measure_width(&font, text, 16) > 0)
	_, _ = font_resolve_glyph(&font, 0xFFFC, 16)
	_ = font_text_ink_extent(&font, text)
	for style in ([?]Run_Face{{}, {style = .Semibold}}) {
		line := shape_line(&font, text, 16, style)
		if testing.expect(t, line != nil) {
			testing.expect(t, line.width > 0)
		}
	}
	testing.expect(t, font.fallbacks_pending, "U+FFFC opened the fallback faces")
	testing.expect_value(t, len(font.fallbacks), 0)
}

// Real text beside the placeholder still finds its fallback face.
@(test)
test_object_replacement_keeps_script_fallbacks :: proc(t: ^testing.T) {
	font: Font
	if !testing.expect(t, font_init_ex(&font, false, lazy = true)) { return }
	defer font_destroy(&font)
	if font.primary_source != .Bundled {
		log.infof("skipped: the primary face is %v, not bundled Inter", font.primary_source)
		return
	}
	line := shape_line(&font, "Caption \uFFFC 漢字", 16, {})
	testing.expect(t, line != nil)
	testing.expect(t, !font.fallbacks_pending, "漢字 beside U+FFFC still opens the fallbacks")
	if face, id := font_resolve_glyph(&font, '漢', 16); id != 0 {
		testing.expect(t, face != font.face, "a fallback face draws 漢")
	} else {
		log.infof("skipped glyph check: no CJK fallback face is installed")
	}
}
