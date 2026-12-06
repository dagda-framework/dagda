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
	is_pressed := (h.has_pressed && h.pressed_id == el.info.id) ||
	              (h.focus.has_space_pending && h.focus.space_pending_id == el.info.id)
	is_hovered := h.has_hovered && h.hovered_id == el.info.id

	fill, border, text_col: sdl.Color
	toggle_state, is_toggle := dagda.toggle_state_of(h.frame, el.info.id)
	dropdown, is_dropdown := dagda.dropdown_of(h.frame, el.info.id)
	picker, is_picker := dagda.color_picker_of(h.frame, el.info.id)
	if is_picker && !is_dropdown {
		// A colour picker control draws like a list dropdown.
		is_dropdown = true
		dropdown = {id = picker.id, kind = .List, disabled = picker.disabled, expanded = picker.expanded}
	}
	if is_dropdown && dropdown.disabled {
		fill = {40, 44, 54, 255}
		border = {70, 78, 94, 255}
		text_col = DROPDOWN_DISABLED_TEXT
	} else if is_dropdown {
		fill = is_hovered || dropdown.expanded ? sdl.Color{52, 60, 78, 255} : sdl.Color{42, 49, 64, 255}
		border = dropdown.expanded ? sdl.Color{118, 176, 255, 255} : sdl.Color{86, 98, 122, 255}
		text_col = {236, 240, 248, 255}
	} else if !is_toggle {
		if is_pressed {
			fill = {46, 98, 178, 255}
		} else if is_hovered {
			fill = {64, 124, 214, 255}
		} else {
			fill = {52, 108, 194, 255}
		}
		border = {118, 176, 255, 255}
		text_col = {248, 250, 255, 255}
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
	sdl.SetRenderDrawColor(r, fill.r, fill.g, fill.b, fill.a)
	sdl.RenderFillRect(r, &rect_draw)
	sdl.SetRenderDrawColor(r, border.r, border.g, border.b, border.a)
	sdl.RenderRect(r, &rect_draw)

	if is_toggle && (toggle_state == .On || toggle_state == .Mixed) {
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
			bar_col = transition_scale_sdl_alpha(bar_col, opacity)
			bar_px := scale_frect({bar_x, rect.y + rect.h - 2 - bar_h, bar_w, bar_h}, scale_x, scale_y)
			sdl.SetRenderDrawColor(r, bar_col.r, bar_col.g, bar_col.b, bar_col.a)
			sdl.RenderFillRect(r, &bar_px)
		}
	}

	px := max(18 * text_scale, 11)
	tw := font_measure_width(&h.font, el.text, px)
	tx := rect.x + max((rect.w - tw) * 0.5, 12)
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
