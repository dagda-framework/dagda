#+private
package sdlhost

import "core:c"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"

Emoji_Span :: struct {
	first, count: int,
}

Emoji_Collect :: struct {
	by_cp:  map[int]Emoji_Span,
	glyphs: [dynamic]Raw_Glyph,
}

emoji_collect_destroy :: proc(ec: ^Emoji_Collect) {
	delete(ec.by_cp)
	delete(ec.glyphs)
}

Emoji_Shaper :: struct {
	face:  Shape_Face,
	ot:    Emoji_OT_Face,
	tried: bool,
}

emoji_shaper_destroy :: proc(s: ^Shaper) {
	emoji_ot_face_free(&s.emoji.ot, s.allocator)
	shape_face_free(&s.emoji.face, s.allocator)
}

emoji_collect_cluster :: proc(font: ^Font, s: ^Shaper, cluster: string, start: int, px: u32, ec: ^Emoji_Collect) -> bool {
	if len(cluster) < 2 { return true }
	first, _ := utf8.decode_rune_in_string(cluster)
	if !emoji_presentation(first) && !strings.contains(cluster, "\ufe0f") && !strings.contains(cluster, "\u20e3") {
		if !unicode.is_emoji_extended_pictographic(first) { return true }
		has_modifier := false
		for r in cluster { has_modifier = has_modifier || unicode.is_emoji_modifier(r) || r == 0x200d }
		if !has_modifier { return true }
	}
	if strings.contains(cluster, "\ufe0e") { return true }
	e := &s.emoji
	if !e.tried {
		e.tried = true
		e.face.fallback = -1
		if !font_is_color(font.face) {
			font_ensure_fallbacks(font)
			for fb, i in font.fallbacks {
				if font_is_color(fb.face) {
					e.face.fallback = i
					break
				}
			}
		}
	}
	primary := Fallback_Face{face = font.face, path = font.font_path}
	fb := &primary
	if e.face.fallback >= 0 {
		fb = &font.fallbacks[e.face.fallback]
	} else if !font_is_color(font.face) { return true }
	id := FT_Get_Char_Index(fb.face, c.ulong(first))
	if id == 0 { return true }
	rest := cluster[utf8.rune_size(first):]
	if rest == "\ufe0f" {
		// An emoji-only face often has the colour glyph in its base cmap.
		if variant := FT_Face_GetCharVariantIndex(fb.face, c.ulong(first), 0xfe0f); variant != 0 { id = variant }
		return emoji_store_single(font, s, u16(id), px, start, ec)
	}
	if len(rest) == 0 {
		return emoji_store_single(font, s, u16(id), px, start, ec)
	}

	when ODIN_OS == .Darwin {
		if ps := FT_Get_Postscript_Name(fb.face); ps != nil && string(ps) == "AppleColorEmoji" {
			if aid := apple_emoji_sequence_id(fb, cluster); aid != 0 {
				return emoji_store_single(font, s, aid, px, start, ec)
			}
			return emoji_store_fallback_parts(font, s, fb.face, cluster, px, start, ec)
		}
	}

	if emoji_ot_face_load(&e.ot, fb.path, int(fb.face.face_index), s.allocator) {
		e.face.upem = e.ot.upem
		if st, ok := emoji_ot_shape_cluster(&e.ot, fb.face, cluster); ok {
			scale := e.ot.upem > 0 ? f32(px) / e.ot.upem : 0
			first_idx := len(ec.glyphs)
			for i in 0 ..< st.count {
				otg := st.buf[i]
				if otg.id == 0 { continue }
				g := shaped_glyph_get(font, s, &e.face, otg.id, px)
				if len(g.rgba) == 0 { continue }
				// Carry unrounded font-unit advances consistently with GPOS
				// offsets so mark attachment sums match the pen exactly. For
				// single-glyph bitmap-strike fonts (e.g. NotoColorEmoji CBDT)
				// without GPOS adjustments, keep FreeType's strike advance to
				// match emoji_store_single.
				adv := f32(otg.x_advance) * scale
				if e.ot.num_hmetrics == 0 {
					adv = g.advance_x + f32(otg.x_advance) * scale
				} else if fb.face.num_fixed_sizes > 0 && st.count == 1 && !otg.gpos_touched && !otg.mark_zeroed {
					adv = g.advance_x
				}
				rg := Raw_Glyph{
					face     = &e.face,
					id       = otg.id,
					offset_x = f32(otg.x_offset) * scale,
					offset_y = f32(otg.y_offset) * scale,
					advance  = adv,
				}
				if _, err := append(&ec.glyphs, rg); err != nil { return false }
			}
			if len(ec.glyphs) > first_idx {
				_, err := map_insert(&ec.by_cp, start, Emoji_Span{first = first_idx, count = len(ec.glyphs) - first_idx})
				return err == nil
			}
		}
	}
	return emoji_store_fallback_parts(font, s, fb.face, cluster, px, start, ec)
}

