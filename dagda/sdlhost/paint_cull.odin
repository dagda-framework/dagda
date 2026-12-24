#+private
package sdlhost

import "dagda:dagda"
import "core:c"
import "core:unicode"
import sdl "vendor:sdl3"

// TEXT_INK_MARGIN is added, in device pixels, to a run's measured ink
// overhang: hinting can move an outline edge by up to a pixel and the
// antialiasing or LCD filter spreads coverage one more.
TEXT_INK_MARGIN :: f32(4)

// text_ink_overhang is how far the ink of text, shaped at px in face,
// reaches past its advance box [0, width] on the left and on the right, in
// logical pixels: each glyph's outline extent placed at its shaped position,
// GPOS offsets included, so attached marks count where they paint. This is
// the run's real ink, where the face's bounding box (font_text_ink_extent)
// bounds the widest glyph in the font: 2.58 em for Inter, though Latin text
// overhangs by a few hundredths of an em. ok is false when the ink cannot be
// measured this way (no shaper, a colour or bitmap glyph, a glyph that does
// not load); callers then fall back to the face-wide bound.
text_ink_overhang :: proc(font: ^Font, text: string, px: f32, face: Run_Face = {}) -> (left, right: f32, ok: bool) {
	if len(text) == 0 || !(px > 0) { return 0, 0, true }
	s := shaper_get(font)
	if s == nil { return }
	line := shape_line(font, text, px, face)
	if line == nil { return }
	scale := f32(line.px)
	lo, hi := f32(0), line.width
	for sg in line.glyphs {
		if sg.face == nil { continue }
		ext, found := s.ink_x[{sg.face, sg.id}]
		if !found {
			ft, _ := shaped_face_ft(font, sg.face)
			if ft == nil { return }
			if font_is_color(ft) {
				// A colour glyph is a scaled bitmap: the extent of the one
				// drawn at this size.
				g := shaped_glyph_get(font, s, sg.face, sg.id, line.px)
				if g == nil { return }
				if g.width > 0 {
					ext = {f32(g.bearing_x) / scale, f32(g.bearing_x + g.width) / scale}
				}
				// Bitmap extents depend on the size: not cached per glyph.
			} else {
				if ft.units_per_EM == 0 { return }
				// Unscaled and unhinted: the design outline in font units,
				// with the face's variation instance applied.
				if FT_Load_Glyph(ft, u32(sg.id), FT_LOAD_NO_SCALE | FT_LOAD_NO_HINTING | FT_LOAD_NO_BITMAP) != 0 { return }
				m := ft.glyph.metrics
				upem := f32(ft.units_per_EM)
				if m.width > 0 {
					ext = {f32(m.horiBearingX) / upem, f32(m.horiBearingX + m.width) / upem}
				}
				s.ink_x[{sg.face, sg.id}] = ext
			}
		}
		if ext[1] <= ext[0] { continue } // no ink (a space)
		lo = min(lo, sg.x + ext[0] * scale)
		hi = max(hi, sg.x + ext[1] * scale)
	}
	// Positions are at the shaped (rounded) size; the text is drawn at px.
	k := px / scale
	return max(-lo, 0) * k, max(hi - line.width, 0) * k, true
}

// text_ink_pad_x is how far past its advance box, in device pixels at
// scale sx, a line of text drawn at px in face can paint: its measured
// overhang (text_ink_overhang) plus TEXT_INK_MARGIN, or, when that cannot be
// measured, the face-wide em bound padded as before.
text_ink_pad_x :: proc(font: ^Font, text: string, px, sx: f32, face: Run_Face = {}) -> (left, right: f32) {
	if l, r, ok := text_ink_overhang(font, text, px, face); ok {
		return l * sx + TEXT_INK_MARGIN, r * sx + TEXT_INK_MARGIN
	}
	ext := font_text_ink_extent(font, text)
	pad := max(ext.x, 1) * px * sx + TEXT_INK_MARGIN
	return pad, pad
}

paint_intersects :: proc(b: sdl.FRect, clip: sdl.Rect) -> bool {
	return b.x < f32(clip.x + clip.w) && b.y < f32(clip.y + clip.h) &&
		b.x + b.w > f32(clip.x) && b.y + b.h > f32(clip.y)
}

