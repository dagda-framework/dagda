#+test
#+build !js
package dagda

import "core:math"
import "core:testing"

@(private = "file")
approx :: proc(a, b: f32, eps: f32 = 0.01) -> bool {
	return math.abs(a - b) <= eps
}

@(private = "file")
expect_rect :: proc(t: ^testing.T, got, want: Rect, label: string) {
	testing.expectf(
		t,
		approx(got.x, want.x) && approx(got.y, want.y) && approx(got.width, want.width) && approx(got.height, want.height),
		"%s: got %v, want %v",
		label,
		got,
		want,
	)
}

@(test)
test_layout_row_gap_padding_and_align :: proc(t: ^testing.T) {
	elems := [?]Canvas_Element{
		{info = {id = 1, role = "a"}, kind = .Button, text = "A"},
		{info = {id = 2, role = "b"}, kind = .Button, text = "B"},
		{info = {id = 3, role = "c"}, kind = .Button, text = "C"},
	}
	canvas := Canvas{size = {400, 200}, elements = elems[:]}

	items := [?]Layout_Node{
		layout_element(0, width = layout_fixed(60), height = layout_fixed(40)),
		layout_element(1, width = layout_fixed(80), height = layout_fixed(60)),
		layout_element(2, width = layout_fixed(50), height = layout_auto()),
	}

	// Align .Center with padding and gap.
	root := layout_row(items[:], gap = 10, padding = {top = 10, right = 20, bottom = 30, left = 20}, align = .Center)
	testing.expect(t, layout_compute(&canvas, root))
	// inner_x = 20, inner_y = 10, inner_w = 360, inner_h = 160
	expect_rect(t, elems[0].bounds, {20, 10 + 60, 60, 40}, "row center [0]")
	expect_rect(t, elems[1].bounds, {90, 10 + 50, 80, 60}, "row center [1]")
	expect_rect(t, elems[2].bounds, {180, 10 + 80, 50, 0}, "row center [2]")

	// Align .End
	root.align = .End
	testing.expect(t, layout_compute(&canvas, root))
	expect_rect(t, elems[0].bounds, {20, 10 + 120, 60, 40}, "row end [0]")
	expect_rect(t, elems[1].bounds, {90, 10 + 100, 80, 60}, "row end [1]")

	// Align .Stretch stretches .Auto cross-axis child, keeps explicit .Fixed height.
	root.align = .Stretch
	testing.expect(t, layout_compute(&canvas, root))
	expect_rect(t, elems[0].bounds, {20, 10, 60, 40}, "row stretch fixed [0]")
	expect_rect(t, elems[2].bounds, {180, 10, 50, 160}, "row stretch auto [2]")
}

@(test)
test_layout_column_justify_modes :: proc(t: ^testing.T) {
	elems := [?]Canvas_Element{
		{info = {id = 1, role = "a"}, kind = .Label, text = "A"},
		{info = {id = 2, role = "b"}, kind = .Label, text = "B"},
		{info = {id = 3, role = "c"}, kind = .Label, text = "C"},
	}
	canvas := Canvas{size = {200, 300}, elements = elems[:]}
	items := [?]Layout_Node{
		layout_element(0, width = layout_fixed(100), height = layout_fixed(40)),
		layout_element(1, width = layout_fixed(100), height = layout_fixed(40)),
		layout_element(2, width = layout_fixed(100), height = layout_fixed(40)),
	}
	// Total children height = 120, free = 180 (with gap = 0)
	root := layout_column(items[:], align = .Center, justify = .Center)
	testing.expect(t, layout_compute(&canvas, root))
	expect_rect(t, elems[0].bounds, {50, 90, 100, 40}, "col center [0]")
	expect_rect(t, elems[1].bounds, {50, 130, 100, 40}, "col center [1]")
	expect_rect(t, elems[2].bounds, {50, 170, 100, 40}, "col center [2]")

	root.justify = .End
	testing.expect(t, layout_compute(&canvas, root))
	expect_rect(t, elems[0].bounds, {50, 180, 100, 40}, "col end [0]")
	expect_rect(t, elems[2].bounds, {50, 260, 100, 40}, "col end [2]")

	root.justify = .Space_Between
	testing.expect(t, layout_compute(&canvas, root))
	// step_extra = 180 / 2 = 90
	expect_rect(t, elems[0].bounds, {50, 0, 100, 40}, "col space-between [0]")
	expect_rect(t, elems[1].bounds, {50, 130, 100, 40}, "col space-between [1]")
	expect_rect(t, elems[2].bounds, {50, 260, 100, 40}, "col space-between [2]")

	root.justify = .Space_Around
	testing.expect(t, layout_compute(&canvas, root))
	// step_extra = 180 / 3 = 60, start = 30
	expect_rect(t, elems[0].bounds, {50, 30, 100, 40}, "col space-around [0]")
	expect_rect(t, elems[1].bounds, {50, 130, 100, 40}, "col space-around [1]")
	expect_rect(t, elems[2].bounds, {50, 230, 100, 40}, "col space-around [2]")

	root.justify = .Space_Evenly
	testing.expect(t, layout_compute(&canvas, root))
	// step_extra = 180 / 4 = 45, start = 45
	expect_rect(t, elems[0].bounds, {50, 45, 100, 40}, "col space-evenly [0]")
	expect_rect(t, elems[1].bounds, {50, 130, 100, 40}, "col space-evenly [1]")
	expect_rect(t, elems[2].bounds, {50, 215, 100, 40}, "col space-evenly [2]")
}

