#+test
package controls

import "core:testing"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

// --- density -------------------------------------------------------------------

@(test)
test_compact_density_tightens_metrics :: proc(t: ^testing.T) {
	c := tokens(.Light, 1, false, .Compact)
	testing.expect_value(t, c.density, Density.Compact)
	testing.expect_value(t, c.control_h, f32(26))
	testing.expect_value(t, c.row_h, f32(24))
	testing.expect_value(t, c.pad, f32(8))
	testing.expect_value(t, c.gap, f32(6))
	testing.expect_value(t, c.font_body, f32(13))
	testing.expect_value(t, c.font_control, f32(12))
	testing.expect_value(t, c.icon_size, f32(14))
	testing.expect_value(t, c.font_small, f32(11))
	testing.expect_value(t, c.font_heading, f32(13))
	// Colours do not change.
	base := tokens(.Light)
	testing.expect_value(t, c.accent, base.accent)
	testing.expect_value(t, c.text, base.text)
	// Applying it again changes nothing, and Comfortable reverses it.
	again := with_density(c, .Compact)
	testing.expect_value(t, again.control_h, c.control_h)
	back := with_density(c, .Comfortable)
	testing.expect_value(t, back.control_h, base.control_h)
	testing.expect_value(t, back.row_h, base.row_h)
	testing.expect_value(t, back.pad, base.pad)
	testing.expect_value(t, back.indent, base.indent)
	testing.expect_value(t, back.font_body, base.font_body)
	testing.expect_value(t, back.radius, base.radius)
	testing.expect_value(t, back.font_small, base.font_small)
	testing.expect_value(t, back.font_heading, base.font_heading)
}

// set_density survives set_theme and follow_system, which an app calls on
// every appearance change.
@(test)
test_set_density_persists_through_set_theme :: proc(t: ^testing.T) {
	ui: Ui
	testing.expect(t, ui_init(&ui, .Light))
	defer ui_destroy(&ui)
	set_density(&ui, .Compact)
	testing.expect_value(t, ui.tokens.control_h, f32(26))
	set_theme(&ui, .Dark, 2)
	testing.expect_value(t, ui.tokens.density, Density.Compact)
	testing.expect_value(t, ui.tokens.control_h, f32(26))
	testing.expect_value(t, ui.tokens.scale, f32(2))
	set_density(&ui, .Comfortable)
	testing.expect_value(t, ui.tokens.control_h, f32(32))
}

// Parts with their own sizes follow density too: a compact checkbox box and
// switch track are smaller.
@(test)
test_compact_parts_are_smaller :: proc(t: ^testing.T) {
	sizes: [Density][2]f32
	for d in Density {
		ui: Ui
		testing.expect(t, ui_init(&ui, .Light))
		set_density(&ui, d)
		ui_begin(&ui, {400, 300})
		checkbox(&ui, {1, "check"}, {0, 0, 200, 26}, "A", .Off)
		toggle_switch(&ui, {2, "switch"}, {0, 40, 200, 26}, "B", false)
		_ = ui_end(&ui)
		box := element_of(&ui, part_id(1, 1))
		track := element_of(&ui, part_id(2, 1))
		testing.expect(t, box != nil && track != nil)
		if box != nil && track != nil {
			sizes[d] = {box.bounds.width, track.bounds.width}
		}
		ui_destroy(&ui)
	}
	testing.expect(t, sizes[.Compact][0] < sizes[.Comfortable][0])
	testing.expect(t, sizes[.Compact][1] < sizes[.Comfortable][1])
}

// --- disabled ------------------------------------------------------------------