// Include the largest loaded face's ink box and baseline metrics. Font loading does
// this once, independent of the number of rows or distinct text strings.
font_note_ink_extent :: proc(font: ^Font, face: FT_Face) {
	ext := face_ink_extent_em(face)
	font.ink_extent_em.x = max(font.ink_extent_em.x, ext.x)
	font.ink_extent_em.y = max(font.ink_extent_em.y, ext.y)
}

// One face's ink box and baseline metrics, in em.
face_ink_extent_em :: proc(face: FT_Face) -> (ext: dagda.Point) {
	if face == nil { return }
	if face.units_per_EM == 0 {
		// Bitmap-only fonts supply their dimensions in strike pixels.
		for strike in ([^]FT_Bitmap_Size)(face.available_sizes)[:face.num_fixed_sizes] {
			if strike.y_ppem <= 0 { continue }
			em := f32(strike.y_ppem) / 64
			ext.x = max(ext.x, f32(strike.width)/em)
			ext.y = max(ext.y, 1 + f32(strike.height)/em)
		}
		return
	}
	box := face.bbox
	upem := f32(face.units_per_EM)
	x := max(abs(f32(box.xMin)), abs(f32(box.xMax)))
	y := max(abs(f32(box.yMin)), abs(f32(box.yMax)))
	metrics := max(abs(f32(face.ascender)), abs(f32(face.descender)))
	return {x/upem, (metrics+y)/upem}
}

// font_text_ink_extent bounds the ink of text drawn in the UI font's regular
// style (Run_Face{}, as unstyled labels and buttons draw). A fallback face
// with a huge bounding box (a wide Arabic ligature, say) must not pad every
// ASCII label, so when the primary face alone draws every glyph the result
// is the primary face's extent. Otherwise it is the extent over every
// loaded face, which also covers the primary face's .notdef box.
//
// The primary face alone draws the text when every code point is in its cmap
// and none can start or join an emoji cluster. Then the shaper builds its
// context without fallbacks (line_needs_fallback in shape.odin), no cluster
// takes the colour face (emoji_collect_cluster), and the unshaped path
// resolves every code point to the primary face (font_resolve_glyph_face).
font_ink_extent_y_bound :: proc(font: ^Font) -> f32 {
	y := max(font.ink_extent_em.y, 1)
	if font.fallbacks_pending {
		return max(y, 4)
	}
	return y
}

font_text_ink_extent :: proc(font: ^Font, text: string) -> dagda.Point {
	if font.face == nil || font.primary_ink_em == {} {
		font_ensure_fallbacks(font)
		return font.ink_extent_em
	}
	for ch in text {
		if !font_primary_draws(font, ch) {
			font_ensure_fallbacks(font)
			return font.ink_extent_em
		}
	}
	return font.primary_ink_em
}

// text_marks reports whether text has combining marks, and whether any
// stack on another mark.
text_marks :: proc(text: string) -> (has_mark, stacked: bool) {
	previous_mark := false
	for ch in text {
		mark := ch >= 0x300 && (unicode.is_nonspacing_mark(ch) || unicode.is_spacing_mark(ch) || unicode.is_enclosing_mark(ch))
		if mark && previous_mark { return true, true }
		has_mark = has_mark || mark
		previous_mark = mark
	}
	return
}

@(private = "file")
font_primary_draws :: proc(font: ^Font, ch: rune) -> bool {
	if !fallback_wanted(ch) { return true }
	switch ch {
	case 0x200D, 0x20E3, 0xFE0F: return false // joins or selects an emoji
	}
	if emoji_presentation(ch) || unicode.is_emoji_modifier(ch) { return false }
	return FT_Get_Char_Index(font.face, c.ulong(ch)) != 0
}

// fallback_wanted reports whether a code point the primary face lacks is
// worth opening the system fallback faces for. U+FFFC (OBJECT REPLACEMENT
// CHARACTER) stands in for an inline object, such as a markdown image that
// did not load: it stays in the text so byte offsets, selection and the
// caret are unchanged, but finding a face that draws it would open every
// fallback font (about 60 MB with Inter, which lacks the glyph). The
// primary face's .notdef draws in its place.
@(private = "package")
fallback_wanted :: proc(ch: rune) -> bool {
	return ch != 0xFFFC
}

