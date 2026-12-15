#+test
#+build !js
package dagda

import "core:math"
import "core:testing"

@(private = "file")
lc_approx :: proc(a, b: f32, eps: f32 = 0.01) -> bool {
	return math.abs(a - b) <= eps
}

@(private = "file")
lc_expect_rect :: proc(t: ^testing.T, got, want: Rect, label: string) {
	testing.expectf(
		t,
		lc_approx(got.x, want.x) && lc_approx(got.y, want.y) && lc_approx(got.width, want.width) && lc_approx(got.height, want.height),
		"%s: got %v, want %v",
		label,
		got,
		want,
	)
}

@(test)
test_layout_stack_overlay_alignment_and_intrinsic :: proc(t: ^testing.T) {
	elems := [?]Canvas_Element{
		{info = {id = 1, role = "bg"}, kind = .Rectangle},
		{info = {id = 2, role = "body"}, kind = .Label, text = "Hello"},
		{info = {id = 3, role = "badge"}, kind = .Label, text = "NEW"},
		{info = {id = 4, role = "center"}, kind = .Rectangle},
	}
	canvas := Canvas{size = {300, 200}, elements = elems[:]}

	children := [?]Layout_Node{
		// Background stretches to fill the entire padded stack.
		layout_element(0, width = layout_percent(100), height = layout_percent(100)),
		// Body is centered horizontally and aligned bottom vertically via overrides.
		layout_element(1, width = layout_fixed(120), height = layout_fixed(40), align_self = .Center, valign = .End),
		// Badge pins to top-end (top-right in LTR).
		layout_element(2, width = layout_fixed(44), height = layout_fixed(20), align_self = .End, valign = .Start),
		// Center uses container defaults (.Center, .Center).
		layout_element(3, width = layout_fixed(60), height = layout_fixed(30)),
	}
	root := layout_stack(children[:], padding = layout_padding_all(10), align = .Center)
	testing.expect(t, layout_compute(&canvas, root))

	// inner rect: x=10, y=10, w=280, h=180
	lc_expect_rect(t, elems[0].bounds, {10, 10, 280, 180}, "stack bg 100%")
	lc_expect_rect(t, elems[1].bounds, {10 + 80, 10 + 140, 120, 40}, "stack body center/end")
	lc_expect_rect(t, elems[2].bounds, {10 + 236, 10, 44, 20}, "stack badge end/start")
	lc_expect_rect(t, elems[3].bounds, {10 + 110, 10 + 75, 60, 30}, "stack default center/center")

	// Stack inside a Column derives its intrinsic size from its flow children
	// (percent bg contributes 0 and expands to match the inner column).
	bubble_elems := [?]Canvas_Element{
		{info = {id = 10, role = "card.bg"}, kind = .Rectangle},
		{info = {id = 11, role = "card.text"}, kind = .Label, text = "msg"},
		{info = {id = 12, role = "card.after"}, kind = .Rectangle},
	}
	bubble_canvas := Canvas{size = {300, 200}, elements = bubble_elems[:]}
	inner_col := [?]Layout_Node{
		layout_element(1, width = layout_fixed(140), height = layout_fixed(50)),
	}
	stack_children := [?]Layout_Node{
		layout_element(0, width = layout_percent(100), height = layout_percent(100)),
		layout_column(inner_col[:], padding = layout_padding_all(12)),
	}
	outer := [?]Layout_Node{
		layout_stack(stack_children[:], align = .Stretch),
		layout_element(2, width = layout_fixed(100), height = layout_fixed(24)),
	}
	testing.expect(t, layout_compute(&bubble_canvas, layout_column(outer[:], gap = 10)))
	// Stack intrinsic size: (140 + 24) x (50 + 24) = 164 x 74.
	lc_expect_rect(t, bubble_elems[0].bounds, {0, 0, 164, 74}, "bubble bg fills intrinsic stack")
	lc_expect_rect(t, bubble_elems[1].bounds, {12, 12, 140, 50}, "bubble text inside inner padding")
	lc_expect_rect(t, bubble_elems[2].bounds, {0, 84, 100, 24}, "sibling placed after stack")
}

