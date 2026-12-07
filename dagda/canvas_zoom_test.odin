#+test
#+build !js
package dagda

import "core:math"
import "core:testing"

@(test)
test_canvas_literals_preserved :: proc(t: ^testing.T) {
	// A Canvas literal stays positional-compatible. Canvas_Element gained
	// disabled in 0.10 (#243), so its literals name their fields; named
	// literals written before 0.10 compile unchanged.
	elems := [2]Canvas_Element{
		{info = {1, "doc.title"}, kind = .Label, text = "Hello", bounds = {20, 30, 200, 40}},
		{info = {2, "doc.box"}, kind = .Rectangle, text = "", bounds = {100, 120, 80, 60}},
	}
	c := Canvas{{960, 540}, elems[:]}
	f, ok := resolve_canvas(c, {960, 540})
	testing.expect(t, ok)
	defer frame_destroy(&f)
	testing.expect(t, f.has_canvas && !f.has_zoom)
	testing.expect_value(t, len(f.elements), 2)
	testing.expect_value(t, f.elements[0].bounds, Rect{20, 30, 200, 40})
	testing.expect_value(t, f.elements[1].bounds, Rect{100, 120, 80, 60})
}

@(test)
test_canvas_zoom_region_pan_chrome_and_letterbox_hits :: proc(t: ^testing.T) {
	// Object_Id 0 is valid as a chrome element.
	CHROME_ID :: Object_Id(0)
	SHAPE_ID :: Object_Id(10)
	elems := [2]Canvas_Element{
		{info = {id = CHROME_ID, role = "chrome.bar"}, kind = .Button, text = "Bar", bounds = {0, 0, 800, 80}},
		{info = {id = SHAPE_ID, role = "slide.shape"}, kind = .Rectangle, bounds = {300, 200, 100, 60}},
	}
	c := Canvas{size = {800, 500}, elements = elems[:]}
	chrome := [1]Object_Id{CHROME_ID}
	region := Rect{0, 80, 800, 420}

	// Viewport 1000x500 introduces 100pt letterbox margins left and right (base scale = 1.0, offset.x = 100).
	vp := Size{1000, 500}

	for scale in ([?]f32{0.5, 1.0, 2.0}) {
		zoom := Canvas_Zoom{scale = scale, pan = {0, 0}, region = region, chrome_ids = chrome[:]}
		f, ok := resolve_canvas_zoom(c, vp, zoom)
		testing.expect(t, ok)
		defer frame_destroy(&f)

		testing.expect(t, f.has_zoom)
		testing.expect(t, !f.elements[0].zoomed)
		testing.expect(t, f.elements[1].zoomed)

		// Chrome stays at exact base transform: offset.x = 100, y = 0, width = 800, height = 80.
		testing.expect_value(t, f.elements[0].bounds, Rect{100, 0, 800, 80})

		// Zoomed shape scales around region centre (400, 290).
		shape_b := f.elements[1].bounds
		testing.expect(t, math.abs(shape_b.width - 100 * scale) < 0.01)
		testing.expect(t, math.abs(shape_b.height - 60 * scale) < 0.01)

		// Hit-test at shape centre hits SHAPE_ID.
		hit_id, hit_ok := hit_test(f, {shape_b.x + shape_b.width * 0.5, shape_b.y + shape_b.height * 0.5})
		testing.expect(t, hit_ok)
		testing.expect_value(t, hit_id, SHAPE_ID)

		// Letterbox click (x=50 < 100) misses everything.
		_, lb_hit := hit_test(f, {50, 250})
		testing.expect(t, !lb_hit)
	}

	// Pan the zoomed shape up behind the chrome bar (y < 80) and verify chrome isolation & region clipping.
	zoom_clipped := Canvas_Zoom{scale = 2.0, pan = {0, 120}, region = region, chrome_ids = chrome[:]}
	fc, ok := resolve_canvas_zoom(c, vp, zoom_clipped)
	testing.expect(t, ok)
	defer frame_destroy(&fc)
	// Even though SHAPE_ID is declared AFTER CHROME_ID and its zoomed bounds extend into y < 80,
	// clicking inside the chrome bar (y=40) MUST hit CHROME_ID and never SHAPE_ID.
	hid, hok := hit_test(fc, {450, 40})
	testing.expect(t, hok)
	testing.expect_value(t, hid, CHROME_ID)

	// Invalid / disabled zoom falls back cleanly to inactive zoom.
	for bad in ([?]f32{0, -1, math.nan_f32(), math.inf_f32(1)}) {
		fb, bok := resolve_canvas_zoom(c, vp, {scale = bad})
		testing.expect(t, bok)
		testing.expect(t, !fb.has_zoom)
		frame_destroy(&fb)
	}

	// Off-sheet zoomed element (x = -40..-10) at 50% zoom must NOT be hittable even though
	// its transformed window rect falls inside the unshrunk zoom.region.
	off_elems := [2]Canvas_Element{
		{info = {id = CHROME_ID, role = "chrome.bar"}, kind = .Button, text = "Bar", bounds = {0, 0, 800, 80}},
		{info = {id = Object_Id(99), role = "off.btn"}, kind = .Button, text = "Off", bounds = {-40, 200, 30, 40}},
	}
	off_c := Canvas{size = {800, 500}, elements = off_elems[:]}
	fo, ok_o := resolve_canvas_zoom(off_c, {800, 500}, {scale = 0.5, pan = {0, 0}, region = region, chrome_ids = chrome[:]})
	testing.expect(t, ok_o)
	defer frame_destroy(&fo)
	off_b := fo.elements[1].bounds
	off_center := Point{off_b.x + off_b.width * 0.5, off_b.y + off_b.height * 0.5}
	_, in_doc := window_point_to_canvas(fo.zoom_transform, off_center)
	testing.expect(t, !in_doc)
	_, off_hit := hit_test(fo, off_center)
	testing.expect(t, !off_hit)
}
