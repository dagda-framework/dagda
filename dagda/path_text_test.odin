#+test
package dagda

import "core:math"
import "core:mem"
import "core:testing"

@(private = "file")
approx :: proc(t: ^testing.T, got, want, tol: f32, what: string) {
	testing.expectf(t, math.abs(got - want) <= tol, "%s: got %v want %v (tol %v)", what, got, want, tol)
}

@(private = "file")
circle :: proc(r: f32, start: f32 = 0, sweep: f32 = 360) -> Text_Path {
	return Path_Arc{center = {0, 0}, radii = {r, r}, start = start, sweep = sweep}
}

@(test)
test_path_sampling_circle_ellipse_arc :: proc(t: ^testing.T) {
	approx(t, path_length(circle(50)), 2 * math.PI * 50, 0.05, "circle length")
	// Ellipse length is between the two circle bounds.
	ell := Text_Path(Path_Arc{center = {0, 0}, radii = {80, 40}, start = 0, sweep = 360})
	el := path_length(ell)
	testing.expect(t, el > 2 * math.PI * 40 && el < 2 * math.PI * 80)
	p, tan, ok := path_point(ell, 0)
	testing.expect(t, ok)
	approx(t, p.x, 80, 0.01, "ellipse start x")
	approx(t, p.y, 0, 0.01, "ellipse start y")
	// Both sweeps of a 90-degree arc end at mirror points.
	pa, _, _ := path_point(Path_Arc{center = {0, 0}, radii = {50, 50}, start = 0, sweep = 90}, 25 * math.PI / 2 * 2)
	_ = pa
	a1, _, _ := path_point(Path_Arc{center = {0, 0}, radii = {50, 50}, start = 0, sweep = 90}, path_length(Path_Arc{center = {0, 0}, radii = {50, 50}, start = 0, sweep = 90}))
	a2, _, _ := path_point(Path_Arc{center = {0, 0}, radii = {50, 50}, start = 0, sweep = -90}, path_length(Path_Arc{center = {0, 0}, radii = {50, 50}, start = 0, sweep = -90}))
	approx(t, a1.x, 0, 0.05, "sweep +90 end x")
	approx(t, a1.y, 50, 0.05, "sweep +90 end y")
	approx(t, a2.x, 0, 0.05, "sweep -90 end x")
	approx(t, a2.y, -50, 0.05, "sweep -90 end y")
	// At the bottom point of the circle (quarter length, canvas y
	// down) the tangent points in -x.
	_, tan_top, _ := path_point(circle(50), path_length(circle(50)) / 4)
	approx(t, tan_top, 180, 0.5, "tangent at quarter")
	// Degenerate paths have no points.
	_, _, ok2 := path_point(Path_Arc{center = {0, 0}, radii = {0, 50}, start = 0, sweep = 90}, 0)
	testing.expect(t, !ok2)
	testing.expect_value(t, path_length(Path_Polyline{points = {{1, 1}}}), f32(0))
}

@(test)
test_path_sampling_cubic_polyline :: proc(t: ^testing.T) {
	line := Text_Path(Path_Cubic{p0 = {0, 0}, p1 = {10, 0}, p2 = {20, 0}, p3 = {30, 0}})
	approx(t, path_length(line), 30, 0.01, "straight cubic length")
	p, tan, ok := path_point(line, 15)
	testing.expect(t, ok)
	approx(t, p.x, 15, 0.05, "cubic mid x")
	approx(t, tan, 0, 0.5, "cubic mid tangent")
	arch := Text_Path(Path_Cubic{p0 = {0, 0}, p1 = {0, 40}, p2 = {40, 40}, p3 = {40, 0}})
	pm, tanm, _ := path_point(arch, path_length(arch) / 2)
	approx(t, pm.x, 20, 0.5, "arch mid x")
	approx(t, pm.y, 30, 0.5, "arch mid y")
	approx(t, tanm, 0, 2, "arch mid tangent")

	open := Text_Path(Path_Polyline{points = {{0, 0}, {30, 0}, {30, 40}}})
	approx(t, path_length(open), 70, 0.001, "polyline length")
	closed := Text_Path(Path_Polyline{points = {{0, 0}, {30, 0}, {30, 40}}, closed = true})
	testing.expect(t, path_length(closed) > 70)
	jp, jt, _ := path_point(open, 30 + 20)
	approx(t, jp.x, 30, 0.01, "joint x")
	approx(t, jp.y, 20, 0.01, "past joint y")
	approx(t, jt, 90, 0.5, "second segment tangent")
	// Distances clamp to both ends.
	c0, _, _ := path_point(open, -5)
	approx(t, c0.x, 0, 0.001, "clamp start")
	c1, _, _ := path_point(open, 999)
	approx(t, c1.y, 40, 0.001, "clamp end")
}