// The advance can overflow a legacy element. Test the vertical ink band
// first, then use the painter's actual alignment and width for side clips.
text_band_visible :: proc(h: ^Host, el: dagda.Resolved_Element, b: dagda.Rect, px, sx, sy: f32, clip: sdl.Rect) -> bool {
	font := &h.font
	// Every loaded face's extent bounds any string's, so rows outside that
	// band skip the per-string face lookup.
	if !text_rows_visible(font, el.text, b, font_ink_extent_y_bound(font)*px*sy + 2, px, sy, clip) { return false }
	ext := font_text_ink_extent(font, el.text)
	if ext.y < font_ink_extent_y_bound(font) && !text_rows_visible(font, el.text, b, max(ext.y, 1)*px*sy + 2, px, sy, clip) { return false }
	// Horizontally, the run's own ink (text_ink_overhang) past its advance.
	face := Run_Face{}
	if el.kind == .Button {
		if st, ok := host_button_style_of(h, el.info.id); ok {
			face.style = font_weight_style(font, st.weight.? or_else .Regular)
		}
	}
	pad_l, pad_r := text_ink_pad_x(font, el.text, px, sx, face)
	if b.x*sx-pad_l < f32(clip.x+clip.w) && (b.x+b.width)*sx+pad_r > f32(clip.x) { return true }
	if el.kind == .Button {
		layout := button_text_layout(h, el, b, frame_text_scale(h.frame, el.zoomed))
		l, r := text_ink_pad_x(font, el.text, layout.px, sx, face)
		return text_advance_visible(layout.text.x, layout.text.width, sx, l, r, clip)
	}
	width := font_measure_width(font, el.text, px)
	x := label_single_line_x(b, width, {}, 0, false)
	return text_advance_visible(x, width, sx, pad_l, pad_r, clip)
}

// text_rows_visible reports whether text whose faces' ink reaches pad_y
// past the box can touch the clip's rows.
@(private = "file")
text_rows_visible :: proc(font: ^Font, text: string, b: dagda.Rect, pad_y, px, sy: f32, clip: sdl.Rect) -> bool {
	top, bottom := b.y*sy-pad_y, (b.y+b.height)*sy+pad_y
	if top < f32(clip.y+clip.h) && bottom > f32(clip.y) { return true }
	// A single attached mark can extend another ink box above or below
	// its base. Only stacked marks can accumulate further GPOS offsets.
	has_mark, stacked := text_marks(text)
	if !has_mark { return false }
	if !stacked && (top-pad_y >= f32(clip.y+clip.h) || bottom+pad_y <= f32(clip.y)) { return false }
	line := shape_line(font, text, px, {})
	if line == nil { return false }
	for glyph in line.glyphs {
		if top-glyph.y*sy < f32(clip.y+clip.h) && bottom-glyph.y*sy > f32(clip.y) { return true }
	}
	return false
}

// text_advance_visible reports whether a line whose advance box is
// [x, x + width] (logical) and whose ink reaches pad_l and pad_r device
// pixels past it can touch the clip's columns.
text_advance_visible :: proc(x, width, sx, pad_l, pad_r: f32, clip: sdl.Rect) -> bool {
	return x*sx-pad_l < f32(clip.x+clip.w) && (x+width)*sx+pad_r > f32(clip.x)
}

