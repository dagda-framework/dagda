package sdlhost

import "core:math"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Text measurement and layout helpers for Canvas elements hosted by sdlhost.
//
// Measurements are computed in logical canvas points (matching label_draw and
// button_draw at 1x canvas scale), so layout results are identical across 1x
// and HiDPI (e.g. 2x) display scales and map cleanly through resolve_canvas.

@(private = "package")
Layout_Measure_Ctx :: struct {
	font:         ^Font,
	label_styles: []dagda.Label_Style_Entry,
	host:         ^Host,
}

@(private = "file")
label_style_from_slice :: proc(styles: []dagda.Label_Style_Entry, id: dagda.Object_Id) -> dagda.Label_Style {
	for entry in styles {
		if entry.id == id {
			style := dagda.label_style_sanitize(entry.style)
			if dagda.label_style_is_set(style) {
				return style
			}
		}
	}
	return {}
}

@(private = "file")
measure_canvas_element_for_host :: proc(h: ^Host, el: dagda.Canvas_Element, max_width: f32) -> dagda.Size {
	if h == nil || !h.font.loaded {
		return {
			width  = max(el.bounds.width, 0),
			height = max(el.bounds.height, 0),
		}
	}
	if el.kind == .Label {
		id := el.info.id
		styled: dagda.Styled_Text_Entry
		has_rich := false
		for entry in h.app.styled_texts {
			if entry.id == id {
				styled = entry
				has_rich = true
				break
			}
		}
		wraps := false
		for wid in h.app.wrap_text_targets {
			if wid == id {
				wraps = true
				has_rich = true
				break
			}
		}
		if !has_rich {
			for ind in h.app.paragraph_indents {
				if ind.id == id && dagda.paragraph_indent_valid(ind) {
					has_rich = true
					break
				}
			}
		}
		if !has_rich {
			for ps in h.app.paragraph_spacings {
				if ps.id == id && dagda.paragraph_spacing_valid(ps) {
					has_rich = true
					break
				}
			}
		}
		if !has_rich {
			for tab in h.app.paragraph_tab_stops {
				if tab.id == id && dagda.tab_stop_valid(tab) {
					has_rich = true
					break
				}
			}
		}
		fam := ""
		for tf in h.app.text_families {
			if tf.id == id {
				trimmed := dagda.text_family_trim(tf.family)
				if len(trimmed) > 0 {
					fam = trimmed
					has_rich = true
				}
				break
			}
		}
		if has_rich {
			h.font.registered = h.app.font_families
			editable := text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, id)
			px: f32 = 24
			weight := dagda.Font_Weight.Regular
			if editable {
				if fs, ok := dagda.field_style_lookup(h.app.field_styles, id); ok {
					if size, ok_sz := dagda.field_style_font_size(fs); ok_sz {
						px = size
					}
				}
			} else {
				style := label_style_from_slice(h.app.label_styles, id)
				if size, ok := dagda.label_style_font_size(style); ok {
					px = size
				}
				weight = style.weight.? or_else .Regular
			}
			styled.id = id
			pad_x := LABEL_INSET
			pad_y: f32 = 12
			avail_w := (wraps && max_width > 0) ? max(max_width - 2 * pad_x, 1) : f32(0)
			if m, ok := measure_styled_text_with_font(&h.font, el.text, px, styled, h.app.paragraph_indents, avail_w, fam, h.app.paragraph_tab_stops, weight, h.app.paragraph_spacings); ok {
				return {
					width  = math.ceil(m.size.width) + 2 * pad_x,
					height = math.ceil(m.size.height) + 2 * pad_y,
				}
			}
		} else if len(h.app.field_styles) > 0 && text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, id) {
			if fs, ok := dagda.field_style_lookup(h.app.field_styles, id); ok {
				if px, ok_sz := dagda.field_style_font_size(fs); ok_sz {
					pad_x := LABEL_INSET
					pad_y: f32 = 12
					if m, ok_m := measure_text_metrics_with_font(&h.font, el.text, px); ok_m {
						block_h := m.line_count <= 1 ? px : f32(m.line_count - 1) * math.ceil(px * 1.35) + px
						return {
							width  = math.ceil(m.size.width) + 2 * pad_x,
							height = math.ceil(block_h) + 2 * pad_y,
						}
					}
				}
			}
		}
	}
	if el.kind == .Button {
		// The weight button_draw paints with (Button_Style.weight).
		for entry in h.app.button_styles {
			if entry.id == el.info.id && dagda.button_style_is_set(entry.style) {
				return measure_button_with_font(&h.font, el.text, entry.style.weight.? or_else .Regular)
			}
		}
	}
	return measure_canvas_element_with_font(&h.font, el, h.app.label_styles, max_width)
}

// measure_button_with_font is a Button's intrinsic size: its text at weight
// plus the default box padding.
@(private = "file")
measure_button_with_font :: proc(font: ^Font, text: string, weight: dagda.Font_Weight) -> dagda.Size {
	px: f32 = 18
	pad_x: f32 = 16
	pad_y: f32 = 11
	tw := font_measure_width(font, text, px, weight)
	return {
		width  = math.ceil(tw) + 2 * pad_x,
		height = math.ceil(px) + 2 * pad_y,
	}
}

