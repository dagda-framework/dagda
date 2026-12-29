package sdlhost

import "dagda:dagda"
import sdl "vendor:sdl3"

// host_resolve_toggle_buttons rebuilds the frame's resolved toggle-button
// table from App.toggle_buttons. It keeps entries whose ID is a .Button in
// this frame with an explicit valid Toggle_State (nil state leaves a slot
// unbound); the first valid entry wins for a repeated ID. Painting, driver
// inspect, and semantic/accessibility adapters all read the resolved table.
// Returns false if allocation fails so the host fails the rebuild rather than
// silently degrading a toggle button into an ordinary button.
@(private = "package")
host_resolve_toggle_buttons :: proc(h: ^Host) -> bool {
	clear(&h.toggle_buttons)
	h.frame.toggle_buttons = nil
	if len(h.app.toggle_buttons) == 0 {
		return true
	}
	outer: for entry in h.app.toggle_buttons {
		state, has := entry.state.?
		if !has || !dagda.toggle_state_valid(state) {
			continue
		}
		for seen in h.toggle_buttons {
			if seen.id == entry.id {
				continue outer
			}
		}
		el, found := dagda.find(h.frame, entry.id)
		if !found || el.kind != .Button || el.window_overlay {
			continue
		}
		prev_len := len(h.toggle_buttons)
		count, alloc_err := append(&h.toggle_buttons, dagda.Toggle_Button{id = entry.id, state = state})
		if alloc_err != nil || count != 1 || len(h.toggle_buttons) != prev_len + 1 {
			clear(&h.toggle_buttons)
			h.frame.toggle_buttons = nil
			return false
		}
	}
	h.frame.toggle_buttons = h.toggle_buttons[:]
	return true
}

