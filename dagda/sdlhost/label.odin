package sdlhost

import "core:math"
import "dagda:dagda"
import sdl "vendor:sdl3"

LABEL_TEXT_COLOR :: sdl.Color{240, 244, 250, 255}

@(private = "package")
HOST_TABLE_LINEAR_THRESHOLD :: 32

// host_find_element looks up an element by ID in h.frame, switching from a
// linear scan to a lazily populated reusable hash map on large frames (> 32).
// Code that replaces or reorders h.frame.elements after the first lookup must
// clear h.frame_el_index_valid.
@(private = "package")
host_find_element :: proc(h: ^Host, id: dagda.Object_Id) -> (dagda.Resolved_Element, bool) {
	if len(h.frame.elements) <= HOST_TABLE_LINEAR_THRESHOLD {
		return dagda.find(h.frame, id)
	}
	if !h.frame_el_index_valid {
		clear(&h.frame_el_index)
		reserve(&h.frame_el_index, len(h.frame.elements))
		for el, idx in h.frame.elements {
			if el.info.id not_in h.frame_el_index {
				h.frame_el_index[el.info.id] = idx
			}
		}
		h.frame_el_index_valid = true
	}
	if idx, ok := h.frame_el_index[id]; ok && idx >= 0 && idx < len(h.frame.elements) {
		return h.frame.elements[idx], true
	}
	return {}, false
}

// host_graphic_index_of returns the first index in h.app.graphics matching id,
// switching from a linear scan to a lazily populated reusable hash map when
// len(h.app.graphics) > HOST_TABLE_LINEAR_THRESHOLD (#456).
@(private = "package")
host_graphic_index_of :: proc(h: ^Host, id: dagda.Object_Id) -> (int, bool) {
	if len(h.app.graphics) <= HOST_TABLE_LINEAR_THRESHOLD {
		for g, idx in h.app.graphics {
			if g.id == id {
				return idx, true
			}
		}
		return 0, false
	}
	if !h.graphics_index_valid {
		clear(&h.graphics_index)
		reserve(&h.graphics_index, len(h.app.graphics))
		for g, idx in h.app.graphics {
			if _, exists := h.graphics_index[g.id]; !exists {
				h.graphics_index[g.id] = idx
			}
		}
		h.graphics_index_valid = true
	}
	if idx, ok := h.graphics_index[id]; ok && idx >= 0 && idx < len(h.app.graphics) {
		return idx, true
	}
	return 0, false
}

// host_graphic_of_live returns the first Graphic in h.app.graphics matching id.
@(private = "package")
host_graphic_of_live :: proc(h: ^Host, id: dagda.Object_Id) -> (Graphic, bool) {
	if idx, ok := host_graphic_index_of(h, id); ok {
		return h.app.graphics[idx], true
	}
	return {}, false
}

// host_graphic_of returns the first Graphic in h.app.graphics matching id (#456),
// falling back to a snapshotted Graphic for an exiting element (#438).
@(private = "package")
host_graphic_of :: proc(h: ^Host, id: dagda.Object_Id) -> (Graphic, bool) {
	if g, ok := host_graphic_of_live(h, id); ok {
		return graphic_apply_state(h, g), true
	}
	if len(h.transitions.exiting_order) > 0 {
		if tr, ok := h.transitions.tracks[id]; ok && tr.exiting && tr.has_snap_graphic {
			return tr.snap_graphic, true
		}
	}
	return {}, false
}

@(private = "package")
host_label_style_of_live :: proc(h: ^Host, id: dagda.Object_Id) -> dagda.Label_Style {
	if len(h.label_style_index) > 0 {
		if idx, ok := h.label_style_index[id]; ok && idx >= 0 && idx < len(h.frame.label_styles) {
			return h.frame.label_styles[idx].style
		}
		return {}
	}
	return dagda.label_style_of(h.frame, id)
}

// host_label_style_of returns the resolved Label_Style for id in h.frame in
// O(1) when the host built its style index (> 32 entries), falling back to
// dagda.label_style_of for small tables (or exiting snapshot for #438).
@(private = "package")
host_label_style_of :: proc(h: ^Host, id: dagda.Object_Id) -> dagda.Label_Style {
	if len(h.transitions.exiting_order) > 0 {
		if tr, ok := h.transitions.tracks[id]; ok && tr.exiting && tr.has_snap_label_style {
			return tr.snap_label_style
		}
	}
	return host_label_style_of_live(h, id)
}

