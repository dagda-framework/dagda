package sdlhost

import "core:c"
import "core:math"
import "dagda:dagda"
import sdl "vendor:sdl3"

// host_resolve_rotations rebuilds h.frame.rotations from App.rotations:
// finite non-zero angles whose ID is in this frame (not host chrome), first
// entry wins for a repeated ID. Returns false on allocation failure.
@(private = "package")
host_resolve_rotations :: proc(h: ^Host) -> bool {
	clear(&h.rotations)
	h.frame.rotations = nil
	outer: for rot in h.app.rotations {
		if rot.angle_degrees == 0 || math.is_nan(rot.angle_degrees) || math.is_inf(rot.angle_degrees) {
			continue
		}
		for seen in h.rotations {
			if seen.id == rot.id {
				continue outer
			}
		}
		el, found := dagda.find(h.frame, rot.id)
		if !found || el.window_overlay {
			continue
		}
		// Only elements painted rotated may carry a resolved rotation so
		// hit-testing and painting always agree (Button, Frame, Handle are
		// always axis-aligned).
		switch el.kind {
		case .Rectangle, .Ellipse, .Line, .Custom, .Image, .Path, .Label:
		case .Button, .Frame, .Handle:
			continue
		}
		prev := len(h.rotations)
		count, err := append(&h.rotations, rot)
		if err != nil || count != 1 || len(h.rotations) != prev + 1 {
			clear(&h.rotations)
			return false
		}
	}
	h.frame.rotations = h.rotations[:]
	return true
}

// render_texture_rotated_quad draws tex across dst rotated clockwise by angle
// degrees about dst's centre using SDL_RenderGeometry, matching the exact
// rotation pipeline used for shapes across software and GPU SDL3 renderers.
@(private = "package")
render_texture_rotated_quad :: proc(r: ^sdl.Renderer, tex: ^sdl.Texture, dst: sdl.FRect, angle: f32, opacity: f32 = 1, match_software := false) -> bool {
	rad := angle * (math.PI / 180.0)
	cs := math.cos(rad)
	sn := math.sin(rad)
	center := sdl.FPoint{dst.x + dst.w * 0.5, dst.y + dst.h * 0.5}
	rot := proc(p, c: sdl.FPoint, cs, sn: f32) -> sdl.FPoint {
		dx := p.x - c.x
		dy := p.y - c.y
		return {c.x + dx * cs - dy * sn, c.y + dx * sn + dy * cs}
	}
	tint := sdl.FColor{1, 1, 1, clamp(opacity, 0, 1)}
	verts := [4]sdl.Vertex{
		{position = rot({dst.x, dst.y}, center, cs, sn), color = tint, tex_coord = {0, 0}},
		{position = rot({dst.x + dst.w, dst.y}, center, cs, sn), color = tint, tex_coord = {1, 0}},
		{position = rot({dst.x + dst.w, dst.y + dst.h}, center, cs, sn), color = tint, tex_coord = {1, 1}},
		{position = rot({dst.x, dst.y + dst.h}, center, cs, sn), color = tint, tex_coord = {0, 1}},
	}
	if match_software {
		// SDL software truncates triangle corners and indexes the source at
		// floor(uv * size). Use nearest filtering and bias the low UV edge
		// by a fraction of a texel to resolve exact integer ties upward.
		_ = sdl.SetTextureScaleMode(tex, .NEAREST)
		for &v in verts {
			v.position = {math.trunc(v.position.x), math.trunc(v.position.y)}
			v.tex_coord.x += (1-v.tex_coord.x) * 0.0001 / f32(tex.w)
			v.tex_coord.y += (1-v.tex_coord.y) * 0.0001 / f32(tex.h)
		}
	}
	indices := [6]c.int{0, 1, 2, 0, 2, 3}
	return sdl.RenderGeometry(r, tex, raw_data(verts[:]), len(verts), raw_data(indices[:]), len(indices))
}