@(private = "file")
four_clusters :: proc() -> (clusters: [4]Path_Cluster, glyphs: [4]Path_Glyph) {
	for i in 0 ..< 4 {
		clusters[i] = {start = i * 2, end = i * 2 + 2, x0 = f32(i) * 20, x1 = f32(i) * 20 + 20}
		glyphs[i] = {cluster = i, x = f32(i) * 20}
	}
	return
}

@(test)
test_path_text_align_offset_side :: proc(t: ^testing.T) {
	clusters, glyphs := four_clusters()
	path := circle(100)
	L := path_length(path)

	layout, ok := path_text_layout(path, clusters[:], glyphs[:], 80, {align = .Start}, context.temp_allocator)
	testing.expect(t, ok)
	defer path_text_layout_destroy(&layout, context.temp_allocator)
	testing.expect_value(t, len(layout.placements), 4)
	// The first glyph pen sits at the cluster start: on the circle
	// (radius 100) at about angle 0 (its centre is anchored 10pt along
	// and the pen rotated back by the shaped offset).
	r0 := math.sqrt(layout.placements[0].pos.x * layout.placements[0].pos.x + layout.placements[0].pos.y * layout.placements[0].pos.y)
	approx(t, r0, 100, 0.6, "start pen radius")
	a0 := math.atan2(f64(layout.placements[0].pos.y), f64(layout.placements[0].pos.x)) * math.DEG_PER_RAD
	approx(t, f32(a0), 0, 0.6, "start pen angle")

	centered, _ := path_text_layout(path, clusters[:], glyphs[:], 80, {align = .Center}, context.temp_allocator)
	defer path_text_layout_destroy(&centered, context.temp_allocator)
	want_s := (L - 80) / 2 + 10
	// Distance of the first placement from the path start point (100, 0)
	// along the circle is want_s; recover via its angle.
	got_ang := math.atan2(centered.placements[0].pos.y, centered.placements[0].pos.x) * math.DEG_PER_RAD
	approx(t, got_ang, f32(want_s / 100 * math.DEG_PER_RAD), 6, "center angle (pen rotated back from centre)")

	ended, _ := path_text_layout(path, clusters[:], glyphs[:], 80, {align = .End, start_offset = 5}, context.temp_allocator)
	defer path_text_layout_destroy(&ended, context.temp_allocator)
	end_ang := math.atan2(ended.placements[3].pos.y, ended.placements[3].pos.x) * math.DEG_PER_RAD
	approx(t, end_ang, f32((L - 5 - 10) / 100 * math.DEG_PER_RAD - 360), 6, "end angle (wrapped, pen offset)")

	inside, _ := path_text_layout(path, clusters[:], glyphs[:], 80, {align = .Start, side = .Inside}, context.temp_allocator)
	defer path_text_layout_destroy(&inside, context.temp_allocator)
	approx(t, inside.placements[0].angle, layout.placements[0].angle + 180 - 360, 0.5, "inside adds 180")
}

@(test)
test_path_text_overflow_clip_squeeze :: proc(t: ^testing.T) {
	path := circle(10) // length ~62.8
	clusters, glyphs := four_clusters() // width 80 > path

	clipped, ok := path_text_layout(path, clusters[:], glyphs[:], 80, {align = .Start, overflow = .Clip}, context.temp_allocator)
	testing.expect(t, ok)
	defer path_text_layout_destroy(&clipped, context.temp_allocator)
	testing.expect(t, clipped.clipped)
	testing.expect(t, len(clipped.placements) < 4, "clip drops past-the-end clusters")

	squeezed, _ := path_text_layout(path, clusters[:], glyphs[:], 80, {align = .Start, overflow = .Squeeze}, context.temp_allocator)
	defer path_text_layout_destroy(&squeezed, context.temp_allocator)
	testing.expect(t, !squeezed.clipped)
	testing.expect_value(t, len(squeezed.placements), 4)
	approx(t, squeezed.scale, path_length(path) / 80, 0.001, "squeeze scale")
	approx(t, squeezed.placed_width, path_length(path), 0.001, "squeezed width")
}

