package dagda

import "core:math"
import "core:mem"

// Optional row and column layout for Canvas elements.
//
// A layout tree computes Canvas_Element.bounds in logical canvas coordinates
// before resolve_canvas / resolve_canvas_zoom runs, so resolved frames,
// hit-testing, and driver inspect all observe the computed rectangles.
//
// Elements in Canvas.elements that are not referenced by the layout tree keep
// their existing bounds untouched (absolute positioning outside a container).
// Nodes with position == .Absolute are placed relative to their parent
// container's top-left corner without participating in flow sizing.

LAYOUT_MAX_DEPTH :: 64

Layout_Kind :: enum {
	Element,
	Row,
	Column,
}

Layout_Position :: enum {
	Flow,
	Absolute,
}

// Cross-axis alignment of flow children inside a Row or Column container.
Layout_Align :: enum {
	Start,
	Center,
	End,
	Stretch,
}

// Main-axis distribution of free space inside a Row or Column container.
Layout_Justify :: enum {
	Start,
	Center,
	End,
	Space_Between,
	Space_Around,
	Space_Evenly,
}

Layout_Size_Kind :: enum {
	Auto,
	Fixed,
	Percent, // value in [0, 100] as a percentage of the parent's content dimension
}

Layout_Size :: struct {
	kind:  Layout_Size_Kind,
	value: f32,
}

Layout_Padding :: struct {
	top:    f32,
	right:  f32,
	bottom: f32,
	left:   f32,
}

// Optional callback used to measure an .Element node when its width or height
// is .Auto. max_width > 0 gives the available width hint when known (0 means
// unconstrained). Returning a Size in logical canvas coordinates lets the
// solver size labels and buttons to their measured text.
Layout_Measure_Proc :: #type proc(user_data: rawptr, element: Canvas_Element, max_width: f32) -> Size

Layout_Node :: struct {
	kind:          Layout_Kind,
	position:      Layout_Position,
	element_index: int,           // index into Canvas.elements when kind == .Element
	children:      []Layout_Node, // child nodes when kind == .Row or .Column

	// Sizing (zero value is .Auto).
	width:         Layout_Size,
	height:        Layout_Size,
	min_width:     f32, // <= 0 means no minimum
	max_width:     f32, // <= 0 means no maximum
	min_height:    f32, // <= 0 means no minimum
	max_height:    f32, // <= 0 means no maximum

	// Flex weights along the parent container's main axis.
	grow:          f32, // >= 0; 0 means do not grow
	shrink:        f32, // >= 0; 0 means do not shrink

	// Container properties (used when kind == .Row or .Column).
	gap:           f32,
	padding:       Layout_Padding,
	align:         Layout_Align,
	justify:       Layout_Justify,

	// Relative offset and optional fallback size when position == .Absolute.
	bounds:        Rect,
}

layout_auto :: proc() -> Layout_Size {
	return {kind = .Auto}
}

layout_fixed :: proc(value: f32) -> Layout_Size {
	return {kind = .Fixed, value = value}
}

layout_percent :: proc(pct: f32) -> Layout_Size {
	return {kind = .Percent, value = pct}
}

layout_padding_all :: proc(v: f32) -> Layout_Padding {
	return {top = v, right = v, bottom = v, left = v}
}

layout_padding_xy :: proc(x, y: f32) -> Layout_Padding {
	return {top = y, right = x, bottom = y, left = x}
}

layout_element :: proc(
	element_index: int,
	width := Layout_Size{},
	height := Layout_Size{},
	grow: f32 = 0,
	shrink: f32 = 0,
	min_width: f32 = 0,
	max_width: f32 = 0,
	min_height: f32 = 0,
	max_height: f32 = 0,
) -> Layout_Node {
	return {
		kind          = .Element,
		element_index = element_index,
		width         = width,
		height        = height,
		grow          = grow,
		shrink        = shrink,
		min_width     = min_width,
		max_width     = max_width,
		min_height    = min_height,
		max_height    = max_height,
	}
}

layout_absolute :: proc(element_index: int, bounds: Rect) -> Layout_Node {
	return {
		kind          = .Element,
		position      = .Absolute,
		element_index = element_index,
		bounds        = bounds,
	}
}