// draw_rotated_label renders an unfocused label or editable field into a
// temporary transparent target texture at full physical pixel resolution and
// blits it rotated clockwise about its centre with optional opacity.
@(private = "package")
draw_rotated_label :: proc(
	h: ^Host,
	el: dagda.Resolved_Element,
	rect_px: sdl.FRect,
	angle: f32,
	is_edit: bool,
	scale_x, scale_y: f32,
	opacity: f32 = 1,
) -> bool {
	if !(rect_px.w > 0 && rect_px.h > 0) {
		return false
	}
	tw := max(c.int(math.ceil(rect_px.w)), 1)
	th := max(c.int(math.ceil(rect_px.h)), 1)
	r := h.renderer
	tex := label_render_target(r, tw, th)
	if tex == nil {
		return false
	}
	defer sdl.DestroyTexture(tex)
	_ = sdl.SetTextureBlendMode(tex, sdl.BLENDMODE_BLEND)

	// Paint any gradient fill directly onto the window target once (honoring
	// angle and opacity) before rendering border/text into the intermediate
	// target texture, so translucent gradients never double-blend through tex.
	if grad, has_grad := dagda.gradient_of(h.frame, el.info.id); has_grad {
		skip_grad := false
		grad_radius: f32 = 0
		grad_corner_style := dagda.Corner_Style.Circular
		grad_sx, grad_sy := scale_x, scale_y
		if is_edit {
			box_mode, rad, cstyle := field_box_style(h.frame, el.info.id)
			if box_mode == .None {
				skip_grad = true
			} else if rad > 0 {
				cs := frame_canvas_scale(h.frame, el.zoomed)
				grad_radius = rad
				grad_corner_style = cstyle
				grad_sx = cs * scale_x
				grad_sy = cs * scale_y
			}
		}
		if !skip_grad {
			aabb := dagda.rotated_aabb({rect_px.x, rect_px.y, rect_px.w, rect_px.h}, angle)
			bg_clip := canvas_clip_rect({aabb.x, aabb.y, aabb.width, aabb.height})
			if sdl.RenderClipEnabled(r) {
				prev_c: sdl.Rect
				sdl.GetRenderClipRect(r, &prev_c)
				bg_clip = intersect_sdl_rect(bg_clip, prev_c)
			}
			if bg_clip.w > 0 && bg_clip.h > 0 {
				_ = draw_gradient_fill(h, el, rect_px, grad, grad_radius, nil, grad_sx, grad_sy, angle, opacity, bg_clip, grad_corner_style)
			}
		}
	}

	prev_target := sdl.GetRenderTarget(r)
	prev_clip: sdl.Rect
	had_clip := sdl.RenderClipEnabled(r)
	if had_clip {
		sdl.GetRenderClipRect(r, &prev_clip)
	}

	if !sdl.SetRenderTarget(r, tex) {
		return false
	}
	sdl.SetRenderClipRect(r, nil)
	sdl.SetRenderDrawColor(r, 0, 0, 0, 0)
	sdl.RenderClear(r)

	saved_order := h.font.lcd_order
	h.font.lcd_order = .Gray
	defer h.font.lcd_order = saved_order
	saved_frame := h.frame
	base_s := h.frame.transform.scale > 0 ? h.frame.transform.scale : f32(1)
	h.frame.transform.offset = {0, 0}
	h.frame.transform.canvas = {el.bounds.width / base_s, el.bounds.height / base_s}
	h.frame.transform.viewport = {el.bounds.width, el.bounds.height}
	if h.frame.has_zoom {
		h.frame.zoom_clip_window = {0, 0, el.bounds.width, el.bounds.height}
	}
	local_bounds := dagda.Rect{x = 0, y = 0, width = el.bounds.width, height = el.bounds.height}
	if is_edit {
		text_edit_draw(h, el.info.id, local_bounds, el.text, false, scale_x, scale_y, skip_gradient = true)
	} else {
		label_draw(h, local_bounds, el.text, host_label_style_of(h, el.info.id), scale_x, scale_y, el.info.id, true, skip_gradient = true)
	}
	h.frame = saved_frame

	_ = sdl.SetRenderTarget(r, prev_target)
	if had_clip {
		sdl.SetRenderClipRect(r, &prev_clip)
	} else {
		sdl.SetRenderClipRect(r, nil)
	}

	_ = render_texture_rotated_quad(r, tex, rect_px, angle, opacity, string(sdl.GetRendererName(r)) == "metal")
	return true
}

