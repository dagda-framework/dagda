package dagda

// Extended layout containers for Canvas elements (#338):
//   - Stack / overlay container (Layout_Kind.Stack, layout_stack)
//   - Wrapping row container for chips and reactions (Layout_Kind.Wrap, layout_wrap)
//   - Right-to-left mirroring following paragraph direction (Layout_Direction)
//   - Pure subtree measurement (layout_measure) and sub-rect placement (layout_compute_rect)
//
// All layout routines are pure deterministic functions of their inputs and
// produce ordinary Canvas_Element.bounds in logical canvas coordinates, so
// hit-testing, driver inspect/tree, capture, and `dagda verify` work unchanged.

// Layout_Direction controls horizontal flow order and Start/End alignment for
// containers (Row, Wrap, Column cross-axis, Stack horizontal axis).
Layout_Direction :: enum u8 {
	Inherit, // inherit from parent container; root defaults to LTR
	LTR,     // left-to-right
	RTL,     // right-to-left: Row/Wrap flow right-to-left, Start=right, End=left
	Auto,    // resolve from first strong UAX #9 character (P2-P3) in child text
}

// layout_direction_from_bidi converts a UAX #9 paragraph Bidi_Direction into
// the corresponding Layout_Direction.
layout_direction_from_bidi :: proc(dir: Bidi_Direction) -> Layout_Direction {
	switch dir {
	case .Auto: return .Auto
	case .LTR:  return .LTR
	case .RTL:  return .RTL
	}
	return .Inherit
}

// layout_text_strong_direction scans text following UAX #9 rules P2-P3
// (skipping isolate spans LRI/RLI/FSI..PDI and stopping at a paragraph
// separator) and reports the first strong direction found, if any.
@(private = "file")
layout_text_strong_direction :: proc(text: string) -> (is_rtl: bool, found: bool) {
	depth := 0
	for r in text {
		c := bidi_class(r)
		switch {
		case c == .LRI || c == .RLI || c == .FSI:
			depth += 1
		case c == .PDI:
			if depth > 0 {
				depth -= 1
			}
		case c == .B:
			return false, false
		case depth == 0 && c == .L:
			return false, true
		case depth == 0 && (c == .R || c == .AL):
			return true, true
		}
	}
	return false, false
}

// layout_direction_for_text returns .RTL when text's first strong UAX #9
// character (P2-P3) is right-to-left (R or AL), and .LTR otherwise.
layout_direction_for_text :: proc(text: string) -> Layout_Direction {
	is_rtl, found := layout_text_strong_direction(text)
	if found && is_rtl {
		return .RTL
	}
	return .LTR
}

// layout_stack creates a stack/overlay container where flow children share the
// container's padded inner box. align controls horizontal alignment (mirrored
// in RTL) and valign controls vertical alignment (nil inherits align). Each
// child may override its own placement with align_self and valign.
layout_stack :: proc(
	children: []Layout_Node,
	padding := Layout_Padding{},
	align := Layout_Align.Start,
	valign: Maybe(Layout_Align) = nil,
	width := Layout_Size{},
	height := Layout_Size{},
	grow: f32 = 0,
	shrink: f32 = 0,
	min_width: f32 = 0,
	max_width: f32 = 0,
	min_height: f32 = 0,
	max_height: f32 = 0,
	align_self: Maybe(Layout_Align) = nil,
	direction := Layout_Direction.Inherit,
) -> Layout_Node {
	return {
		kind       = .Stack,
		children   = children,
		padding    = padding,
		align      = align,
		valign     = valign,
		width      = width,
		height     = height,
		grow       = grow,
		shrink     = shrink,
		min_width  = min_width,
		max_width  = max_width,
		min_height = min_height,
		max_height = max_height,
		align_self = align_self,
		direction  = direction,
	}
}