layout_row :: proc(
	children: []Layout_Node,
	gap: f32 = 0,
	padding := Layout_Padding{},
	align := Layout_Align.Start,
	justify := Layout_Justify.Start,
	width := Layout_Size{},
	height := Layout_Size{},
	grow: f32 = 0,
	shrink: f32 = 0,
) -> Layout_Node {
	return {
		kind     = .Row,
		children = children,
		gap      = gap,
		padding  = padding,
		align    = align,
		justify  = justify,
		width    = width,
		height   = height,
		grow     = grow,
		shrink   = shrink,
	}
}

layout_column :: proc(
	children: []Layout_Node,
	gap: f32 = 0,
	padding := Layout_Padding{},
	align := Layout_Align.Start,
	justify := Layout_Justify.Start,
	width := Layout_Size{},
	height := Layout_Size{},
	grow: f32 = 0,
	shrink: f32 = 0,
) -> Layout_Node {
	return {
		kind     = .Column,
		children = children,
		gap      = gap,
		padding  = padding,
		align    = align,
		justify  = justify,
		width    = width,
		height   = height,
		grow     = grow,
		shrink   = shrink,
	}
}

@(private = "file")
LAYOUT_STACK_CAP :: 16

@(private = "file")
Layout_Ctx :: struct {
	elements:          []Canvas_Element,
	measure:           Layout_Measure_Proc,
	measure_user_data: rawptr,
	allocator:         mem.Allocator,
}

@(private = "file")
layout_finite_nonneg :: proc(v: f32) -> f32 {
	if math.is_nan(v) || math.is_inf(v) || v <= 0 {
		return 0
	}
	return v
}

@(private = "file")
layout_finite :: proc(v: f32) -> f32 {
	if math.is_nan(v) || math.is_inf(v) {
		return 0
	}
	return v
}

@(private = "file")
layout_clamp_dim :: proc(v, min_v, max_v: f32) -> f32 {
	res := layout_finite_nonneg(v)
	lo := layout_finite_nonneg(min_v)
	hi := layout_finite_nonneg(max_v)
	if hi > 0 && res > hi {
		res = hi
	}
	if lo > 0 && res < lo {
		res = lo
	}
	return res
}

@(private = "file")
layout_validate_tree :: proc(node: Layout_Node, elem_count: int, depth: int) -> bool {
	if depth > LAYOUT_MAX_DEPTH {
		return false
	}
	switch node.kind {
	case .Element:
		return node.element_index >= 0 && node.element_index < elem_count
	case .Row, .Column:
		for child in node.children {
			if !layout_validate_tree(child, elem_count, depth + 1) {
				return false
			}
		}
		return true
	}
	return false
}

@(private = "file")
layout_measure_element :: proc(ctx: ^Layout_Ctx, index: int, max_width: f32) -> Size {
	el := ctx.elements[index]
	if ctx.measure != nil {
		s := ctx.measure(ctx.measure_user_data, el, layout_finite_nonneg(max_width))
		return {
			width  = layout_finite_nonneg(s.width),
			height = layout_finite_nonneg(s.height),
		}
	}
	return {
		width  = layout_finite_nonneg(el.bounds.width),
		height = layout_finite_nonneg(el.bounds.height),
	}
}

@(private = "file")
layout_effective_width_hint :: proc(node: Layout_Node, avail_w: f32, stretch_w: bool) -> f32 {
	avail := layout_finite_nonneg(avail_w)
	switch node.width.kind {
	case .Fixed:
		return layout_clamp_dim(node.width.value, node.min_width, node.max_width)
	case .Percent:
		if avail > 0 {
			return layout_clamp_dim(avail * layout_finite_nonneg(node.width.value) / 100, node.min_width, node.max_width)
		}
		if node.max_width > 0 {
			return layout_clamp_dim(node.max_width, node.min_width, node.max_width)
		}
		return 0
	case .Auto:
		if stretch_w && avail > 0 {
			return layout_clamp_dim(avail, node.min_width, node.max_width)
		}
		max_w := layout_finite_nonneg(node.max_width)
		if max_w > 0 && avail > 0 {
			return layout_clamp_dim(min(avail, max_w), node.min_width, max_w)
		}
		if max_w > 0 {
			return layout_clamp_dim(max_w, node.min_width, max_w)
		}
		if avail > 0 {
			return layout_clamp_dim(avail, node.min_width, 0)
		}
		return 0
	}
	return 0
}