// draw_label_with_opacity renders an axis-aligned editable or rich-styled label
// into a temporary transparent target texture at full physical pixel resolution
// and blits it with texture alpha modulation so every sub-primitive (field box,
// selection, caret, preedit, dropdown chevron, styled spans) fades uniformly.
@(private = "package")
draw_label_with_opacity :: proc(
	h: ^Host,
	el: dagda.Resolved_Element,
	bounds: dagda.Rect,
	rect_px: sdl.FRect,
	is_edit: bool,
	is_focused: bool,
	scale_x, scale_y: f32,
	opacity: f32,
) -> bool {
	if !(rect_px.w > 0 && rect_px.h > 0) {
		return false
	}
	tw := max(c.int(math.ceil(rect_px.w)), 1)
	th := max(c.int(math.ceil(rect_px.h)), 1)
	r := h.renderer
	tex := label_render_target(r, tw, th)
	if tex == nil {
		return false
	}
	defer sdl.DestroyTexture(tex)
	_ = sdl.SetTextureBlendMode(tex, sdl.BLENDMODE_BLEND)

	// Paint any gradient fill directly onto the window target once (with
	// uniform opacity) before rendering border/text/caret into the intermediate
	// target texture, so translucent gradients never double-blend through tex.
	if grad, has_grad := dagda.gradient_of(h.frame, el.info.id); has_grad {
		skip_grad := false
		grad_radius: f32 = 0
		grad_corner_style := dagda.Corner_Style.Circular
		grad_sx, grad_sy := scale_x, scale_y
		if is_edit {
			box_mode, rad, cstyle := field_box_style(h.frame, el.info.id)
			if box_mode == .None {
				skip_grad = true
			} else if rad > 0 {
				cs := frame_canvas_scale(h.frame, el.zoomed)
				grad_radius = rad
				grad_corner_style = cstyle
				grad_sx = cs * scale_x
				grad_sy = cs * scale_y
			}
		}
		if !skip_grad {
			bg_clip := canvas_clip_rect(rect_px)
			if sdl.RenderClipEnabled(r) {
				prev_c: sdl.Rect
				sdl.GetRenderClipRect(r, &prev_c)
				bg_clip = intersect_sdl_rect(bg_clip, prev_c)
			}
			if bg_clip.w > 0 && bg_clip.h > 0 {
				_ = draw_gradient_fill(h, el, rect_px, grad, grad_radius, nil, grad_sx, grad_sy, 0, opacity, bg_clip, grad_corner_style)
			}
		}
	}

	prev_target := sdl.GetRenderTarget(r)
	prev_clip: sdl.Rect
	had_clip := sdl.RenderClipEnabled(r)
	if had_clip {
		sdl.GetRenderClipRect(r, &prev_clip)
	}

	if !sdl.SetRenderTarget(r, tex) {
		return false
	}
	sdl.SetRenderClipRect(r, nil)
	sdl.SetRenderDrawColor(r, 0, 0, 0, 0)
	sdl.RenderClear(r)

	saved_order := h.font.lcd_order
	h.font.lcd_order = .Gray
	defer h.font.lcd_order = saved_order
	// Keep the caret in view against the window frame, where the field's
	// bounds are: in the local frame below they lie outside the canvas, its
	// view width is 0, and each sync would scroll it by the caret width and
	// back again, so the faded text painted 1px off on alternate paints.
	if is_edit && is_focused {
		text_edit_sync_scroll(&h.text_edit, &h.font, h.frame, h.app.text_edit, h.app.editable_text_targets, h.app.multiline_text_targets)
	}
	saved_frame := h.frame
	base_s := h.frame.transform.scale > 0 ? h.frame.transform.scale : f32(1)
	h.frame.transform.offset = {0, 0}
	h.frame.transform.canvas = {bounds.width / base_s, bounds.height / base_s}
	h.frame.transform.viewport = {bounds.width, bounds.height}
	if h.frame.has_zoom {
		h.frame.zoom_clip_window = {0, 0, bounds.width, bounds.height}
	}
	local_bounds := dagda.Rect{x = 0, y = 0, width = bounds.width, height = bounds.height}
	local_el := el
	local_el.bounds = local_bounds
	if is_edit {
		text_edit_draw(h, el.info.id, local_bounds, el.text, is_focused, scale_x, scale_y, skip_gradient = true, sync_scroll = false)
		if dd, is_dd := dagda.dropdown_of(h.frame, el.info.id); is_dd {
			dropdown_draw_editable_chevron(h, local_el, dd, scale_x, scale_y)
		}
	} else {
		label_draw(h, local_bounds, el.text, host_label_style_of(h, el.info.id), scale_x, scale_y, el.info.id, true, skip_gradient = true)
	}
	h.frame = saved_frame

	_ = sdl.SetRenderTarget(r, prev_target)
	if had_clip {
		sdl.SetRenderClipRect(r, &prev_clip)
	} else {
		sdl.SetRenderClipRect(r, nil)
	}
	_ = sdl.SetTextureAlphaMod(tex, u8(clamp(math.round(opacity * 255), 0, 255)))
	dst := rect_px
	return sdl.RenderTexture(r, tex, nil, &dst)
}

@(private = "package")
label_render_target :: proc(r: ^sdl.Renderer, width, height: c.int) -> ^sdl.Texture {
	format := sdl.PixelFormat.RGBA8888
	if string(sdl.GetRendererName(r)) == "metal" { format = .BGRA32 }
	return sdl.CreateTexture(r, format, .TARGET, width, height)
}
