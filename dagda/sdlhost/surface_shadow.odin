package sdlhost

import "dagda:dagda"
import sdl "vendor:sdl3"

// Surface shadows (#312). A button's active surface, and a canvas graphic's
// surface, cast a drop shadow through the #310 painter: the same blur, cache,
// read-back, table blend and sibling batch. This file does not rasterize.

// graphic_resolved_shadow is the shadow a canvas graphic paints. A surface
// shadow replaces Graphic.shadow. A surface that leaves shadow nil keeps
// Graphic.shadow. An explicit surface shadow that paints nothing suppresses
// Graphic.shadow.
@(private = "package")
graphic_resolved_shadow :: proc(g: Graphic) -> (dagda.Shadow, bool) {
	if surf, has_surf := g.surface.?; has_surf && dagda.surface_shadow_set(surf) {
		return dagda.surface_shadow(surf)
	}
	if dagda.shadow_valid(g.shadow) {
		return g.shadow, true
	}
	return {}, false
}

// button_shadow_draw paints the active surface shadow of a button at
// rect_px, which is the unshifted face. pressed_offset moves the face
// after this returns; the shadow stays. Lengths in s are logical points
// (canvas units on a canvas), the same unit as the bevel width.
@(private = "package")
button_shadow_draw :: proc(
	h: ^Host,
	el: dagda.Resolved_Element,
	rect_px: sdl.FRect,
	radius: f32,
	s: dagda.Shadow,
	scale_x, scale_y, opacity: f32,
	corner_style: dagda.Corner_Style = .Circular,
) {
	c := &h.shadow_cache
	if el.info.id in c.batch_done {
		return
	}
	job, ok := button_shadow_job(h, el, rect_px, radius, s, scale_x, scale_y, opacity, corner_style)
	if !ok || h.renderer == nil {
		return
	}
	reg, rok := shadow_region(job.shape, job.s, job.kx, job.ky, job.opacity, job.clip, job.id)
	if !rok {
		return
	}
	items: [SHADOW_BATCH_MAX]Shadow_Item
	items[0] = {job, reg}
	n := 1
	if shadow_batching {
		n = button_shadow_batch_scan(h, el, scale_x, scale_y, items[:])
	}
	_ = shadow_composite(h, items[:n])
	if n > 1 {
		for it in items[1:n] {
			c.batch_done[it.job.id] = {}
		}
	}
}

@(private = "file")
button_shadow_job :: proc(
	h: ^Host,
	el: dagda.Resolved_Element,
	rect_px: sdl.FRect,
	radius: f32,
	s: dagda.Shadow,
	scale_x, scale_y, opacity: f32,
	corner_style: dagda.Corner_Style = .Circular,
) -> (job: Shadow_Job, ok: bool) {
	if !dagda.shadow_valid(s) || !(rect_px.w > 0) || !(rect_px.h > 0) || opacity <= 0 {
		return
	}
	r := h.renderer
	if r == nil {
		return
	}
	cs := frame_canvas_scale(h.frame, el.zoomed)
	kx := cs * scale_x
	ky := cs * scale_y
	shape := Shadow_Shape{
		kind         = .Rectangle,
		b            = rect_px,
		angle        = dagda.rotation_of(h.frame, el.info.id),
		corner_style = corner_style,
	}
	if radius > 0 && kx > 0 && ky > 0 {
		shape.rx = clamp(radius * kx, 0, rect_px.w * 0.5)
		shape.ry = clamp(radius * ky, 0, rect_px.h * 0.5)
	}
	clip := canvas_clip_rect({0, 0, h.viewport.width * scale_x, h.viewport.height * scale_y})
	if sdl.RenderClipEnabled(r) {
		prev: sdl.Rect
		sdl.GetRenderClipRect(r, &prev)
		clip = intersect_sdl_rect(clip, prev)
	}
	if clip.w <= 0 || clip.h <= 0 {
		return
	}
	// No occluder. The face paints next and may be a gradient, a bevel, or
	// a rect shifted by pressed_offset. Skipping pixels that face does not
	// cover would leave a hole in the shadow.
	return {
		shape = shape, s = s, kx = kx, ky = ky, opacity = opacity, clip = clip, id = el.info.id,
	}, true
}

@(private = "file")
button_shadow_overlaps :: proc(a: sdl.Rect, x0, y0, x1, y1: int) -> bool {
	return int(a.x) < x1 && x0 < int(a.x) + int(a.w) && int(a.y) < y1 && y0 < int(a.y) + int(a.h)
}

@(private = "file")
button_face_px :: proc(e: dagda.Resolved_Element, sx, sy: f32) -> sdl.Rect {
	b := scale_frect({e.bounds.x, e.bounds.y, e.bounds.width, e.bounds.height}, sx, sy)
	return canvas_outer_rect({b.x - 2, b.y - 2, b.w + 4, b.h + 4})
}

