#+test
package controls

import "core:fmt"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

@(private = "file")
Skin_Fixture :: struct {
	ui:    Ui,
	skins: [4]Skin, // borrowed by the Ui, as an app keeps them
}

@(private = "file")
graphic_of :: proc(ui: ^Ui, id: dagda.Object_Id) -> (sdlhost.Graphic, bool) {
	for g in ui.graphics[:ui.n_graphics] {
		if g.id == id {
			return g, true
		}
	}
	return {}, false
}

@(private = "file")
button_style_of :: proc(ui: ^Ui, id: dagda.Object_Id) -> (dagda.Button_Style, bool) {
	for e in ui.button_styles[:ui.n_button_styles] {
		if e.id == id {
			return e.style, true
		}
	}
	return {}, false
}

@(private = "file")
build_skinned :: proc(ui: ^Ui) -> dagda.Canvas {
	ui_begin(ui, {800, 600})
	panel(ui, 1, {0, 0, 200, 100})
	button(ui, {2, "save"}, {0, 120, 100, 32}, "Save")
	button(ui, {3, "go"}, {0, 160, 100, 32}, "Go", .Primary)
	slider(ui, {4, "slider"}, {0, 200, 300, 32}, 40, 0, 100)
	text_input(ui, {5, "field"}, {0, 240, 300, 80}, "Name", "Ada")
	toggle_switch(ui, {6, "switch"}, {0, 330, 200, 32}, "Off", false)
	checkbox(ui, {7, "check"}, {0, 370, 200, 32}, "Box", .Off)
	d := dialog_begin(ui, {8, "dialog"}, "Sure?", {300, 160})
	dialog_end(ui, &d)
	return ui_end(ui)
}

@(private = "file")
bevel_skin :: proc() -> Skin {
	t := tokens(.Light)
	t.text = {1, 2, 3, 255}
	face := dagda.Surface{color = {200, 200, 200, 255}, bevel = dagda.Bevel{light = {255, 255, 255, 255}, dark = {60, 60, 60, 255}, width = 2}}
	t.surfaces = {
		sheet = dagda.Surface{color = {190, 190, 190, 255}},
		surface = face, surface_raised = face, surface_sunken = face,
		control = face, control_hover = face, control_pressed = face, control_disabled = face,
	}
	return {name = "bevel", light = t}
}

// The built-in sets have no surfaces, and with no skin registered the Ui
// paints exactly what tokens() and palette_of() give, with no report.
@(test)
test_default_skin_is_the_builtin_tokens :: proc(t: ^testing.T) {
	for scheme in Scheme {
		k := tokens(scheme)
		s := k.surfaces
		_, a := s.sheet.?
		_, b := s.surface.?
		_, c := s.control.?
		_, d := s.control_disabled.?
		testing.expect(t, !a && !b && !c && !d)
	}
	f := new(Skin_Fixture)
	defer free(f)
	testing.expect(t, ui_init(&f.ui, .Light))
	defer ui_destroy(&f.ui)
	set_theme(&f.ui, .Dark, 1.5, true)
	testing.expect_value(t, f.ui.tokens.sheet, tokens(.Dark, 1.5, true).sheet)
	testing.expect_value(t, f.ui.tokens.scale, f32(1.5))
	testing.expect(t, f.ui.tokens.high_contrast)
	testing.expect_value(t, fmt.tprint(f.ui.palette), fmt.tprint(palette_of(tokens(.Dark, 1.5, true))))
	testing.expect_value(t, current_skin(&f.ui), DEFAULT_SKIN)
	testing.expect_value(t, len(f.ui.skin.report.names), 0)
	app: sdlhost.App
	attach(&f.ui, &app)
	testing.expect(t, app.skin_report == &f.ui.skin.report)

	build_skinned(&f.ui)
	g, ok := graphic_of(&f.ui, 1)
	testing.expect(t, ok)
	_, has := g.surface.?
	testing.expect(t, !has)
	st, _ := button_style_of(&f.ui, 2)
	testing.expect(t, !dagda.button_style_uses_surface(st))
	_, sheet := graphic_of(&f.ui, sheet_id(&f.ui))
	testing.expect(t, !sheet)
}