// layout_wrap creates a wrapping row container for chips, tags, and reactions.
// Flow children advance horizontally separated by gap and wrap onto subsequent
// lines separated by cross_gap (which defaults to gap when nil).
layout_wrap :: proc(
	children: []Layout_Node,
	gap: f32 = 0,
	cross_gap: Maybe(f32) = nil,
	padding := Layout_Padding{},
	align := Layout_Align.Start,
	justify := Layout_Justify.Start,
	width := Layout_Size{},
	height := Layout_Size{},
	grow: f32 = 0,
	shrink: f32 = 0,
	min_width: f32 = 0,
	max_width: f32 = 0,
	min_height: f32 = 0,
	max_height: f32 = 0,
	align_self: Maybe(Layout_Align) = nil,
	valign: Maybe(Layout_Align) = nil,
	direction := Layout_Direction.Inherit,
) -> Layout_Node {
	return {
		kind       = .Wrap,
		children   = children,
		gap        = gap,
		cross_gap  = cross_gap,
		padding    = padding,
		align      = align,
		justify    = justify,
		width      = width,
		height     = height,
		grow       = grow,
		shrink     = shrink,
		min_width  = min_width,
		max_width  = max_width,
		min_height = min_height,
		max_height = max_height,
		align_self = align_self,
		valign     = valign,
		direction  = direction,
	}
}

// layout_measure computes the intrinsic size of root against canvas.elements
// at an optional available width hint (avail_width > 0 wraps text and wrap
// containers; 0 is unconstrained) without mutating canvas.elements.
layout_measure :: proc(
	canvas: Canvas,
	root: Layout_Node,
	avail_width: f32 = 0,
	measure: Layout_Measure_Proc = nil,
	measure_user_data: rawptr = nil,
	allocator := context.allocator,
) -> (size: Size, ok: bool) {
	if !layout_validate_tree(root, len(canvas.elements), 0) {
		return {}, false
	}
	ctx := Layout_Ctx{
		elements          = canvas.elements,
		measure           = measure,
		measure_user_data = measure_user_data,
		allocator         = allocator,
	}
	aw := layout_finite_nonneg(avail_width)
	return layout_intrinsic_size(&ctx, root, aw, 0, aw > 0 && root.width.kind == .Auto), true
}

// layout_compute_rect evaluates root inside an arbitrary bounds rectangle and
// writes the resulting rectangles into canvas.elements[...].bounds. Useful for
// laying out a scroll container's content in content coordinates ({0, 0, w, h})
// or placing a layout subtree inside a sub-region of a canvas.
layout_compute_rect :: proc(
	canvas: ^Canvas,
	root: Layout_Node,
	bounds: Rect,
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
	area := Rect{
		x      = layout_finite(bounds.x),
		y      = layout_finite(bounds.y),
		width  = layout_finite_nonneg(bounds.width),
		height = layout_finite_nonneg(bounds.height),
	}
	root_rect: Rect
	if root.position == .Absolute {
		root_rect = layout_resolve_absolute(&ctx, root, area, 0)
	} else {
		root_w := layout_resolve_axis(root.width, area.width, area.width, root.min_width, root.max_width)
		root_h := layout_resolve_axis(root.height, area.height, area.height, root.min_height, root.max_height)
		root_rect = {x = area.x, y = area.y, width = root_w, height = root_h}
	}
	return layout_place_node(&ctx, root, root_rect, 0, false)
}

// --- Internal helpers shared with dagda/layout.odin -------------------------

@(private = "file")
LAYOUT_WRAP_EPSILON :: f32(1e-4)

@(private = "file")
layout_subtree_strong_direction :: proc(ctx: ^Layout_Ctx, node: Layout_Node, depth: int) -> (is_rtl: bool, found: bool) {
	if depth > LAYOUT_MAX_DEPTH {
		return false, false
	}
	if node.kind == .Element {
		el := ctx.elements[node.element_index]
		if len(el.text) == 0 {
			return false, false
		}
		return layout_text_strong_direction(el.text)
	}
	for child in node.children {
		if rtl, ok := layout_subtree_strong_direction(ctx, child, depth + 1); ok {
			return rtl, true
		}
	}
	return false, false
}

@(private = "package")
layout_resolve_direction :: proc(ctx: ^Layout_Ctx, node: Layout_Node, parent_rtl: bool) -> bool {
	switch node.direction {
	case .Inherit:
		return parent_rtl
	case .LTR:
		return false
	case .RTL:
		return true
	case .Auto:
		if is_rtl, found := layout_subtree_strong_direction(ctx, node, 0); found {
			return is_rtl
		}
		return parent_rtl
	}
	return parent_rtl
}