// button_shadow_batch_scan fills items[1:] with the shadows of the buttons
// after el that can be composited now. A run stops at anything that is not
// a button, at a rotated button, and at a pressed offset: the offset moves
// the face and the shadow must stay under the unshifted bounds only. A
// later shadow joins when it overlaps no face already in the run.
@(private = "file")
button_shadow_batch_scan :: proc(h: ^Host, el: dagda.Resolved_Element, sx, sy: f32, items: []Shadow_Item) -> int {
	r := h.renderer
	if !host_is_main_target(h) || h.damage.has_clip || h.frame.has_zoom || len(h.frame.scroll_containers) > 0 ||
	   len(h.transitions.tracks) > 0 || el.has_clip || el.zoomed || el.window_overlay ||
	   dagda.rotation_of(h.frame, el.info.id) != 0 {
		return 1
	}
	style0, _ := host_button_style_of(h, el.info.id)
	inter0 := button_interaction(h, el)
	if off, has := dagda.button_pressed_offset(style0, inter0.pressed); has && (off.x != 0 || off.y != 0) {
		return 1
	}
	idx := -1
	for e, i in h.frame.elements {
		if e.info.id == el.info.id {
			idx = i
			break
		}
	}
	if idx < 0 {
		return 1
	}
	painted: [SHADOW_BATCH_MAX * 4]sdl.Rect
	np := 0
	painted[np] = button_face_px(el, sx, sy)
	np += 1
	n := 1
	scan: for j in idx + 1 ..< len(h.frame.elements) {
		if n >= len(items) || np >= len(painted) {
			break
		}
		e := h.frame.elements[j]
		if e.kind != .Button || e.has_clip || e.zoomed || e.window_overlay || dagda.rotation_of(h.frame, e.info.id) != 0 {
			break scan
		}
		style, has := host_button_style_of(h, e.info.id)
		inter := button_interaction(h, e)
		if off, ok := dagda.button_pressed_offset(style, inter.pressed); ok && (off.x != 0 || off.y != 0) {
			break scan
		}
		active, aok := dagda.button_surface_for(style, dagda.button_surface_state(inter))
		sh, sok := dagda.Shadow{}, false
		if aok {
			sh, sok = dagda.surface_shadow(active)
		}
		if has && sok {
			b := scale_frect({e.bounds.x, e.bounds.y, e.bounds.width, e.bounds.height}, sx, sy)
			radius: f32
			if dagda.button_style_face_is_set(style) {
				radius = max(style.corner_radius.? or_else 0, 0)
			}
			job, jok := button_shadow_job(h, e, b, radius, sh, sx, sy, 1, style.corner_style)
			if !jok {
				break scan
			}
			reg, rok := shadow_region(job.shape, job.s, job.kx, job.ky, job.opacity, job.clip, job.id)
			if !rok {
				break scan
			}
			for p in painted[:np] {
				if button_shadow_overlaps(p, reg.bx0, reg.by0, reg.bx1, reg.by1) {
					break scan
				}
			}
			items[n] = {job, reg}
			n += 1
		}
		painted[np] = button_face_px(e, sx, sy)
		np += 1
	}
	return n
}

// host_refresh_button_shadows puts each button's active surface shadow into
// frame.shadows, after the canvas shadows host_resolve_shadows recorded.
// Hover and press change the active shadow without a rebuild, so this runs
// with the surface reports. Both frames share the host array.
@(private = "package")
host_refresh_button_shadows :: proc(h: ^Host) {
	h.shadow_gen += 1
	// Drop the button shadows from the last refresh; the canvas shadows
	// host_resolve_shadows collected stay at the front.
	had_buttons := len(h.shadows) > h.canvas_shadow_count
	if had_buttons {
		_ = resize(&h.shadows, h.canvas_shadow_count)
	}
	// Apps whose button styles carry no surface shadow skip the walk.
	any_shadow := false
	for entry in h.button_styles {
		if button_style_has_surface_shadow(entry.style) {
			any_shadow = true
			break
		}
	}
	if !any_shadow {
		if had_buttons {
			h.frame.shadows = len(h.shadows) > 0 ? h.shadows[:] : nil
			h.driver_frame.shadows = h.frame.shadows
		}
		return
	}
	for el in h.frame.elements {
		if el.kind != .Button || el.window_overlay {
			continue
		}
		style, has := host_button_style_of(h, el.info.id)
		if !has {
			continue
		}
		inter := button_interaction(h, el)
		active, ok := dagda.button_surface_for(style, dagda.button_surface_state(inter))
		if !ok {
			continue
		}
		sh, sok := dagda.surface_shadow(active)
		if !sok {
			continue
		}
		_, _ = append(&h.shadows, dagda.Element_Shadow{id = el.info.id, shadow = sh})
	}
	if len(h.shadows) > 0 {
		h.frame.shadows = h.shadows[:]
	} else {
		h.frame.shadows = nil
	}
	h.driver_frame.shadows = h.frame.shadows
}

// button_style_has_surface_shadow reports a style with a surface slot that
// names a shadow, so host_refresh_button_shadows can skip apps without one.
@(private = "package")
button_style_has_surface_shadow :: proc(s: dagda.Button_Style) -> bool {
	slots := [4]Maybe(dagda.Surface){s.surface, s.hover_surface, s.pressed_surface, s.disabled_surface}
	for slot in slots {
		if surf, ok := slot.?; ok && dagda.surface_shadow_set(surf) {
			return true
		}
	}
	return false
}