// button_draw paints ordinary buttons identically to before, and paints
// declared toggle buttons with distinct persistent Off, On, and Mixed visuals
// (fill, border, and bottom indicator geometry) that stay visually distinct
// from transient pointer/Space press feedback.
// button_target_colors computes a button's unsettled target fill, border, and
// text colours (and whether a Button_Style surface replaces its flat fill).
// Shared by overlay_motion_prepare_buttons (before damage hashing) and
// button_draw so painting never mutates animation state (#438).
@(private = "package")
button_target_colors :: proc(h: ^Host, el: dagda.Resolved_Element) -> (
	fill, border, text_col: sdl.Color,
	is_pressed: bool,
	has_active_surface: bool,
) {
	disabled := el.disabled
	is_pressed = !disabled && ((h.has_pressed && h.pressed_id == el.info.id) ||
	             (h.focus.has_space_pending && h.focus.space_pending_id == el.info.id))
	is_hovered := !disabled && h.has_hovered && h.hovered_id == el.info.id

	toggle_state, is_toggle := dagda.toggle_state_of(h.frame, el.info.id)
	dropdown, is_dropdown := dagda.dropdown_of(h.frame, el.info.id)
	picker, is_picker := dagda.color_picker_of(h.frame, el.info.id)
	if is_picker && !is_dropdown {
		is_dropdown = true
		dropdown = {id = picker.id, kind = .List, disabled = picker.disabled, expanded = picker.expanded}
	}
	ch := host_chrome(h)
	if disabled || (is_dropdown && dropdown.disabled) {
		pal := host_palette(h)
		fill = pal.button_disabled_fill != nil ? to_sdl_color(pal.button_disabled_fill.?) : ch.inert_control
		border = pal.button_disabled_border != nil ? to_sdl_color(pal.button_disabled_border.?) : ch.inert_border
		text_col = pal.button_disabled_text != nil ? to_sdl_color(pal.button_disabled_text.?) : ch.inert_text
	} else if is_dropdown {
		fill = ch.control
		if is_hovered || dropdown.expanded {
			fill = is_pressed ? ch.control_pressed : ch.control_hover
		}
		border = dropdown.expanded ? ch.control_open_border : ch.control_border
		text_col = ch.control_text
	} else if !is_toggle {
		pal := host_palette(h)
		if is_pressed {
			fill = to_sdl_color(pal.button_pressed.? or_else dagda.Color{46, 98, 178, 255})
		} else if is_hovered {
			fill = to_sdl_color(pal.button_hover.? or_else dagda.Color{64, 124, 214, 255})
		} else {
			fill = to_sdl_color(pal.button_fill.? or_else dagda.Color{52, 108, 194, 255})
		}
		border = to_sdl_color(pal.button_border.? or_else dagda.Color{118, 176, 255, 255})
		text_col = to_sdl_color(pal.button_text.? or_else dagda.Color{248, 250, 255, 255})
	} else {
		look := ch.toggle[toggle_state]
		fill = is_pressed ? look.pressed : (is_hovered ? look.hover : look.fill)
		border = look.border
		text_col = look.text
	}

	style, has_style := host_button_style_of(h, el.info.id)
	styled := has_style && dagda.button_style_face_is_set(style)
	inert := disabled || (is_dropdown && dropdown.disabled)
	if has_style && inert {
		dc :: proc(c: sdl.Color) -> dagda.Color { return {c.r, c.g, c.b, c.a} }
		face_fill, face_border := dc(fill), dc(border)
		if !is_dropdown {
			face_fill = style.fill.? or_else face_fill
			face_border = style.border.? or_else face_border
		}
		fill = to_sdl_color(style.disabled_fill.? or_else face_fill)
		border = to_sdl_color(style.disabled_border.? or_else face_border)
		if tc, ok := style.disabled_text.?; ok {
			text_col = to_sdl_color(tc)
		}
	} else if styled && is_dropdown {
		dc :: proc(c: sdl.Color) -> dagda.Color { return {c.r, c.g, c.b, c.a} }
		base := style.fill.? or_else dc(ch.control)
		hover := style.hover.? or_else (style.fill != nil ? base : dc(ch.control_hover))
		pressed := style.pressed.? or_else (style.fill != nil || style.hover != nil ? hover : dc(ch.control_pressed))
		f := base
		if is_hovered || dropdown.expanded {
			f = is_pressed ? pressed : hover
		}
		fill = to_sdl_color(f)
		if b, ok := style.border.?; ok && !dropdown.expanded {
			border = to_sdl_color(b)
		}
		if tc, ok := style.text.?; ok {
			text_col = to_sdl_color(tc)
		}
	} else if styled {
		pal := host_palette(h)
		base := style.fill.? or_else (pal.button_fill.? or_else dagda.Color{52, 108, 194, 255})
		hover := style.hover.? or_else base
		f := base
		if is_pressed {
			f = style.pressed.? or_else hover
		} else if is_hovered {
			f = hover
		}
		fill = to_sdl_color(f)
		border = to_sdl_color(style.border.? or_else (pal.button_border.? or_else dagda.Color{118, 176, 255, 255}))
		text_col = to_sdl_color(style.text.? or_else (pal.button_text.? or_else dagda.Color{248, 250, 255, 255}))
	}

	inter := button_interaction(h, el)
	_, has_active_surface = dagda.button_surface_for(style, dagda.button_surface_state(inter))
	return
}