// Called after transition bounds and the popover prelude. Exceptional paint
// such as a zero-height stroked line uses the graphic's own exact clip.
element_paint_visible :: proc(h: ^Host, el: dagda.Resolved_Element, b: dagda.Rect, sx, sy: f32, clip: sdl.Rect) -> bool {
	if clip.w <= 0 || clip.h <= 0 { return false }
	box := scale_frect({b.x,b.y,b.width,b.height}, sx, sy)
	// SDL's software fills truncate coordinates, including negative ones.
	pad := f32(1)
	if h.focus.has_focus && h.focus.focused_id == el.info.id { pad += 3*max(sx,sy) }
	if paint_intersects({box.x-pad,box.y-pad,box.w+2*pad,box.h+2*pad}, clip) { return true }
	angle := dagda.rotation_of(h.frame, el.info.id)
	scale := frame_canvas_scale(h.frame, el.zoomed)
	if sh, ok := dagda.shadow_of(h.frame, el.info.id); ok {
		x0,y0,x1,y1, valid := dagda.shadow_extent({box.x,box.y,box.w,box.h}, angle, sh, scale*sx, scale*sy)
		if valid && paint_intersects({f32(x0), f32(y0), f32(x1-x0), f32(y1-y0)}, clip) { return true }
	}
	if angle != 0 {
		aabb := dagda.rotated_aabb({box.x,box.y,box.w,box.h}, angle)
		if paint_intersects({aabb.x-1,aabb.y-1,aabb.width+2,aabb.height+2}, clip) { return true }
	}
	switch el.kind {
	case .Rectangle, .Ellipse, .Custom, .Image, .Path, .Frame, .Handle: return false
	case .Line:
		// Zero-extent axes expand by the animated graphic stroke width.
		// graphic_draw already intersects this band's rotated extent.
		return b.width == 0 || b.height == 0
	case .Button:
		face := b
		style, _ := host_button_style_of(h, el.info.id)
		if off, ok := dagda.button_pressed_offset(style, button_interaction(h,el).pressed); ok {
			face.x += off.x*scale
			face.y += off.y*scale
			if paint_intersects(scale_frect({face.x,face.y,face.width,face.height},sx,sy),clip) { return true }
		}
		if len(el.text) == 0 { return false }
		// Button text may overflow horizontally. Defer near rows to the painter.
		px := max(18*frame_text_scale(h.frame, el.zoomed), 11)
		if size,ok := style.font_size.?; ok { px = max(px, size*scale) }
		return text_band_visible(h, el, face, px, sx, sy, clip)

	case .Label:
		if path, ok := dagda.text_path_of(h.frame, el.info.id); ok {
			ext := path.extent_window
			return paint_intersects({ext.x*sx-2, ext.y*sy-2, ext.width*sx+4, ext.height*sy+4}, clip)
		}
		if len(el.text) == 0 || label_is_multiline(el.text) { return false }
		if text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, el.info.id) { return false }
		if _, rich := dagda.styled_text_of(h.frame, el.info.id); rich { return false }
		if dagda.label_style_is_set(host_label_style_of(h, el.info.id)) { return false }
		px := max(24*frame_text_scale(h.frame, el.zoomed), el.zoomed ? 6 : 12)
		return text_band_visible(h, el, b, px, sx, sy, clip)
	}
	return true
}


// Resolve the element's effective physical clip before issuing SDL work.
// The first member of a popover tail paints the panel itself, even when
// its content is culled. Subsequent members inherit the panel clip.
prepare_element_paint :: proc(h: ^Host, el: dagda.Resolved_Element, index: int, bounds: dagda.Rect,
	sx, sy: f32, output, canvas, zoom: sdl.Rect) -> bool {
	clip := output
	if h.frame.has_canvas {
		clip = intersect_sdl_rect(clip, h.frame.has_zoom && el.zoomed ? zoom : canvas)
	}
	if el.has_clip {
		cr := el.clip_window
		clip = intersect_sdl_rect(clip, canvas_clip_rect(scale_frect({cr.x,cr.y,cr.width,cr.height},sx,sy)))
	}
	if h.popover.has_tail && index >= h.popover.tail_start && index < h.popover.tail_end {
		host_set_clip(h, clip)
		if !popover_draw_prelude(h, index, sx, sy) { return false }
		if sdl.RenderClipEnabled(h.renderer) {
			panel: sdl.Rect
			_ = sdl.GetRenderClipRect(h.renderer, &panel)
			clip = intersect_sdl_rect(panel, output)
		}
		return element_paint_visible(h,el,bounds,sx,sy,clip)
	}
	if !element_paint_visible(h,el,bounds,sx,sy,clip) { return false }
	if el.has_clip || h.frame.has_zoom || (h.frame.has_canvas && len(h.frame.scroll_containers) > 0) {
		host_set_clip(h, clip)
	} else if len(h.frame.scroll_containers) > 0 {
		host_reset_clip(h)
	}
	return true
}