@(private = "file")
layout_intrinsic_size :: proc(ctx: ^Layout_Ctx, node: Layout_Node, avail_w: f32, depth: int, stretch_w := false, known_w := false) -> Size {
	if depth > LAYOUT_MAX_DEPTH {
		return {}
	}
	eff_w := known_w ? layout_finite_nonneg(avail_w) : layout_effective_width_hint(node, avail_w, stretch_w)
	switch node.kind {
	case .Element:
		measured := layout_measure_element(ctx, node.element_index, eff_w)
		w: f32
		switch node.width.kind {
		case .Auto:    w = measured.width
		case .Fixed:   w = layout_finite_nonneg(node.width.value)
		case .Percent: w = 0
		}
		h: f32
		switch node.height.kind {
		case .Auto:    h = measured.height
		case .Fixed:   h = layout_finite_nonneg(node.height.value)
		case .Percent: h = 0
		}
		return {
			width  = layout_clamp_dim(w, node.min_width, node.max_width),
			height = layout_clamp_dim(h, node.min_height, node.max_height),
		}
	case .Row, .Column:
		pad_l := layout_finite_nonneg(node.padding.left)
		pad_r := layout_finite_nonneg(node.padding.right)
		pad_t := layout_finite_nonneg(node.padding.top)
		pad_b := layout_finite_nonneg(node.padding.bottom)
		gap := layout_finite_nonneg(node.gap)

		inner_avail_w: f32 = 0
		if eff_w > 0 {
			inner_avail_w = max(eff_w - pad_l - pad_r, 0)
		}

		content_w: f32 = 0
		content_h: f32 = 0
		flow_count := 0
		for child in node.children {
			if child.position != .Flow {
				continue
			}
			child_avail_w: f32 = 0
			child_stretch_w := false
			if node.kind == .Column {
				child_avail_w = inner_avail_w
				child_stretch_w = node.align == .Stretch
			} else if child.width.kind == .Percent {
				child_avail_w = inner_avail_w
			}
			cs := layout_intrinsic_size(ctx, child, child_avail_w, depth + 1, child_stretch_w)
			if node.kind == .Row {
				if flow_count > 0 {
					content_w += gap
				}
				content_w += cs.width
				if cs.height > content_h {
					content_h = cs.height
				}
			} else {
				if flow_count > 0 {
					content_h += gap
				}
				content_h += cs.height
				if cs.width > content_w {
					content_w = cs.width
				}
			}
			flow_count += 1
		}

		w: f32
		switch node.width.kind {
		case .Auto:    w = content_w + pad_l + pad_r
		case .Fixed:   w = layout_finite_nonneg(node.width.value)
		case .Percent: w = 0
		}
		h: f32
		switch node.height.kind {
		case .Auto:    h = content_h + pad_t + pad_b
		case .Fixed:   h = layout_finite_nonneg(node.height.value)
		case .Percent: h = 0
		}
		return {
			width  = layout_clamp_dim(w, node.min_width, node.max_width),
			height = layout_clamp_dim(h, node.min_height, node.max_height),
		}
	}
	return {}
}

@(private = "file")
layout_resolve_axis :: proc(spec: Layout_Size, avail, intrinsic, min_v, max_v: f32) -> f32 {
	raw: f32
	switch spec.kind {
	case .Auto:
		raw = intrinsic
	case .Fixed:
		raw = layout_finite_nonneg(spec.value)
	case .Percent:
		raw = layout_finite_nonneg(avail) * layout_finite_nonneg(spec.value) / 100
	}
	return layout_clamp_dim(raw, min_v, max_v)
}

@(private = "file")
Flow_Item :: struct {
	child_idx: int,
	base_main: f32,
	main_size: f32,
	min_main:  f32,
	max_main:  f32,
	grow:      f32,
	shrink:    f32,
	frozen:    bool,
}