@(test)
test_layout_wrap_chips_and_cross_gap :: proc(t: ^testing.T) {
	elems: [6]Canvas_Element
	for i in 0 ..< len(elems) {
		elems[i] = {info = {id = Object_Id(i + 1), role = "chip"}, kind = .Label, text = "chip"}
	}
	canvas := Canvas{size = {200, 200}, elements = elems[:]}

	// Widths: 60, 70, 80, 50, 50, 90 with gap=10 inside inner_w=180 (padding=10).
	// Line 0: 60 + 10 + 70 = 140 (next +10+80 = 230 > 180 -> wrap)
	// Line 1: 80 + 10 + 50 = 140 (next +10+50 = 200 > 180 -> wrap)
	// Line 2: 50 + 10 + 90 = 150
	chips := [?]Layout_Node{
		layout_element(0, width = layout_fixed(60), height = layout_fixed(24)),
		layout_element(1, width = layout_fixed(70), height = layout_fixed(30)),
		layout_element(2, width = layout_fixed(80), height = layout_fixed(20)),
		layout_element(3, width = layout_fixed(50), height = layout_fixed(20)),
		layout_element(4, width = layout_fixed(50), height = layout_fixed(26)),
		layout_element(5, width = layout_fixed(90), height = layout_fixed(26)),
	}
	root := layout_wrap(
		chips[:],
		gap = 10,
		cross_gap = f32(6),
		padding = layout_padding_all(10),
		align = .Center,
	)
	testing.expect(t, layout_compute(&canvas, root))

	// Line 0: y=10, line_h=30 -> chip 0 centered at y=13, chip 1 at y=10
	lc_expect_rect(t, elems[0].bounds, {10, 13, 60, 24}, "wrap line 0 [0]")
	lc_expect_rect(t, elems[1].bounds, {80, 10, 70, 30}, "wrap line 0 [1]")
	// Line 1: y=10 + 30 + 6 = 46, line_h=20
	lc_expect_rect(t, elems[2].bounds, {10, 46, 80, 20}, "wrap line 1 [2]")
	lc_expect_rect(t, elems[3].bounds, {100, 46, 50, 20}, "wrap line 1 [3]")
	// Line 2: y=46 + 20 + 6 = 72, line_h=26
	lc_expect_rect(t, elems[4].bounds, {10, 72, 50, 26}, "wrap line 2 [4]")
	lc_expect_rect(t, elems[5].bounds, {70, 72, 90, 26}, "wrap line 2 [5]")

	// Intrinsic height measured at avail_width=200 matches 10 + 30 + 6 + 20 + 6 + 26 + 10 = 108.
	sz, ok := layout_measure(canvas, root, avail_width = 200)
	testing.expect(t, ok)
	testing.expectf(t, lc_approx(sz.width, 170) && lc_approx(sz.height, 108), "wrap measure got %v want {170, 108}", sz)

	// Explicit cross_gap = 0 gives zero vertical gap between lines (not gap=10).
	root.cross_gap = f32(0)
	sz0, ok0 := layout_measure(canvas, root, avail_width = 200)
	testing.expect(t, ok0)
	testing.expectf(t, lc_approx(sz0.height, 96), "wrap cross_gap=0 height got %v want 96", sz0.height)

	// Per-line grow distributes free space within each wrapped line.
	grow_chips := [?]Layout_Node{
		layout_element(0, width = layout_fixed(60), height = layout_fixed(20), grow = 1),
		layout_element(1, width = layout_fixed(70), height = layout_fixed(20), grow = 1),
		layout_element(2, width = layout_fixed(80), height = layout_fixed(20), grow = 1),
	}
	grow_root := layout_wrap(grow_chips[:], gap = 10, padding = layout_padding_all(10))
	testing.expect(t, layout_compute(&canvas, grow_root))
	// Line 0 (inner_w=180): base 60+10+70=140, free=40 -> +20 each -> 80, 90.
	// Line 1 (inner_w=180): single item 80, free=100 -> grows to 180.
	lc_expect_rect(t, elems[0].bounds, {10, 10, 80, 20}, "wrap grow line 0 [0]")
	lc_expect_rect(t, elems[1].bounds, {100, 10, 90, 20}, "wrap grow line 0 [1]")
	lc_expect_rect(t, elems[2].bounds, {10, 40, 180, 20}, "wrap grow line 1 [2]")
}

