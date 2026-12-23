#+test
package controls

import "core:math"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

@(private = "file")
composite_over :: proc(fg, bg: Color) -> Color {
	a := f32(fg.a) / 255.0
	blend :: proc(f, b: u8, a: f32) -> u8 {
		return u8(clamp(math.round(f32(f) * a + f32(b) * (1 - a)), 0, 255))
	}
	return {blend(fg.r, bg.r, a), blend(fg.g, bg.g, a), blend(fg.b, bg.b, a), 255}
}

@(test)
test_material_color_translucent_and_opaque_fallback :: proc(t: ^testing.T) {
	backdrops := [2]Color{{0, 0, 0, 255}, {255, 255, 255, 255}}
	for scheme in ([?]Scheme{.Light, .Dark}) {
		tok := tokens(scheme)

		// Active material without reduce_transparency yields translucent colours (0 < a < 255)
		// that remain readable (>= 4.5:1 for both body and muted text) even over unblurred
		// worst-case solid black and solid white backdrops.
		for role in ([?]Material_Surface_Role{.Sheet, .Surface, .Raised}) {
			c_live := material_color(tok, role, .Mica, false)
			testing.expect(t, c_live.a > 0 && c_live.a < 255, "active material should resolve translucent fill")
			for bg in backdrops {
				comp := composite_over(c_live, bg)
				body_ratio := dagda.color_contrast_ratio(tok.text, comp)
				muted_ratio := dagda.color_contrast_ratio(tok.text_muted, comp)
				testing.expectf(t, body_ratio >= 4.5, "scheme=%v role=%v bg=%v body contrast %.2f < 4.5", scheme, role, bg, body_ratio)
				testing.expectf(t, muted_ratio >= 4.5, "scheme=%v role=%v bg=%v muted contrast %.2f < 4.5", scheme, role, bg, muted_ratio)
			}

			// Active material == .None falls back to fully opaque (a == 255).
			c_none := material_color(tok, role, .None, false)
			testing.expect_value(t, c_none.a, u8(255))

			// reduce_transparency == true falls back to fully opaque even when material != .None.
			c_red := material_color(tok, role, .Acrylic, true)
			testing.expect_value(t, c_red, c_none)
			testing.expect_value(t, c_red.a, u8(255))

			// Opaque fallback must preserve WCAG AA (>= 4.5:1) contrast for body and muted text.
			ratio := dagda.color_contrast_ratio(tok.text, c_none)
			testing.expectf(t, ratio >= 4.5, "scheme=%v role=%v text contrast %.2f < 4.5", scheme, role, ratio)
			mratio := dagda.color_contrast_ratio(tok.text_muted, c_none)
			testing.expectf(t, mratio >= 4.5, "scheme=%v role=%v muted contrast %.2f < 4.5", scheme, role, mratio)
		}

		// High-contrast tokens always stay opaque even when a material is active.
		hc := tokens(scheme, 1, true)
		for role in ([?]Material_Surface_Role{.Sheet, .Surface, .Raised}) {
			c_hc := material_color(hc, role, .Mica, false)
			testing.expect_value(t, c_hc.a, u8(255))
			ratio := dagda.color_contrast_ratio(hc.text, c_hc)
			testing.expectf(t, ratio >= 7.0, "high-contrast scheme=%v role=%v contrast %.2f < 7.0", scheme, role, ratio)
		}
	}
}

@(test)
test_material_panel_preserves_role_surface_and_corner_style :: proc(t: ^testing.T) {
	ui: Ui
	if !testing.expect(t, ui_init(&ui, .Dark)) { return }
	defer ui_destroy(&ui)

	ui.tokens.corner_style = .Continuous
	ui.tokens.surfaces.surface = dagda.Surface{
		color = ui.tokens.surface,
		bevel = dagda.Bevel{width = 1, light = {255, 255, 255, 40}, dark = {0, 0, 0, 40}},
	}

	ui_begin(&ui, {400, 300})
	material_panel(&ui, 10, {12, 12, 180, 120}, .Surface)
	_ = ui_end(&ui)

	testing.expect(t, ui.n_graphics >= 1)
	g := ui.graphics[0]
	testing.expect_value(t, g.id, dagda.Object_Id(10))
	testing.expect_value(t, g.corner_style, dagda.Corner_Style.Continuous)
	_, has_surf := g.surface.?
	testing.expect(t, has_surf, "material_panel should preserve role_surface on opaque fallback")
}

@(test)
test_palette_for_material_and_custom_skin_zero_fallback :: proc(t: ^testing.T) {
	tok := tokens(.Dark)

	base := palette_of(tok)

	// No active material: palette_for_material matches palette_of.
	p_opaque := palette_for_material(tok, .None, false)
	testing.expect_value(t, p_opaque.sheet.?, base.sheet.?)
	testing.expect_value(t, p_opaque.background.?, base.background.?)
	testing.expect_value(t, p_opaque.letterbox.?, base.letterbox.?)
	testing.expect_value(t, p_opaque.chrome_bar.?, base.chrome_bar.?)
	testing.expect_value(t, p_opaque.chrome_surface.?, base.chrome_surface.?)
	testing.expect_value(t, p_opaque.sheet.?.a, u8(255))

	// Reduce transparency: also matches palette_of.
	p_red := palette_for_material(tok, .Mica, true)
	testing.expect_value(t, p_red.sheet.?, base.sheet.?)
	testing.expect_value(t, p_red.background.?, base.background.?)
	testing.expect_value(t, p_red.chrome_bar.?, base.chrome_bar.?)
	testing.expect_value(t, p_red.chrome_surface.?, base.chrome_surface.?)

	// Active material without reduce_transparency: sheet & chrome get translucent fills.
	p_live := palette_for_material(tok, .Mica, false)
	testing.expect(t, p_live.sheet.?.a < 255)
	testing.expect(t, p_live.background.?.a < 255)
	testing.expect(t, p_live.letterbox.?.a < 255)
	testing.expect(t, p_live.chrome_bar.?.a < 255)
	testing.expect(t, p_live.chrome_surface.?.a < 255)

	// Custom skin with zeroed translucent tokens derives sensible translucent alpha.
	custom := tok
	custom.sheet_translucent = {}
	custom.surface_translucent = {}
	custom.raised_translucent = {}
	c_derived := material_color(custom, .Surface, .Sidebar, false)
	testing.expect(t, c_derived.a > 0 && c_derived.a < 255)
	testing.expect_value(t, c_derived.r, custom.surface.r)
	testing.expect_value(t, c_derived.g, custom.surface.g)
	testing.expect_value(t, c_derived.b, custom.surface.b)
}