@(private = "file")
layout_place_node :: proc(ctx: ^Layout_Ctx, node: Layout_Node, rect: Rect, depth: int) -> bool {
	if depth > LAYOUT_MAX_DEPTH {
		return false
	}
	if node.kind == .Element {
		ctx.elements[node.element_index].bounds = rect
		return true
	}

	is_row := node.kind == .Row
	pad_l := layout_finite_nonneg(node.padding.left)
	pad_r := layout_finite_nonneg(node.padding.right)
	pad_t := layout_finite_nonneg(node.padding.top)
	pad_b := layout_finite_nonneg(node.padding.bottom)
	gap := layout_finite_nonneg(node.gap)

	inner_x := rect.x + pad_l
	inner_y := rect.y + pad_t
	inner_w := max(rect.width - pad_l - pad_r, 0)
	inner_h := max(rect.height - pad_t - pad_b, 0)
	main_avail := is_row ? inner_w : inner_h
	cross_avail := is_row ? inner_h : inner_w

	// Count flow children.
	flow_count := 0
	for child in node.children {
		if child.position == .Flow {
			flow_count += 1
		}
	}

	// Lay out flow children.
	if flow_count > 0 {
		stack_items: [LAYOUT_STACK_CAP]Flow_Item
		items: []Flow_Item
		heap_items := false
		if flow_count <= LAYOUT_STACK_CAP {
			items = stack_items[:flow_count]
		} else {
			alloc_items, err := make([]Flow_Item, flow_count, ctx.allocator)
			if err != nil || len(alloc_items) != flow_count {
				if len(alloc_items) > 0 {
					delete(alloc_items, ctx.allocator)
				}
				return false
			}
			items = alloc_items
			heap_items = true
		}
		defer if heap_items {
			delete(items, ctx.allocator)
		}

		// Step 1: compute base main size for each flow child.
		fi := 0
		base_sum: f32 = 0
		for child, ci in node.children {
			if child.position != .Flow {
				continue
			}
			main_spec := is_row ? child.width : child.height
			min_main := layout_finite_nonneg(is_row ? child.min_width : child.min_height)
			max_main := layout_finite_nonneg(is_row ? child.max_width : child.max_height)

			intrinsic_main: f32 = 0
			if main_spec.kind == .Auto {
				hint_w := is_row ? 0 : inner_w
				stretch_w := !is_row && node.align == .Stretch
				intr := layout_intrinsic_size(ctx, child, hint_w, depth + 1, stretch_w)
				intrinsic_main = is_row ? intr.width : intr.height
			}
			base := layout_resolve_axis(main_spec, main_avail, intrinsic_main, min_main, max_main)
			items[fi] = {
				child_idx = ci,
				base_main = base,
				main_size = base,
				min_main  = min_main,
				max_main  = max_main,
				grow      = layout_finite_nonneg(child.grow),
				shrink    = layout_finite_nonneg(child.shrink),
			}
			base_sum += base
			fi += 1
		}

		// Step 2: flex grow / shrink with iterative min/max clamping.
		total_gap := flow_count > 1 ? gap * f32(flow_count - 1) : 0
		initial_free := main_avail - total_gap - base_sum

		if initial_free > 0 {
			for &item in items {
				if item.grow <= 0 {
					item.frozen = true
				}
			}
			for {
				used: f32 = 0
				total_grow: f32 = 0
				for item in items {
					if item.frozen {
						used += item.main_size
					} else {
						used += item.base_main
						total_grow += item.grow
					}
				}
				free := main_avail - total_gap - used
				if total_grow <= 0 || free <= 0 {
					break
				}
				any_clamped := false
				for &item in items {
					if item.frozen {
						continue
					}
					candidate := item.base_main + free * (item.grow / total_grow)
					clamped := layout_clamp_dim(candidate, item.min_main, item.max_main)
					item.main_size = clamped
					if item.max_main > 0 && candidate > item.max_main {
						item.frozen = true
						any_clamped = true
					}
				}
				if !any_clamped {
					break
				}
			}
		} else if initial_free < 0 {
			for &item in items {
				if item.shrink <= 0 || item.base_main <= 0 {
					item.frozen = true
				}
			}
			for {
				used: f32 = 0
				total_weight: f32 = 0
				for item in items {
					if item.frozen {
						used += item.main_size
					} else {
						used += item.base_main
						total_weight += item.shrink * item.base_main
					}
				}
				deficit := used + total_gap - main_avail
				if total_weight <= 0 || deficit <= 0 {
					break
				}
				any_clamped := false
				for &item in items {
					if item.frozen {
						continue
					}
					weight := item.shrink * item.base_main
					candidate := item.base_main - deficit * (weight / total_weight)
					floor_v := max(item.min_main, 0)
					if candidate < floor_v {
						item.main_size = floor_v
						item.frozen = true
						any_clamped = true
					} else {
						item.main_size = layout_clamp_dim(candidate, item.min_main, item.max_main)
					}
				}
				if !any_clamped {
					break
				}
			}
		}

		// Step 3: justify along main axis and align along cross axis.
		final_sum: f32 = 0
		for item in items {
			final_sum += item.main_size
		}
		free := main_avail - total_gap - final_sum

		cursor: f32 = 0
		step_extra: f32 = 0
		switch node.justify {
		case .Start:
			cursor = 0
		case .Center:
			cursor = free * 0.5
		case .End:
			cursor = free
		case .Space_Between:
			if flow_count > 1 && free > 0 {
				step_extra = free / f32(flow_count - 1)
			}
		case .Space_Around:
			if free > 0 {
				step_extra = free / f32(flow_count)
				cursor = step_extra * 0.5
			} else {
				cursor = free * 0.5
			}
		case .Space_Evenly:
			if free > 0 {
				step_extra = free / f32(flow_count + 1)
				cursor = step_extra
			} else {
				cursor = free * 0.5
			}
		}

		for item in items {
			child := node.children[item.child_idx]
			cross_spec := is_row ? child.height : child.width
			min_cross := layout_finite_nonneg(is_row ? child.min_height : child.min_width)
			max_cross := layout_finite_nonneg(is_row ? child.max_height : child.max_width)

			cross_size: f32
			if cross_spec.kind == .Auto {
				if node.align == .Stretch {
					cross_size = layout_clamp_dim(cross_avail, min_cross, max_cross)
				} else {
					hint_w := is_row ? item.main_size : inner_w
					intr := layout_intrinsic_size(ctx, child, hint_w, depth + 1, false, is_row)
					intr_cross := is_row ? intr.height : intr.width
					cross_size = layout_clamp_dim(intr_cross, min_cross, max_cross)
				}
			} else {
				cross_size = layout_resolve_axis(cross_spec, cross_avail, 0, min_cross, max_cross)
			}

			cross_pos: f32 = 0
			switch node.align {
			case .Start, .Stretch:
				cross_pos = 0
			case .Center:
				cross_pos = (cross_avail - cross_size) * 0.5
			case .End:
				cross_pos = cross_avail - cross_size
			}

			child_rect: Rect
			if is_row {
				child_rect = {
					x      = inner_x + cursor,
					y      = inner_y + cross_pos,
					width  = item.main_size,
					height = cross_size,
				}
			} else {
				child_rect = {
					x      = inner_x + cross_pos,
					y      = inner_y + cursor,
					width  = cross_size,
					height = item.main_size,
				}
			}

			if !layout_place_node(ctx, child, child_rect, depth + 1) {
				return false
			}
			cursor += item.main_size + gap + step_extra
		}
	}

	// Step 4: lay out absolute children relative to this container's border box.
	for child in node.children {
		if child.position != .Absolute {
			continue
		}
		abs_rect := layout_resolve_absolute(ctx, child, rect, depth + 1)
		if !layout_place_node(ctx, child, abs_rect, depth + 1) {
			return false
		}
	}

	return true
}