@(test)
test_layout_percent_grow_shrink_and_minmax :: proc(t: ^testing.T) {
	// 1. Percent sizing + flex grow with max_width clamp and redistribution.
	elems := [?]Canvas_Element{
		{info = {id = 1, role = "a"}, kind = .Rectangle},
		{info = {id = 2, role = "b"}, kind = .Rectangle},
		{info = {id = 3, role = "c"}, kind = .Rectangle},
	}
	canvas := Canvas{size = {400, 100}, elements = elems[:]}
	grow_items := [?]Layout_Node{
		layout_element(0, width = layout_percent(25), height = layout_percent(50)), // 100x50
		layout_element(1, grow = 1, max_width = 100, height = layout_fixed(40)),   // wants 150 -> clamped to 100
		layout_element(2, grow = 1, height = layout_fixed(40)),                    // gets leftover 200
	}
	root := layout_row(grow_items[:], align = .Start)
	testing.expect(t, layout_compute(&canvas, root))
	expect_rect(t, elems[0].bounds, {0, 0, 100, 50}, "percent [0]")
	expect_rect(t, elems[1].bounds, {100, 0, 100, 40}, "grow max-clamped [1]")
	expect_rect(t, elems[2].bounds, {200, 0, 200, 40}, "grow redistributed [2]")

	// 2. Flex shrink with min_width clamp and redistribution.
	shrink_canvas := Canvas{size = {100, 50}, elements = elems[:2]}
	shrink_items := [?]Layout_Node{
		layout_element(0, width = layout_fixed(80), height = layout_fixed(30), shrink = 1, min_width = 60),
		layout_element(1, width = layout_fixed(80), height = layout_fixed(30), shrink = 1),
	}
	shrink_root := layout_row(shrink_items[:])
	testing.expect(t, layout_compute(&shrink_canvas, shrink_root))
	expect_rect(t, elems[0].bounds, {0, 0, 60, 30}, "shrink min-clamped [0]")
	expect_rect(t, elems[1].bounds, {60, 0, 40, 30}, "shrink redistributed [1]")
}

@(test)
test_layout_measured_text_and_nested_containers :: proc(t: ^testing.T) {
	mock_measure :: proc(user_data: rawptr, el: Canvas_Element, max_width: f32) -> Size {
		_ = user_data
		_ = max_width
		// 10px per byte + 20px horizontal padding, 32px height.
		return {width = f32(len(el.text)) * 10 + 20, height = 32}
	}

	elems := [?]Canvas_Element{
		{info = {id = 1, role = "title"}, kind = .Label, text = "Hello"},     // 70x32
		{info = {id = 2, role = "ok"}, kind = .Button, text = "OK"},          // 40x32
		{info = {id = 3, role = "cancel"}, kind = .Button, text = "Cancel"},  // 80x32
	}
	canvas := Canvas{size = {300, 200}, elements = elems[:]}

	btn_children := [?]Layout_Node{
		layout_element(1),
		layout_element(2),
	}
	col_children := [?]Layout_Node{
		layout_element(0),
		layout_row(btn_children[:], gap = 10), // intrinsic size: (40 + 10 + 80) = 130 x 32
	}
	root := layout_column(col_children[:], gap = 16, align = .Center, justify = .Center)

	testing.expect(t, layout_compute(&canvas, root, mock_measure))
	// Total column content height = 32 + 16 + 32 = 80 -> start y = (200 - 80) / 2 = 60
	expect_rect(t, elems[0].bounds, {115, 60, 70, 32}, "measured title")
	// Inner row width = 130 -> start x = (300 - 130) / 2 = 85, y = 60 + 32 + 16 = 108
	expect_rect(t, elems[1].bounds, {85, 108, 40, 32}, "measured ok")
	expect_rect(t, elems[2].bounds, {135, 108, 80, 32}, "measured cancel")
}