@(test)
test_layout_wrap_many_children_heap_path :: proc(t: ^testing.T) {
	N :: 24
	elems: [N]Canvas_Element
	nodes: [N]Layout_Node
	for i in 0 ..< N {
		elems[i] = {info = {id = Object_Id(i + 1), role = "tag"}, kind = .Rectangle}
		nodes[i] = layout_element(i, width = layout_fixed(40), height = layout_fixed(20))
	}
	// 4 per line: 4*40 + 3*10 = 190 <= 200 -> 6 lines.
	canvas := Canvas{size = {200, 300}, elements = elems[:]}
	root := layout_wrap(nodes[:], gap = 10, cross_gap = f32(5))
	sz, ok_m := layout_measure(canvas, root, avail_width = 200)
	testing.expect(t, ok_m)
	testing.expectf(t, lc_approx(sz.height, 6 * 20 + 5 * 5), "24-chip wrap height got %v", sz.height)
	testing.expect(t, layout_compute(&canvas, root))
	lc_expect_rect(t, elems[0].bounds, {0, 0, 40, 20}, "chip 0")
	lc_expect_rect(t, elems[3].bounds, {150, 0, 40, 20}, "chip 3")
	lc_expect_rect(t, elems[4].bounds, {0, 25, 40, 20}, "chip 4")
	lc_expect_rect(t, elems[23].bounds, {150, 125, 40, 20}, "chip 23")
}