@(private = "package")
host_button_style_of_live :: proc(h: ^Host, id: dagda.Object_Id) -> (dagda.Button_Style, bool) {
	if len(h.button_style_index) > 0 {
		if idx, ok := h.button_style_index[id]; ok && idx >= 0 && idx < len(h.frame.button_styles) {
			return h.frame.button_styles[idx].style, true
		}
		return {}, false
	}
	return dagda.button_style_of(h.frame, id)
}

// host_button_style_of is host_label_style_of for h.frame.button_styles.
@(private = "package")
host_button_style_of :: proc(h: ^Host, id: dagda.Object_Id) -> (dagda.Button_Style, bool) {
	if st, ok := host_button_style_of_live(h, id); ok {
		return st, true
	}
	if len(h.transitions.exiting_order) > 0 {
		if tr, ok := h.transitions.tracks[id]; ok && tr.exiting && tr.has_snap_button_style {
			return tr.snap_button_style, true
		}
	}
	return {}, false
}

// host_resolve_label_styles rebuilds the frame's resolved label-style table
// from App.label_styles. It keeps entries whose ID is a read-only Label in
// this frame (not an editable target) and whose sanitized style still has an
// explicit field; the first entry wins for a repeated ID. Painting and the
// driver frame both read the result, so inspect reports what was painted.
@(private = "package")
host_resolve_label_styles :: proc(h: ^Host) {
	clear(&h.label_styles)
	clear(&h.label_style_index)
	h.frame.label_styles = nil
	if len(h.app.label_styles) == 0 {
		return
	}
	use_index := len(h.app.label_styles) > HOST_TABLE_LINEAR_THRESHOLD
	if use_index {
		reserve(&h.label_style_index, len(h.app.label_styles))
	}
	outer: for entry in h.app.label_styles {
		style := dagda.label_style_sanitize(entry.style)
		if !dagda.label_style_is_set(style) {
			continue
		}
		if use_index {
			if _, dup := h.label_style_index[entry.id]; dup {
				continue
			}
		} else {
			for seen in h.label_styles {
				if seen.id == entry.id {
					continue outer
				}
			}
		}
		el, found := host_find_element(h, entry.id)
		if !found || el.kind != .Label || text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, entry.id) {
			continue
		}
		// On allocation failure the label keeps host defaults (and inspect
		// says so), rather than painting a style inspect does not report.
		idx := len(h.label_styles)
		if n, err := append(&h.label_styles, dagda.Label_Style_Entry{id = entry.id, style = style}); err == nil && n == 1 {
			if use_index {
				h.label_style_index[entry.id] = idx
			}
		}
	}
	h.frame.label_styles = h.label_styles[:]
}

// host_resolve_button_styles rebuilds the frame's resolved button-style
// table from App.button_styles: the first entry with an explicit field for
// each .Button in this frame.
@(private = "package")
host_resolve_button_styles :: proc(h: ^Host) {
	clear(&h.button_styles)
	clear(&h.button_style_index)
	h.frame.button_styles = nil
	if len(h.app.button_styles) == 0 {
		return
	}
	use_index := len(h.app.button_styles) > HOST_TABLE_LINEAR_THRESHOLD
	if use_index {
		reserve(&h.button_style_index, len(h.app.button_styles))
	}
	outer: for entry in h.app.button_styles {
		if !dagda.button_style_is_set(entry.style) {
			continue
		}
		if use_index {
			if _, dup := h.button_style_index[entry.id]; dup {
				continue
			}
		} else {
			for seen in h.button_styles {
				if seen.id == entry.id {
					continue outer
				}
			}
		}
		el, found := host_find_element(h, entry.id)
		if !found || el.kind != .Button {
			continue
		}
		idx := len(h.button_styles)
		if n, err := append(&h.button_styles, entry); err == nil && n == 1 {
			if use_index {
				h.button_style_index[entry.id] = idx
			}
		}
	}
	h.frame.button_styles = h.button_styles[:]
}