@(test)
test_path_text_glyph_offsets_and_ink :: proc(t: ^testing.T) {
	// One cluster, 12 wide, with two glyphs 6 apart (offsets preserved).
	clusters := [1]Path_Cluster{{start = 0, end = 2, x0 = 0, x1 = 12}}
	glyphs := [2]Path_Glyph{
		{cluster = 0, x = 0, ink = {x = 0, y = -10, width = 8, height = 10}},
		{cluster = 0, x = 6},
	}
	layout, ok := path_text_layout(circle(1000), clusters[:], glyphs[:], 12, {align = .Start, line_height = 20}, context.temp_allocator)
	testing.expect(t, ok)
	defer path_text_layout_destroy(&layout, context.temp_allocator)
	testing.expect_value(t, len(layout.placements), 2)
	d := math.sqrt(
		(layout.placements[1].pos.x - layout.placements[0].pos.x) * (layout.placements[1].pos.x - layout.placements[0].pos.x) +
		(layout.placements[1].pos.y - layout.placements[0].pos.y) * (layout.placements[1].pos.y - layout.placements[0].pos.y))
	approx(t, d, 6, 0.05, "glyph spacing preserved")
	// At the path start (angle 0, tangent +90deg in canvas coords), the
	// 8x10 ink rotates to about 10 wide, 8 tall.
	approx(t, layout.placements[0].ink.width, 10, 0.3, "rotated ink width")
	approx(t, layout.placements[0].ink.height, 8, 0.3, "rotated ink height")
	testing.expect(t, layout.ink.width >= layout.placements[0].ink.width)

	// Deterministic: a second identical layout is byte-identical.
	again, _ := path_text_layout(circle(1000), clusters[:], glyphs[:], 12, {align = .Start, line_height = 20}, context.temp_allocator)
	defer path_text_layout_destroy(&again, context.temp_allocator)
	testing.expect_value(t, again.placements[0], layout.placements[0])
	testing.expect_value(t, again.ink, layout.ink)
}

@(test)
test_path_arc_negative_sweep_tangent :: proc(t: ^testing.T) {
	// start=0, sweep=-90: the point travels upward (canvas y-down),
	// so tangents are the positive-sweep derivatives reversed.
	neg := Text_Path(Path_Arc{center = {0, 0}, radii = {50, 50}, start = 0, sweep = -90})
	p0, tan0, ok := path_point(neg, 0)
	testing.expect(t, ok)
	approx(t, p0.x, 50, 0.05, "neg start x")
	approx(t, tan0, -90, 0.5, "neg start tangent points up")
	L := path_length(neg)
	pend, tan_end, _ := path_point(neg, L)
	approx(t, pend.x, 0, 0.05, "neg end x")
	approx(t, pend.y, -50, 0.05, "neg end y")
	approx(t, tan_end, 180, 0.5, "neg end tangent")
	// An ellipse with negative sweep also reports the reversed tangent.
	ell_neg := Text_Path(Path_Arc{center = {0, 0}, radii = {80, 40}, start = 0, sweep = -360})
	_, etan, _ := path_point(ell_neg, 0)
	approx(t, etan, -90, 0.5, "ellipse neg start tangent")
	ell_pos := Text_Path(Path_Arc{center = {0, 0}, radii = {80, 40}, start = 0, sweep = 360})
	_, ptan, _ := path_point(ell_pos, 0)
	approx(t, ptan, 90, 0.5, "ellipse pos start tangent")
}

// A counting/failing allocator pair for ownership tests.
@(private = "file")
Count_State :: struct {
	allocs:  int,
	allowed: int, // < 0 means unlimited
}