// set_skins refuses a bad table whole and keeps the previous one; a
// good table replaces it, keeping the selection when its name survives.
@(test)
test_set_skins_validates_and_borrows :: proc(t: ^testing.T) {
	f := new(Skin_Fixture)
	defer free(f)
	testing.expect(t, ui_init(&f.ui, .Light))
	defer ui_destroy(&f.ui)
	light := tokens(.Light)
	Case :: struct { table: [2]Skin, err: Skin_Error, at: int }
	cases := [?]Case{
		{{{name = "a", light = light}, {name = "", light = light}}, .Empty_Name, 1},
		{{{name = DEFAULT_SKIN, light = light}, {name = "b", light = light}}, .Reserved_Name, 0},
		{{{name = "a", light = light}, {name = "b"}}, .No_Variant, 1},
		{{{name = "a", light = light}, {name = "a", dark = light}}, .Duplicate, 1},
	}
	for &c in cases {
		err, at := set_skins(&f.ui, c.table[:])
		testing.expect_value(t, err, c.err)
		testing.expect_value(t, at, c.at)
		testing.expect_value(t, len(skins(&f.ui)), 0)
	}
	f.skins[0] = {name = "x", light = light}
	f.skins[1] = {name = "y", dark = tokens(.Dark)}
	err, _ := set_skins(&f.ui, f.skins[:2])
	testing.expect_value(t, err, Skin_Error.None)
	testing.expect_value(t, len(skins(&f.ui)), 2)
	testing.expect(t, raw_data(skins(&f.ui)) == &f.skins[0], "the table is borrowed, not copied")
	testing.expect(t, !use_skin(&f.ui, "nope"))
	testing.expect_value(t, current_skin(&f.ui), DEFAULT_SKIN)
	testing.expect(t, use_skin(&f.ui, "y"))
	// A refused table leaves the current one and its selection alone.
	bad := [1]Skin{{name = ""}}
	err, _ = set_skins(&f.ui, bad[:])
	testing.expect_value(t, err, Skin_Error.Empty_Name)
	testing.expect_value(t, current_skin(&f.ui), "y")
	// The selection survives a new table that still names it...
	f.skins[2] = {name = "y", light = light}
	set_skins(&f.ui, f.skins[1:3])
	testing.expect_value(t, current_skin(&f.ui), "y")
	// ...and falls back to the default when it does not.
	set_skins(&f.ui, f.skins[0:1])
	testing.expect_value(t, current_skin(&f.ui), DEFAULT_SKIN)
	testing.expect_value(t, len(f.ui.skin.report.names), 2)
	// An empty table removes every skin and the report.
	set_skins(&f.ui, nil)
	testing.expect_value(t, len(f.ui.skin.report.names), 0)
	testing.expect_value(t, fmt.tprint(f.ui.palette), fmt.tprint(palette_of(tokens(.Light))))
}

// Both variants follow the scheme; one variant serves both; high
// contrast falls back to the built-in high-contrast tokens.
@(test)
test_skin_variants_and_high_contrast :: proc(t: ^testing.T) {
	l := tokens(.Light)
	l.text = {10, 0, 0, 255}
	d := tokens(.Dark)
	d.text = {20, 0, 0, 255}
	both := Skin{name = "both", light = l, dark = d}
	testing.expect_value(t, skin_tokens(both, .Light).text, l.text)
	testing.expect_value(t, skin_tokens(both, .Dark).text, d.text)
	only := Skin{name = "only", dark = d}
	k := skin_tokens(only, .Light, 2)
	testing.expect_value(t, k.text, d.text)
	testing.expect_value(t, k.scheme, Scheme.Dark)
	testing.expect_value(t, k.scale, f32(2))
	testing.expect_value(t, skin_tokens(only, .Light, -3).scale, f32(1))
	hc := skin_tokens(both, .Dark, 1, true)
	testing.expect_value(t, hc.text, tokens(.Dark, 1, true).text)
	testing.expect(t, hc.high_contrast)
	hc_only := skin_tokens(only, .Light, 1, true)
	testing.expect_value(t, hc_only.sheet, tokens(.Dark, 1, true).sheet)
	bevel := skin_tokens(bevel_skin(), .Light, 1, true)
	_, has := bevel.surfaces.control.?
	testing.expect(t, !has)
}

