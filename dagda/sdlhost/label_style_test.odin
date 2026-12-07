#+test
package sdlhost

import "core:testing"
import "dagda:dagda"

@(private = "file")
Style_App :: struct {
	elements: [4]dagda.Canvas_Element,
	editable: [1]dagda.Object_Id,
	styles:   [6]dagda.Label_Style_Entry,
	show:     bool,
}

@(private = "file")
style_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	app := (^Style_App)(user_data)
	app.elements = {
		{info = {id = 1, role = "title"}, kind = .Label, text = "Title", bounds = {x = 10, y = 10, width = 200, height = 40}},
		{info = {id = 2, role = "field"}, kind = .Label, text = "edit", bounds = {x = 10, y = 60, width = 200, height = 40}},
		{info = {id = 3, role = "button"}, kind = .Button, text = "Go", bounds = {x = 10, y = 110, width = 100, height = 40}},
		{info = {id = 4, role = "body"}, kind = .Label, text = "a\nb", bounds = {x = 10, y = 160, width = 200, height = 60}},
	}
	n := app.show ? 4 : 3
	return {size = {width = 300, height = 240}, elements = app.elements[:n]}
}

// The host resolves App.label_styles per rebuild: only read-only labels in
// the frame, sanitized, first entry per ID; the driver frame shares it.
@(test)
test_label_styles_resolve_per_rebuild :: proc(t: ^testing.T) {
	app := Style_App{show = true}
	app.editable = {2}
	app.styles = {
		{id = 1, style = {align = .Left}},
		{id = 1, style = {align = .Right}}, // duplicate: first wins
		{id = 2, style = {box = .None}}, // editable field: ignored
		{id = 3, style = {color = dagda.Color{1, 2, 3, 255}}}, // button: ignored
		{id = 4, style = {font_size = -1}}, // nothing valid left: omitted
		{id = 9, style = {box = .None}}, // not in the frame
	}
	h: Host
	h.app = App{
		user_data             = &app,
		canvas                = style_canvas,
		text_edit             = {enabled = true},
		editable_text_targets = app.editable[:],
		label_styles          = app.styles[:],
		menus                 = []Menu{{text = "File"}},
	}
	h.viewport = {width = 300, height = 240}
	h.menu.highlighted = -1
	defer {
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.frame)
		dagda.frame_destroy(&h.driver_frame)
		delete(h.label_styles)
	}
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, len(h.frame.label_styles), 1)
	align, _ := dagda.label_style_of(h.frame, 1).align.?
	testing.expect_value(t, align, dagda.Label_H_Align.Left)
	for id in ([]dagda.Object_Id{2, 3, 4, 9}) {
		testing.expect(t, !dagda.label_style_is_set(dagda.label_style_of(h.frame, id)))
	}
	// Driver inspect reads the same table (menus force a separate driver frame).
	testing.expect(t, raw_data(h.driver_frame.elements) != raw_data(h.frame.elements))
	align, _ = dagda.label_style_of(h.driver_frame, 1).align.?
	testing.expect_value(t, align, dagda.Label_H_Align.Left)

	// The builder-side refresh lands on the next rebuild.
	app.styles[0].style = {valign = .Top}
	app.styles[4].style = {font_size = 18}
	testing.expect(t, host_rebuild_frame(&h))
	_, has_align := dagda.label_style_of(h.frame, 1).align.?
	testing.expect(t, !has_align)
	size, _ := dagda.label_style_of(h.driver_frame, 4).font_size.?
	testing.expect_value(t, size, f32(18))

	// A label that leaves the frame drops out of the table.
	app.show = false
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, !dagda.label_style_is_set(dagda.label_style_of(h.driver_frame, 4)))
}