@(test)
test_material_panel_region_only_opaque_window_renders_translucent_sidebar :: proc(t: ^testing.T) {
	ID_SIDEBAR :: dagda.Object_Id(10)
	ID_SUB_PANEL :: dagda.Object_Id(11)
	ID_CARD :: dagda.Object_Id(20)

	State :: struct {
		ui:                    Ui,
		regions:               [1]dagda.Material_Region,
		saw_regions_active:    bool,
		sidebar_color:         Color,
		card_color:            Color,
		window_default_color:  Color,
		explicit_active_color: Color,
	}

	build_canvas :: proc(ud: rawptr) -> dagda.Canvas {
		s := (^State)(ud)
		ui := &s.ui
		set_theme(ui, .Dark)
		ui_begin(ui, {480, 320})

		s.saw_regions_active = sdlhost.window_material_regions_active()
		s.sidebar_color = material_surface_color(ui, .Surface, ID_SIDEBAR)
		s.card_color = material_surface_color(ui, .Raised, ID_CARD)
		s.window_default_color = material_surface_color(ui, .Surface)
		s.explicit_active_color = material_surface_color(
			ui,
			.Surface,
			active_material = s.saw_regions_active ? .Sidebar : .None,
		)

		// Sidebar panel matches Material_Region{id = ID_SIDEBAR} -> translucent.
		material_panel(ui, ID_SIDEBAR, {0, 0, 180, 320}, .Surface, role = "test.sidebar", radius = 0)
		// Sub-panel inside the sidebar explicitly targets region_id = ID_SIDEBAR -> translucent.
		material_panel(ui, ID_SUB_PANEL, {16, 200, 148, 80}, .Raised, role = "test.subpanel", region_id = ID_SIDEBAR)
		// Main workspace card is NOT in App.material_regions -> stays opaque on opaque window.
		material_panel(ui, ID_CARD, {220, 40, 200, 120}, .Raised, role = "test.card")
		return ui_end(ui)
	}

	s: State
	if !testing.expect(t, ui_init(&s.ui, .Dark)) { return }
	defer ui_destroy(&s.ui)

	s.regions[0] = {id = ID_SIDEBAR, material = .Sidebar}
	app := sdlhost.App{
		title            = "region-only-controls-test",
		width            = 480,
		height           = 320,
		user_data        = &s,
		canvas           = build_canvas,
		window_material  = .None,
		material_regions = s.regions[:],
	}
	attach(&s.ui, &app)

	samples := [4][2]i32{
		{40, 40},   // inside ID_SIDEBAR (translucent surface over alpha-0 hole)
		{80, 240},  // inside ID_SUB_PANEL (region_id = ID_SIDEBAR, translucent raised)
		{300, 100}, // inside ID_CARD (non-region panel -> opaque)
		{300, 240}, // bare window sheet -> opaque
	}
	pixels: [4][4]u8
	if !testing.expect(t, sdlhost.test_render_material_regions_only(app, 480, 320, samples[:], pixels[:])) {
		return
	}

	testing.expect(t, s.saw_regions_active, "simulated region-only host should report window_material_regions_active() == true")
	testing.expect(t, s.sidebar_color.a > 0 && s.sidebar_color.a < 255, "region-matched sidebar should resolve translucent color")
	testing.expect_value(t, s.card_color.a, u8(255))
	testing.expect_value(t, s.window_default_color.a, u8(255))
	testing.expect(t, s.explicit_active_color.a > 0 && s.explicit_active_color.a < 255, "explicit active_material should resolve translucent color")

	// Sidebar pixel must be translucent (0 < alpha < 255) over the cleared hole.
	testing.expectf(t, pixels[0][3] > 0 && pixels[0][3] < 255, "expected translucent sidebar pixel alpha (0 < a < 255), got %d", pixels[0][3])
	testing.expect_value(t, pixels[0][3], s.ui.tokens.surface_translucent.a)
	// Sub-panel targeting region_id = ID_SIDEBAR blends translucent raised over translucent sidebar (< 255).
	testing.expectf(t, pixels[1][3] > 0 && pixels[1][3] < 255, "expected translucent sub-panel pixel alpha (0 < a < 255), got %d", pixels[1][3])
	// Non-region card and bare window sheet must remain fully opaque (alpha == 255).
	testing.expectf(t, pixels[2][3] == 255, "expected opaque non-region card alpha 255, got %d", pixels[2][3])
	testing.expectf(t, pixels[3][3] == 255, "expected opaque window background alpha 255, got %d", pixels[3][3])
}