@(test)
test_layout_rtl_mirroring_and_auto_direction :: proc(t: ^testing.T) {
	// 1. Explicit RTL mirrors Row flow order and justify Start/End.
	elems := [?]Canvas_Element{
		{info = {id = 1, role = "first"}, kind = .Button, text = "First"},
		{info = {id = 2, role = "second"}, kind = .Button, text = "Second"},
	}
	canvas := Canvas{size = {200, 60}, elements = elems[:]}
	items := [?]Layout_Node{
		layout_element(0, width = layout_fixed(40), height = layout_fixed(30)),
		layout_element(1, width = layout_fixed(60), height = layout_fixed(30)),
	}
	root := layout_row(items[:], gap = 10, padding = {left = 10, right = 10}, justify = .Start, direction = .RTL)
	testing.expect(t, layout_compute(&canvas, root))
	// inner_x=10, inner_w=180. RTL Start puts item 0 flush right: x = 10 + 180 - 40 = 150.
	// Item 1 to its left: x = 10 + 180 - 40 - 10 - 60 = 80.
	lc_expect_rect(t, elems[0].bounds, {150, 0, 40, 30}, "rtl row start [0]")
	lc_expect_rect(t, elems[1].bounds, {80, 0, 60, 30}, "rtl row start [1]")

	root.justify = .End
	testing.expect(t, layout_compute(&canvas, root))
	// RTL End packs against left edge: item 1 at x=10, item 0 at x=80.
	lc_expect_rect(t, elems[0].bounds, {80, 0, 40, 30}, "rtl row end [0]")
	lc_expect_rect(t, elems[1].bounds, {10, 0, 60, 30}, "rtl row end [1]")

	// 2. Column inherits RTL: cross-axis .Start aligns right, .End aligns left.
	col_items := [?]Layout_Node{
		layout_element(0, width = layout_fixed(50), height = layout_fixed(20)),
		layout_element(1, width = layout_fixed(50), height = layout_fixed(20), align_self = .End),
	}
	col_root := layout_column(col_items[:], gap = 10, align = .Start, direction = .RTL)
	testing.expect(t, layout_compute(&canvas, col_root))
	lc_expect_rect(t, elems[0].bounds, {150, 0, 50, 20}, "rtl col start -> right")
	lc_expect_rect(t, elems[1].bounds, {0, 30, 50, 20}, "rtl col align_self end -> left")

	// 3. Wrap row mirrors each line in RTL.
	w_elems := [?]Canvas_Element{
		{info = {id = 1, role = "a"}, kind = .Label, text = "A"},
		{info = {id = 2, role = "b"}, kind = .Label, text = "B"},
		{info = {id = 3, role = "c"}, kind = .Label, text = "C"},
	}
	w_canvas := Canvas{size = {120, 100}, elements = w_elems[:]}
	w_nodes := [?]Layout_Node{
		layout_element(0, width = layout_fixed(50), height = layout_fixed(20)),
		layout_element(1, width = layout_fixed(50), height = layout_fixed(20)),
		layout_element(2, width = layout_fixed(40), height = layout_fixed(20)),
	}
	w_root := layout_wrap(w_nodes[:], gap = 10, direction = .RTL)
	testing.expect(t, layout_compute(&w_canvas, w_root))
	// Line 0: [0] on right (70..120), [1] on left (10..60).
	// Line 1: [2] on right (80..120).
	lc_expect_rect(t, w_elems[0].bounds, {70, 0, 50, 20}, "rtl wrap [0]")
	lc_expect_rect(t, w_elems[1].bounds, {10, 0, 50, 20}, "rtl wrap [1]")
	lc_expect_rect(t, w_elems[2].bounds, {80, 30, 40, 20}, "rtl wrap [2]")

	// 4. Stack mirrors horizontal Start/End in RTL.
	s_elems := [?]Canvas_Element{
		{info = {id = 1, role = "badge"}, kind = .Label, text = "1"},
	}
	s_canvas := Canvas{size = {100, 50}, elements = s_elems[:]}
	s_nodes := [?]Layout_Node{
		layout_element(0, width = layout_fixed(20), height = layout_fixed(16), align_self = .End, valign = .Start),
	}
	testing.expect(t, layout_compute(&s_canvas, layout_stack(s_nodes[:], direction = .RTL)))
	lc_expect_rect(t, s_elems[0].bounds, {0, 0, 20, 16}, "rtl stack end -> left")

	// 5. Auto direction resolves from UAX #9 first strong character (skipping neutral digits).
	testing.expect_value(t, layout_direction_for_text("مرحبا بالعالم"), Layout_Direction.RTL)
	testing.expect_value(t, layout_direction_for_text("Hello world"), Layout_Direction.LTR)
	testing.expect_value(t, layout_direction_for_text("12345"), Layout_Direction.LTR)
	testing.expect_value(t, layout_direction_from_bidi(.RTL), Layout_Direction.RTL)
	testing.expect_value(t, layout_direction_from_bidi(.Auto), Layout_Direction.Auto)

	auto_elems := [?]Canvas_Element{
		{info = {id = 1, role = "time"}, kind = .Label, text = "12:30"},
		{info = {id = 2, role = "msg"}, kind = .Label, text = "مرحبا بالعالم"},
	}
	auto_canvas := Canvas{size = {200, 40}, elements = auto_elems[:]}
	auto_nodes := [?]Layout_Node{
		layout_element(0, width = layout_fixed(50), height = layout_fixed(20)),
		layout_element(1, width = layout_fixed(80), height = layout_fixed(20)),
	}
	auto_root := layout_row(auto_nodes[:], gap = 10, direction = .Auto)
	testing.expect(t, layout_compute(&auto_canvas, auto_root))
	// Neutral "12:30" skipped, Arabic "مرحبا" triggers RTL -> item 0 flush right at x=150.
	lc_expect_rect(t, auto_elems[0].bounds, {150, 0, 50, 20}, "auto rtl [0]")
	lc_expect_rect(t, auto_elems[1].bounds, {60, 0, 80, 20}, "auto rtl [1]")
}