@(private = "file")
count_alloc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	st := (^Count_State)(data)
	switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		st.allocs += 1
		if st.allowed == 0 {
			return nil, .Out_Of_Memory
		}
		if st.allowed > 0 {
			st.allowed -= 1
		}
	case .Free, .Free_All, .Query_Info, .Query_Features:
	}
	base := context.allocator
	return base.procedure(base.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
test_path_text_scratch_once_and_allocation_failure :: proc(t: ^testing.T) {
	// 200 glyphs still need only a handful of allocations: the sampling
	// table is built once per layout, not once per glyph.
	clusters := make([]Path_Cluster, 200, context.temp_allocator)
	glyphs := make([]Path_Glyph, 200, context.temp_allocator)
	for i in 0 ..< 200 {
		clusters[i] = {start = i, end = i + 1, x0 = f32(i) * 5, x1 = f32(i) * 5 + 5}
		glyphs[i] = {cluster = i, x = f32(i) * 5}
	}
	path := circle(1000)

	counting: Count_State = {allowed = -1}
	alloc := mem.Allocator{procedure = count_alloc, data = &counting}
	layout, ok := path_text_layout(path, clusters, glyphs, 1000, {align = .Start}, alloc)
	testing.expect(t, ok)
	testing.expect_value(t, len(layout.placements), 200)
	path_text_layout_destroy(&layout, alloc)
	testing.expectf(t, counting.allocs <= 16, "layout made %d allocations for 200 glyphs (per-glyph sampling would need >= 200)", counting.allocs)

	// Scratch allocation failure: no partial success, nothing placed.
	failing: Count_State = {allowed = 0}
	falloc := mem.Allocator{procedure = count_alloc, data = &failing}
	bad, ok2 := path_text_layout(path, clusters, glyphs, 1000, {align = .Start}, falloc)
	testing.expect(t, !ok2)
	testing.expect(t, bad.placements == nil)
	// Output allocation failure (tables succeed, output cannot grow).
	failing2: Count_State = {allowed = 2}
	falloc2 := mem.Allocator{procedure = count_alloc, data = &failing2}
	bad2, ok3 := path_text_layout(path, clusters, glyphs, 1000, {align = .Start}, falloc2)
	testing.expect(t, !ok3)
	testing.expect(t, bad2.placements == nil)
}

@(test)
test_path_text_tracking_allocator_ownership :: proc(t: ^testing.T) {
	// With a tracking allocator, every result (full, squeezed, and
	// clipped-to-empty) frees exactly what it allocated.
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	alloc := mem.tracking_allocator(&track)

	clusters, glyphs := four_clusters()
	full, ok := path_text_layout(circle(100), clusters[:], glyphs[:], 80, {align = .Start}, alloc)
	testing.expect(t, ok)
	path_text_layout_destroy(&full, alloc)
	testing.expect_value(t, len(track.allocation_map), 0)

	// All four clusters clip away on a tiny path: empty result, no leak.
	empty, ok2 := path_text_layout(circle(1), clusters[:], glyphs[:], 80, {align = .End, overflow = .Clip}, alloc)
	testing.expect(t, ok2)
	testing.expect_value(t, len(empty.placements), 0)
	path_text_layout_destroy(&empty, alloc)
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

@(test)
test_path_ownership_degenerate_and_nil :: proc(t: ^testing.T) {
	// An all-identical closed polyline is degenerate (length 0): the
	// layout refuses it and frees the sampled points it allocated.
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	a := mem.tracking_allocator(&track)
	pts := [?]Point{{5, 5}, {5, 5}}
	path := Text_Path(Path_Polyline{points = pts[:], closed = true})
	_, ok := path_text_layout(path, nil, nil, 0, {}, a)
	testing.expect(t, !ok)
	testing.expect_value(t, len(track.allocation_map), 0)

	// path_length frees its sampled points even through a tracking
	// temp allocator.
	{
		prev_temp := context.temp_allocator
		context.temp_allocator = a
		arc := Text_Path(Path_Arc{center = {0, 0}, radii = {5, 5}, start = 0, sweep = 360})
		_ = path_length(arc)
		context.temp_allocator = prev_temp
	}
	testing.expect_value(t, len(track.allocation_map), 0)

	// Refused allocations never index the failed slice: a closed
	// polyline under nil_allocator fails cleanly.
	_, ok2 := path_text_layout(path, nil, nil, 0, {}, mem.nil_allocator())
	testing.expect(t, !ok2)
	{
		prev_temp := context.temp_allocator
		context.temp_allocator = mem.nil_allocator()
		testing.expect_value(t, path_length(path), f32(0))
		context.temp_allocator = prev_temp
	}
}

@(test)
test_path_long_polyline_lookup :: proc(t: ^testing.T) {
	// 2000-point polyline: lookups go through the cumulative table and
	// stay exact at segment joints (the search is a lower-bound, not a
	// per-glyph scan).
	pts := make([]Point, 2000, context.temp_allocator)
	for i in 0 ..< 2000 {
		pts[i] = {f32(i), f32(i % 7)}
	}
	path := Text_Path(Path_Polyline{points = pts[:]})
	total := path_length(path)
	testing.expect(t, total > 1999)
	for i in 1 ..< 2000 {
		d := path_length(Text_Path(Path_Polyline{points = pts[:i + 1]}))
		p, _, ok := path_point(path, d)
		testing.expect(t, ok)
		if math.abs(p.x - f32(i)) > 0.01 || math.abs(p.y - f32(i % 7)) > 0.01 {
			testing.expectf(t, false, "joint %d: got (%v, %v)", i, p.x, p.y)
			return
		}
	}
}

@(private = "file")
line_clusters :: proc(count: int, width: f32, allocator := context.temp_allocator) -> (clusters: []Path_Cluster, glyphs: []Path_Glyph) {
	clusters = make([]Path_Cluster, count, allocator)
	glyphs = make([]Path_Glyph, count, allocator)
	for i in 0 ..< count {
		clusters[i] = {start = i, end = i + 1, x0 = f32(i) * width, x1 = f32(i + 1) * width}
		glyphs[i] = {cluster = i, x = f32(i) * width + width / 2, ink = {width = 1, height = 1}}
	}
	return
}

@(test)
test_path_text_offset_squeeze_and_align_window :: proc(t: ^testing.T) {
	pts := [?]Point{{0, 0}, {100, 0}}
	path := Text_Path(Path_Polyline{points = pts[:]})
	clusters, glyphs := line_clusters(10, 12)

	// Offset 60 on a 100pt path leaves a 40pt span: squeezing 120pt
	// into it gives centres 62, 66, ..., 98 in every alignment (the
	// run fills the window exactly and never piles at the endpoint).
	for align in ([?]Path_Text_Align{.Start, .Center, .End}) {
		layout, ok := path_text_layout(path, clusters, glyphs, 120,
			{align = align, start_offset = 60, overflow = .Squeeze}, context.temp_allocator)
		testing.expect(t, ok)
		defer path_text_layout_destroy(&layout, context.temp_allocator)
		testing.expect_value(t, len(layout.placements), 10)
		approx(t, layout.scale, f32(1) / 3, 0.0001, "offset squeeze scale")
		approx(t, layout.placed_width, 40, 0.001, "offset squeeze placed width")
		for placement, i in layout.placements {
			approx(t, placement.pos.x, 62 + f32(i) * 4, 0.001, "offset squeeze centre")
			if i > 0 {
				testing.expect(t, placement.pos.x > layout.placements[i - 1].pos.x, "centres must not pile")
			}
		}
	}

	// Without squeezing, alignment distributes only the span after the
	// offset: first centres are 20 (Start), 25 (Center), 30 (End).
	align_cases := [?]struct {
		align: Path_Text_Align,
		first: f32,
	}{{.Start, 20}, {.Center, 25}, {.End, 30}}
	clusters4, glyphs4 := line_clusters(4, 20)
	for c in align_cases {
		layout, ok := path_text_layout(path, clusters4, glyphs4, 80,
			{align = c.align, start_offset = 10, overflow = .Clip}, context.temp_allocator)
		testing.expect(t, ok)
		defer path_text_layout_destroy(&layout, context.temp_allocator)
		testing.expect_value(t, len(layout.placements), 4)
		approx(t, layout.placements[0].pos.x, c.first, 0.001, "offset align first centre")
		testing.expect(t, layout.placements[3].pos.x <= 100, "offset align stays in span")
	}
}

@(test)
test_path_text_offset_out_of_range :: proc(t: ^testing.T) {
	pts := [?]Point{{0, 0}, {100, 0}}
	path := Text_Path(Path_Polyline{points = pts[:]})
	clusters, glyphs := line_clusters(10, 12)

	// A negative offset clamps to the path start.
	layout, ok := path_text_layout(path, clusters, glyphs, 120,
		{start_offset = -20, overflow = .Squeeze}, context.temp_allocator)
	testing.expect(t, ok)
	defer path_text_layout_destroy(&layout, context.temp_allocator)
	approx(t, layout.placements[0].pos.x, 5, 0.001, "negative offset clamps")
	approx(t, layout.placements[9].pos.x, 95, 0.001, "negative offset last centre")

	// At or beyond the end there is no span: Squeeze refuses
	// positive-width text instead of scaling to the endpoint, and a
	// non-finite offset is invalid. Clip still succeeds with every
	// centre outside the window clipped away.
	for off in ([?]f32{100, 1000}) {
		bad, ok2 := path_text_layout(path, clusters, glyphs, 120,
			{start_offset = off, overflow = .Squeeze}, context.temp_allocator)
		testing.expect(t, !ok2)
		testing.expect(t, bad.placements == nil)
	}
	bad_nan, ok3 := path_text_layout(path, clusters, glyphs, 120,
		{start_offset = math.nan_f32(), overflow = .Squeeze}, context.temp_allocator)
	testing.expect(t, !ok3)
	testing.expect(t, bad_nan.placements == nil)

	empty, ok4 := path_text_layout(path, clusters, glyphs, 120,
		{start_offset = 100, overflow = .Clip}, context.temp_allocator)
	testing.expect(t, ok4)
	defer path_text_layout_destroy(&empty, context.temp_allocator)
	testing.expect(t, empty.clipped)
	testing.expect_value(t, len(empty.placements), 0)
}