// measure_canvas_element_with_font computes the intrinsic logical size of a
// Canvas_Element using the host's loaded font and optional label_styles table.
// Labels and Buttons are sized to fit their measured text plus default box
// padding; a label's horizontal padding is its Label_Style.inset when set (the
// same inset label_draw and verify use), so inset = 0 measures the text alone.
// Other element kinds return their existing non-negative bounds size.
measure_canvas_element_with_font :: proc(
	font: ^Font,
	el: dagda.Canvas_Element,
	label_styles: []dagda.Label_Style_Entry = nil,
	max_width: f32 = 0,
) -> dagda.Size {
	_ = max_width
	if font == nil || !font.loaded {
		return {
			width  = max(el.bounds.width, 0),
			height = max(el.bounds.height, 0),
		}
	}

	switch el.kind {
	case .Label:
		style := label_style_from_slice(label_styles, el.info.id)
		px: f32 = 24
		if size, ok := dagda.label_style_font_size(style); ok {
			px = size
		}
		pad_x := LABEL_INSET
		if inset, ok := dagda.label_style_inset(style); ok {
			pad_x = inset
		}
		pad_y: f32 = 12
		m, ok := measure_text_metrics_with_font(font, el.text, px, weight = style.weight.? or_else .Regular)
		if !ok {
			return {
				width  = max(el.bounds.width, 0),
				height = max(el.bounds.height, 0),
			}
		}
		block_h := m.line_count <= 1 ? px : f32(m.line_count - 1) * math.ceil(px * 1.35) + px
		return {
			width  = math.ceil(m.size.width) + 2 * pad_x,
			height = math.ceil(block_h) + 2 * pad_y,
		}

	case .Button:
		return measure_button_with_font(font, el.text, .Regular)

	case .Frame, .Handle, .Rectangle, .Ellipse, .Line, .Image, .Path, .Custom:
		return {
			width  = max(el.bounds.width, 0),
			height = max(el.bounds.height, 0),
		}
	}
	return {}
}

@(private = "package")
host_layout_measure_proc :: proc(user_data: rawptr, el: dagda.Canvas_Element, max_width: f32) -> dagda.Size {
	ctx := (^Layout_Measure_Ctx)(user_data)
	if ctx == nil {
		return {}
	}
	if ctx.host != nil {
		return measure_canvas_element_for_host(ctx.host, el, max_width)
	}
	return measure_canvas_element_with_font(ctx.font, el, ctx.label_styles, max_width)
}

// layout_canvas_with_font computes row/column layout bounds for canvas using
// font (and optional label_styles) to measure .Auto text elements.
layout_canvas_with_font :: proc(
	canvas: ^dagda.Canvas,
	root: dagda.Layout_Node,
	font: ^Font,
	label_styles: []dagda.Label_Style_Entry = nil,
	allocator := context.allocator,
) -> bool {
	if font == nil || !font.loaded {
		return dagda.layout_compute(canvas, root, nil, nil, allocator)
	}
	ctx := Layout_Measure_Ctx{
		font         = font,
		label_styles = label_styles,
	}
	return dagda.layout_compute(canvas, root, host_layout_measure_proc, &ctx, allocator)
}

// measure_canvas_element measures el using the active host window's font and
// label_styles (plus styled_texts, wrap_text_targets, paragraph_indents,
// paragraph_tab_stops, and text_families when set) while executing inside an
// App.canvas or App.view builder. Outside a builder it returns ok = false.
measure_canvas_element :: proc(el: dagda.Canvas_Element, max_width: f32 = 0) -> (size: dagda.Size, ok: bool) {
	if !dispatch_in_builder || dispatch_host == nil {
		return {}, false
	}
	return measure_canvas_element_for_host(dispatch_host, el, max_width), true
}

// layout_canvas computes row/column layout bounds for canvas before resolution.
// When called inside an App.canvas builder, it automatically uses the host
// window's loaded font and App text tables to measure .Auto text elements.
layout_canvas :: proc(canvas: ^dagda.Canvas, root: dagda.Layout_Node, allocator := context.allocator) -> bool {
	if dispatch_in_builder && dispatch_host != nil {
		t0 := sdl.GetTicksNS()
		ok: bool
		if dispatch_host.font.loaded {
			ctx := Layout_Measure_Ctx{
				font         = &dispatch_host.font,
				label_styles = dispatch_host.app.label_styles,
				host         = dispatch_host,
			}
			ok = dagda.layout_compute(canvas, root, host_layout_measure_proc, &ctx, allocator)
		} else {
			ok = dagda.layout_compute(canvas, root, nil, nil, allocator)
		}
		perf_add_layout_ns(dispatch_host, sdl.GetTicksNS() - t0)
		return ok
	}
	return dagda.layout_compute(canvas, root, nil, nil, allocator)
}
