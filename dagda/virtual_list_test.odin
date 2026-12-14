#+test
#+build !js
package dagda

import "core:math"
import "core:testing"

@(test)
test_virtual_heights_basic_measure_append_prepend_truncate :: proc(t: ^testing.T) {
	vh: Virtual_Heights
	virtual_heights_init(&vh, 10, 40)
	defer virtual_heights_destroy(&vh)

	testing.expect_value(t, virtual_heights_count(&vh), 10)
	testing.expect_value(t, virtual_heights_total(&vh), f64(400))
	testing.expect(t, !virtual_heights_is_measured(&vh, 3))
	testing.expect_value(t, virtual_heights_row_height(&vh, 3), f64(40))
	testing.expect_value(t, virtual_heights_row_y(&vh, 3), f64(120))

	// Measure row 2 = 100 (+60) and row 5 = 20 (-20).
	d2, ch2 := virtual_heights_set_height(&vh, 2, 100)
	testing.expect(t, ch2)
	testing.expect_value(t, d2, f64(60))
	testing.expect(t, virtual_heights_is_measured(&vh, 2))

	d5, ch5 := virtual_heights_set_height(&vh, 5, 20)
	testing.expect(t, ch5)
	testing.expect_value(t, d5, f64(-20))

	// Setting same height again is a no-op.
	d2_again, ch2_again := virtual_heights_set_height(&vh, 2, 100)
	testing.expect(t, !ch2_again)
	testing.expect_value(t, d2_again, f64(0))

	// Expected heights: [40, 40, 100, 40, 40, 20, 40, 40, 40, 40] -> total 440.
	testing.expect_value(t, virtual_heights_total(&vh), f64(440))
	testing.expect_value(t, virtual_heights_row_y(&vh, 0), f64(0))
	testing.expect_value(t, virtual_heights_row_y(&vh, 2), f64(80))
	testing.expect_value(t, virtual_heights_row_y(&vh, 3), f64(180))
	testing.expect_value(t, virtual_heights_row_y(&vh, 6), f64(280))
	testing.expect_value(t, virtual_heights_row_y(&vh, 10), f64(440))

	// Prepend 3 rows with known/mixed heights: [30, 0 (est 40), 70].
	pre := [3]f32{30, 0, 70}
	virtual_heights_prepend_heights(&vh, pre[:])
	testing.expect_value(t, virtual_heights_count(&vh), 13)
	// New visual heights: [30, 40, 70, 40, 40, 100, 40, 40, 20, 40, 40, 40, 40]
	// Total = 140 + 440 = 580.
	testing.expect_value(t, virtual_heights_total(&vh), f64(580))
	testing.expect_value(t, virtual_heights_row_height(&vh, 0), f64(30))
	testing.expect_value(t, virtual_heights_row_height(&vh, 1), f64(40))
	testing.expect(t, !virtual_heights_is_measured(&vh, 1))
	testing.expect_value(t, virtual_heights_row_height(&vh, 2), f64(70))
	testing.expect_value(t, virtual_heights_row_height(&vh, 5), f64(100)) // old row 2 shifted by +3
	testing.expect_value(t, virtual_heights_row_y(&vh, 0), f64(0))
	testing.expect_value(t, virtual_heights_row_y(&vh, 1), f64(30))
	testing.expect_value(t, virtual_heights_row_y(&vh, 2), f64(70))
	testing.expect_value(t, virtual_heights_row_y(&vh, 3), f64(140))
	testing.expect_value(t, virtual_heights_row_y(&vh, 5), f64(220))
	testing.expect_value(t, virtual_heights_row_y(&vh, 6), f64(320))

	// row_at_y across both front and back trees.
	testing.expect_value(t, virtual_heights_row_at_y(&vh, 0), 0)
	testing.expect_value(t, virtual_heights_row_at_y(&vh, 29.9), 0)
	testing.expect_value(t, virtual_heights_row_at_y(&vh, 30), 1)
	testing.expect_value(t, virtual_heights_row_at_y(&vh, 69.9), 1)
	testing.expect_value(t, virtual_heights_row_at_y(&vh, 70), 2)
	testing.expect_value(t, virtual_heights_row_at_y(&vh, 139.9), 2)
	testing.expect_value(t, virtual_heights_row_at_y(&vh, 140), 3)
	testing.expect_value(t, virtual_heights_row_at_y(&vh, 220), 5)
	testing.expect_value(t, virtual_heights_row_at_y(&vh, 319.9), 5)
	testing.expect_value(t, virtual_heights_row_at_y(&vh, 320), 6)

	// Append 2 rows: [55, 0 (est 40)].
	app := [2]f32{55, 0}
	virtual_heights_append_heights(&vh, app[:])
	testing.expect_value(t, virtual_heights_count(&vh), 15)
	testing.expect_value(t, virtual_heights_total(&vh), f64(675))
	testing.expect_value(t, virtual_heights_row_y(&vh, 13), f64(580))
	testing.expect_value(t, virtual_heights_row_y(&vh, 14), f64(635))

	// Clear measured height of a front row (row 0: 30 -> est 40, +10).
	dc, chc := virtual_heights_clear_height(&vh, 0)
	testing.expect(t, chc)
	testing.expect_value(t, dc, f64(10))
	testing.expect(t, !virtual_heights_is_measured(&vh, 0))
	testing.expect_value(t, virtual_heights_total(&vh), f64(685))

	// Truncate tail in back (15 -> 6), then into front (6 -> 2).
	virtual_heights_truncate(&vh, 6)
	testing.expect_value(t, virtual_heights_count(&vh), 6)
	// Remaining: [40, 40, 70, 40, 40, 100] -> 330
	testing.expect_value(t, virtual_heights_total(&vh), f64(330))

	virtual_heights_truncate(&vh, 2)
	testing.expect_value(t, virtual_heights_count(&vh), 2)
	// Remaining: [40, 40] -> 80
	testing.expect_value(t, virtual_heights_total(&vh), f64(80))
	testing.expect_value(t, virtual_heights_row_y(&vh, 1), f64(40))
	testing.expect_value(t, virtual_heights_row_at_y(&vh, 45), 1)
}