// Choosing a skin restyles at once with the last theme inputs, and the
// next build paints every role through its surface; going back to the
// default paints the flat colours again.
@(test)
test_use_skin_restyles_controls_live :: proc(t: ^testing.T) {
	f := new(Skin_Fixture)
	defer free(f)
	testing.expect(t, ui_init(&f.ui, .Light))
	defer ui_destroy(&f.ui)
	f.skins[0] = bevel_skin()
	err, _ := set_skins(&f.ui, f.skins[:1])
	testing.expect_value(t, err, Skin_Error.None)
	set_theme(&f.ui, .Dark, 2)
	testing.expect(t, use_skin(&f.ui, "bevel"))
	testing.expect_value(t, current_skin(&f.ui), "bevel")
	testing.expect_value(t, f.ui.tokens.text, dagda.Color{1, 2, 3, 255})
	testing.expect_value(t, f.ui.tokens.scale, f32(2))
	label, _ := f.ui.palette.label_text.?
	testing.expect_value(t, label, dagda.Color{1, 2, 3, 255})

	c := build_skinned(&f.ui)
	testing.expect(t, !f.ui.overflow)
	frame, ok := dagda.resolve_canvas(c, {800, 600})
	testing.expect(t, ok, "duplicate IDs in a skinned build")
	defer dagda.frame_destroy(&frame)
	// The sheet is painted first, under everything.
	testing.expect_value(t, c.elements[0].info.id, sheet_id(&f.ui))
	testing.expect_value(t, c.elements[0].bounds, dagda.Rect{0, 0, 800, 600})
	for id in ([?]dagda.Object_Id{1, part_id(4, 1), part_id(4, 4), part_id(5, 4), part_id(6, 1), part_id(7, 1), 8, sheet_id(&f.ui)}) {
		g, found := graphic_of(&f.ui, id)
		testing.expectf(t, found, "graphic %v", id)
		s, has := g.surface.?
		testing.expectf(t, has, "graphic %v has no surface", id)
		if b, hb := s.bevel.?; hb && id != sheet_id(&f.ui) {
			testing.expectf(t, b.width == 4, "graphic %v bevel %v is not scaled to 2x", id, b.width)
		}
	}
	// The slider's value fill stays the flat accent.
	fill, _ := graphic_of(&f.ui, part_id(4, 2))
	_, fill_has := fill.surface.?
	testing.expect(t, !fill_has)
	st, _ := button_style_of(&f.ui, 2)
	_, a := st.surface.?
	_, b := st.hover_surface.?
	_, p := st.pressed_surface.?
	_, d := st.disabled_surface.?
	testing.expect(t, a && b && p && d)
	primary, _ := button_style_of(&f.ui, 3)
	testing.expect(t, !dagda.button_style_uses_surface(primary))
	// The field's own background turns transparent over its surface.
	for e in f.ui.field_colors[:f.ui.n_field_colors] {
		if e.id == 5 {
			bg, _ := e.background.?
			testing.expect_value(t, bg.a, u8(0))
		}
	}

	testing.expect(t, use_skin(&f.ui, DEFAULT_SKIN))
	build_skinned(&f.ui)
	g, _ := graphic_of(&f.ui, 1)
	_, has := g.surface.?
	testing.expect(t, !has)
	_, sheet := graphic_of(&f.ui, sheet_id(&f.ui))
	testing.expect(t, !sheet)
	for e in f.ui.field_colors[:f.ui.n_field_colors] {
		if e.id == 5 {
			bg, _ := e.background.?
			testing.expect_value(t, bg, sdl_color(tokens(.Dark).surface_sunken).?)
		}
	}
}