// LABEL_INSET is the omitted Label_Style.inset in logical points, and
// LABEL_CENTER_MIN_X the left margin of single-line text with align omitted.
LABEL_INSET :: f32(16)
LABEL_CENTER_MIN_X :: f32(12)

// label_inset_x returns, in window pixels, the horizontal gap between a plain
// label's sides and its text: an explicit Label_Style.inset at the canvas
// scale (like an explicit font_size), or the legacy padding. label_draw, the
// text audit (and so verify) and measure_canvas_element all use this rule.
@(private = "package")
label_inset_x :: proc(frame: dagda.Frame, style: dagda.Label_Style, zoomed: bool) -> (pad_x: f32, explicit: bool) {
	if inset, ok := dagda.label_style_inset(style); ok {
		return inset * frame_canvas_scale(frame, zoomed), true
	}
	return max(LABEL_INSET * frame_text_scale(frame, zoomed), zoomed ? 4 : 10), false
}

// label_single_line_x returns where a plain single-line label's text of
// width tw starts in bounds, for the style's alignment and pad_x from
// label_inset_x.
@(private = "package")
label_single_line_x :: proc(bounds: dagda.Rect, tw: f32, style: dagda.Label_Style, pad_x: f32, explicit_inset: bool) -> f32 {
	align, explicit := style.align.?
	if !explicit {
		// Centered, but never closer than this to the left edge.
		return bounds.x + max((bounds.width - tw) * 0.5, explicit_inset ? pad_x : LABEL_CENTER_MIN_X)
	}
	switch align {
	case .Left, .Justify: return bounds.x + pad_x
	case .Center: return bounds.x + (bounds.width - tw) * 0.5
	case .Right:  return bounds.x + bounds.width - pad_x - tw
	}
	return bounds.x + pad_x
}

@(private = "package")
label_line_count :: proc(text: string) -> int {
	n := 1
	for i := 0; i < len(text); i += 1 {
		if text[i] == '\r' {
			if i + 1 < len(text) && text[i + 1] == '\n' {
				i += 1
			}
			n += 1
		} else if text[i] == '\n' {
			n += 1
		}
	}
	return n
}

// label_draw paints every read-only label. The zero (all omitted) style
// reproduces the legacy pixels exactly: box fill and border, the text color,
// a 24-point size scaled by the clamped canvas scale, single-line text
// centered with at least 12 points from the left edge and vertically centered
// without an interior clip, and multiline text left/top aligned on the shared
// multiline field geometry, clipped to the interior. Explicit fields apply
// independently:
//   align .Center   centered exactly in the box (it may overflow both sides)
//   align .Left     the label inset from the left edge; .Right the same inset
//                   at the right edge (an overflowing line extends to the left)
//   inset           that horizontal inset (label_inset_x); omitted, the
//                   legacy padding, whether or not the box paints
//   valign .Top     the field's top padding; .Middle centers the text block;
//                   .Bottom the same padding from the bottom edge (#323)
// A label with any explicit field is clipped to its interior on both
// single-line and multiline paths, so overflow never paints outside its box.
// The canvas clip set by host_draw and the output scale always apply.
// label_bottom_line_y is the top of a single bottom-aligned line (#323): its
// line box (1.35 em, as on the multiline and rich-text paths) ends at the
// same padding from the bottom edge that .Top keeps from the top.
@(private = "package")
label_bottom_line_y :: proc(bounds: dagda.Rect, px, pad_y: f32) -> f32 {
	line_h := math.ceil(px * 1.35)
	pad := min(pad_y, max((bounds.height - line_h) * 0.5, 0))
	return bounds.y + bounds.height - pad - line_h
}

