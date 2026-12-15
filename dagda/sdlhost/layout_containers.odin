package sdlhost

import "dagda:dagda"
import sdl "vendor:sdl3"

// Host-integrated layout measurement and sub-rect placement helpers (#338).
//
// Builds on the shared text measurement engine (dagda/sdlhost/text_measure.odin)
// and core layout containers (dagda/layout_containers.odin) so apps can measure
// variable-height container trees (such as scrollable message columns) and
// place them in content coordinates or sub-regions of a canvas.

// layout_measure_canvas_with_font measures the intrinsic size of root at
// avail_width (0 = unconstrained) using font and optional label_styles without
// mutating canvas.elements.
layout_measure_canvas_with_font :: proc(
	canvas: dagda.Canvas,
	root: dagda.Layout_Node,
	font: ^Font,
	avail_width: f32 = 0,
	label_styles: []dagda.Label_Style_Entry = nil,
	allocator := context.allocator,
) -> (size: dagda.Size, ok: bool) {
	if font == nil || !font.loaded {
		return dagda.layout_measure(canvas, root, avail_width, nil, nil, allocator)
	}
	ctx := Layout_Measure_Ctx{
		font         = font,
		label_styles = label_styles,
	}
	return dagda.layout_measure(canvas, root, avail_width, host_layout_measure_proc, &ctx, allocator)
}

// layout_measure_canvas measures the intrinsic size of root at avail_width
// (0 = unconstrained) without mutating canvas.elements. Inside an App.canvas
// builder it automatically uses the host window's loaded font and App text
// tables (label_styles, wrap_text_targets, styled_texts, paragraph_indents,
// paragraph_tab_stops, text_families).
layout_measure_canvas :: proc(
	canvas: dagda.Canvas,
	root: dagda.Layout_Node,
	avail_width: f32 = 0,
	allocator := context.allocator,
) -> (size: dagda.Size, ok: bool) {
	if dispatch_in_builder && dispatch_host != nil {
		t0 := sdl.GetTicksNS()
		if dispatch_host.font.loaded {
			ctx := Layout_Measure_Ctx{
				font         = &dispatch_host.font,
				label_styles = dispatch_host.app.label_styles,
				host         = dispatch_host,
			}
			size, ok = dagda.layout_measure(canvas, root, avail_width, host_layout_measure_proc, &ctx, allocator)
		} else {
			size, ok = dagda.layout_measure(canvas, root, avail_width, nil, nil, allocator)
		}
		perf_add_layout_ns(dispatch_host, sdl.GetTicksNS() - t0)
		return size, ok
	}
	return dagda.layout_measure(canvas, root, avail_width, nil, nil, allocator)
}

// layout_canvas_in_rect_with_font evaluates root inside bounds using font and
// optional label_styles to measure .Auto text elements.
layout_canvas_in_rect_with_font :: proc(
	canvas: ^dagda.Canvas,
	root: dagda.Layout_Node,
	bounds: dagda.Rect,
	font: ^Font,
	label_styles: []dagda.Label_Style_Entry = nil,
	allocator := context.allocator,
) -> bool {
	if font == nil || !font.loaded {
		return dagda.layout_compute_rect(canvas, root, bounds, nil, nil, allocator)
	}
	ctx := Layout_Measure_Ctx{
		font         = font,
		label_styles = label_styles,
	}
	return dagda.layout_compute_rect(canvas, root, bounds, host_layout_measure_proc, &ctx, allocator)
}

// layout_canvas_in_rect evaluates root inside bounds, writing the computed
// Canvas_Element bounds in logical canvas coordinates. Inside an App.canvas
// builder it automatically uses the host window's loaded font and App text
// tables. Ideal for laying out a Scroll_Container's children in content
// coordinates ({0, 0, content_w, content_h}).
layout_canvas_in_rect :: proc(
	canvas: ^dagda.Canvas,
	root: dagda.Layout_Node,
	bounds: dagda.Rect,
	allocator := context.allocator,
) -> bool {
	if dispatch_in_builder && dispatch_host != nil {
		t0 := sdl.GetTicksNS()
		ok: bool
		if dispatch_host.font.loaded {
			ctx := Layout_Measure_Ctx{
				font         = &dispatch_host.font,
				label_styles = dispatch_host.app.label_styles,
				host         = dispatch_host,
			}
			ok = dagda.layout_compute_rect(canvas, root, bounds, host_layout_measure_proc, &ctx, allocator)
		} else {
			ok = dagda.layout_compute_rect(canvas, root, bounds, nil, nil, allocator)
		}
		perf_add_layout_ns(dispatch_host, sdl.GetTicksNS() - t0)
		return ok
	}
	return dagda.layout_compute_rect(canvas, root, bounds, nil, nil, allocator)
}