@(private = "file")
build_disabled :: proc(ui: ^Ui, sel: ^Select_State, off: bool) -> dagda.Canvas {
	ui_begin(ui, {800, 600})
	button(ui, {1, "save"}, {0, 0, 100, 32}, "Save", .Primary, disabled = off)
	checkbox(ui, {2, "check"}, {0, 40, 200, 32}, "Wrap", .On, disabled = off)
	toggle_switch(ui, {3, "switch"}, {0, 80, 200, 32}, "Snap", true, disabled = off)
	slider(ui, {4, "slider"}, {0, 120, 300, 32}, 40, 0, 100, 10, disabled = off)
	segs := [?]Segment{{info = {6, "seg.a"}, text = "A"}, {info = {7, "seg.b"}, text = "B", disabled = true}}
	segmented(ui, {5, "seg"}, {0, 160, 200, 32}, segs[:], 0, disabled = off)
	opts := [?]Select_Option{{id = 9, text = "One"}}
	select_trigger(ui, sel, {8, "select"}, {0, 200, 200, 32}, opts[:], disabled = off)
	field(ui, {10, "field"}, {0, 240, 200, 30}, "Ada", name = "Name", disabled = off)
	tb := toolbar_begin(ui, {11, "bar"}, {0, 300, 400, 40})
	toolbar_button(ui, &tb, {12, "bold"}, "Bold", true, disabled = off)
	toolbar_end(ui, &tb)
	return ui_end(ui)
}

@(test)
test_disabled_controls_take_no_input :: proc(t: ^testing.T) {
	ui: Ui
	testing.expect(t, ui_init(&ui, .Light))
	defer ui_destroy(&ui)
	sel: Select_State
	defer select_destroy(&sel)
	sel.open = true
	c := build_disabled(&ui, &sel, true)
	f, ok := dagda.resolve_canvas(c, {800, 600})
	testing.expect(t, ok)
	defer dagda.frame_destroy(&f)
	for id in ([?]dagda.Object_Id{1, 2, 3, 4, 6, 7, 8, 12}) {
		el, found := dagda.find(f, id)
		testing.expectf(t, found && el.disabled && el.actions == {}, "id %v resolves disabled with no actions", id)
		_, ok = activate(&ui, id)
		testing.expectf(t, !ok, "id %v reports nothing when activated", id)
		if id != 8 { // a select trigger is not a described control
			d, described := describe(&ui, id)
			testing.expectf(t, described && d.disabled, "id %v describes as disabled", id)
		}
	}
	testing.expect(t, !sel.open)
	// Keys and drags on a disabled slider change nothing.
	_, ok = key(&ui, .Right, {}, {focused = true, id = 4})
	testing.expect(t, !ok)
	r := element_of(&ui, 4).bounds
	_, ok = pointer(&ui, {phase = .Press, has_target = true, target_id = 4, point = {r.x + r.width * 0.9, r.y}})
	testing.expect(t, !ok)
	// A disabled slider's parts do not answer the pointer.
	g := graphic_of(&ui, part_id(4, 4))
	testing.expect(t, g != nil && g.state_of == 0)
	// A disabled field is shown but is not an edit target or a Tab stop.
	for e in ui.edit_targets[:ui.n_edit_targets] {
		testing.expect(t, e != 10)
	}
	d, _ := describe(&ui, 10)
	testing.expect(t, d.kind == "Text field" && d.disabled)
	// No disabled control is a focus scope member.
	for s in scopes(&ui) {
		for m in s.members {
			testing.expectf(t, m != 6 && m != 7 && m != 12, "disabled %v is not a scope member", m)
		}
	}
}

// The same controls enabled work, so the test above is about disabled.
@(test)
test_enabled_controls_still_work :: proc(t: ^testing.T) {
	ui: Ui
	testing.expect(t, ui_init(&ui, .Light))
	defer ui_destroy(&ui)
	sel: Select_State
	defer select_destroy(&sel)
	c := build_disabled(&ui, &sel, false)
	f, ok := dagda.resolve_canvas(c, {800, 600})
	testing.expect(t, ok)
	defer dagda.frame_destroy(&f)
	for id in ([?]dagda.Object_Id{1, 2, 3, 4, 6, 8, 12}) {
		el, _ := dagda.find(f, id)
		testing.expectf(t, !el.disabled, "id %v is enabled", id)
	}
	// One disabled segment stays disabled inside an enabled control.
	el, _ := dagda.find(f, 7)
	testing.expect(t, el.disabled)
	ev, got := activate(&ui, 2)
	testing.expect(t, got && ev.kind == .Toggled)
	ev, got = key(&ui, .Right, {}, {focused = true, id = 4})
	testing.expect(t, got && ev.value == 50)
	found := false
	for e in ui.edit_targets[:ui.n_edit_targets] {
		found ||= e == 10
	}
	testing.expect(t, found)
}