@(private = "package")
layout_justify_line :: proc(justify: Layout_Justify, free: f32, count: int) -> (cursor: f32, step_extra: f32) {
	switch justify {
	case .Start:
		cursor = 0
	case .Center:
		cursor = free * 0.5
	case .End:
		cursor = free
	case .Space_Between:
		if count > 1 && free > 0 {
			step_extra = free / f32(count - 1)
		}
	case .Space_Around:
		if free > 0 {
			step_extra = free / f32(count)
			cursor = step_extra * 0.5
		} else {
			cursor = free * 0.5
		}
	case .Space_Evenly:
		if free > 0 {
			step_extra = free / f32(count + 1)
			cursor = step_extra
		} else {
			cursor = free * 0.5
		}
	}
	return
}

@(private = "package")
layout_align_offset :: proc(align: Layout_Align, avail, size: f32, mirror: bool) -> f32 {
	switch align {
	case .Start, .Stretch:
		return mirror ? (avail - size) : 0
	case .Center:
		return (avail - size) * 0.5
	case .End:
		return mirror ? 0 : (avail - size)
	}
	return 0
}

// layout_solve_flex_line distributes free space (grow) or deficit (shrink)
// across items with iterative min/max clamping. Exact same math as Row/Column.
@(private = "package")
layout_solve_flex_line :: proc(items: []Flow_Item, main_avail, gap: f32) {
	count := len(items)
	if count == 0 {
		return
	}
	base_sum: f32 = 0
	for &item in items {
		item.main_size = item.base_main
		item.frozen = false
		base_sum += item.base_main
	}
	total_gap := count > 1 ? gap * f32(count - 1) : 0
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
}

@(private = "file")
Row_Measure_Meta :: struct {
	natural_w:   f32,
	natural_h:   f32,
	has_natural: bool,
}