@(test)
test_layout_absolute_inside_and_outside_containers :: proc(t: ^testing.T) {
	elems := [?]Canvas_Element{
		{info = {id = 1, role = "flow.a"}, kind = .Button, text = "A"},
		{info = {id = 2, role = "flow.b"}, kind = .Button, text = "B"},
		{info = {id = 3, role = "abs.inside"}, kind = .Label, text = "Badge"},
		{info = {id = 4, role = "abs.outside"}, kind = .Rectangle, bounds = {250, 150, 40, 30}},
	}
	canvas := Canvas{size = {300, 200}, elements = elems[:]}

	inner_children := [?]Layout_Node{
		layout_element(0, width = layout_fixed(50), height = layout_fixed(30)),
		layout_absolute(2, {12, 8, 44, 20}), // relative to inner row, ignored by flow
		layout_element(1, width = layout_fixed(50), height = layout_fixed(30)),
	}
	outer_children := [?]Layout_Node{
		layout_row(inner_children[:], gap = 10, padding = layout_padding_all(5)),
	}
	root := layout_column(outer_children[:], padding = layout_padding_all(20))

	testing.expect(t, layout_compute(&canvas, root))
	// Inner row starts at (20, 20), has padding 5 -> flow children start at (25, 25).
	expect_rect(t, elems[0].bounds, {25, 25, 50, 30}, "flow a")
	expect_rect(t, elems[1].bounds, {85, 25, 50, 30}, "flow b (unaffected by abs sibling)")
	// Absolute child inside inner row is relative to inner row origin (20, 20).
	expect_rect(t, elems[2].bounds, {32, 28, 44, 20}, "abs inside container")
	// Element 3 is outside the layout tree and keeps its explicit canvas bounds.
	expect_rect(t, elems[3].bounds, {250, 150, 40, 30}, "abs outside container")
}

@(test)
test_resolve_canvas_layout_two_scales_and_immutability :: proc(t: ^testing.T) {
	elems := [?]Canvas_Element{
		{info = {id = 1, role = "label"}, kind = .Label, text = "Count"},
		{info = {id = 2, role = "btn"}, kind = .Button, text = "+"},
	}
	canvas := Canvas{size = {200, 100}, elements = elems[:]}
	items := [?]Layout_Node{
		layout_element(0, width = layout_fixed(80), height = layout_fixed(30)),
		layout_element(1, width = layout_fixed(80), height = layout_fixed(30)),
	}
	root := layout_column(items[:], gap = 10, align = .Center, justify = .Center)

	// Scale 1x: viewport == canvas size.
	f1, ok1 := resolve_canvas_layout(canvas, root, {200, 100})
	testing.expect(t, ok1)
	defer frame_destroy(&f1)

	// Scale 2x: viewport == 2 * canvas size.
	f2, ok2 := resolve_canvas_layout(canvas, root, {400, 200})
	testing.expect(t, ok2)
	defer frame_destroy(&f2)

	// Caller's slice must remain untouched.
	expect_rect(t, elems[0].bounds, {0, 0, 0, 0}, "caller slice not mutated")

	e1, found1 := find(f1, 2)
	e2, found2 := find(f2, 2)
	testing.expect(t, found1 && found2)
	// Column height = 30 + 10 + 30 = 70 -> y0 = 15, y1 = 55; x = (200 - 80)/2 = 60.
	expect_rect(t, e1.canvas_bounds, {60, 55, 80, 30}, "1x canvas_bounds")
	expect_rect(t, e1.bounds, {60, 55, 80, 30}, "1x window bounds")
	expect_rect(t, e2.canvas_bounds, {60, 55, 80, 30}, "2x canvas_bounds stable")
	expect_rect(t, e2.bounds, {120, 110, 160, 60}, "2x window bounds scaled")

	// Hit-testing matches resolved bounds at both scales.
	hit1, ok_h1 := hit_test(f1, {100, 70})
	hit2, ok_h2 := hit_test(f2, {200, 140})
	testing.expect(t, ok_h1 && hit1 == 2)
	testing.expect(t, ok_h2 && hit2 == 2)
}

