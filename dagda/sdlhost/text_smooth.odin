#+private
package sdlhost

import "core:c"
import "core:math"
import "core:os"
import "core:strings"
import sdl "vendor:sdl3"

// Smooth 1x text rendering (#396):
//   - Light vertical-only hinting (FT_LOAD_TARGET_LIGHT) so FreeType rasters
//     preserve horizontal design advances matching kb_text_shape.
//   - 4-phase horizontal subpixel positioning at 1x (and fractional scales
//     < 1.75x up to TEXT_SUBPIXEL_MAX_PX), with physical-pixel rounding instead
//     of logical-x flooring at every scale.
//   - Foreground-luminance-aware gamma-correct grayscale coverage with gentle
//     stem darkening (Skia/DirectWrite-style 4-bucket LUT) applied once when
//     caching each grayscale glyph mask, so Software, Metal, OpenGL and
//     fallback SDL renderers stay pixel-identical with zero readbacks and zero
//     per-frame shader cost.
//   - Opt-out via App.disable_smooth_text = true or DAGDA_LEGACY_TEXT=1.

FT_LOAD_TARGET_LIGHT    :: i32(1 << 16) // FT_LOAD_TARGET_(FT_RENDER_MODE_LIGHT)
FT_GLYPH_FORMAT_OUTLINE :: u32(0x6f75746c) // 'outl'
FT_RENDER_MODE_NORMAL   :: c.int(0)

TEXT_SUBPIXEL_PHASES :: 4
TEXT_SUBPIXEL_STEP   :: FT_Pos(64 / TEXT_SUBPIXEL_PHASES) // 16 in 26.6 fixed point = 0.25 px
TEXT_SUBPIXEL_MAX_PX :: u32(48)
TEXT_ENV_LEGACY      :: "DAGDA_LEGACY_TEXT"

// Glyph_Tone selects the precomputed gamma/stem-darkening coverage LUT baked
// into a cached grayscale glyph bitmap. .Raw leaves FreeType coverage untouched
// (used by legacy mode, direct font_get_glyph callers, and colour emoji).
Glyph_Tone :: enum u8 {
	Raw,
	Dark,      // dark foreground (light background): L_fg ~ 0.00
	Mid_Dark,  // muted dark foreground:              L_fg ~ 0.33
	Mid_Light, // muted light foreground:             L_fg ~ 0.67
	Light,     // light foreground (dark background): L_fg ~ 1.00
}

smooth_text_parse_legacy :: proc(raw: string) -> bool {
	if len(raw) == 0 {
		return false
	}
	trimmed := strings.trim_space(raw)
	return strings.equal_fold(trimmed, "1") ||
		strings.equal_fold(trimmed, "true") ||
		strings.equal_fold(trimmed, "yes") ||
		strings.equal_fold(trimmed, "on")
}

smooth_text_env_legacy :: proc() -> bool {
	buf: [32]u8
	raw, err := os.lookup_env_buf(buf[:], TEXT_ENV_LEGACY)
	if err != nil {
		return false
	}
	return smooth_text_parse_legacy(raw)
}

smooth_text_resolve_legacy :: proc(app_disable: bool, env_value: string) -> bool {
	return app_disable || smooth_text_parse_legacy(env_value)
}

font_hint_load_flags :: proc(font: ^Font) -> i32 {
	if font != nil && font.legacy_text {
		return 0
	}
	return FT_LOAD_TARGET_LIGHT
}

// Quantize a glyph's logical horizontal pen position into a physical pixel
// column and a 2-bit horizontal subpixel phase (0, 0.25, 0.5, 0.75 px).
//
// In legacy mode, preserves v0.18.0 logical-x flooring.
// In smooth mode at 1x / fractional scales (< 1.75x) with isotropic scale and
// UI/body sizes (<= 48 px), uses 4 horizontal subpixel phases. At 2x+ or for
// oversized glyphs, rounds directly in physical pixels with phase 0 so atlas
// memory does not multiply where physical pixels are already fine.
smooth_text_subpixel_position :: proc(x, sx, sy: f32, raster_px: u32, legacy: bool, allow_subpixel := true) -> (phys_x: i32, phase: u8) {
	if legacy {
		return i32(math.round(math.floor(x) * sx)), 0
	}
	if allow_subpixel && sx < 1.75 && abs(sx - sy) < 0.01 && raster_px <= TEXT_SUBPIXEL_MAX_PX {
		qi := i32(math.floor(x * sx * f32(TEXT_SUBPIXEL_PHASES) + 0.5))
		return qi >> 2, u8(qi & 3)
	}
	return i32(math.floor(x * sx + 0.5)), 0
}

