package sdlhost

import "core:c"
import "core:math"
import "dagda:dagda"

// OS/2 version 2 adds sCapHeight at byte 88 (signed, big endian).
// Cache the device-pixel height alongside the other face metrics.
@(private = "package")
font_cap_height :: proc(font: ^Font, px: u32, style: Run_Face) -> f32 {
	key := Glyph_Key{codepoint = 'H', px_height = px, style = style.style, family = style.family}
	if height, ok := font.cap_heights[key]; ok { return height }
	face, glyph := font_resolve_glyph_face(font, 'H', px, style)
	table: [90]u8
	length := c.ulong(len(table))
	height: f32
	if face.units_per_EM > 0 && FT_Load_Sfnt_Table(face, 0x4f532f32, 0, raw_data(table[:]), &length) == 0 && length == len(table) {
		version, _ := ot_u16(table[:], 0)
		cap, _ := ot_i16(table[:], 88)
		if version >= 2 && cap > 0 {
			height = math.round(f32(cap) * f32(px) / f32(face.units_per_EM))
		}
	}
	// A hinted flat capital can land on either neighbouring pixel.
	// Use that grid fit when it agrees with the declared design height,
	// or as the metric itself for fonts without sCapHeight.
	if glyph != 0 {
		g := font_get_glyph_face(font, 'H', f32(px), style)
		hinted := f32(2 * g.bearing_y - g.height)
		if hinted > 0 && (height <= 0 || abs(hinted - height) <= 1) {
			height = hinted
		}
	}
	if height <= 0 {
		m := face.size.metrics
		height = f32(m.ascender + m.descender) / 64
	}
	context.allocator = font.allocator
	font.cap_heights[key] = height
	return height
}

// Text painting takes the top of an ascender box. Choose its baseline
// first, then subtract exactly the ascender the painter will add back.
@(private = "package")
optical_text_y :: proc(font: ^Font, box: dagda.Rect, px: f32, face: Run_Face = {}, scale_y: f32 = 1) -> f32 {
	if font == nil || !font.loaded {
		return box.y + (box.height - px) * 0.5
	}
	cap := font_cap_height(font, u32(max(math.round(px * scale_y), 1)), face)
	baseline := math.round((box.y + box.height * 0.5) * scale_y + cap * 0.5) / scale_y
	return baseline - font_ascender_face(font, px, face)
}
