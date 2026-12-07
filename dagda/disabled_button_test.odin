#+test
#+build !js
package dagda

import "core:testing"

// #243: a disabled .Button keeps its kind, ID, text and bounds through the
// flow, canvas and layout resolvers, offers no actions, and invoke and click
// never reach the handler. disabled on any other kind is ignored.

@(private = "file")
Disabled_Calls :: struct {
	count: int,
}

@(private = "file")
disabled_count_handler :: proc(user_data: rawptr, id: Object_Id, action: Action) -> bool {
	(^Disabled_Calls)(user_data).count += 1
	return true
}

@(test)
test_disabled_button_flow_resolve :: proc(t: ^testing.T) {
	elems := [3]Element{
		{info = {1, "undo"}, kind = .Button, text = "Undo", disabled = true},
		{info = {2, "redo"}, kind = .Button, text = "Redo"},
		{info = {3, "note"}, kind = .Label, text = "Note", disabled = true},
	}
	f, ok := resolve({elements = elems[:]}, {400, 300})
	testing.expect(t, ok)
	defer frame_destroy(&f)
	testing.expect_value(t, f.elements[0].kind, Element_Kind.Button)
	testing.expect(t, f.elements[0].disabled && f.elements[0].actions == {})
	testing.expect(t, !f.elements[1].disabled && f.elements[1].actions == {.Activate})
	// A label cannot be disabled: the flag is ignored.
	testing.expect(t, !f.elements[2].disabled)

	calls: Disabled_Calls
	testing.expect_value(t, invoke(f, 1, .Activate, disabled_count_handler, &calls), Invoke_Result.Unsupported_Action)
	center := Point{f.elements[0].bounds.x + 5, f.elements[0].bounds.y + 5}
	// Still hit-tested (it covers what is under it), never activated.
	id, hit := hit_test(f, center)
	testing.expect(t, hit && id == 1)
	testing.expect_value(t, click(f, center, disabled_count_handler, &calls), Invoke_Result.Unsupported_Action)
	testing.expect_value(t, calls.count, 0)
	testing.expect_value(t, invoke(f, 2, .Activate, disabled_count_handler, &calls), Invoke_Result.Applied)
	testing.expect_value(t, calls.count, 1)
}

@(test)
test_disabled_button_canvas_and_layout_resolve :: proc(t: ^testing.T) {
	elems := [2]Canvas_Element{
		{info = {1, "add"}, kind = .Button, text = "Add", bounds = {10, 10, 80, 30}, disabled = true},
		{info = {2, "box"}, kind = .Rectangle, bounds = {100, 10, 80, 30}, disabled = true},
	}
	c := Canvas{size = {200, 100}, elements = elems[:]}
	f, ok := resolve_canvas(c, {200, 100})
	testing.expect(t, ok)
	defer frame_destroy(&f)
	testing.expect(t, f.elements[0].disabled && f.elements[0].actions == {})
	testing.expect_value(t, f.elements[0].bounds, Rect{10, 10, 80, 30})
	testing.expect(t, !f.elements[1].disabled)

	z, zok := resolve_canvas_zoom(c, {200, 100}, {scale = 2})
	testing.expect(t, zok)
	defer frame_destroy(&z)
	testing.expect(t, z.elements[0].disabled && z.elements[0].actions == {})

	children := [1]Layout_Node{layout_element(0)}
	root := layout_row(children[:])
	l, lok := resolve_canvas_layout(c, root, {200, 100})
	testing.expect(t, lok)
	defer frame_destroy(&l)
	testing.expect(t, l.elements[0].disabled && l.elements[0].actions == {})
	testing.expect_value(t, l.elements[0].kind, Element_Kind.Button)

	// Re-enabling is only the flag: same kind and ID, actions back.
	elems[0].disabled = false
	g, gok := resolve_canvas(c, {200, 100})
	testing.expect(t, gok)
	defer frame_destroy(&g)
	testing.expect(t, !g.elements[0].disabled && g.elements[0].actions == {.Activate})
	testing.expect_value(t, g.elements[0].info.id, Object_Id(1))
}

@(test)
test_button_style_disabled_fields :: proc(t: ^testing.T) {
	only_disabled := Button_Style{disabled_text = Color{1, 2, 3, 255}}
	testing.expect(t, button_style_is_set(only_disabled))
	testing.expect(t, !button_style_face_is_set(only_disabled))
	testing.expect(t, button_style_face_is_set({fill = Color{}, disabled_fill = Color{}}))
	testing.expect(t, !button_style_face_is_set({}))
}
