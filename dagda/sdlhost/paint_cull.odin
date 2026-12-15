#+private
package sdlhost

import "dagda:dagda"
import sdl "vendor:sdl3"

paint_intersects :: proc(b: sdl.FRect, clip: sdl.Rect) -> bool {
	return b.x < f32(clip.x + clip.w) && b.y < f32(clip.y + clip.h) &&
		b.x + b.w > f32(clip.x) && b.y + b.h > f32(clip.y)
}

// Include the largest loaded face's ink box and advance. Font loading does
// this once, independent of the number of rows or distinct text strings.
font_note_ink_extent :: proc(font: ^Font, face: FT_Face) {
	if face.units_per_EM == 0 { return } // bitmap strikes use the default allowance
	box := face.bbox
	upem := f32(face.units_per_EM)
	x := max(abs(f32(box.xMin)), abs(f32(box.xMax)), abs(f32(face.max_advance_width)))
	y := max(abs(f32(box.yMin)), abs(f32(box.yMax))) + abs(f32(face.ascender))
	font.ink_extent_em.x = max(font.ink_extent_em.x, 2*x/upem)
	font.ink_extent_em.y = max(font.ink_extent_em.y, y/upem)
}

// Legacy single-line text can overflow the layout horizontally. Bound the
// advance by the byte count (at least the number of input codepoints).
// Allow stacked marks to accumulate vertical positioning across the run.
text_band_visible :: proc(font: ^Font, b: dagda.Rect, px, sx, sy: f32, clip: sdl.Rect, text: string) -> bool {
	width_pad := (max(font.ink_extent_em.x, 4)*max(px,1)*sx+2) * f32(len(text))
	if b.x*sx-width_pad >= f32(clip.x+clip.w) || (b.x+b.width)*sx+width_pad <= f32(clip.x) { return false }
	pad := max(font.ink_extent_em.y, 4)*max(px,1)*sy+2
	if b.y*sy-pad < f32(clip.y+clip.h) && (b.y+b.height)*sy+pad > f32(clip.y) { return true }
	pad *= f32(len(text))
	if b.y*sy-pad >= f32(clip.y+clip.h) || (b.y+b.height)*sy+pad <= f32(clip.y) { return false }
	for ch in transmute([]u8)text { if ch >= 128 { return true } }
	return false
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
	case .Rectangle, .Ellipse, .Image, .Path, .Frame, .Handle: return false
	case .Line:
		// Zero-extent axes expand by the animated graphic stroke width.
		// graphic_draw already intersects this band's rotated extent.
		return b.width == 0 || b.height == 0
	case .Button:
		face := b
		style, _ := dagda.button_style_of(h.frame, el.info.id)
		if off, ok := dagda.button_pressed_offset(style, button_interaction(h,el).pressed); ok {
			face.x += off.x*scale
			face.y += off.y*scale
			if paint_intersects(scale_frect({face.x,face.y,face.width,face.height},sx,sy),clip) { return true }
		}
		if len(el.text) == 0 { return false }
		// Button text may overflow horizontally. Defer near rows to the painter.
		px := max(18*frame_text_scale(h.frame, el.zoomed), 11)
		if size,ok := style.font_size.?; ok { px = max(px, size*scale) }
		return text_band_visible(&h.font, face, px, sx, sy, clip, el.text)

	case .Label:
		if path, ok := dagda.text_path_of(h.frame, el.info.id); ok {
			ext := path.extent_window
			return paint_intersects({ext.x*sx-2, ext.y*sy-2, ext.width*sx+4, ext.height*sy+4}, clip)
		}
		if len(el.text) == 0 || label_is_multiline(el.text) { return false }
		if text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, el.info.id) { return false }
		if _, rich := dagda.styled_text_of(h.frame, el.info.id); rich { return false }
		if dagda.label_style_is_set(dagda.label_style_of(h.frame, el.info.id)) { return false }
		px := max(24*frame_text_scale(h.frame, el.zoomed), el.zoomed ? 6 : 12)
		return text_band_visible(&h.font, b, px, sx, sy, clip, el.text)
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
		_ = sdl.SetRenderClipRect(h.renderer, &clip)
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
		_ = sdl.SetRenderClipRect(h.renderer, &clip)
	} else if len(h.frame.scroll_containers) > 0 {
		_ = sdl.SetRenderClipRect(h.renderer, nil)
	}
	return true
}