// The report lists every skin, the default first, names the active one,
// and measures each role's text against its base colour (a transparent
// surface colour falls back to the flat token).
@(test)
test_skin_report_for_verify :: proc(t: ^testing.T) {
	f := new(Skin_Fixture)
	defer free(f)
	testing.expect(t, ui_init(&f.ui, .Light))
	defer ui_destroy(&f.ui)
	sk := bevel_skin()
	l := sk.light.?
	l.surface = {9, 9, 9, 255}
	l.surfaces.surface = dagda.Surface{image = dagda.Surface_Image{id = 1}}
	sk.light = l
	f.skins[0] = sk
	set_skins(&f.ui, f.skins[:1])
	r := f.ui.skin.report
	testing.expect_value(t, len(r.names), 2)
	testing.expect_value(t, r.names[0], DEFAULT_SKIN)
	testing.expect_value(t, r.names[1], "bevel")
	testing.expect_value(t, r.active, DEFAULT_SKIN)
	use_skin(&f.ui, "bevel")
	r = f.ui.skin.report
	testing.expect_value(t, r.active, "bevel")
	testing.expect_value(t, len(r.contrast), SKIN_CONTRAST_PAIRS)
	for c in r.contrast {
		switch c.role {
		case "surface":
			// The role's own surface, over its flat token.
			testing.expect_value(t, c.base, dagda.Color{9, 9, 9, 255})
			_, has_image := c.surface.image.?
			testing.expect(t, has_image)
		case "control":
			testing.expect_value(t, c.surface.color, dagda.Color{200, 200, 200, 255})
			testing.expect_value(t, c.text, dagda.Color{1, 2, 3, 255})
			testing.expect_value(t, c.size, dagda.Size{120, 32})
		}
	}
	// A role without a surface is measured on its flat colour.
	set_skins(&f.ui, nil)
	f.skins[0] = {name = "plain", light = tokens(.Light)}
	set_skins(&f.ui, f.skins[:1])
	use_skin(&f.ui, "plain")
	for c in f.ui.skin.report.contrast {
		if c.role == "sheet" {
			testing.expect_value(t, c.surface.color, tokens(.Light).sheet)
			_, g := c.surface.gradient.?
			testing.expect(t, !g)
		}
	}
}

// The skin drives the host chrome (#313): popups take surface_raised and
// the bar surface; the highlight and the default skin stay flat.
@(test)
test_skin_drives_chrome_surfaces :: proc(t: ^testing.T) {
	f := new(Skin_Fixture)
	defer free(f)
	testing.expect(t, ui_init(&f.ui, .Light))
	defer ui_destroy(&f.ui)
	f.skins[0] = bevel_skin()
	set_skins(&f.ui, f.skins[:1])
	testing.expect(t, !dagda.palette_has_chrome_surface(f.ui.palette))
	use_skin(&f.ui, "bevel")
	pop, ok := f.ui.palette.chrome_popup_surface.?
	testing.expect(t, ok)
	testing.expect_value(t, pop.color, dagda.Color{200, 200, 200, 255})
	b, _ := pop.bevel.?
	testing.expect_value(t, b.width, f32(2))
	_, bar := f.ui.palette.chrome_bar_surface.?
	testing.expect(t, bar)
	_, hl := f.ui.palette.chrome_highlight_surface.?
	testing.expect(t, !hl)
	// Chrome is not scaled with the UI scale.
	set_theme(&f.ui, .Light, 2)
	pop, _ = f.ui.palette.chrome_popup_surface.?
	b, _ = pop.bevel.?
	testing.expect_value(t, b.width, f32(2))
	// High contrast keeps flat chrome.
	set_theme(&f.ui, .Light, 1, true)
	testing.expect(t, !dagda.palette_has_chrome_surface(f.ui.palette))
}