@(test)
test_layout_validation_and_many_children :: proc(t: ^testing.T) {
	elems := [?]Canvas_Element{
		{info = {id = 1, role = "only"}, kind = .Label, text = "Only"},
	}
	canvas := Canvas{size = {100, 100}, elements = elems[:]}

	// Out-of-range element index fails cleanly.
	bad_items := [?]Layout_Node{layout_element(1)}
	testing.expect(t, !layout_compute(&canvas, layout_row(bad_items[:])))
	neg_items := [?]Layout_Node{layout_element(-1)}
	testing.expect(t, !layout_compute(&canvas, layout_row(neg_items[:])))

	// Many (> LAYOUT_STACK_CAP) flow children exercise heap path with no leaks.
	N :: 24
	many_elems: [N]Canvas_Element
	many_nodes: [N]Layout_Node
	for i in 0 ..< N {
		many_elems[i] = {info = {id = Object_Id(i + 1), role = "item"}, kind = .Rectangle}
		many_nodes[i] = layout_element(i, grow = 1, height = layout_fixed(10))
	}
	many_canvas := Canvas{size = {240, 20}, elements = many_elems[:]}
	testing.expect(t, layout_compute(&many_canvas, layout_row(many_nodes[:])))
	for i in 0 ..< N {
		expect_rect(t, many_elems[i].bounds, {f32(i) * 10, 0, 10, 10}, "many child")
	}
}

