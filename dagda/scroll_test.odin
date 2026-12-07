#+test
#+build !js
package dagda

import "core:testing"

@(test)
test_scroll_clamp_and_reveal_rect :: proc(t: ^testing.T) {
	content := Size{width = 400, height = 3200}
	viewport := Size{width = 400, height = 320}

	mx := scroll_max_offset(content, viewport)
	testing.expect_value(t, mx.x, f32(0))
	testing.expect_value(t, mx.y, f32(2880))

	c1 := scroll_clamp_offset({-20, 5000}, content, viewport)
	testing.expect_value(t, c1.x, f32(0))
	testing.expect_value(t, c1.y, f32(2880))

	// Already visible target -> offset unchanged.
	same := scroll_offset_for_rect({0, 100}, {0, 150, 400, 32}, viewport, content)
	testing.expect_value(t, same.y, f32(100))

	// Target below viewport -> scrolls minimally to align bottom edge.
	down := scroll_offset_for_rect({0, 0}, {0, 640, 400, 32}, viewport, content)
	testing.expect_value(t, down.y, f32(352)) // 640 + 32 - 320

	// Target above viewport -> scrolls minimally to align top edge.
	up := scroll_offset_for_rect({0, 500}, {0, 128, 400, 32}, viewport, content)
	testing.expect_value(t, up.y, f32(128))
}

@(test)
test_virtual_row_range_and_id_lookup :: proc(t: ^testing.T) {
	// 10,000 rows * 32px = 320,000px; viewport 320px (10 rows visible).
	r0 := virtual_row_range(0, 320, 10000, 32, overscan = 1)
	testing.expect_value(t, r0.first, 0)
	testing.expect_value(t, r0.count, 11) // 0..10
	testing.expect_value(t, r0.total_height, f32(320000))

	// Scroll to row 9,000 (y = 288,000).
	r9000 := virtual_row_range(288000, 320, 10000, 32, overscan = 1)
	testing.expect_value(t, r9000.first, 8999)
	testing.expect_value(t, r9000.count, 12) // 8999..9010
	testing.expect(t, r9000.first <= 9000 && 9000 < r9000.first + r9000.count)

	// Stable ID lookup for row 9,000.
	spec := Virtual_List_Spec{
		row_count    = 10000,
		row_height   = 32,
		first_row_id = Object_Id(1000),
		has_row_ids  = true,
	}
	idx, ok := virtual_row_index_for_id(spec, Object_Id(10000))
	testing.expect(t, ok)
	testing.expect_value(t, idx, 9000)

	_, bad := virtual_row_index_for_id(spec, Object_Id(999))
	testing.expect(t, !bad)
	_, bad2 := virtual_row_index_for_id(spec, Object_Id(11000))
	testing.expect(t, !bad2)

	// Noncontiguous reordered stable IDs via row_index_of take precedence over first_row_id.
	ids := [3]Object_Id{Object_Id(9001), Object_Id(42), Object_Id(777)}
	custom := Virtual_List_Spec{
		row_count       = len(ids),
		row_height      = 32,
		row_lookup_data = &ids,
		row_index_of    = proc(data: rawptr, id: Object_Id) -> (int, bool) {
			arr := (^[3]Object_Id)(data)
			for item, i in arr^ {
				if item == id { return i, true }
			}
			return 0, false
		},
	}
	i_42, ok_42 := virtual_row_index_for_id(custom, Object_Id(42))
	testing.expect(t, ok_42)
	testing.expect_value(t, i_42, 1)
	// Swap rows 0 and 1 -> stable ID 42 now resolves to row 0.
	ids[0], ids[1] = ids[1], ids[0]
	i_42_after, ok_42_after := virtual_row_index_for_id(custom, Object_Id(42))
	testing.expect(t, ok_42_after)
	testing.expect_value(t, i_42_after, 0)
}

@(test)
test_hit_test_respects_scroll_clip :: proc(t: ^testing.T) {
	els := [2]Canvas_Element{
		{info = {id = 1, role = "row"}, kind = .Button, text = "Row 0", bounds = {10, 10, 100, 40}},
		{info = {id = 2, role = "row"}, kind = .Button, text = "Row 1", bounds = {10, 50, 100, 40}},
	}
	frame, ok := resolve_canvas({size = {200, 200}, elements = els[:]}, {200, 200})
	testing.expect(t, ok)
	defer frame_destroy(&frame)

	// Clip both rows to y in [10, 60).
	frame.elements[0].has_clip = true
	frame.elements[0].clip_window = {10, 10, 100, 50}
	frame.elements[1].has_clip = true
	frame.elements[1].clip_window = {10, 10, 100, 50}

	// Inside clip on Row 1 (y=55) -> hits Row 1.
	id_in, hit_in := hit_test(frame, {50, 55})
	testing.expect(t, hit_in)
	testing.expect_value(t, id_in, Object_Id(2))

	// Outside clip on Row 1 (y=65, still inside Row 1's unclipped bounds [50, 90)) -> misses!
	_, hit_out := hit_test(frame, {50, 65})
	testing.expect(t, !hit_out)
}
