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
	// A disabled button (#243) shows neither hover nor press.
	disabled := el.disabled
	is_pressed := !disabled && ((h.has_pressed && h.pressed_id == el.info.id) ||
	              (h.focus.has_space_pending && h.focus.space_pending_id == el.info.id))
	is_hovered := !disabled && h.has_hovered && h.hovered_id == el.info.id

	fill, border, text_col: sdl.Color
	toggle_state, is_toggle := dagda.toggle_state_of(h.frame, el.info.id)
	dropdown, is_dropdown := dagda.dropdown_of(h.frame, el.info.id)
	picker, is_picker := dagda.color_picker_of(h.frame, el.info.id)
	if is_picker && !is_dropdown {
		// A colour picker control draws like a list dropdown.
		is_dropdown = true
		dropdown = {id = picker.id, kind = .List, disabled = picker.disabled, expanded = picker.expanded}
	}
	if is_dropdown && (dropdown.disabled || disabled) {
		fill = {40, 44, 54, 255}
		border = {70, 78, 94, 255}
		text_col = DROPDOWN_DISABLED_TEXT
	} else if is_dropdown {
		fill = is_hovered || dropdown.expanded ? sdl.Color{52, 60, 78, 255} : sdl.Color{42, 49, 64, 255}
		border = dropdown.expanded ? sdl.Color{118, 176, 255, 255} : sdl.Color{86, 98, 122, 255}
		text_col = {236, 240, 248, 255}
	} else if disabled {
		// Ordinary and toggle buttons alike; a toggle keeps its state bar.
		pal := host_palette(h)
		fill = to_sdl_color(pal.button_disabled_fill.? or_else dagda.Color{40, 44, 54, 255})
		border = to_sdl_color(pal.button_disabled_border.? or_else dagda.Color{70, 78, 94, 255})
		text_col = to_sdl_color(pal.button_disabled_text.? or_else dagda.Color{120, 128, 146, 255})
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
		switch toggle_state {
		case .Off:
			if is_pressed {
				fill = {34, 40, 54, 255}
			} else if is_hovered {
				fill = {52, 60, 78, 255}
			} else {
				fill = {42, 49, 64, 255}
			}
			border = {86, 98, 122, 255}
			text_col = {224, 230, 240, 255}
		case .On:
			if is_pressed {
				fill = {30, 96, 138, 255}
			} else if is_hovered {
				fill = {48, 134, 186, 255}
			} else {
				fill = {38, 118, 168, 255}
			}
			border = {126, 212, 255, 255}
			text_col = {248, 252, 255, 255}
		case .Mixed:
			if is_pressed {
				fill = {64, 54, 98, 255}
			} else if is_hovered {
				fill = {92, 78, 136, 255}
			} else {
				fill = {78, 66, 118, 255}
			}
			border = {196, 170, 255, 255}
			text_col = {246, 242, 255, 255}
		}
	}

	style, has_style := dagda.button_style_of(h.frame, el.info.id)
	has_style = has_style && !is_dropdown
	// styled: the style shapes the face (fill, radius, font, alignment). A
	// style with only disabled_* colours leaves the face as an unstyled one.
	styled := has_style && dagda.button_style_face_is_set(style)
	if has_style && disabled {
		pal := host_palette(h)
		f := style.disabled_fill.? or_else (style.fill.? or_else (pal.button_disabled_fill.? or_else dagda.Color{40, 44, 54, 255}))
		b := style.disabled_border.? or_else (style.border.? or_else (pal.button_disabled_border.? or_else dagda.Color{70, 78, 94, 255}))
		t := style.disabled_text.? or_else (pal.button_disabled_text.? or_else dagda.Color{120, 128, 146, 255})
		fill, border, text_col = to_sdl_color(f), to_sdl_color(b), to_sdl_color(t)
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


	rect_draw := rect_px
	if styled {
		radius := max(style.corner_radius.? or_else 0, 0)
		g := Graphic{fill = {fill.r, fill.g, fill.b, fill.a}, stroke = {border.r, border.g, border.b, border.a}, stroke_width = 1, corner_radius = radius}
		if g.fill.a > 0 || g.stroke.a > 0 {
			clip := canvas_clip_rect(rect_draw)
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
		sdl.SetRenderDrawColor(r, fill.r, fill.g, fill.b, fill.a)
		sdl.RenderFillRect(r, &rect_draw)
		sdl.SetRenderDrawColor(r, border.r, border.g, border.b, border.a)
		sdl.RenderRect(r, &rect_draw)
	}

	if !styled && is_toggle && (toggle_state == .On || toggle_state == .Mixed) {
		bar_h := min(max(3 * text_scale, 2), max(rect.h - 4, 0))
		inner_w := max(rect.w - 4, 0)
		if bar_h > 0 && inner_w > 0 {
			bar_x := rect.x + 2
			bar_w := inner_w
			bar_col := sdl.Color{146, 224, 255, 255}
			if toggle_state == .Mixed {
				bar_w = min(inner_w, max(inner_w * 0.5, 4))
				bar_x = rect.x + (rect.w - bar_w) * 0.5
				bar_col = {222, 200, 255, 255}
			}
			if disabled {
				bar_col = text_col
			}
			bar_col = transition_scale_sdl_alpha(bar_col, opacity)
			bar_px := scale_frect({bar_x, rect.y + rect.h - 2 - bar_h, bar_w, bar_h}, scale_x, scale_y)
			sdl.SetRenderDrawColor(r, bar_col.r, bar_col.g, bar_col.b, bar_col.a)
			sdl.RenderFillRect(r, &bar_px)
		}
	}

	px := max(18 * text_scale, 11)
	if styled {
		if size, ok := style.font_size.?; ok && size > 0 {
			px = max(size * frame_canvas_scale(h.frame, el.zoomed), 1)
		}
	}
	tw := font_measure_width(&h.font, el.text, px)
	tx := rect.x + max((rect.w - tw) * 0.5, 12)
	if styled {
		inset := max(style.inset.? or_else 12, 0) * (dagda.button_style_is_set(style) ? frame_canvas_scale(h.frame, el.zoomed) : text_scale)
		switch style.align.? or_else .Center {
		case .Left:   tx = rect.x + inset
		case .Right:  tx = rect.x + rect.w - inset - tw
		case .Center: tx = rect.x + (rect.w - tw) * 0.5
		}
	}
	if is_dropdown {
		// The value reads from the leading edge; the chevron takes the end.
		zone := dropdown_chevron_zone({rect.x, rect.y, rect.w, rect.h})
		dropdown_draw_chevron(h, zone, dropdown.expanded, text_col, scale_x, scale_y)
		tx = rect.x + 10
	}
	ty := rect.y + (rect.h - px) * 0.5
	if is_picker {
		color_picker_draw_value(h, rect, picker, scale_x, scale_y, opacity)
		ty -= 3
	}
	font_draw_text(&h.font, r, el.text, tx, ty, px, text_col, scale_x, scale_y)
}

@(private = "package")
to_sdl_color :: proc(c: dagda.Color) -> sdl.Color {
	return {c.r, c.g, c.b, c.a}
}