@(private = "package")
button_draw :: proc(
	h: ^Host,
	el: dagda.Resolved_Element,
	rect: sdl.FRect,
	rect_px: sdl.FRect,
	text_scale, scale_x, scale_y: f32,
	opacity: f32 = 1,
) {
	if opacity <= 0 {
		return
	}
	r := h.renderer
	disabled := el.disabled
	toggle_state, is_toggle := dagda.toggle_state_of(h.frame, el.info.id)
	dropdown, is_dropdown := dagda.dropdown_of(h.frame, el.info.id)
	picker, is_picker := dagda.color_picker_of(h.frame, el.info.id)
	if is_picker && !is_dropdown {
		is_dropdown = true
		dropdown = {id = picker.id, kind = .List, disabled = picker.disabled, expanded = picker.expanded}
	}
	ch := host_chrome(h)
	style, has_style := host_button_style_of(h, el.info.id)
	styled := has_style && dagda.button_style_face_is_set(style)

	fill, border, text_col, is_pressed, _ := button_target_colors(h, el)
	is_hovered := !disabled && h.has_hovered && h.hovered_id == el.info.id
	inert := disabled || (is_dropdown && dropdown.disabled)

	rect_face := rect
	rect_draw := rect_px
	inter := button_interaction(h, el)
	active, has_active := dagda.button_surface_for(style, dagda.button_surface_state(inter))
	if !has_active {
		fill, border, text_col = overlay_motion_button_colors(h, el.info.id, fill, border, text_col)
	}
	text_col_pre_opacity := text_col
	if opacity < 1 {
		fill = transition_scale_sdl_alpha(fill, opacity)
		border = transition_scale_sdl_alpha(border, opacity)
		text_col = transition_scale_sdl_alpha(text_col, opacity)
	}
	old_blend: sdl.BlendMode
	if opacity < 1 {
		sdl.GetRenderDrawBlendMode(r, &old_blend)
		sdl.SetRenderDrawBlendMode(r, sdl.BLENDMODE_BLEND)
	}
	defer if opacity < 1 {
		sdl.SetRenderDrawBlendMode(r, old_blend)
	}
	// Prepare backdrop blur BEFORE button shadow so glass never absorbs its
	// own drop shadow (#443).
	off, has_off := dagda.button_pressed_offset(style, inter.pressed)
	rect_blur := rect_draw
	if has_off {
		cs := frame_canvas_scale(h.frame, el.zoomed)
		rect_blur.x += off.x * cs * scale_x
		rect_blur.y += off.y * cs * scale_y
	}
	btn_bb_prep: Backdrop_Blur_Prepared
	if has_active {
		if bb, has_bb := dagda.surface_backdrop_blur(active); has_bb {
			radius := styled ? max(style.corner_radius.? or_else 0, 0) : f32(0)
			bb_clip := canvas_outer_rect(rect_blur)
			if sdl.RenderClipEnabled(r) {
				prev_bb: sdl.Rect
				_ = sdl.GetRenderClipRect(r, &prev_bb)
				bb_clip = intersect_sdl_rect(bb_clip, prev_bb)
			}
			if bb_clip.w > 0 && bb_clip.h > 0 {
				s := frame_canvas_scale(h.frame, el.zoomed)
				btn_bb_prep = backdrop_blur_prepare(h, el, rect_blur, bb, radius, nil, s * scale_x, s * scale_y, 0, opacity, bb_clip, style.corner_style)
			}
		}
	}
	// The shadow is the active surface's own, at the unshifted bounds.
	// pressed_offset moves the face and the label, not the shadow.
	if has_active {
		if sh, ok := dagda.surface_shadow(active); ok {
			radius := styled ? max(style.corner_radius.? or_else 0, 0) : f32(0)
			button_shadow_draw(h, el, rect_draw, radius, sh, scale_x, scale_y, opacity, style.corner_style)
		}
	}
	if has_off {
		cs := frame_canvas_scale(h.frame, el.zoomed)
		dx := off.x * cs
		dy := off.y * cs
		rect_face.x += dx
		rect_face.y += dy
		rect_draw.x += dx * scale_x
		rect_draw.y += dy * scale_y
	}
	if btn_bb_prep.active {
		backdrop_blur_composite(h, btn_bb_prep)
	}

	grad, has_grad := dagda.gradient_of(h.frame, el.info.id)
	filled := false
	if has_active {
		if surface_needs_raster_on(h, active) {
			radius := styled ? max(style.corner_radius.? or_else 0, 0) : f32(0)
			filled = button_paint_surface(h, el, rect_draw, active, radius, scale_x, scale_y, opacity, border, styled, style.corner_style)
		}
		if !filled {
			fill = to_sdl_color(transition_scale_color_alpha(active.color, opacity))
			has_grad = false
		}
	}
	if filled {
		// The surface painted the face and its border.
	} else if has_grad {
		radius := styled ? max(style.corner_radius.? or_else 0, 0) : f32(0)
		clip := canvas_clip_rect(rect_draw)
		previous: sdl.Rect
		had_clip := sdl.RenderClipEnabled(r)
		if had_clip {
			sdl.GetRenderClipRect(r, &previous)
			clip = intersect_sdl_rect(clip, previous)
		}
		if clip.w > 0 && clip.h > 0 {
			s := frame_canvas_scale(h.frame, el.zoomed)
			_ = draw_gradient_fill(h, el, rect_draw, grad, radius, nil, s*scale_x, s*scale_y, 0, opacity, clip, style.corner_style)
			if styled {
				g := Graphic{stroke = {border.r, border.g, border.b, border.a}, stroke_width = 1, corner_radius = radius, corner_style = style.corner_style}
				if g.stroke.a > 0 {
					sdl.SetRenderClipRect(r, &clip)
					old_blend: sdl.BlendMode
					sdl.GetRenderDrawBlendMode(r, &old_blend)
					sdl.SetRenderDrawBlendMode(r, sdl.BLENDMODE_BLEND)
					draw_contour(r, rect_draw, g, false, s*scale_x, s*scale_y, clip)
					sdl.SetRenderDrawBlendMode(r, old_blend)
					text_box_pop_clip(r, previous, had_clip)
				}
			} else {
				sdl.SetRenderDrawColor(r, border.r, border.g, border.b, border.a)
				stroke_rect_snapped(r, rect_draw)
			}
		}
	} else if styled {
		radius := max(style.corner_radius.? or_else 0, 0)
		g := Graphic{fill = {fill.r, fill.g, fill.b, fill.a}, stroke = {border.r, border.g, border.b, border.a}, stroke_width = 1, corner_radius = radius, corner_style = style.corner_style}
		if g.fill.a > 0 || g.stroke.a > 0 {
			clip := canvas_outer_rect(rect_draw) // anti-aliased contour (#300)
			previous: sdl.Rect
			had_clip := sdl.RenderClipEnabled(r)
			if had_clip {
				sdl.GetRenderClipRect(r, &previous)
				clip = intersect_sdl_rect(clip, previous)
			}
			if clip.w > 0 && clip.h > 0 {
				sdl.SetRenderClipRect(r, &clip)
				old_blend: sdl.BlendMode
				sdl.GetRenderDrawBlendMode(r, &old_blend)
				sdl.SetRenderDrawBlendMode(r, sdl.BLENDMODE_BLEND)
				s := frame_canvas_scale(h.frame, el.zoomed)
				draw_contour(r, rect_draw, g, false, s*scale_x, s*scale_y, clip)
				sdl.SetRenderDrawBlendMode(r, old_blend)
				text_box_pop_clip(r, previous, had_clip)
			}
		}
	} else {
		if fill.a > 0 {
			old_fb: sdl.BlendMode
			if btn_bb_prep.active && fill.a < 255 {
				sdl.GetRenderDrawBlendMode(r, &old_fb)
				sdl.SetRenderDrawBlendMode(r, sdl.BLENDMODE_BLEND)
			}
			sdl.SetRenderDrawColor(r, fill.r, fill.g, fill.b, fill.a)
			fill_rect_snapped(r, rect_draw)
			if btn_bb_prep.active && fill.a < 255 {
				sdl.SetRenderDrawBlendMode(r, old_fb)
			}
		}
		if border.a > 0 {
			sdl.SetRenderDrawColor(r, border.r, border.g, border.b, border.a)
			stroke_rect_snapped(r, rect_draw)
		}
	}

	if !styled && is_toggle && (toggle_state == .On || toggle_state == .Mixed) {
		bar_h := min(max(3 * text_scale, 2), max(rect_face.h - 4, 0))
		inner_w := max(rect_face.w - 4, 0)
		if bar_h > 0 && inner_w > 0 {
			bar_x := rect_face.x + 2
			bar_w := inner_w
			bar_col := ch.toggle[toggle_state].bar
			if toggle_state == .Mixed {
				bar_w = min(inner_w, max(inner_w * 0.5, 4))
				bar_x = rect_face.x + (rect_face.w - bar_w) * 0.5
			}
			if disabled {
				bar_col = text_col
			}
			bar_col = transition_scale_sdl_alpha(bar_col, opacity)
			bar_px := scale_frect({bar_x, rect_face.y + rect_face.h - 2 - bar_h, bar_w, bar_h}, scale_x, scale_y)
			sdl.SetRenderDrawColor(r, bar_col.r, bar_col.g, bar_col.b, bar_col.a)
			fill_rect_snapped(r, bar_px)
		}
	}

	lay := button_text_layout(h, el, {rect_face.x, rect_face.y, rect_face.w, rect_face.h}, text_scale, scale_y)
	if lay.is_trigger {
		dropdown_draw_chevron(h, lay.chevron, dropdown.expanded, text_col, scale_x, scale_y)
	}
	if is_picker {
		color_picker_draw_value(h, rect_face, picker, scale_x, scale_y, opacity)
	}
	if lay.has_icon && style.icon_image_id != 0 {
		// Use pre-opacity text colour as fallback tint and pass opacity ONLY
		// once to draw_image (avoiding opacity^2/opacity^3 darkening and
		// per-frame SVG tint cache churn during fades).
		base_col := dagda.Color{text_col_pre_opacity.r, text_col_pre_opacity.g, text_col_pre_opacity.b, text_col_pre_opacity.a}
		icon_col := base_col
		if inert {
			icon_col = style.icon_disabled_tint.? or_else base_col
		} else if is_hovered || is_pressed {
			icon_col = style.icon_hover_tint.? or_else (style.icon_tint.? or_else base_col)
		} else {
			icon_col = style.icon_tint.? or_else base_col
		}
		icon_px := scale_frect({lay.icon.x, lay.icon.y, lay.icon.width, lay.icon.height}, scale_x, scale_y)
		icon_g := Graphic{
			id         = el.info.id,
			image_id   = style.icon_image_id,
			image_fit  = .Fit,
			image_tint = icon_col,
		}
		draw_image(h, icon_g, icon_px, scale_x, scale_y, 0, opacity, frame_canvas_scale(h.frame, el.zoomed))
	}
	tx, ty, px := lay.text.x, lay.text.y, lay.px
	if len(el.text) == 0 {
		return
	}
	if lay.is_trigger {
		// The value stops at the chevron slot, where the audit measures it
		// as cut (#238), rather than painting under the chevron.
		room := sdl.FRect{rect_face.x, rect_face.y, max(lay.chevron.x - rect_face.x, 0), rect_face.h}
		clip := canvas_clip_rect(scale_frect(room, scale_x, scale_y))
		previous: sdl.Rect
		had_clip := sdl.RenderClipEnabled(r)
		if had_clip {
			sdl.GetRenderClipRect(r, &previous)
			clip = intersect_sdl_rect(clip, previous)
		}
		if clip.w > 0 && clip.h > 0 {
			sdl.SetRenderClipRect(r, &clip)
			font_draw_text(&h.font, r, el.text, tx, ty, px, text_col, scale_x, scale_y, device_baseline = true, weight = lay.weight)
		}
		text_box_pop_clip(r, previous, had_clip)
		return
	}
	font_draw_text(&h.font, r, el.text, tx, ty, px, text_col, scale_x, scale_y, device_baseline = true, weight = lay.weight)
}