@(private = "package")
label_draw :: proc(h: ^Host, bounds: dagda.Rect, text: string, raw_style: dagda.Label_Style, scale_x, scale_y: f32, id: dagda.Object_Id = 0, has_id := false, opacity: f32 = 1, skip_gradient := false) {
	if opacity <= 0 {
		return
	}
	text := text
	mask_buf: [192]u8
	mask_owned := false
	if has_id && dagda.is_masked_hidden(h.frame, id) {
		text, mask_owned = masked_display_buf(text, mask_buf[:])
	}
	defer if mask_owned { delete(text) }
	r := h.renderer
	style := has_id ? transition_label_style_of(h, id, raw_style, opacity) : raw_style
	styled := dagda.label_style_is_set(style)
	rect_px := scale_frect({x = bounds.x, y = bounds.y, w = bounds.width, h = bounds.height}, scale_x, scale_y)
	pal := host_palette(h)
	grad, has_grad := dagda.gradient_of(h.frame, id)
	has_label_grad := has_id && has_grad
	if has_label_grad && !skip_gradient {
		bg_clip := canvas_clip_rect(rect_px)
		prev_clip: sdl.Rect
		if sdl.RenderClipEnabled(r) {
			sdl.GetRenderClipRect(r, &prev_clip)
			bg_clip = intersect_sdl_rect(bg_clip, prev_clip)
		}
		if bg_clip.w > 0 && bg_clip.h > 0 {
			el_proxy := dagda.Resolved_Element{info = {id = id}, kind = .Label}
			_ = draw_gradient_fill(h, el_proxy, rect_px, grad, 0, nil, scale_x, scale_y, 0, opacity, bg_clip)
		}
	}
	if (style.box.? or_else .Box) == .Box {
		old_blend: sdl.BlendMode
		if opacity < 1 {
			sdl.GetRenderDrawBlendMode(r, &old_blend)
			sdl.SetRenderDrawBlendMode(r, sdl.BLENDMODE_BLEND)
		}
		if !has_label_grad {
			box_fill := transition_scale_sdl_alpha(to_sdl_color(pal.label_fill.? or_else dagda.Color{31, 36, 47, 255}), opacity)
			sdl.SetRenderDrawColor(r, box_fill.r, box_fill.g, box_fill.b, box_fill.a)
			fill_rect_snapped(r, rect_px)
		}
		box_border := transition_scale_sdl_alpha(to_sdl_color(pal.label_border.? or_else dagda.Color{56, 65, 84, 255}), opacity)
		sdl.SetRenderDrawColor(r, box_border.r, box_border.g, box_border.b, box_border.a)
		stroke_rect_snapped(r, rect_px)
		if opacity < 1 {
			sdl.SetRenderDrawBlendMode(r, old_blend)
		}
	}

	color := LABEL_TEXT_COLOR
	if c, ok := pal.label_text.?; ok {
		color = {c.r, c.g, c.b, c.a}
	}
	if c, ok := style.color.?; ok {
		color = {c.r, c.g, c.b, c.a}
	}
	zoomed := has_id && frame_element_zoomed(h.frame, id)
	if has_id {
		rich, has_rich := host_styled_text_of(h, id)
		is_selectable := dagda.text_selectable(h.frame, id)
		if has_rich || is_selectable {
			// Like the plain path: a borderless label clips at its bounds.
			prev_clip, prev_clip_enabled := text_box_push_interior_clip(r, bounds, scale_x, scale_y, (style.box.? or_else .Box) == .None ? 0 : TEXT_BOX_CLIP_INSET)
			defer text_box_pop_clip(r, prev_clip, prev_clip_enabled)
			sel_s, sel_e := 0, 0
			has_sel := false
			if is_selectable {
				sel_s, sel_e, has_sel = label_sel_range_for(h, id)
			}
			el_proxy := dagda.Resolved_Element{
				info   = {id = id},
				kind   = .Label,
				text   = text,
				bounds = bounds,
				zoomed = zoomed,
			}
			pre_rich: Maybe(dagda.Styled_Text_Entry) = has_rich ? rich : nil
			layout := label_build_styled_layout(
				&h.font, h.frame, el_proxy, style, color,
				sel_start = sel_s, sel_end = sel_e,
				has_hovered_link = h.inline_text.has_hovered,
				hovered_action_id = h.inline_text.hovered_action_id,
				el_links = host_element_text_links(h, id),
				el_images = host_element_inline_images(h, id),
				pre_rich = pre_rich, scale_y = scale_y,
			)
			defer styled_text_layout_destroy(&layout)
			palette := editing_field_palette(host_editing_colors(h), color, to_sdl_color(pal.label_fill.? or_else dagda.Color{31, 36, 47, 255}), {})
			if has_sel {
				palette.field_override = true
			}
			styled_text_layout_draw(&layout, h, bounds, palette, false, 0, 0, scale_x, scale_y, draw_selection = has_sel)
			return
		}
	}
	when FRAME_PROBE { if probe.active != .None { probe.plain_labels += 1 } }
	text_scale := frame_text_scale(h.frame, zoomed)
	min_px: f32 = zoomed ? 6 : 12
	px := max(24 * text_scale, min_px)
	if size, ok := dagda.label_style_font_size(style); ok {
		px = size * frame_canvas_scale(h.frame, zoomed)
	}
	if !(px > 0) {
		return
	}
	pad_x, explicit_inset := label_inset_x(h.frame, style, zoomed)
	pad_y := max(12 * text_scale, zoomed ? 3 : 8)

	if !label_is_multiline(text) {
		// The interior clip lives for this whole draw scope (a defer inside
		// the if would pop it before the text is painted).
		prev_clip: sdl.Rect
		prev_clip_enabled := false
		// A borderless label clips at its own edges: there is no border to
		// keep the text inside of.
		clip_inset: f32 = (style.box.? or_else .Box) == .None ? 0 : TEXT_BOX_CLIP_INSET
		if styled {
			prev_clip, prev_clip_enabled = text_box_push_interior_clip(r, bounds, scale_x, scale_y, clip_inset)
		}
		defer if styled {
			text_box_pop_clip(r, prev_clip, prev_clip_enabled)
		}
		weight := style.weight.? or_else .Regular
		tw := font_measure_width(&h.font, text, px, weight)
		tx := label_single_line_x(bounds, tw, style, pad_x, explicit_inset)
		ty: f32
		valign := style.valign.? or_else .Middle
		switch valign {
		case .Top:    ty = bounds.y + min(pad_y, max((bounds.height - px) * 0.5, 0))
		case .Middle: ty = optical_text_y(&h.font, bounds, px, scale_y = scale_y)
		case .Bottom: ty = label_bottom_line_y(bounds, px, pad_y)
		}
		_ = font_draw_text(&h.font, r, text, tx, ty, px, color, scale_x, scale_y, device_baseline = valign == .Middle, weight = weight)
		return
	}

	// The geometry of text_edit_multiline_layout, at the chosen size.
	vis := (zoomed && h.frame.has_zoom) ? bounds : text_edit_visible_rect(h.frame, bounds, zoomed)
	line_h := math.ceil(px * 1.35)
	pad := min(pad_x, max((vis.width - TEXT_EDIT_CARET_WIDTH) * 0.5, 0))
	pad_top := min(pad_y, max((vis.height - line_h) * 0.5, 0))
	first_line_y: f32
	switch style.valign.? or_else .Top {
	case .Top:
		first_line_y = vis.y + pad_top
	case .Middle:
		block_h := f32(label_line_count(text) - 1) * line_h + px
		first_line_y = bounds.y + (bounds.height - block_h) * 0.5
	case .Bottom:
		first_line_y = vis.y + vis.height - pad_top - f32(label_line_count(text)) * line_h
	}
	align := style.align.? or_else .Left
	weight := style.weight.? or_else .Regular

	prev_clip, prev_clip_enabled := text_box_push_interior_clip(r, bounds, scale_x, scale_y, (style.box.? or_else .Box) == .None ? 0 : TEXT_BOX_CLIP_INSET)
	defer text_box_pop_clip(r, prev_clip, prev_clip_enabled)

	bottom := bounds.y + bounds.height
	line_index := 0
	start := 0
	for i := 0; i <= len(text); i += 1 {
		at_end := i == len(text)
		if !at_end && text[i] != '\n' && text[i] != '\r' {
			continue
		}
		y := first_line_y + f32(line_index) * line_h
		if y >= bottom {
			break
		}
		if line := text[start:i]; len(line) > 0 {
			tx: f32
			switch align {
			case .Left, .Justify: tx = vis.x + pad
			case .Center: tx = vis.x + (vis.width - font_measure_width(&h.font, line, px, weight)) * 0.5
			case .Right:  tx = vis.x + vis.width - pad - font_measure_width(&h.font, line, px, weight)
			}
			_ = font_draw_text(&h.font, r, line, tx, y, px, color, scale_x, scale_y, weight = weight)
		}
		if at_end {
			break
		}
		if text[i] == '\r' && i + 1 < len(text) && text[i + 1] == '\n' {
			i += 1
		}
		line_index += 1
		start = i + 1
	}
}