// --- building your own controls ----------------------------------------------

// A composite is kept whole or dropped whole, built-in parts included.
@(test)
test_widget_is_admitted_whole :: proc(t: ^testing.T) {
	small := DEFAULT_CAPACITY
	small.elements = 4
	ui: Ui
	testing.expect(t, ui_init(&ui, .Light, capacity = small))
	defer ui_destroy(&ui)
	ui_begin(&ui, {400, 300})
	w := widget_begin(&ui)
	testing.expect(t, element(&ui, {1, "qty.down"}, .Button, {0, 0, 30, 30}, "-"))
	field(&ui, {2, "qty.value"}, {30, 0, 60, 30}, "3", name = "Quantity")
	button(&ui, {3, "qty.up"}, {90, 0, 30, 30}, "+")
	testing.expect(t, widget_end(&ui, w))
	w = widget_begin(&ui)
	element(&ui, {4, "qty2.down"}, .Button, {0, 40, 30, 30}, "-")
	button(&ui, {5, "qty2.up"}, {90, 40, 30, 30}, "+") // no room
	testing.expect(t, !widget_end(&ui, w))
	c := ui_end(&ui)
	testing.expect(t, ui.overflow)
	for el in c.elements {
		testing.expect(t, el.info.id != 4 && el.info.id != 5)
	}
}

// An app's own Button inside a dialog joins its focus trap, as built-in
// controls do.
@(test)
test_element_joins_open_dialog :: proc(t: ^testing.T) {
	ui: Ui
	testing.expect(t, ui_init(&ui, .Light))
	defer ui_destroy(&ui)
	ui_begin(&ui, {800, 600})
	d := dialog_begin(&ui, {80, "dialog"}, "Pick", {300, 160})
	element(&ui, {90, "swatch"}, .Button, {d.body.x, d.body.y, 30, 30})
	dialog_button(&ui, &d, {81, "ok"}, "OK", is_default = true)
	dialog_end(&ui, &d)
	_ = ui_end(&ui)
	found := false
	for s in scopes(&ui) {
		if s.kind == .Modal {
			for m in s.members {
				found ||= m == 90
			}
		}
	}
	testing.expect(t, found)
}

@(test)
test_set_toggle_and_accessible_replace :: proc(t: ^testing.T) {
	ui: Ui
	testing.expect(t, ui_init(&ui, .Light))
	defer ui_destroy(&ui)
	ui_begin(&ui, {800, 600})
	tb := toolbar_begin(&ui, {10, "bar"}, {0, 0, 400, 40})
	toolbar_button(&ui, &tb, {11, "strike"}, "S", false)
	toolbar_end(&ui, &tb)
	field(&ui, {20, "size"}, {0, 50, 60, 26}, "12")
	testing.expect(t, set_toggle(&ui, 11, .Mixed))
	testing.expect(t, set_toggle(&ui, 30, .On)) // a new entry
	testing.expect(t, set_accessible(&ui, {id = 20, role = .Combo_Box, name = "Font size"}))
	testing.expect(t, set_accessible(&ui, {id = 20, role = .Combo_Box, name = "Size"}))
	_ = ui_end(&ui)
	n_strike, n_size := 0, 0
	for e in ui.toggles[:ui.n_toggles] {
		if e.id == 11 {
			n_strike += 1
			testing.expect_value(t, e.state, dagda.Toggle_State.Mixed)
		}
	}
	for n in ui.a11y[:ui.n_a11y] {
		if n.id == 20 {
			n_size += 1
			testing.expect_value(t, n.name, "Size")
		}
	}
	testing.expect_value(t, n_strike, 1)
	testing.expect_value(t, n_size, 1)
}

