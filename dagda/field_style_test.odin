#+test
package dagda

import "core:math"
import "core:testing"

@(test)
test_field_style_validation_and_lookup :: proc(t: ^testing.T) {
	// Valid positive sizes.
	sz, ok := field_style_font_size({id = 1, font_size = 14})
	testing.expect(t, ok && sz == 14)
	testing.expect(t, field_style_is_set({id = 1, font_size = 14}))

	// Invalid sizes are treated as omitted.
	for bad in ([?]Maybe(f32){nil, 0, -1, -24, math.nan_f32(), math.inf_f32(1), math.inf_f32(-1)}) {
		fs := Field_Style{id = 1, font_size = bad}
		_, valid := field_style_font_size(fs)
		testing.expect(t, !valid)
		testing.expect(t, !field_style_is_set(fs))
		san := field_style_sanitize(fs)
		testing.expect(t, san.font_size == nil)
	}

	// Lookup skips invalid entries, honors first valid entry, and accepts Object_Id(0).
	entries := [?]Field_Style{
		{id = 0, font_size = 16},
		{id = 2, font_size = -10},
		{id = 2, font_size = 14},
		{id = 2, font_size = 32},
	}
	e0, ok0 := field_style_lookup(entries[:], 0)
	testing.expect(t, ok0 && e0.font_size == f32(16))

	e2, ok2 := field_style_lookup(entries[:], 2)
	testing.expect(t, ok2 && e2.font_size == f32(14))

	_, ok9 := field_style_lookup(entries[:], 9)
	testing.expect(t, !ok9)
}

@(test)
test_field_style_frame_lookup :: proc(t: ^testing.T) {
	els := [?]Element{
		{info = {id = 1, role = "a"}, kind = .Label, text = "hello"},
		{info = {id = 2, role = "b"}, kind = .Label, text = "world"},
	}
	frame, ok := resolve({elements = els[:]}, {400, 200})
	testing.expect(t, ok)
	defer frame_destroy(&frame)

	// Empty frame table fast-paths cleanly.
	_, has_empty := field_font_size_of(frame, 1)
	testing.expect(t, !has_empty)

	styles := [?]Field_Style{
		{id = 1, font_size = 14},
		{id = 2, font_size = 32},
	}
	frame.field_styles = styles[:]

	s1, ok1 := field_font_size_of(frame, 1)
	testing.expect(t, ok1 && s1 == 14)

	fs2, ok2 := field_style_of(frame, 2)
	testing.expect(t, ok2 && fs2.font_size == f32(32))

	_, ok3 := field_font_size_of(frame, 99)
	testing.expect(t, !ok3)
}

@(test)
test_field_style_corner_radius_and_box :: proc(t: ^testing.T) {
	// Valid corner radii (>= 0, finite).
	for good in ([?]f32{0, 4, 12.5}) {
		fs := Field_Style{id = 1, corner_radius = good}
		r, ok := field_style_corner_radius(fs)
		testing.expect(t, ok && r == good)
		testing.expect(t, field_style_is_set(fs))
	}

	// Invalid corner radii are dropped as omitted.
	for bad in ([?]Maybe(f32){nil, -0.5, -10, math.nan_f32(), math.inf_f32(1), math.inf_f32(-1)}) {
		fs := Field_Style{id = 1, corner_radius = bad}
		_, valid := field_style_corner_radius(fs)
		testing.expect(t, !valid)
		testing.expect(t, !field_style_is_set(fs))
		san := field_style_sanitize(fs)
		testing.expect(t, san.corner_radius == nil)
	}

	// Box mode alone marks style as set.
	testing.expect(t, field_style_is_set({id = 1, box = .None}))
	testing.expect(t, field_style_is_set({id = 1, box = .Box}))
	testing.expect(t, !field_style_is_set({id = 1}))

	// Sanitizing drops an invalid radius while keeping a valid box mode.
	mixed := field_style_sanitize({id = 1, font_size = -5, corner_radius = math.nan_f32(), box = .None})
	testing.expect(t, mixed.font_size == nil && mixed.corner_radius == nil && mixed.box == .None)
	testing.expect(t, field_style_is_set(mixed))

	// Frame lookups for corner_radius and box.
	els := [?]Element{
		{info = {id = 1, role = "a"}, kind = .Label, text = "rounded"},
		{info = {id = 2, role = "b"}, kind = .Label, text = "borderless"},
		{info = {id = 3, role = "c"}, kind = .Label, text = "plain"},
	}
	frame, ok := resolve({elements = els[:]}, {400, 200})
	testing.expect(t, ok)
	defer frame_destroy(&frame)

	_, has_r0 := field_corner_radius_of(frame, 1)
	testing.expect(t, !has_r0)
	testing.expect_value(t, field_box_of(frame, 1), Field_Box.Box)

	styles := [?]Field_Style{
		{id = 1, corner_radius = 10},
		{id = 2, box = .None},
	}
	frame.field_styles = styles[:]

	r1, ok1 := field_corner_radius_of(frame, 1)
	testing.expect(t, ok1 && r1 == 10)
	testing.expect_value(t, field_box_of(frame, 1), Field_Box.Box)

	_, ok2 := field_corner_radius_of(frame, 2)
	testing.expect(t, !ok2)
	testing.expect_value(t, field_box_of(frame, 2), Field_Box.None)

	_, ok3 := field_corner_radius_of(frame, 3)
	testing.expect(t, !ok3)
	testing.expect_value(t, field_box_of(frame, 3), Field_Box.Box)
}