// layout_row_intrinsic_size computes a Row's intrinsic size, accounting for
// flex grow/shrink when the Row's width is constrained so auto-height wrapping
// children inside the Row report their true wrapped height to parent Columns.
@(private = "package")
layout_row_intrinsic_size :: proc(ctx: ^Layout_Ctx, node: Layout_Node, eff_w: f32, depth: int, is_fixed_w: bool) -> Size {
	pad_l := layout_finite_nonneg(node.padding.left)
	pad_r := layout_finite_nonneg(node.padding.right)
	pad_t := layout_finite_nonneg(node.padding.top)
	pad_b := layout_finite_nonneg(node.padding.bottom)
	gap := layout_finite_nonneg(node.gap)

	inner_avail_w: f32 = 0
	if eff_w > 0 {
		inner_avail_w = max(eff_w - pad_l - pad_r, 0)
	}

	flow_count := 0
	for child in node.children {
		if child.position == .Flow {
			flow_count += 1
		}
	}

	content_w: f32 = 0
	content_h: f32 = 0

	if flow_count > 0 {
		stack_items: [LAYOUT_STACK_CAP]Flow_Item
		stack_meta: [LAYOUT_STACK_CAP]Row_Measure_Meta
		items: []Flow_Item
		meta: []Row_Measure_Meta
		heap_alloc := false
		if flow_count <= LAYOUT_STACK_CAP {
			items = stack_items[:flow_count]
			meta = stack_meta[:flow_count]
		} else {
			alloc_items, err1 := make([]Flow_Item, flow_count, ctx.allocator)
			alloc_meta, err2 := make([]Row_Measure_Meta, flow_count, ctx.allocator)
			if err1 != nil || err2 != nil || len(alloc_items) != flow_count || len(alloc_meta) != flow_count {
				if len(alloc_items) > 0 { delete(alloc_items, ctx.allocator) }
				if len(alloc_meta) > 0 { delete(alloc_meta, ctx.allocator) }
				return {}
			}
			items = alloc_items
			meta = alloc_meta
			heap_alloc = true
		}
		defer if heap_alloc {
			delete(items, ctx.allocator)
			delete(meta, ctx.allocator)
		}

		fi := 0
		base_sum: f32 = 0
		for child, ci in node.children {
			if child.position != .Flow {
				continue
			}
			min_w := layout_finite_nonneg(child.min_width)
			max_w := layout_finite_nonneg(child.max_width)
			intr_w: f32 = 0
			m := Row_Measure_Meta{}
			if child.width.kind == .Auto {
				cs := layout_intrinsic_size(ctx, child, 0, depth + 1, false)
				intr_w = cs.width
				m = {natural_w = cs.width, natural_h = cs.height, has_natural = true}
			}
			base := layout_resolve_axis(child.width, inner_avail_w, intr_w, min_w, max_w)
			items[fi] = {
				child_idx = ci,
				base_main = base,
				main_size = base,
				min_main  = min_w,
				max_main  = max_w,
				grow      = layout_finite_nonneg(child.grow),
				shrink    = layout_finite_nonneg(child.shrink),
			}
			meta[fi] = m
			base_sum += base
			fi += 1
		}

		total_gap := flow_count > 1 ? gap * f32(flow_count - 1) : 0
		if eff_w > 0 && (is_fixed_w || base_sum + total_gap > inner_avail_w) {
			layout_solve_flex_line(items, inner_avail_w, gap)
		}

		for item, i in items {
			child := node.children[item.child_idx]
			if i > 0 {
				content_w += gap
			}
			content_w += item.main_size

			min_h := layout_finite_nonneg(child.min_height)
			max_h := layout_finite_nonneg(child.max_height)
			ch: f32
			switch child.height.kind {
			case .Fixed:
				ch = layout_clamp_dim(child.height.value, min_h, max_h)
			case .Percent:
				ch = layout_clamp_dim(0, min_h, max_h)
			case .Auto:
				if meta[i].has_natural && item.main_size == meta[i].natural_w {
					ch = layout_clamp_dim(meta[i].natural_h, min_h, max_h)
				} else {
					cs := layout_intrinsic_size(ctx, child, item.main_size, depth + 1, false, true)
					ch = layout_clamp_dim(cs.height, min_h, max_h)
				}
			}
			if ch > content_h {
				content_h = ch
			}
		}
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

// --- Stack / Overlay container ----------------------------------------------

@(private = "package")
layout_stack_intrinsic_size :: proc(ctx: ^Layout_Ctx, node: Layout_Node, eff_w: f32, depth: int) -> Size {
	pad_l := layout_finite_nonneg(node.padding.left)
	pad_r := layout_finite_nonneg(node.padding.right)
	pad_t := layout_finite_nonneg(node.padding.top)
	pad_b := layout_finite_nonneg(node.padding.bottom)

	inner_avail_w: f32 = 0
	if eff_w > 0 {
		inner_avail_w = max(eff_w - pad_l - pad_r, 0)
	}

	content_w: f32 = 0
	content_h: f32 = 0
	for child in node.children {
		if child.position != .Flow {
			continue
		}
		h_align := child.align_self.? or_else node.align
		cs := layout_intrinsic_size(ctx, child, inner_avail_w, depth + 1, h_align == .Stretch)
		if cs.width > content_w {
			content_w = cs.width
		}
		if cs.height > content_h {
			content_h = cs.height
		}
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

@(private = "package")
layout_place_stack :: proc(ctx: ^Layout_Ctx, node: Layout_Node, rect: Rect, depth: int, is_rtl: bool) -> bool {
	pad_l := layout_finite_nonneg(node.padding.left)
	pad_r := layout_finite_nonneg(node.padding.right)
	pad_t := layout_finite_nonneg(node.padding.top)
	pad_b := layout_finite_nonneg(node.padding.bottom)

	inner_x := rect.x + pad_l
	inner_y := rect.y + pad_t
	inner_w := max(rect.width - pad_l - pad_r, 0)
	inner_h := max(rect.height - pad_t - pad_b, 0)

	container_v_align := node.valign.? or_else node.align

	for child in node.children {
		if child.position != .Flow {
			continue
		}
		h_align := child.align_self.? or_else node.align
		v_align := child.valign.? or_else container_v_align

		cw: f32
		intr_measured := false
		intr: Size
		if child.width.kind == .Auto {
			if h_align == .Stretch {
				cw = layout_clamp_dim(inner_w, child.min_width, child.max_width)
			} else {
				intr = layout_intrinsic_size(ctx, child, inner_w, depth + 1, false)
				intr_measured = true
				cw = layout_clamp_dim(intr.width, child.min_width, child.max_width)
			}
		} else {
			cw = layout_resolve_axis(child.width, inner_w, 0, child.min_width, child.max_width)
		}

		ch: f32
		if child.height.kind == .Auto {
			if v_align == .Stretch {
				ch = layout_clamp_dim(inner_h, child.min_height, child.max_height)
			} else if intr_measured && cw == intr.width {
				ch = layout_clamp_dim(intr.height, child.min_height, child.max_height)
			} else {
				intr_h := layout_intrinsic_size(ctx, child, cw, depth + 1, false, true)
				ch = layout_clamp_dim(intr_h.height, child.min_height, child.max_height)
			}
		} else {
			ch = layout_resolve_axis(child.height, inner_h, 0, child.min_height, child.max_height)
		}

		cx := layout_align_offset(h_align, inner_w, cw, is_rtl)
		cy := layout_align_offset(v_align, inner_h, ch, false)

		child_rect := Rect{
			x      = inner_x + cx,
			y      = inner_y + cy,
			width  = cw,
			height = ch,
		}
		if !layout_place_node(ctx, child, child_rect, depth + 1, is_rtl) {
			return false
		}
	}

	for child in node.children {
		if child.position != .Absolute {
			continue
		}
		abs_rect := layout_resolve_absolute(ctx, child, rect, depth + 1)
		if !layout_place_node(ctx, child, abs_rect, depth + 1, is_rtl) {
			return false
		}
	}

	return true
}

// --- Wrap container (wrapping row) ------------------------------------------

@(private = "file")
Wrap_Item_Meta :: struct {
	natural_w:   f32,
	natural_h:   f32,
	has_natural: bool,
	height:      f32,
}

@(private = "package")
layout_wrap_intrinsic_size :: proc(ctx: ^Layout_Ctx, node: Layout_Node, eff_w: f32, depth: int, is_fixed_w: bool) -> Size {
	pad_l := layout_finite_nonneg(node.padding.left)
	pad_r := layout_finite_nonneg(node.padding.right)
	pad_t := layout_finite_nonneg(node.padding.top)
	pad_b := layout_finite_nonneg(node.padding.bottom)
	gap := layout_finite_nonneg(node.gap)
	line_gap := layout_finite_nonneg(node.cross_gap.? or_else node.gap)

	has_wrap_w := eff_w > 0
	wrap_w := has_wrap_w ? max(eff_w - pad_l - pad_r, 0) : f32(0)

	flow_count := 0
	for child in node.children {
		if child.position == .Flow {
			flow_count += 1
		}
	}

	content_w: f32 = 0
	content_h: f32 = 0

	if flow_count > 0 {
		stack_items: [LAYOUT_STACK_CAP]Flow_Item
		stack_meta: [LAYOUT_STACK_CAP]Wrap_Item_Meta
		items: []Flow_Item
		meta: []Wrap_Item_Meta
		heap_alloc := false
		if flow_count <= LAYOUT_STACK_CAP {
			items = stack_items[:flow_count]
			meta = stack_meta[:flow_count]
		} else {
			alloc_items, err1 := make([]Flow_Item, flow_count, ctx.allocator)
			alloc_meta, err2 := make([]Wrap_Item_Meta, flow_count, ctx.allocator)
			if err1 != nil || err2 != nil || len(alloc_items) != flow_count || len(alloc_meta) != flow_count {
				if len(alloc_items) > 0 { delete(alloc_items, ctx.allocator) }
				if len(alloc_meta) > 0 { delete(alloc_meta, ctx.allocator) }
				return {}
			}
			items = alloc_items
			meta = alloc_meta
			heap_alloc = true
		}
		defer if heap_alloc {
			delete(items, ctx.allocator)
			delete(meta, ctx.allocator)
		}

		fi := 0
		for child, ci in node.children {
			if child.position != .Flow {
				continue
			}
			min_w := layout_finite_nonneg(child.min_width)
			max_w := layout_finite_nonneg(child.max_width)
			intr_w: f32 = 0
			m := Wrap_Item_Meta{}
			if child.width.kind == .Auto {
				cs := layout_intrinsic_size(ctx, child, has_wrap_w ? wrap_w : 0, depth + 1, false)
				intr_w = cs.width
				m = {natural_w = cs.width, natural_h = cs.height, has_natural = true}
			}
			base := layout_resolve_axis(child.width, wrap_w, intr_w, min_w, max_w)
			items[fi] = {
				child_idx = ci,
				base_main = base,
				main_size = base,
				min_main  = min_w,
				max_main  = max_w,
				grow      = layout_finite_nonneg(child.grow),
				shrink    = layout_finite_nonneg(child.shrink),
			}
			meta[fi] = m
			fi += 1
		}

		// Pack flow items into lines and compute each line's flex widths and height.
		line_idx := 0
		i := 0
		for i < flow_count {
			line_start := i
			line_base_w := items[i].base_main
			i += 1
			for i < flow_count {
				next_w := line_base_w + gap + items[i].base_main
				if has_wrap_w && next_w > wrap_w + LAYOUT_WRAP_EPSILON {
					break
				}
				line_base_w = next_w
				i += 1
			}
			line_end := i
			line_items := items[line_start:line_end]

			if has_wrap_w && (is_fixed_w || line_base_w > wrap_w) {
				layout_solve_flex_line(line_items, wrap_w, gap)
			}

			line_w: f32 = 0
			line_h: f32 = 0
			for item, li in line_items {
				if li > 0 {
					line_w += gap
				}
				line_w += item.main_size
				child := node.children[item.child_idx]
				min_h := layout_finite_nonneg(child.min_height)
				max_h := layout_finite_nonneg(child.max_height)
				m := meta[line_start + li]
				ih: f32
				switch child.height.kind {
				case .Fixed:
					ih = layout_clamp_dim(child.height.value, min_h, max_h)
				case .Percent:
					ih = layout_clamp_dim(0, min_h, max_h)
				case .Auto:
					if m.has_natural && item.main_size == m.natural_w {
						ih = layout_clamp_dim(m.natural_h, min_h, max_h)
					} else {
						cs := layout_intrinsic_size(ctx, child, item.main_size, depth + 1, false, true)
						ih = layout_clamp_dim(cs.height, min_h, max_h)
					}
				}
				if ih > line_h {
					line_h = ih
				}
			}

			if line_w > content_w {
				content_w = line_w
			}
			if line_idx > 0 {
				content_h += line_gap
			}
			content_h += line_h
			line_idx += 1
		}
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

@(private = "package")
layout_place_wrap :: proc(ctx: ^Layout_Ctx, node: Layout_Node, rect: Rect, depth: int, is_rtl: bool) -> bool {
	pad_l := layout_finite_nonneg(node.padding.left)
	pad_r := layout_finite_nonneg(node.padding.right)
	pad_t := layout_finite_nonneg(node.padding.top)
	pad_b := layout_finite_nonneg(node.padding.bottom)
	gap := layout_finite_nonneg(node.gap)
	line_gap := layout_finite_nonneg(node.cross_gap.? or_else node.gap)

	inner_x := rect.x + pad_l
	inner_y := rect.y + pad_t
	inner_w := max(rect.width - pad_l - pad_r, 0)
	inner_h := max(rect.height - pad_t - pad_b, 0)

	flow_count := 0
	for child in node.children {
		if child.position == .Flow {
			flow_count += 1
		}
	}

	if flow_count > 0 {
		stack_items: [LAYOUT_STACK_CAP]Flow_Item
		stack_meta: [LAYOUT_STACK_CAP]Wrap_Item_Meta
		items: []Flow_Item
		meta: []Wrap_Item_Meta
		heap_alloc := false
		if flow_count <= LAYOUT_STACK_CAP {
			items = stack_items[:flow_count]
			meta = stack_meta[:flow_count]
		} else {
			alloc_items, err1 := make([]Flow_Item, flow_count, ctx.allocator)
			alloc_meta, err2 := make([]Wrap_Item_Meta, flow_count, ctx.allocator)
			if err1 != nil || err2 != nil || len(alloc_items) != flow_count || len(alloc_meta) != flow_count {
				if len(alloc_items) > 0 { delete(alloc_items, ctx.allocator) }
				if len(alloc_meta) > 0 { delete(alloc_meta, ctx.allocator) }
				return false
			}
			items = alloc_items
			meta = alloc_meta
			heap_alloc = true
		}
		defer if heap_alloc {
			delete(items, ctx.allocator)
			delete(meta, ctx.allocator)
		}

		fi := 0
		for child, ci in node.children {
			if child.position != .Flow {
				continue
			}
			min_w := layout_finite_nonneg(child.min_width)
			max_w := layout_finite_nonneg(child.max_width)
			intr_w: f32 = 0
			m := Wrap_Item_Meta{}
			if child.width.kind == .Auto {
				cs := layout_intrinsic_size(ctx, child, inner_w, depth + 1, false)
				intr_w = cs.width
				m = {natural_w = cs.width, natural_h = cs.height, has_natural = true}
			}
			base := layout_resolve_axis(child.width, inner_w, intr_w, min_w, max_w)
			items[fi] = {
				child_idx = ci,
				base_main = base,
				main_size = base,
				min_main  = min_w,
				max_main  = max_w,
				grow      = layout_finite_nonneg(child.grow),
				shrink    = layout_finite_nonneg(child.shrink),
			}
			meta[fi] = m
			fi += 1
		}

		line_y: f32 = 0
		line_idx := 0
		i := 0
		for i < flow_count {
			line_start := i
			line_base_w := items[i].base_main
			i += 1
			for i < flow_count {
				next_w := line_base_w + gap + items[i].base_main
				if next_w > inner_w + LAYOUT_WRAP_EPSILON {
					break
				}
				line_base_w = next_w
				i += 1
			}
			line_end := i
			line_items := items[line_start:line_end]
			line_count := len(line_items)

			layout_solve_flex_line(line_items, inner_w, gap)

			// Measure each item's natural height at its final width to determine line_h.
			line_sum: f32 = 0
			line_h: f32 = 0
			for item, li in line_items {
				line_sum += item.main_size
				child := node.children[item.child_idx]
				min_h := layout_finite_nonneg(child.min_height)
				max_h := layout_finite_nonneg(child.max_height)
				m := &meta[line_start + li]
				ih: f32
				if child.height.kind == .Auto {
					if m.has_natural && item.main_size == m.natural_w {
						ih = layout_clamp_dim(m.natural_h, min_h, max_h)
					} else {
						cs := layout_intrinsic_size(ctx, child, item.main_size, depth + 1, false, true)
						ih = layout_clamp_dim(cs.height, min_h, max_h)
					}
				} else {
					ih = layout_resolve_axis(child.height, inner_h, 0, min_h, max_h)
				}
				m.height = ih
				if ih > line_h {
					line_h = ih
				}
			}

			if line_idx > 0 {
				line_y += line_gap
			}
			total_gap := line_count > 1 ? gap * f32(line_count - 1) : 0
			free := inner_w - total_gap - line_sum
			cursor, step_extra := layout_justify_line(node.justify, free, line_count)

			for item, li in line_items {
				child := node.children[item.child_idx]
				child_align := child.align_self.? or_else node.align
				min_h := layout_finite_nonneg(child.min_height)
				max_h := layout_finite_nonneg(child.max_height)

				ih := meta[line_start + li].height
				if child.height.kind == .Auto && child_align == .Stretch {
					ih = layout_clamp_dim(line_h, min_h, max_h)
				}
				cross_pos := layout_align_offset(child_align, line_h, ih, false)
				x := is_rtl ? (inner_x + inner_w - cursor - item.main_size) : (inner_x + cursor)
				child_rect := Rect{
					x      = x,
					y      = inner_y + line_y + cross_pos,
					width  = item.main_size,
					height = ih,
				}
				if !layout_place_node(ctx, child, child_rect, depth + 1, is_rtl) {
					return false
				}
				cursor += item.main_size + gap + step_extra
			}

			line_y += line_h
			line_idx += 1
		}
	}

	for child in node.children {
		if child.position != .Absolute {
			continue
		}
		abs_rect := layout_resolve_absolute(ctx, child, rect, depth + 1)
		if !layout_place_node(ctx, child, abs_rect, depth + 1, is_rtl) {
			return false
		}
	}

	return true
}
