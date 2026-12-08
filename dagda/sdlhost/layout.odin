package sdlhost

import "core:math"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Text measurement and layout helpers for Canvas elements hosted by sdlhost.
//
// Measurements are computed in logical canvas points (matching label_draw and
// button_draw at 1x canvas scale), so layout results are identical across 1x
// and HiDPI (e.g. 2x) display scales and map cleanly through resolve_canvas.

@(private = "file")
Layout_Measure_Ctx :: struct {
	font:         ^Font,
	label_styles: []dagda.Label_Style_Entry,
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
		if !label_is_multiline(el.text) {
			tw := font_measure_width(font, el.text, px)
			return {
				width  = math.ceil(tw) + 2 * pad_x,
				height = math.ceil(px) + 2 * pad_y,
			}
		}
		line_h := math.ceil(px * 1.35)
		max_line_w: f32 = 0
		line_count := 0
		start := 0
		for i := 0; i <= len(el.text); i += 1 {
			at_end := i == len(el.text)
			if !at_end && el.text[i] != '\n' && el.text[i] != '\r' {
				continue
			}
			line := el.text[start:i]
			if len(line) > 0 {
				w := font_measure_width(font, line, px)
				if w > max_line_w {
					max_line_w = w
				}
			}
			line_count += 1
			if at_end {
				break
			}
			if el.text[i] == '\r' && i + 1 < len(el.text) && el.text[i + 1] == '\n' {
				i += 1
			}
			start = i + 1
		}
		if line_count < 1 {
			line_count = 1
		}
		block_h := f32(line_count - 1) * line_h + px
		return {
			width  = math.ceil(max_line_w) + 2 * pad_x,
			height = math.ceil(block_h) + 2 * pad_y,
		}

	case .Button:
		px: f32 = 18
		pad_x: f32 = 16
		pad_y: f32 = 11
		tw := font_measure_width(font, el.text, px)
		return {
			width  = math.ceil(tw) + 2 * pad_x,
			height = math.ceil(px) + 2 * pad_y,
		}

	case .Frame, .Handle, .Rectangle, .Ellipse, .Line, .Image, .Path:
		return {
			width  = max(el.bounds.width, 0),
			height = max(el.bounds.height, 0),
		}
	}
	return {}
}

@(private = "file")
host_layout_measure_proc :: proc(user_data: rawptr, el: dagda.Canvas_Element, max_width: f32) -> dagda.Size {
	ctx := (^Layout_Measure_Ctx)(user_data)
	if ctx == nil {
		return {}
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
// label_styles while executing inside an App.canvas or App.view builder.
// Outside a builder it returns ok = false.
measure_canvas_element :: proc(el: dagda.Canvas_Element, max_width: f32 = 0) -> (size: dagda.Size, ok: bool) {
	if !dispatch_in_builder || dispatch_host == nil {
		return {}, false
	}
	return measure_canvas_element_with_font(&dispatch_host.font, el, dispatch_host.app.label_styles, max_width), true
}

// layout_canvas computes row/column layout bounds for canvas before resolution.
// When called inside an App.canvas builder, it automatically uses the host
// window's loaded font and App.label_styles to measure .Auto text elements.
layout_canvas :: proc(canvas: ^dagda.Canvas, root: dagda.Layout_Node, allocator := context.allocator) -> bool {
	if dispatch_in_builder && dispatch_host != nil {
		t0 := sdl.GetTicksNS()
		ok := layout_canvas_with_font(canvas, root, &dispatch_host.font, dispatch_host.app.label_styles, allocator)
		perf_add_layout_ns(dispatch_host, sdl.GetTicksNS() - t0)
		return ok
	}
	return dagda.layout_compute(canvas, root, nil, nil, allocator)
}