// DAGDA_SKIN pins a skin by name once set_skins gives it; use_skin still
// records the app's choice underneath.
@(test)
test_skin_env_pins :: proc(t: ^testing.T) {
	f := new(Skin_Fixture)
	defer free(f)
	testing.expect(t, ui_init(&f.ui, .Light))
	defer ui_destroy(&f.ui)
	f.ui.skin.env_len = copy(f.ui.skin.env[:], "bevel")
	f.skins[0] = {name = "other", light = tokens(.Light)}
	f.skins[1] = bevel_skin()
	set_skins(&f.ui, f.skins[:2])
	testing.expect_value(t, current_skin(&f.ui), "bevel")
	testing.expect(t, use_skin(&f.ui, "other"))
	testing.expect_value(t, current_skin(&f.ui), "bevel")
	testing.expect_value(t, f.ui.skin.selected, 1)
	testing.expect_value(t, f.ui.skin.report.active, "bevel")
}

// A skin that sets Tokens.corner_style = .Continuous applies continuous
// (squircle) corners to panels, buttons, checkboxes, sliders and inputs,
// and reverts to .Circular when switched back to DEFAULT_SKIN (#441).
@(test)
test_skin_continuous_corners :: proc(t: ^testing.T) {
	f := new(Skin_Fixture)
	defer free(f)
	testing.expect(t, ui_init(&f.ui, .Light))
	defer ui_destroy(&f.ui)
	lt := tokens(.Light)
	lt.corner_style = .Continuous
	lt.radius = 12
	dt := tokens(.Dark)
	dt.corner_style = .Continuous
	dt.radius = 12
	f.skins[0] = {name = "squircle", light = lt, dark = dt}
	err, _ := set_skins(&f.ui, f.skins[:1])
	testing.expect_value(t, err, Skin_Error.None)

	// Default skin keeps .Circular.
	build_skinned(&f.ui)
	p0, _ := graphic_of(&f.ui, 1)
	testing.expect_value(t, p0.corner_style, dagda.Corner_Style.Circular)
	b0, _ := button_style_of(&f.ui, 2)
	testing.expect_value(t, b0.corner_style, dagda.Corner_Style.Circular)

	// Switching to the squircle skin propagates .Continuous to rounded rects
	// (panel, input frame, checkbox, dialog, buttons) while keeping full
	// capsule pills (slider & switch tracks) circular.
	testing.expect(t, use_skin(&f.ui, "squircle"))
	build_skinned(&f.ui)
	// The text field's box is the host's (field_box.odin): its corners come
	// from the field style the control sets.
	field_corner := proc(ui: ^Ui, id: dagda.Object_Id) -> dagda.Corner_Style {
		for s in ui.field_styles[:ui.n_field_styles] {
			if s.id == id { return s.corner_style }
		}
		return .Circular
	}
	testing.expect_value(t, field_corner(&f.ui, 5), dagda.Corner_Style.Continuous)
	for id in ([?]dagda.Object_Id{1, part_id(7, 1), 8}) {
		g, found := graphic_of(&f.ui, id)
		testing.expectf(t, found, "graphic %v", id)
		testing.expectf(t, g.corner_style == .Continuous, "graphic %v corner_style=%v want .Continuous", id, g.corner_style)
	}
	for id in ([?]dagda.Object_Id{part_id(4, 1), part_id(6, 1)}) {
		g, found := graphic_of(&f.ui, id)
		testing.expectf(t, found, "capsule graphic %v", id)
		testing.expectf(t, g.corner_style == .Circular, "capsule %v corner_style=%v want .Circular", id, g.corner_style)
	}
	b1, _ := button_style_of(&f.ui, 2)
	testing.expect_value(t, b1.corner_style, dagda.Corner_Style.Continuous)
	b2, _ := button_style_of(&f.ui, 3)
	testing.expect_value(t, b2.corner_style, dagda.Corner_Style.Continuous)

	// Switching back to DEFAULT_SKIN restores .Circular.
	testing.expect(t, use_skin(&f.ui, DEFAULT_SKIN))
	build_skinned(&f.ui)
	p2, _ := graphic_of(&f.ui, 1)
	testing.expect_value(t, p2.corner_style, dagda.Corner_Style.Circular)
	b3, _ := button_style_of(&f.ui, 2)
	testing.expect_value(t, b3.corner_style, dagda.Corner_Style.Circular)
}