// A toolbar slot counts as an item: it joins the toolbar's scope, and the
// separators after it get distinct IDs.
@(test)
test_toolbar_slot_counts_as_item :: proc(t: ^testing.T) {
	ui: Ui
	testing.expect(t, ui_init(&ui, .Light))
	defer ui_destroy(&ui)
	ui_begin(&ui, {800, 600})
	tb := toolbar_begin(&ui, {10, "bar"}, {0, 0, 600, 40})
	toolbar_button(&ui, &tb, {11, "bold"}, "B", false)
	toolbar_separator(&ui, &tb)
	r, ok := toolbar_slot(&ui, &tb, 12, 60)
	testing.expect(t, ok)
	field(&ui, {12, "size"}, r, "12", name = "Font size")
	toolbar_separator(&ui, &tb)
	toolbar_button(&ui, &tb, {13, "italic"}, "I", false)
	toolbar_end(&ui, &tb)
	_, ok = toolbar_slot(&ui, &tb, 14, 2000)
	testing.expect(t, !ok)
	c := ui_end(&ui)
	f, resolved := dagda.resolve_canvas(c, {800, 600})
	testing.expect(t, resolved) // unique IDs
	dagda.frame_destroy(&f)
	in_scope := false
	for s in scopes(&ui) {
		if s.kind == .Toolbar {
			for m in s.members {
				in_scope ||= m == 12
			}
		}
	}
	testing.expect(t, in_scope)
}

// field is a bare field at the rect's height: no caption element, and the
// name is what assistive technology reads.
@(test)
test_field_has_no_caption :: proc(t: ^testing.T) {
	ui: Ui
	testing.expect(t, ui_init(&ui, .Light))
	defer ui_destroy(&ui)
	ui_begin(&ui, {800, 600})
	field(&ui, {1, "name-box"}, {10, 10, 80, 22}, "A1", name = "Name box")
	_ = ui_end(&ui)
	testing.expect(t, element_of(&ui, part_id(1, 1)) == nil)
	el := element_of(&ui, 1)
	testing.expect(t, el != nil && el.bounds.height == 22)
	named := false
	for n in ui.a11y[:ui.n_a11y] {
		named ||= n.id == 1 && n.name == "Name box" && n.role == sdlhost.Accessibility_Role.Text_Field
	}
	testing.expect(t, named)
}

// A boxless field is an edit target with the look's size and colours and no
// box, and no shape is painted behind it.
@(test)
test_boxless_field_uses_its_look :: proc(t: ^testing.T) {
	ui: Ui
	testing.expect(t, ui_init(&ui, .Light))
	defer ui_destroy(&ui)
	ui_begin(&ui, {800, 600})
	ink := Color{10, 20, 30, 255}
	paper := Color{250, 249, 248, 255}
	field(&ui, {1, "doc.body"}, {10, 10, 400, 300}, "Hello", look = {font_size = 18, text = ink, background = paper, boxless = true})
	_ = ui_end(&ui)
	testing.expect_value(t, ui.n_edit_targets, 1)
	testing.expect_value(t, ui.edit_targets[0], dagda.Object_Id(1))
	testing.expect_value(t, ui.n_field_styles, 1)
	fs := ui.field_styles[0]
	size, _ := fs.font_size.?
	testing.expect_value(t, size, f32(18))
	box, _ := fs.box.?
	testing.expect_value(t, box, dagda.Field_Box.None)
	fc := ui.field_colors[0]
	text, _ := fc.text.?
	bg, _ := fc.background.?
	testing.expect_value(t, text, sdl_color(ink).?)
	testing.expect_value(t, bg, sdl_color(paper).?)
	_, has_border := fc.border.?
	testing.expect(t, !has_border)
	testing.expect(t, graphic_of(&ui, part_id(1, 4)) == nil)
}

