#+private
package sdlhost

import "core:c"
import "core:math"
import sdl "vendor:sdl3"

COLOR_FONT_PATHS :: [?]string{
	"/System/Library/Fonts/Apple Color Emoji.ttc",
	"C:/Windows/Fonts/seguiemj.ttf",
	"/usr/share/fonts/truetype/noto/NotoColorEmoji.ttf",
	"/usr/share/fonts/noto/NotoColorEmoji.ttf",
	"/usr/share/fonts/google-noto-color-emoji-fonts/NotoColorEmoji.ttf",
}

FT_Bitmap_Size :: struct {
	height, width: i16,
	size, x_ppem, y_ppem: FT_Pos,
}

// A strike may omit a glyph even when FT_Load_Glyph succeeds (Apple sbix).
// Try strikes in increasing distance from the requested ppem. Ties favour
// downsampling. The same scale applies to bearings, pixels and advance.
load_color_strike :: proc(face: FT_Face, id, px: u32, flags: i32) -> (f32, bool) {
	sizes := ([^]FT_Bitmap_Size)(face.available_sizes)[:face.num_fixed_sizes]
	target := i64(px) * 64
	last := i64(-1)
	for _ in sizes {
		best, rank := -1, max(i64)
		for size, i in sizes {
			ppem := i64(size.y_ppem)
			if ppem <= 0 { continue }
			priority := abs(ppem - target)*2 + (ppem < target ? 1 : 0)
			if priority > last && priority < rank { best, rank = i, priority }
		}
		if best < 0 { break }
		if FT_Select_Size(face, c.int(best)) == 0 && FT_Load_Glyph(face, id, flags) == 0 &&
		   face.glyph.bitmap.pixel_mode == FT_PIXEL_MODE_BGRA && face.glyph.bitmap.width > 0 {
			return f32(target) / f32(sizes[best].y_ppem), true
		}
		last = rank
	}
	return 1, false
}

// Keep strike selection, scalable fallback and advance units identical for
// logical measurements and native-resolution masks.
font_load_sized_glyph :: proc(face: FT_Face, id, px: u32, flags: i32) -> (f32, bool) {
	if face == nil { return 1, false }
	load_flags := flags
	if font_is_color(face) {
		load_flags |= 1 << 20 // FT_LOAD_COLOR
		if face.num_fixed_sizes > 0 {
			if scale, ok := load_color_strike(face, id, px, load_flags); ok { return scale, true }
			if FT_Set_Pixel_Sizes(face, 0, px) != 0 { return 1, false }
		}
	}
	return 1, FT_Load_Glyph(face, id, load_flags) == 0
}

font_raster_glyph :: proc(face: FT_Face, id, px: u32) -> (Cached_Glyph, bool) {
	return font_raster_glyph_ex(face, id, px, false, 0, .Raw)
}

font_raster_glyph_ex :: proc(face: FT_Face, id, px: u32, legacy: bool, phase: u8, tone: Glyph_Tone, lcd := false) -> (Cached_Glyph, bool) {
	is_color := font_is_color(face)
	hint_flag := (legacy || is_color) ? i32(0) : FT_LOAD_TARGET_LIGHT
	use_subpixel := !legacy && !is_color && phase > 0 && phase < TEXT_SUBPIXEL_PHASES
	use_lcd := lcd && !legacy && !is_color
	load_flags := (use_subpixel || use_lcd) ? hint_flag : (FT_LOAD_RENDER | hint_flag)
	scale, loaded := font_load_sized_glyph(face, id, px, load_flags)
	if !loaded { return {}, false }
	slot := face.glyph
	if use_subpixel || use_lcd {
		if use_subpixel && slot.format == FT_GLYPH_FORMAT_OUTLINE {
			FT_Outline_Translate(&slot.outline, FT_Pos(phase) * TEXT_SUBPIXEL_STEP, 0)
		}
		mode := FT_RENDER_MODE_NORMAL
		if use_lcd && slot.format == FT_GLYPH_FORMAT_OUTLINE { mode = FT_RENDER_MODE_LCD }
		if FT_Render_Glyph(slot, mode) != 0 {
			// Some FreeType builds lack the LCD rasterizer. Reload the outline.
			if use_lcd { return font_raster_glyph_ex(face, id, px, legacy, phase, tone) }
			return {}, false
		}
	}
	bmp := slot.bitmap
	g := Cached_Glyph{
		advance_x = f32(slot.advance.x) * scale / 64,
		bearing_x = int(math.round(f32(slot.bitmap_left) * scale)),
		bearing_y = int(math.round(f32(slot.bitmap_top) * scale)),
	}
	if bmp.pixel_mode != FT_PIXEL_MODE_BGRA {
		g.lcd = use_lcd && bmp.pixel_mode == FT_PIXEL_MODE_LCD
		g.alpha, _ = copy_ft_bitmap_alpha(bmp, lcd = g.lcd)
		if len(g.alpha) > 0 {
			if !legacy { smooth_text_apply_tone(g.alpha, tone) }
			g.width, g.height = int(bmp.width), int(bmp.rows)
			if g.lcd { g.width /= 3 }
		}
		return g, true
	}
	w, h := int(bmp.width), int(bmp.rows)
	if bmp.buffer == nil || w == 0 || h == 0 || abs(int(bmp.pitch)) < 4 * w { return g, true }
	dw := max(1, int(math.round(f32(w) * scale)))
	dh := max(1, int(math.round(f32(h) * scale)))
	if dw > max(int) / 4 / dh { return g, false }
	n := dw * dh * 4
	pixels, err := make([]u8, n)
	if err != nil || len(pixels) != n { return g, false }
	for y in 0 ..< dh {
		sy := (2*y + 1) * h / (2*dh)
		row := sy * int(bmp.pitch)
		for x in 0 ..< dw {
			sx := (2*x + 1) * w / (2*dw)
			src := bmp.buffer[row+sx*4:][:4]
			dst := pixels[(y*dw+x)*4:][:4]
			a := int(src[3])
			if a == 0 { continue }
			// FreeType supplies premultiplied BGRA; the exact compositor
			// takes straight RGBA.
			for channel in 0 ..< 3 {
				dst[channel] = u8(min(255, (int(src[2-channel]) * 255 + a/2) / a))
			}
			dst[3] = src[3]
		}
	}
	g.width, g.height, g.rgba = dw, dh, pixels
	return g, true
}

font_is_color :: proc(face: FT_Face) -> bool {
	return face != nil && face.face_flags & (1 << 14) != 0 // FT_FACE_FLAG_COLOR
}

// Unshaped and single-codepoint callers use the same colour fallback even
// when the UI font contains a monochrome version of this emoji.
font_color_fallback :: proc(font: ^Font, ch: rune, px: u32) -> (FT_Face, u32) {
	if font_is_color(font.face) {
		if id := FT_Get_Char_Index(font.face, c.ulong(ch)); id != 0 {
			font_set_size(font, px)
			return font.face, id
		}
	}
	font_ensure_fallbacks(font)
	for &fb in font.fallbacks {
		if !font_is_color(fb.face) { continue }
		if id := FT_Get_Char_Index(fb.face, c.ulong(ch)); id != 0 {
			fallback_face_size(&fb, px)
			return fb.face, id
		}
	}
	return nil, 0
}