@(private = "file")
layout_resolve_absolute :: proc(ctx: ^Layout_Ctx, node: Layout_Node, parent: Rect, depth: int) -> Rect {
	x := parent.x + layout_finite(node.bounds.x)
	y := parent.y + layout_finite(node.bounds.y)

	w_fallback := layout_finite_nonneg(node.bounds.width)
	if node.width.kind == .Auto && !(w_fallback > 0) {
		intr_w := layout_intrinsic_size(ctx, node, parent.width, depth)
		w_fallback = intr_w.width
	}
	w := layout_resolve_axis(node.width, parent.width, w_fallback, node.min_width, node.max_width)

	h_fallback := layout_finite_nonneg(node.bounds.height)
	if node.height.kind == .Auto && !(h_fallback > 0) {
		intr_h := layout_intrinsic_size(ctx, node, w, depth, false, true)
		h_fallback = intr_h.height
	}
	h := layout_resolve_axis(node.height, parent.height, h_fallback, node.min_height, node.max_height)
	return {x = x, y = y, width = w, height = h}
}

// layout_compute evaluates root against canvas.size and writes the resulting
// rectangles into canvas.elements[...].bounds for every .Element node in root.
// Canvas elements not referenced by root keep their existing bounds.
//
// Returns false if any .Element node has an out-of-range element_index, if
// nesting exceeds LAYOUT_MAX_DEPTH, or on allocation failure.
layout_compute :: proc(
	canvas: ^Canvas,
	root: Layout_Node,
	measure: Layout_Measure_Proc = nil,
	measure_user_data: rawptr = nil,
	allocator := context.allocator,
) -> bool {
	if canvas == nil {
		return false
	}
	if !layout_validate_tree(root, len(canvas.elements), 0) {
		return false
	}

	ctx := Layout_Ctx{
		elements          = canvas.elements,
		measure           = measure,
		measure_user_data = measure_user_data,
		allocator         = allocator,
	}

	canvas_rect := Rect{
		x      = 0,
		y      = 0,
		width  = layout_finite_nonneg(canvas.size.width),
		height = layout_finite_nonneg(canvas.size.height),
	}

	root_rect: Rect
	if root.position == .Absolute {
		root_rect = layout_resolve_absolute(&ctx, root, canvas_rect, 0)
	} else {
		root_w := layout_resolve_axis(root.width, canvas_rect.width, canvas_rect.width, root.min_width, root.max_width)
		root_h := layout_resolve_axis(root.height, canvas_rect.height, canvas_rect.height, root.min_height, root.max_height)
		root_rect = {x = 0, y = 0, width = root_w, height = root_h}
	}

	return layout_place_node(&ctx, root, root_rect, 0)
}