@(test)
test_layout_row_flex_child_wrapped_height_in_column :: proc(t: ^testing.T) {
	// Natural text is 240x12; wraps into ceil(240 / max_width) * 12 when constrained.
	wrap_measure :: proc(user_data: rawptr, el: Canvas_Element, max_width: f32) -> Size {
		_ = user_data
		if el.info.role == "avatar" {
			return {36, 36}
		}
		if max_width > 0 && max_width < 240 {
			return {max_width, math.ceil(240 / max_width) * 12}
		}
		return {240, 12}
	}

	elems := [?]Canvas_Element{
		{info = {id = 1, role = "avatar"}, kind = .Rectangle},
		{info = {id = 2, role = "body"}, kind = .Label, text = "long message"},
		{info = {id = 3, role = "next"}, kind = .Rectangle},
	}
	// Column width=166, padding=0 -> Row gets 166.
	// Avatar=36, gap=10 -> Body grows/shrinks to 120 -> ceil(240/120)=2 lines -> height=24.
	// Avatar is 36 > 24 -> Row height = 36. Now test narrower column width=106:
	// Avatar=36, gap=10 -> Body gets 60 -> ceil(240/60)=4 lines -> height=48 > 36!
	canvas := Canvas{size = {106, 200}, elements = elems[:]}
	row_children := [?]Layout_Node{
		layout_element(0, width = layout_fixed(36), height = layout_fixed(36)),
		layout_element(1, grow = 1, shrink = 1),
	}
	col_children := [?]Layout_Node{
		layout_row(row_children[:], gap = 10, align = .Start),
		layout_element(2, width = layout_fixed(100), height = layout_fixed(20)),
	}
	root := layout_column(col_children[:], gap = 8, align = .Stretch)
	testing.expect(t, layout_compute(&canvas, root, wrap_measure))

	lc_expect_rect(t, elems[0].bounds, {0, 0, 36, 36}, "avatar")
	lc_expect_rect(t, elems[1].bounds, {46, 0, 60, 48}, "wrapped body inside flex row")
	// Sibling starts cleanly below wrapped row (48 + 8 = 56), zero overlap!
	lc_expect_rect(t, elems[2].bounds, {0, 56, 100, 20}, "sibling below wrapped row")
}

@(test)
test_layout_compute_rect_and_fractional_determinism :: proc(t: ^testing.T) {
	// Pure determinism at fractional scales/sizes: repeated runs produce bit-identical Rects.
	frac_measure :: proc(user_data: rawptr, el: Canvas_Element, max_width: f32) -> Size {
		scale := (^f32)(user_data)^
		w := f32(len(el.text)) * 7.25 * scale
		h := math.ceil(14 * scale * 1.35)
		if max_width > 0 && w > max_width {
			lines := math.ceil(w / max_width)
			return {max_width, lines * h}
		}
		return {w, h}
	}

	scales := [?]f32{1.0, 1.25, 1.5, 1.75}
	for s in scales {
		scale := s
		elems_a := [?]Canvas_Element{
			{info = {id = 1, role = "a"}, kind = .Label, text = "Fractional scale message one"},
			{info = {id = 2, role = "b"}, kind = .Label, text = "+1 3"},
			{info = {id = 3, role = "c"}, kind = .Label, text = "Ship 2"},
		}
		elems_b := elems_a
		cv_a := Canvas{size = {333.5, 400}, elements = elems_a[:]}
		cv_b := Canvas{size = {333.5, 400}, elements = elems_b[:]}

		wrap_nodes := [?]Layout_Node{layout_element(1), layout_element(2)}
		col_nodes := [?]Layout_Node{
			layout_element(0),
			layout_wrap(wrap_nodes[:], gap = 6 * scale, cross_gap = 4 * scale),
		}
		root := layout_column(col_nodes[:], gap = 8 * scale, padding = layout_padding_all(10 * scale), align = .Stretch)

		sz_a, ok_ma := layout_measure(cv_a, root, avail_width = 250.25, measure = frac_measure, measure_user_data = &scale)
		sz_b, ok_mb := layout_measure(cv_b, root, avail_width = 250.25, measure = frac_measure, measure_user_data = &scale)
		testing.expect(t, ok_ma && ok_mb)
		testing.expect_value(t, sz_a, sz_b)

		target := Rect{x = 12.5, y = 24.75, width = 250.25, height = sz_a.height}
		testing.expect(t, layout_compute_rect(&cv_a, root, target, frac_measure, &scale))
		testing.expect(t, layout_compute_rect(&cv_b, root, target, frac_measure, &scale))
		for i in 0 ..< len(elems_a) {
			testing.expect_value(t, elems_a[i].bounds, elems_b[i].bounds)
			testing.expect(t, elems_a[i].bounds.x >= target.x)
			testing.expect(t, elems_a[i].bounds.y >= target.y)
		}
	}
}
