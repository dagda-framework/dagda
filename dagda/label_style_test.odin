#+test
#+build !js
package dagda

import "core:math"
import "core:testing"

@(test)
test_label_style_omission_and_sanitize :: proc(t: ^testing.T) {
	testing.expect(t, !label_style_is_set({}))
	testing.expect(t, label_style_is_set({valign = .Top}))
	testing.expect(t, label_style_is_set({color = Color{1, 2, 3, 255}}))
	// A non-positive or non-finite size counts as omitted.
	for bad in ([]f32{0, -4, math.inf_f32(1), math.nan_f32()}) {
		testing.expect(t, !label_style_is_set({font_size = bad}))
		_, has := label_style_sanitize({font_size = bad, align = .Left}).font_size.?
		testing.expect(t, !has)
	}
	size, ok := label_style_font_size({font_size = 40})
	testing.expect(t, ok)
	testing.expect_value(t, size, f32(40))
}

@(test)
test_label_style_inset :: proc(t: ^testing.T) {
	// An explicit zero is a set field, not an omission.
	testing.expect(t, label_style_is_set({inset = 0}))
	inset, ok := label_style_inset({inset = 0})
	testing.expect(t, ok)
	testing.expect_value(t, inset, f32(0))
	inset, ok = label_style_inset({inset = 6.5})
	testing.expect(t, ok)
	testing.expect_value(t, inset, f32(6.5))
	_, ok = label_style_inset({})
	testing.expect(t, !ok)
	// A negative or non-finite inset counts as omitted.
	for bad in ([]f32{-1, math.inf_f32(1), math.inf_f32(-1), math.nan_f32()}) {
		testing.expect(t, !label_style_is_set({inset = bad}))
		clean := label_style_sanitize({inset = bad, align = .Left})
		_, has := clean.inset.?
		testing.expect(t, !has)
		testing.expect(t, label_style_is_set(clean))
	}
}

@(test)
test_label_style_of_frame :: proc(t: ^testing.T) {
	// resolve leaves the table empty; a host attaches its own.
	frame, ok := resolve({elements = []Element{{info = {id = 0, role = "x"}, kind = .Label, text = "t"}}}, {width = 200, height = 100})
	testing.expect(t, ok)
	defer frame_destroy(&frame)
	testing.expect_value(t, len(frame.label_styles), 0)
	testing.expect(t, !label_style_is_set(label_style_of(frame, 0)))

	table := []Label_Style_Entry{{id = 0, style = {box = .None}}}
	frame.label_styles = table
	box, has := label_style_of(frame, 0).box.?
	testing.expect(t, has && box == .None)
	testing.expect(t, !label_style_is_set(label_style_of(frame, 7)))
}