// A boxed field with a look keeps its box and takes the size and colours.
@(test)
test_field_look_sets_size_and_colours :: proc(t: ^testing.T) {
	ui: Ui
	testing.expect(t, ui_init(&ui, .Light))
	defer ui_destroy(&ui)
	ui_begin(&ui, {800, 600})
	ink := Color{200, 0, 0, 255}
	field(&ui, {1, "cell"}, {10, 10, 80, 22}, "x", look = {font_size = 11, text = ink})
	_ = ui_end(&ui)
	size, _ := ui.field_styles[0].font_size.?
	testing.expect_value(t, size, f32(11))
	_, has_box := ui.field_styles[0].box.?
	testing.expect(t, !has_box)
	text, _ := ui.field_colors[0].text.?
	testing.expect_value(t, text, sdl_color(ink).?)
}

// scroll_end takes a content width; 0 keeps the viewport's.
@(test)
test_scroll_content_width :: proc(t: ^testing.T) {
	ui: Ui
	testing.expect(t, ui_init(&ui, .Light))
	defer ui_destroy(&ui)
	ui_begin(&ui, {800, 600})
	wide := scroll_begin(&ui, {1, "sheet"}, {0, 0, 300, 200})
	button(&ui, {2, "cell"}, {0, 0, 80, 20}, "A1")
	scroll_end(&ui, &wide, content_height = 900, content_width = 1200)
	narrow := scroll_begin(&ui, {3, "list"}, {400, 0, 300, 200})
	button(&ui, {4, "row"}, {400, 0, 80, 20}, "Row")
	scroll_end(&ui, &narrow, content_height = 900)
	_ = ui_end(&ui)
	testing.expect_value(t, ui.n_scroll_containers, 2)
	testing.expect_value(t, ui.scroll_containers[0].content_size, dagda.Size{1200, 900})
	testing.expect_value(t, ui.scroll_containers[1].content_size, dagda.Size{300, 900})
}

// text takes a font family.
@(test)
test_text_family :: proc(t: ^testing.T) {
	ui: Ui
	testing.expect(t, ui_init(&ui, .Light))
	defer ui_destroy(&ui)
	ui_begin(&ui, {800, 600})
	text(&ui, {1, "slide.title"}, {0, 0, 200, 40}, "Title", 24, {0, 0, 0, 255}, family = "Serif Display")
	text(&ui, {2, "slide.body"}, {0, 40, 200, 40}, "Body", 14, {0, 0, 0, 255})
	_ = ui_end(&ui)
	testing.expect_value(t, ui.n_text_families, 1)
	testing.expect_value(t, ui.text_families[0].id, dagda.Object_Id(1))
	testing.expect_value(t, ui.text_families[0].family, "Serif Display")
}

// focus_group declares a Group scope whose members are the controls added.
@(test)
test_focus_group_members :: proc(t: ^testing.T) {
	ui: Ui
	testing.expect(t, ui_init(&ui, .Light))
	defer ui_destroy(&ui)
	ui_begin(&ui, {800, 600})
	g := focus_group(&ui, {50, "inspector.controls"})
	slider(&ui, {1, "opacity"}, {0, 0, 200, 24}, 50, 0, 100)
	group_add(&ui, g, 1)
	slider(&ui, {2, "blur"}, {0, 30, 200, 24}, 5, 0, 40)
	group_add(&ui, g, 2, initial = true)
	group_add(&ui, {}, 3) // the zero group is ignored
	_ = ui_end(&ui)
	found := false
	for sc in ui.scopes[:ui.n_scopes] {
		if sc.id != 50 { continue }
		found = true
		testing.expect_value(t, sc.kind, Scope_Kind.Group)
		testing.expect_value(t, len(sc.members), 2)
		if len(sc.members) == 2 {
			testing.expect_value(t, sc.members[0], dagda.Object_Id(1))
			testing.expect_value(t, sc.members[1], dagda.Object_Id(2))
		}
		testing.expect(t, sc.has_initial && sc.initial == 2)
	}
	testing.expect(t, found)
}