@(test)
test_virtual_heights_matches_bruteforce_after_random_ops :: proc(t: ^testing.T) {
	vh: Virtual_Heights
	virtual_heights_init(&vh, 200, 48)
	defer virtual_heights_destroy(&vh)

	ref := make([dynamic]f64)
	defer delete(ref)
	for _ in 0 ..< 200 {
		append(&ref, 48)
	}

	// Deterministic pseudo-random height generator.
	state: u64 = 0x123456789ABCDEF
	next_h :: proc(s: ^u64) -> f32 {
		s^ = s^ * 6364136223846793005 + 1442695040888963407
		return f32(24 + ((s^ >> 32) % 120))
	}

	// Measure scattered rows.
	for i := 0; i < 200; i += 3 {
		h := next_h(&state)
		_, _ = virtual_heights_set_height(&vh, i, h)
		ref[i] = f64(h)
	}

	// Prepend 50 unmeasured rows, then measure half of them.
	virtual_heights_prepend(&vh, 50)
	new_ref := make([dynamic]f64, 0, len(ref) + 50)
	for _ in 0 ..< 50 {
		append(&new_ref, 48)
	}
	append(&new_ref, ..ref[:])
	delete(ref)
	ref = new_ref

	for i := 0; i < 50; i += 2 {
		h := next_h(&state)
		_, _ = virtual_heights_set_height(&vh, i, h)
		ref[i] = f64(h)
	}

	// Append 35 unmeasured rows and measure every 5th.
	virtual_heights_append(&vh, 35)
	for _ in 0 ..< 35 {
		append(&ref, 48)
	}
	for i := len(ref) - 35; i < len(ref); i += 5 {
		h := next_h(&state)
		_, _ = virtual_heights_set_height(&vh, i, h)
		ref[i] = f64(h)
	}

	// Verify every single prefix sum and row_at_y boundary against brute force!
	testing.expect_value(t, virtual_heights_count(&vh), len(ref))
	acc: f64 = 0
	for i in 0 ..< len(ref) {
		got_y := virtual_heights_row_y(&vh, i)
		got_h := virtual_heights_row_height(&vh, i)
		testing.expect(t, math.abs(got_y - acc) < 1e-6)
		testing.expect(t, math.abs(got_h - ref[i]) < 1e-6)
		testing.expect_value(t, virtual_heights_row_at_y(&vh, acc), i)
		testing.expect_value(t, virtual_heights_row_at_y(&vh, acc + ref[i] * 0.5), i)
		testing.expect_value(t, virtual_heights_row_at_y(&vh, acc + ref[i] - 0.01), i)
		acc += ref[i]
	}
	testing.expect(t, math.abs(virtual_heights_total(&vh) - acc) < 1e-6)

	// Verify visible_range across the front/back boundary (row 48..53).
	y48 := virtual_heights_row_y(&vh, 48)
	y52 := virtual_heights_row_y(&vh, 52)
	vis0 := virtual_heights_visible_range(&vh, y48, y52 - y48, overscan = 0)
	testing.expect_value(t, vis0.first, 48)
	testing.expect_value(t, vis0.count, 4) // rows 48, 49, 50, 51
	vis1 := virtual_heights_visible_range(&vh, y48, y52 - y48, overscan = 1)
	testing.expect_value(t, vis1.first, 47)
	testing.expect_value(t, vis1.count, 6) // rows 47..52
}