@(private = "package")
to_sdl_color :: proc(c: dagda.Color) -> sdl.Color {
	return {c.r, c.g, c.b, c.a}
}

// Button_Text_Layout is where a button's text goes: one answer for painting
// (button_draw) and for the layout audit (--final-frame, dagda verify), so
// both measure the font, inset and chevron slot that are painted.
Button_Text_Layout :: struct {
	px:         f32,
	text:       dagda.Rect, // the text's box at its measured width
	is_trigger: bool,       // a dropdown or colour picker trigger
	chevron:    dagda.Rect, // its chevron slot at the trailing end
	has_icon:   bool,       // optional bundled or custom button icon (#442)
	icon:       dagda.Rect,
	weight:     dagda.Font_Weight, // Button_Style.weight (Regular when unset)
}

// button_text_layout lays out el's text in bounds (logical window points).
// A Button_Style applies to every button, dropdown and colour picker
// triggers included (#238): its font_size, and for a trigger its inset from
// the leading edge (default 10), else its align and inset. A colour
// picker's value bar sits under its text, which moves up 3 points.
@(private = "package")
button_text_layout :: proc(h: ^Host, el: dagda.Resolved_Element, bounds: dagda.Rect, text_scale: f32, scale_y: f32 = 1) -> (out: Button_Text_Layout) {
	style, has_style := host_button_style_of(h, el.info.id)
	// Only face fields lay the text out; disabled_* and icon_* fields do not
	// restyle the button face (#243, #442).
	styled := has_style && dagda.button_style_face_is_set(style)
	_, is_dropdown := dagda.dropdown_of(h.frame, el.info.id)
	_, is_picker := dagda.color_picker_of(h.frame, el.info.id)
	canvas_scale := frame_canvas_scale(h.frame, el.zoomed)
	px := max(18 * text_scale, 11)
	if styled {
		if size, ok := style.font_size.?; ok && size > 0 {
			px = max(size * canvas_scale, 1)
		}
	}
	if has_style { out.weight = style.weight.? or_else .Regular }
	tw := len(el.text) > 0 ? font_measure_width(&h.font, el.text, px, out.weight) : f32(0)
	tx := bounds.x + max((bounds.width - tw) * 0.5, 12)
	if has_style && style.icon_image_id != 0 && !is_dropdown && !is_picker {
		isz := (style.icon_size > 0 ? style.icon_size : f32(16)) * canvas_scale
		isz = min(isz, max(bounds.height - 6, 4))
		gap := len(el.text) > 0 ? f32(6) * canvas_scale : f32(0)
		total_w := isz + gap + tw
		inset := max(style.inset.? or_else 12, 0) * canvas_scale
		start_x: f32
		switch style.align.? or_else .Center {
		case .Left, .Justify: start_x = bounds.x + inset
		case .Right:  start_x = bounds.x + bounds.width - inset - total_w
		case .Center: start_x = bounds.x + (bounds.width - total_w) * 0.5
		}
		out.has_icon = true
		if style.icon_trailing && len(el.text) > 0 {
			out.icon = {x = start_x + tw + gap, y = bounds.y + (bounds.height - isz) * 0.5, width = isz, height = isz}
			tx = start_x
		} else {
			out.icon = {x = start_x, y = bounds.y + (bounds.height - isz) * 0.5, width = isz, height = isz}
			tx = start_x + isz + gap
		}
	} else if styled {
		inset := max(style.inset.? or_else 12, 0) * (dagda.button_style_is_set(style) ? canvas_scale : text_scale)
		switch style.align.? or_else .Center {
		case .Left, .Justify: tx = bounds.x + inset
		case .Right:  tx = bounds.x + bounds.width - inset - tw
		case .Center: tx = bounds.x + (bounds.width - tw) * 0.5
		}
	}
	if is_dropdown || is_picker {
		// The value reads from the leading edge; the chevron takes the end.
		out.is_trigger = true
		out.chevron = dropdown_chevron_zone(bounds)
		tx = bounds.x + 10
		if styled {
			if inset, ok := style.inset.?; ok {
				tx = bounds.x + max(inset, 0) * canvas_scale
			}
		}
	}
	text_box := bounds
	if is_picker {
		text_box.y -= 3
	}
	ty := optical_text_y(&h.font, text_box, px, scale_y = scale_y)
	out.px = px
	out.text = {x = tx, y = ty, width = tw, height = px}
	return
}