@(test)
test_layout_width_dependent_measure_hints :: proc(t: ^testing.T) {
	// Natural single-line size is 240x10; wraps into ceil(240 / max_width) lines of 10px when constrained.
	wrap_measure :: proc(user_data: rawptr, el: Canvas_Element, max_width: f32) -> Size {
		_ = el
		if user_data != nil {
			(^f32)(user_data)^ = max_width
		}
		if max_width > 0 && max_width < 240 {
			lines := math.ceil(240 / max_width)
			return {width = max_width, height = lines * 10}
		}
		return {width = 240, height = 10}
	}

	// 1. Fixed width (60) inside 300-wide column measures height at max_width=60 -> 60x40.
	{
		els := [?]Canvas_Element{{info = {id = 1, role = "p"}, kind = .Label, text = "wrapped"}}
		cv := Canvas{size = {300, 200}, elements = els[:]}
		last_hint: f32 = -1
		children := [?]Layout_Node{layout_element(0, width = layout_fixed(60))}
		testing.expect(t, layout_compute(&cv, layout_column(children[:]), wrap_measure, &last_hint))
		testing.expect(t, approx(last_hint, 60))
		expect_rect(t, els[0].bounds, {0, 0, 60, 40}, "fixed width wrap in column")
	}

	// 2. Percent width (20% of 300 = 60) inside 300-wide column measures height at 60 -> 60x40.
	{
		els := [?]Canvas_Element{{info = {id = 1, role = "p"}, kind = .Label, text = "wrapped"}}
		cv := Canvas{size = {300, 200}, elements = els[:]}
		children := [?]Layout_Node{layout_element(0, width = layout_percent(20))}
		testing.expect(t, layout_compute(&cv, layout_column(children[:]), wrap_measure))
		expect_rect(t, els[0].bounds, {0, 0, 60, 40}, "percent width wrap in column")
	}

	// 3. Auto width with max_width=60 inside 300-wide column measures height at 60 -> 60x40.
	{
		els := [?]Canvas_Element{{info = {id = 1, role = "p"}, kind = .Label, text = "wrapped"}}
		cv := Canvas{size = {300, 200}, elements = els[:]}
		children := [?]Layout_Node{layout_element(0, max_width = 60)}
		testing.expect(t, layout_compute(&cv, layout_column(children[:]), wrap_measure))
		expect_rect(t, els[0].bounds, {0, 0, 60, 40}, "max_width wrap in column")
	}

	// 4. Stretch alignment in a 60-wide column measures height at 60 -> 60x40.
	{
		els := [?]Canvas_Element{{info = {id = 1, role = "p"}, kind = .Label, text = "wrapped"}}
		cv := Canvas{size = {60, 200}, elements = els[:]}
		children := [?]Layout_Node{layout_element(0)}
		testing.expect(t, layout_compute(&cv, layout_column(children[:], align = .Stretch), wrap_measure))
		expect_rect(t, els[0].bounds, {0, 0, 60, 40}, "stretch wrap in column")
	}

	// 5. Nested padded column (width=80, padding=10 -> inner 60) inside 300-wide column.
	{
		els := [?]Canvas_Element{
			{info = {id = 1, role = "p"}, kind = .Label, text = "wrapped"},
			{info = {id = 2, role = "after"}, kind = .Button, text = "OK"},
		}
		cv := Canvas{size = {300, 200}, elements = els[:]}
		inner := [?]Layout_Node{layout_element(0)}
		outer := [?]Layout_Node{
			layout_column(inner[:], padding = layout_padding_all(10), width = layout_fixed(80)),
			layout_element(1, width = layout_fixed(80), height = layout_fixed(20)),
		}
		testing.expect(t, layout_compute(&cv, layout_column(outer[:]), wrap_measure))
		expect_rect(t, els[0].bounds, {10, 10, 60, 40}, "nested column wrapped child")
		expect_rect(t, els[1].bounds, {0, 60, 80, 20}, "sibling after nested wrapped column")
	}

	// 6. Unconstrained Auto child inside a Row keeps natural sizing (max_width=0 -> 240x10).
	{
		els := [?]Canvas_Element{{info = {id = 1, role = "p"}, kind = .Label, text = "natural"}}
		cv := Canvas{size = {300, 200}, elements = els[:]}
		last_hint: f32 = -1
		children := [?]Layout_Node{layout_element(0)}
		testing.expect(t, layout_compute(&cv, layout_row(children[:]), wrap_measure, &last_hint))
		expect_rect(t, els[0].bounds, {0, 0, 240, 10}, "unconstrained natural row child")
	}

	// 7. Row child with Percent width (20% of 300 = 60) measures height at 60 (not 12).
	{
		els := [?]Canvas_Element{{info = {id = 1, role = "p"}, kind = .Label, text = "row-pct"}}
		cv := Canvas{size = {300, 200}, elements = els[:]}
		last_hint: f32 = -1
		children := [?]Layout_Node{layout_element(0, width = layout_percent(20))}
		testing.expect(t, layout_compute(&cv, layout_row(children[:]), wrap_measure, &last_hint))
		testing.expect(t, approx(last_hint, 60))
		expect_rect(t, els[0].bounds, {0, 0, 60, 40}, "row percent child")
	}

	// 8. Row child with flex-shrunk Fixed width (120 shrunk to 60) measures height at 60.
	{
		els := [?]Canvas_Element{{info = {id = 1, role = "p"}, kind = .Label, text = "row-shrink"}}
		cv := Canvas{size = {60, 200}, elements = els[:]}
		last_hint: f32 = -1
		children := [?]Layout_Node{layout_element(0, width = layout_fixed(120), shrink = 1)}
		testing.expect(t, layout_compute(&cv, layout_row(children[:]), wrap_measure, &last_hint))
		testing.expect(t, approx(last_hint, 60))
		expect_rect(t, els[0].bounds, {0, 0, 60, 40}, "row flex-shrunk fixed child")
	}

	// 9. Absolute child with Percent width (20% of 300 = 60) measures height at 60 (not 12).
	{
		els := [?]Canvas_Element{{info = {id = 1, role = "p"}, kind = .Label, text = "abs-pct"}}
		cv := Canvas{size = {300, 200}, elements = els[:]}
		last_hint: f32 = -1
		abs_node := Layout_Node{
			kind          = .Element,
			position      = .Absolute,
			element_index = 0,
			width         = layout_percent(20),
			bounds        = {10, 15, 0, 0},
		}
		children := [?]Layout_Node{abs_node}
		testing.expect(t, layout_compute(&cv, layout_column(children[:]), wrap_measure, &last_hint))
		testing.expect(t, approx(last_hint, 60))
		expect_rect(t, els[0].bounds, {10, 15, 60, 40}, "absolute percent child")
	}
}
