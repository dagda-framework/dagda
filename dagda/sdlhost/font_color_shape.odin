#+private
package sdlhost

import "core:c"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"
import kbts "vendor:kb_text_shape"

// Segoe UI Emoji and Noto Color Emoji use OpenType substitutions. Shape
// the whole grapheme against the colour face, including its join controls.
emoji_sequence_id :: proc(s: ^Shaper, fb: ^Fallback_Face, cluster: string) -> u16 {
	when ODIN_OS == .Darwin {
		if ps := FT_Get_Postscript_Name(fb.face); ps != nil && string(ps) == "AppleColorEmoji" {
			return apple_emoji_sequence_id(fb, cluster)
		}
	}
	e := &s.emoji
	if !e.face.loaded && !shape_face_load(&e.face, fb.path, int(fb.face.face_index), &s.allocator) { return 0 }
	if e.ctx == nil {
		fn, fd := kbts.AllocatorFromOdinAllocator(shape_kbts_allocator(&s.allocator))
		e.ctx = kbts.CreateShapeContext(fn, fd)
		if e.ctx == nil { return 0 }
		shape_push_face(e.ctx, &e.face)
	}
	kbts.ShapeBegin(e.ctx, .KBTS_DIRECTION_LTR, .DONT_KNOW)
	kbts.ShapeUtf8(e.ctx, cluster, .CODEPOINT_INDEX)
	kbts.ShapeEnd(e.ctx)
	id: u16
	for run in kbts.ShapeRun(e.ctx) {
		run := run
		for g in kbts.GlyphIteratorNext(&run.Glyphs) {
			if id != 0 || g.Id == 0 { return 0 }
			id = g.Id
		}
	}
	return kbts.ShapeError(e.ctx) == .NONE ? id : 0
}

Emoji_Shaper :: struct {
	face: Shape_Face,
	ctx: ^kbts.shape_context,
	tried: bool,
}

emoji_shaper_destroy :: proc(s: ^Shaper) {
	if s.emoji.ctx != nil { kbts.DestroyShapeContext(s.emoji.ctx) }
	shape_face_free(&s.emoji.face, s.allocator)
}

emoji_collect_cluster :: proc(font: ^Font, s: ^Shaper, cluster: string, start: int, px: u32, glyphs: ^map[int]Raw_Glyph) -> bool {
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
	} else if len(rest) > 0 {
		id = u32(emoji_sequence_id(s, fb, cluster))
		if id == 0 {
			// Older faces may have just the individual family members or
			// regional indicators. They still share one edit/selection stop.
			k := start
			for r in cluster {
				if r != 0x200d && r != 0xfe0f {
					part := FT_Get_Char_Index(fb.face, c.ulong(r))
					if part != 0 && !emoji_store_component(font, s, u16(part), px, k, glyphs) { return false }
				}
				k += 1
			}
			return true
		}
	}
	return emoji_store_component(font, s, u16(id), px, start, glyphs)
}

emoji_store_component :: proc(font: ^Font, s: ^Shaper, id: u16, px: u32, cp: int, glyphs: ^map[int]Raw_Glyph) -> bool {
	g := shaped_glyph_get(font, s, &s.emoji.face, id, px)
	if len(g.rgba) == 0 { return true }
	_, err := map_insert(glyphs, cp, Raw_Glyph{face = &s.emoji.face, id = id, advance = g.advance_x})
	return err == nil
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