emoji_store_single :: proc(font: ^Font, s: ^Shaper, id: u16, px: u32, cp: int, ec: ^Emoji_Collect) -> bool {
	g := shaped_glyph_get(font, s, &s.emoji.face, id, px)
	if len(g.rgba) == 0 { return true }
	first_idx := len(ec.glyphs)
	if _, err := append(&ec.glyphs, Raw_Glyph{face = &s.emoji.face, id = id, advance = g.advance_x}); err != nil {
		return false
	}
	_, err := map_insert(&ec.by_cp, cp, Emoji_Span{first = first_idx, count = 1})
	return err == nil
}

emoji_store_fallback_parts :: proc(font: ^Font, s: ^Shaper, face: FT_Face, cluster: string, px: u32, start: int, ec: ^Emoji_Collect) -> bool {
	// Older faces or sequences without combined artwork (e.g., regional
	// indicators on Segoe UI Emoji) keep their individual colour glyphs in the
	// same grapheme cluster so caret and selection still move in one step.
	first_idx := len(ec.glyphs)
	for r in cluster {
		if r == 0x200d || r == 0xfe0f { continue }
		part := FT_Get_Char_Index(face, c.ulong(r))
		if part == 0 { continue }
		g := shaped_glyph_get(font, s, &s.emoji.face, u16(part), px)
		if len(g.rgba) == 0 { continue }
		if _, err := append(&ec.glyphs, Raw_Glyph{face = &s.emoji.face, id = u16(part), advance = g.advance_x}); err != nil {
			return false
		}
	}
	if len(ec.glyphs) > first_idx {
		_, err := map_insert(&ec.by_cp, start, Emoji_Span{first = first_idx, count = len(ec.glyphs) - first_idx})
		return err == nil
	}
	return true
}

// Unicode 18.0 Emoji_Presentation. Text-default symbols need VS16.
emoji_presentation :: proc(r: rune) -> bool {
	switch r {
	case 0x231a..=0x231b,
	     0x23e9..=0x23ec,
	     0x23f0,
	     0x23f3,
	     0x25fd..=0x25fe,
	     0x2614..=0x2615,
	     0x2648..=0x2653,
	     0x267f,
	     0x2693,
	     0x26a1,
	     0x26aa..=0x26ab,
	     0x26bd..=0x26be,
	     0x26c4..=0x26c5,
	     0x26ce,
	     0x26d4,
	     0x26ea,
	     0x26f2..=0x26f3,
	     0x26f5,
	     0x26fa,
	     0x26fd,
	     0x2705,
	     0x270a..=0x270b,
	     0x2728,
	     0x274c,
	     0x274e,
	     0x2753..=0x2755,
	     0x2757,
	     0x2795..=0x2797,
	     0x27b0,
	     0x27bf,
	     0x2b1b..=0x2b1c,
	     0x2b50,
	     0x2b55,
	     0x1f004,
	     0x1f0cf,
	     0x1f18e,
	     0x1f191..=0x1f19a,
	     0x1f1e6..=0x1f1ff,
	     0x1f201,
	     0x1f21a,
	     0x1f22f,
	     0x1f232..=0x1f236,
	     0x1f238..=0x1f23a,
	     0x1f250..=0x1f251,
	     0x1f300..=0x1f320,
	     0x1f32d..=0x1f335,
	     0x1f337..=0x1f37c,
	     0x1f37e..=0x1f393,
	     0x1f3a0..=0x1f3ca,
	     0x1f3cf..=0x1f3d3,
	     0x1f3e0..=0x1f3f0,
	     0x1f3f4,
	     0x1f3f8..=0x1f43e,
	     0x1f440,
	     0x1f442..=0x1f4fc,
	     0x1f4ff..=0x1f53d,
	     0x1f54b..=0x1f54e,
	     0x1f550..=0x1f567,
	     0x1f57a,
	     0x1f595..=0x1f596,
	     0x1f5a4,
	     0x1f5fb..=0x1f64f,
	     0x1f680..=0x1f6c5,
	     0x1f6cc,
	     0x1f6d0..=0x1f6d2,
	     0x1f6d5..=0x1f6d9,
	     0x1f6dc..=0x1f6df,
	     0x1f6eb..=0x1f6ec,
	     0x1f6f4..=0x1f6fc,
	     0x1f7e0..=0x1f7eb,
	     0x1f7f0,
	     0x1f90c..=0x1f93a,
	     0x1f93c..=0x1f945,
	     0x1f947..=0x1f9ff,
	     0x1fa70..=0x1fa7c,
	     0x1fa80..=0x1fac6,
	     0x1fac8,
	     0x1facc..=0x1fadd,
	     0x1fadf..=0x1faeb,
	     0x1faef..=0x1fafa:
		return true
	}
	return false
}