@(test)
test_scroll_offset_for_span_alignments :: proc(t: ^testing.T) {
	// Viewport 300, content 3000, row at [1000, 1060) (height 60).
	testing.expect_value(t, scroll_offset_for_span(0, 1000, 60, 300, 3000, .Top), f64(1000))
	testing.expect_value(t, scroll_offset_for_span(0, 1000, 60, 300, 3000, .Center), f64(880)) // 1030 - 150
	testing.expect_value(t, scroll_offset_for_span(0, 1000, 60, 300, 3000, .Bottom), f64(760)) // 1060 - 300
	testing.expect_value(t, scroll_offset_for_span(0, 1000, 60, 300, 3000, .Nearest), f64(760))
	// Already visible -> Nearest leaves offset unchanged.
	testing.expect_value(t, scroll_offset_for_span(900, 1000, 60, 300, 3000, .Nearest), f64(900))
	// Clamping at top and bottom.
	testing.expect_value(t, scroll_offset_for_span(500, 10, 40, 300, 3000, .Center), f64(0))
	testing.expect_value(t, scroll_offset_for_span(0, 2960, 40, 300, 3000, .Top), f64(2700))
}

@(test)
test_virtual_heights_100k_rows :: proc(t: ^testing.T) {
	vh: Virtual_Heights
	virtual_heights_init(&vh, 100000, 48)
	defer virtual_heights_destroy(&vh)

	testing.expect_value(t, virtual_heights_count(&vh), 100000)
	testing.expect_value(t, virtual_heights_total(&vh), f64(4800000))

	// Measure a slice near the bottom and near the middle.
	for i in 99980 ..< 100000 {
		_, _ = virtual_heights_set_height(&vh, i, f32(30 + (i % 70)))
	}
	virtual_heights_prepend(&vh, 50)
	virtual_heights_append(&vh, 25)
	testing.expect_value(t, virtual_heights_count(&vh), 100075)

	// Old row 99980 is now at 100030 and retained its measured height!
	testing.expect(t, virtual_heights_is_measured(&vh, 100030))
	testing.expect_value(t, virtual_heights_row_height(&vh, 100030), f64(30 + (99980 % 70)))

	// Visible range at the bottom returns only ~8-12 rows, not 100,075.
	total := virtual_heights_total(&vh)
	vis := virtual_heights_visible_range(&vh, total - 400, 400, overscan = 1)
	testing.expect(t, vis.count > 0 && vis.count <= 20)
	testing.expect_value(t, vis.first + vis.count, 100075)
}