// Quantize foreground sRGB luminance (Rec. 709) into one of four tone buckets.
smooth_text_tone :: proc(color: sdl.Color, legacy: bool) -> Glyph_Tone {
	if legacy {
		return .Raw
	}
	lum := (54 * int(color.r) + 183 * int(color.g) + 19 * int(color.b) + 128) >> 8
	bucket := (lum * 3 + 127) / 255
	return Glyph_Tone(1 + clamp(bucket, 0, 3))
}

// Precomputed LUTs for gamma = 1.5 with stem-darkening contrast = 0.7 on dark
// foregrounds:
//   a_dark = min(1, a + 0.7 * a * (1 - a))
//   a_b    = 1 - (1 - a_dark)^(1 / 1.5)
//   a_w    = a^(1 / 1.5)
//   out(L) = round(255 * ((1 - L) * a_b + L * a_w))
// for L in {0, 1/3, 2/3, 1}. Strictly monotonic with 0 -> 0 and 255 -> 255.
// Because stem darkening largely cancels the dark-ink gamma darkening, the
// Dark (L = 0) curve stays close to plain sRGB blending (at most +7/255 in
// mid-tones), whereas Light (L = 1) lifts mid-coverage noticeably (+33/255 at
// 50%) so light-on-dark stems stay full.
@(rodata)
SMOOTH_TEXT_TONE_LUTS := [4][256]u8{
	// Dark (L = 0.00)
	{
		  0,   1,   2,   3,   5,   6,   7,   8,   9,  10,  11,  12,  14,  15,  16,  17,
		 18,  19,  20,  21,  22,  24,  25,  26,  27,  28,  29,  30,  31,  32,  33,  35,
		 36,  37,  38,  39,  40,  41,  42,  43,  44,  45,  47,  48,  49,  50,  51,  52,
		 53,  54,  55,  56,  57,  58,  59,  61,  62,  63,  64,  65,  66,  67,  68,  69,
		 70,  71,  72,  73,  74,  75,  76,  77,  79,  80,  81,  82,  83,  84,  85,  86,
		 87,  88,  89,  90,  91,  92,  93,  94,  95,  96,  97,  98,  99, 100, 101, 102,
		103, 104, 105, 106, 107, 108, 109, 110, 111, 112, 113, 114, 115, 116, 117, 118,
		119, 120, 121, 122, 123, 124, 125, 126, 127, 128, 129, 130, 131, 132, 133, 134,
		135, 136, 137, 138, 139, 140, 141, 142, 143, 144, 145, 146, 146, 147, 148, 149,
		150, 151, 152, 153, 154, 155, 156, 157, 158, 159, 160, 161, 162, 162, 163, 164,
		165, 166, 167, 168, 169, 170, 171, 172, 173, 173, 174, 175, 176, 177, 178, 179,
		180, 181, 182, 183, 183, 184, 185, 186, 187, 188, 189, 190, 191, 191, 192, 193,
		194, 195, 196, 197, 198, 198, 199, 200, 201, 202, 203, 204, 205, 205, 206, 207,
		208, 209, 210, 211, 211, 212, 213, 214, 215, 216, 217, 218, 218, 219, 220, 221,
		222, 223, 224, 224, 225, 226, 227, 228, 229, 230, 231, 232, 232, 233, 234, 235,
		236, 237, 238, 239, 240, 241, 242, 243, 244, 245, 246, 248, 249, 250, 252, 255,
	},
	// Mid_Dark (L = 1/3)
	{
		  0,   3,   5,   7,   8,  10,  11,  13,  14,  16,  17,  19,  20,  21,  23,  24,
		 25,  27,  28,  29,  31,  32,  33,  34,  35,  37,  38,  39,  40,  42,  43,  44,
		 45,  46,  47,  49,  50,  51,  52,  53,  54,  55,  57,  58,  59,  60,  61,  62,
		 63,  64,  65,  67,  68,  69,  70,  71,  72,  73,  74,  75,  76,  77,  78,  79,
		 81,  82,  83,  84,  85,  86,  87,  88,  89,  90,  91,  92,  93,  94,  95,  96,
		 97,  98,  99, 100, 101, 102, 103, 104, 105, 106, 107, 108, 109, 110, 111, 112,
		113, 114, 115, 116, 117, 118, 119, 120, 121, 122, 123, 124, 125, 126, 127, 128,
		129, 130, 131, 131, 132, 133, 134, 135, 136, 137, 138, 139, 140, 141, 142, 143,
		144, 145, 145, 146, 147, 148, 149, 150, 151, 152, 153, 154, 155, 156, 156, 157,
		158, 159, 160, 161, 162, 163, 164, 165, 165, 166, 167, 168, 169, 170, 171, 172,
		172, 173, 174, 175, 176, 177, 178, 179, 179, 180, 181, 182, 183, 184, 185, 185,
		186, 187, 188, 189, 190, 190, 191, 192, 193, 194, 195, 196, 196, 197, 198, 199,
		200, 201, 201, 202, 203, 204, 205, 206, 206, 207, 208, 209, 210, 210, 211, 212,
		213, 214, 215, 215, 216, 217, 218, 219, 219, 220, 221, 222, 223, 223, 224, 225,
		226, 227, 228, 228, 229, 230, 231, 232, 232, 233, 234, 235, 236, 237, 237, 238,
		239, 240, 241, 242, 243, 243, 244, 245, 246, 247, 248, 249, 250, 252, 253, 255,
	},
	// Mid_Light (L = 2/3)
	{
		  0,   5,   7,  10,  12,  14,  16,  18,  20,  22,  23,  25,  27,  28,  30,  31,
		 33,  34,  36,  37,  39,  40,  41,  43,  44,  45,  47,  48,  49,  51,  52,  53,
		 55,  56,  57,  58,  59,  61,  62,  63,  64,  65,  67,  68,  69,  70,  71,  72,
		 74,  75,  76,  77,  78,  79,  80,  81,  82,  84,  85,  86,  87,  88,  89,  90,
		 91,  92,  93,  94,  95,  96,  97,  98,  99, 100, 101, 102, 103, 104, 105, 106,
		107, 108, 109, 110, 111, 112, 113, 114, 115, 116, 117, 118, 119, 120, 121, 122,
		123, 124, 125, 126, 127, 128, 129, 130, 131, 132, 132, 133, 134, 135, 136, 137,
		138, 139, 140, 141, 142, 143, 143, 144, 145, 146, 147, 148, 149, 150, 151, 151,
		152, 153, 154, 155, 156, 157, 158, 158, 159, 160, 161, 162, 163, 164, 165, 165,
		166, 167, 168, 169, 170, 170, 171, 172, 173, 174, 175, 176, 176, 177, 178, 179,
		180, 180, 181, 182, 183, 184, 185, 185, 186, 187, 188, 189, 189, 190, 191, 192,
		193, 194, 194, 195, 196, 197, 197, 198, 199, 200, 201, 201, 202, 203, 204, 205,
		205, 206, 207, 208, 209, 209, 210, 211, 212, 212, 213, 214, 215, 215, 216, 217,
		218, 219, 219, 220, 221, 222, 222, 223, 224, 225, 225, 226, 227, 228, 228, 229,
		230, 231, 231, 232, 233, 234, 234, 235, 236, 237, 237, 238, 239, 240, 240, 241,
		242, 243, 244, 244, 245, 246, 247, 247, 248, 249, 250, 251, 252, 253, 254, 255,
	},
	// Light (L = 1.00)
	{
		  0,   6,  10,  13,  16,  19,  21,  23,  25,  27,  29,  31,  33,  35,  37,  39,
		 40,  42,  44,  45,  47,  48,  50,  51,  53,  54,  56,  57,  58,  60,  61,  63,
		 64,  65,  67,  68,  69,  70,  72,  73,  74,  75,  77,  78,  79,  80,  81,  83,
		 84,  85,  86,  87,  88,  89,  91,  92,  93,  94,  95,  96,  97,  98,  99, 100,
		101, 103, 104, 105, 106, 107, 108, 109, 110, 111, 112, 113, 114, 115, 116, 117,
		118, 119, 120, 121, 122, 123, 124, 125, 125, 126, 127, 128, 129, 130, 131, 132,
		133, 134, 135, 136, 137, 138, 138, 139, 140, 141, 142, 143, 144, 145, 146, 146,
		147, 148, 149, 150, 151, 152, 153, 153, 154, 155, 156, 157, 158, 159, 159, 160,
		161, 162, 163, 164, 164, 165, 166, 167, 168, 169, 169, 170, 171, 172, 173, 173,
		174, 175, 176, 177, 177, 178, 179, 180, 181, 181, 182, 183, 184, 185, 185, 186,
		187, 188, 188, 189, 190, 191, 192, 192, 193, 194, 195, 195, 196, 197, 198, 198,
		199, 200, 201, 201, 202, 203, 204, 204, 205, 206, 207, 207, 208, 209, 210, 210,
		211, 212, 213, 213, 214, 215, 215, 216, 217, 218, 218, 219, 220, 220, 221, 222,
		223, 223, 224, 225, 225, 226, 227, 228, 228, 229, 230, 230, 231, 232, 232, 233,
		234, 235, 235, 236, 237, 237, 238, 239, 239, 240, 241, 241, 242, 243, 244, 244,
		245, 246, 246, 247, 248, 248, 249, 250, 250, 251, 252, 252, 253, 254, 254, 255,
	},
}

smooth_text_apply_tone :: proc(alpha: []u8, tone: Glyph_Tone) {
	if tone == .Raw || len(alpha) == 0 {
		return
	}
	idx := int(tone) - 1
	if idx < 0 || idx >= len(SMOOTH_TEXT_TONE_LUTS) {
		return
	}
	lut := &SMOOTH_TEXT_TONE_LUTS[idx]
	for &v in alpha {
		v = lut[v]
	}
}
