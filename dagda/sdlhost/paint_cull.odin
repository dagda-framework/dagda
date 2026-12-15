#+private
package sdlhost

import "core:math"
import "core:strings"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Unstyled single-line labels can paint outside their layout box. Cache
// their actual ink envelope independently of their position, so scrolling
// a legacy list doesn't reshape invisible rows on every repaint.
Ink_Key :: struct { text: string, px, sx, sy: f32 }
Line_Ink :: struct { left, top, right, bottom, width: f32 }

ink_cache_clear :: proc(font: ^Font) {
	for key in font.atlas.ink { delete(key.text, font.allocator) }
	delete(font.atlas.ink)
	font.atlas.ink = nil
}

line_ink :: proc(font: ^Font, key: Ink_Key) -> (Line_Ink, bool) {
	if ink, ok := font.atlas.ink[key]; ok { return ink, true }
	line := shape_line(font, key.text, key.px, {})
	if line == nil { return {}, false }
	height := max(1, u32(math.round(f32(line.px)*key.sy)))
	ascent := font_ascender(font, key.px)
	ink := Line_Ink{width = line.width}
	for sg in line.glyphs {
		if sg.face == nil { continue }
		g := shaped_glyph_get(font, font.shaper, sg.face, sg.id, height)
		left := sg.x*key.sx + math.round(f32(g.bearing_x)*key.sx/key.sy)
		top := (ascent-sg.y)*key.sy - f32(g.bearing_y)
		ink.left = min(ink.left, left-key.sx-1)
		ink.top = min(ink.top, top-key.sy-1)
		ink.right = max(ink.right, left + math.round(f32(g.width)*key.sx/key.sy)+1)
		ink.bottom = max(ink.bottom, top + f32(g.height)+1)
	}
	context.allocator = font.allocator
	if len(font.atlas.ink) >= 4096 { ink_cache_clear(font) }
	owned := key
	if len(key.text) > 4096 { return ink, true }
	text, err := strings.clone(key.text)
	if err == nil {
		owned.text = text
		if _, e := map_insert(&font.atlas.ink, owned, ink); e != nil { delete(text) }
	}
	return ink, true
}

paint_intersects :: proc(b: sdl.FRect, clip: sdl.Rect) -> bool {
	return b.x < f32(clip.x + clip.w) && b.y < f32(clip.y + clip.h) &&
		b.x + b.w > f32(clip.x) && b.y + b.h > f32(clip.y)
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
		layout := button_text_layout(h, el, face, frame_text_scale(h.frame, el.zoomed))
		if layout.is_trigger { return false }
		ink, ok := line_ink(&h.font, {el.text,layout.px,sx,sy})
		if !ok { return true }
		return paint_intersects({layout.text.x*sx+ink.left, layout.text.y*sy+ink.top,
			ink.right-ink.left, ink.bottom-ink.top}, clip)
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
		ink, ok := line_ink(&h.font, {el.text, px, sx, sy})
		if !ok { return true }
		x := (b.x + max((b.width-ink.width)*0.5, LABEL_CENTER_MIN_X))*sx
		y := (b.y + (b.height-px)*0.5)*sy
		return paint_intersects({x+ink.left,y+ink.top,ink.right-ink.left,ink.bottom-ink.top}, clip)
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