// resolve_canvas_layout_zoom computes layout bounds on a temporary copy of
// canvas.elements and resolves the resulting Canvas with zoom into a Frame.
// The caller's canvas.elements slice is not mutated.
resolve_canvas_layout_zoom :: proc(
	canvas: Canvas,
	root: Layout_Node,
	viewport: Size,
	zoom: Canvas_Zoom,
	measure: Layout_Measure_Proc = nil,
	measure_user_data: rawptr = nil,
	allocator := context.allocator,
) -> (Frame, bool) {
	elems, err := make([]Canvas_Element, len(canvas.elements), allocator)
	if err != nil || len(elems) != len(canvas.elements) {
		if len(elems) > 0 {
			delete(elems, allocator)
		}
		return {}, false
	}
	defer delete(elems, allocator)
	copy(elems, canvas.elements)

	laid_out := Canvas{size = canvas.size, elements = elems}
	if !layout_compute(&laid_out, root, measure, measure_user_data, allocator) {
		return {}, false
	}
	return resolve_canvas_zoom(laid_out, viewport, zoom, allocator)
}

// resolve_canvas_layout computes layout bounds on a temporary copy of
// canvas.elements and resolves the resulting Canvas into a Frame.
// The caller's canvas.elements slice is not mutated.
resolve_canvas_layout :: proc(
	canvas: Canvas,
	root: Layout_Node,
	viewport: Size,
	measure: Layout_Measure_Proc = nil,
	measure_user_data: rawptr = nil,
	allocator := context.allocator,
) -> (Frame, bool) {
	return resolve_canvas_layout_zoom(canvas, root, viewport, {}, measure, measure_user_data, allocator)
}
