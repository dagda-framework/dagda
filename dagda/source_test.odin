#+test
#+build !js
package dagda

import "core:testing"

@(test)
test_source_location_table_lookup :: proc(t: ^testing.T) {
	src := Source_Location{file = "app/main.odin", line = 42, column = 7}
	entries := []Source_Location_Entry{{id = 1, source = src}, {id = 2, source = {}}}
	when SOURCE_LOCATIONS_ENABLED {
		frame := Frame{source_locations = entries}
		got, ok := source_location_of(frame, 1)
		testing.expect(t, ok)
		testing.expect_value(t, got, src)
		_, ok2 := source_location_of(frame, 2)
		testing.expect(t, !ok2) // zero entry is unrecorded
		_, ok3 := source_location_of(frame, 99)
		testing.expect(t, !ok3)
	} else {
		// Release: no table member exists and lookup is an unconditional miss.
		_, ok := source_location_of(Frame{}, 1)
		testing.expect(t, !ok)
	}
}

@(test)
test_source_location_resolvers_attach_table :: proc(t: ^testing.T) {
	entries := []Source_Location_Entry{{id = 1, source = {file = "a.odin", line = 3, column = 2}}}
	view := View{elements = {{info = {id = 1, role = "a.b"}, kind = .Label, text = "x"}}}
	frame, ok := resolve_with_source_locations(view, {320, 200}, entries)
	testing.expect(t, ok)
	defer frame_destroy(&frame)
	got, fok := source_location_of(frame, 1)
	when SOURCE_LOCATIONS_ENABLED {
		testing.expect(t, fok && got.line == 3)
	} else {
		testing.expect(t, !fok) // manual entries are ignored in release
	}

	canvas := Canvas{size = {100, 100}, elements = {{info = {id = 1, role = "a.b"}, kind = .Label, text = "x", bounds = {0, 0, 10, 10}}}}
	cframe, cok := resolve_canvas_with_source_locations(canvas, {100, 100}, entries)
	testing.expect(t, cok)
	defer frame_destroy(&cframe)
	_, cfok := source_location_of(cframe, 1)
	testing.expect_value(t, cfok, SOURCE_LOCATIONS_ENABLED)

	// Plain resolvers leave the table empty: no source, no change.
	plain, pok := resolve(view, {320, 200})
	testing.expect(t, pok)
	defer frame_destroy(&plain)
	_, has := source_location_of(plain, 1)
	testing.expect(t, !has)
}

next_line :: proc(loc := #caller_location) -> int {
	return int(loc.line) + 1
}

@(test)
test_declare_helpers_follow_opt_in :: proc(t: ^testing.T) {
	el_line := next_line()
	el, el_src := declare_element({id = 1, role = "a.b"}, .Label, "x")
	ce_line := next_line()
	ce, ce_src := declare_canvas_element({id = 2, role = "c.d"}, .Button, "y", {})
	ann_line := next_line()
	ann, ann_src := annotate_canvas_element({info = {id = 3, role = "e.f"}, kind = .Button, text = "Go", bounds = {}})
	testing.expect_value(t, ann, Canvas_Element{info = {id = 3, role = "e.f"}, kind = .Button, text = "Go"})
	testing.expect_value(t, ann_src.id, Object_Id(3))
	when SOURCE_LOCATIONS_ENABLED {
		testing.expect_value(t, ann_src.source.line, ann_line)
	} else {
		testing.expect(t, !source_location_is_set(ann_src.source))
	}
	testing.expect_value(t, el, Element{info = {id = 1, role = "a.b"}, kind = .Label, text = "x"})
	testing.expect_value(t, ce, Canvas_Element{info = {id = 2, role = "c.d"}, kind = .Button, text = "y"})
	testing.expect_value(t, el_src.id, Object_Id(1))
	testing.expect_value(t, ce_src.id, Object_Id(2))
	when SOURCE_LOCATIONS_ENABLED {
		testing.expect(t, source_location_is_set(el_src.source))
		testing.expect_value(t, el_src.source.line, el_line)
		testing.expect_value(t, ce_src.source.line, ce_line)
		testing.expect(t, el_src.source.file != "" && el_src.source.column > 0)
	} else {
		testing.expect(t, !source_location_is_set(el_src.source))
		testing.expect(t, !source_location_is_set(ce_src.source))
	}
}
