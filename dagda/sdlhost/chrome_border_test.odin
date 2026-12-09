#+test
package sdlhost

import "core:math"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

// #314: a chrome border whose alpha is 0 is not drawn (chrome_border_drawn),
// the rule Button_Style.border already follows. On the software renderer at
// 1x and 2x: the menu bar's bottom line, an open menu's outline and a
// tooltip's outline show what is under them (the bar, the popup fill, a
// popup surface's own bevel) instead of the border's RGB. With alpha 255
// the same pixels are the border, so the test sees the difference.

@(private = "file") CB_BOLD :: dagda.Object_Id(1)
@(private = "file") CB_ITEM :: dagda.Object_Id(100)
@(private = "file") CB_BAR :: dagda.Color{230, 216, 190, 255}
@(private = "file") CB_POPUP :: dagda.Color{248, 240, 224, 255}
@(private = "file") CB_LIGHT :: dagda.Color{255, 255, 255, 255}
@(private = "file") CB_DARK :: dagda.Color{150, 120, 80, 255}

@(private = "file")
CB_App :: struct {
	elements: [1]dagda.Canvas_Element,
	items:    [2]Menu_Item,
	menus:    [1]Menu,
	tips:     [1]dagda.Tooltip,
	palette:  dagda.Palette,
}

@(private = "file")
cb_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	a := (^CB_App)(user_data)
	a.elements = {{info = {id = CB_BOLD, role = "fmt.bold"}, kind = .Button, text = "B", bounds = {300, 120, 40, 32}}}
	a.tips = {{id = CB_BOLD, text = "Bold"}}
	return {size = {width = 640, height = 400}, elements = a.elements[:]}
}

@(private = "file")
cb_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	return true
}

@(private = "file")
cb_render :: proc(t: ^testing.T, k: f32, border_alpha: u8, surfaced: bool, check: proc(t: ^testing.T, h: ^Host, s: ^sdl.Surface, k: f32, border: dagda.Color)) {
	surface := sdl.CreateSurface(i32(640 * k), i32(400 * k), .RGBA32)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	r := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, r != nil) { return }
	defer sdl.DestroyRenderer(r)
	a := new(CB_App)
	defer free(a)
	a.items = {{{id = CB_ITEM, role = "fmt.item"}, "Bold", true}, {{id = CB_ITEM + 1, role = "fmt.item2"}, "Italic", true}}
	a.menus = {{text = "Format", items = a.items[:]}}
	border := dagda.Color{120, 90, 50, border_alpha}
	a.palette = dagda.Palette{chrome_bar = CB_BAR, chrome_surface = CB_POPUP, chrome_border = border, chrome_text = dagda.Color{20, 20, 20, 255}}
	if surfaced {
		a.palette.chrome_popup_surface = dagda.Surface{color = CB_POPUP, bevel = dagda.Bevel{light = CB_LIGHT, dark = CB_DARK, width = 3}}
	}
	h := Host{
		app = App{
			title = "Chrome border", width = 640, height = 400, user_data = a,
			canvas = cb_canvas, handle = cb_handle, menus = a.menus[:],
			tooltips = a.tips[:], palette = &a.palette,
		},
		viewport = {width = 640, height = 400},
		renderer = r,
		tooltip = {delay_ms = 500},
	}
	h.menu.highlighted = -1
	defer {
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
		font_destroy_textures(&h.font)
		font_destroy(&h.font)
		destroy_image_cache(&h)
		gradient_cache_destroy(&h.gradient_cache)
		shadow_cache_destroy(&h.shadow_cache)
		image_fill_cache_destroy(&h.image_fill_cache)
		surface_cache_destroy(&h.surface_cache)
		delete(h.surface_reports)
		delete(h.chrome_text_notes)
		delete(h.tooltips)
		delete(h.toggle_buttons)
		delete(h.button_styles)
		delete(h.label_styles)
		delete(h.styled_texts)
		delete(h.styled_text_spans)
		delete(h.styled_text_aligns)
		delete(h.dropdown_entries)
		delete(h.dropdown_options)
		delete(h.color_entries)
		delete(h.color_swatches)
		delete(h.driver_menu_checks)
		delete(h.driver_menu_tree)
		delete(h.driver_menu_labels)
		delete(h.driver_menu_access_keys)
		delete(h.menu_walk_levels)
		menu_submenu_index_destroy(&h.submenu_index)
		delete(h.rotations)
		delete(h.text_families)
		delete(h.gradients)
		delete(h.gradient_stops)
	}
	if !testing.expect(t, font_init(&h.font)) { return }
	if !testing.expect(t, host_rebuild_frame(&h)) { return }
	check(t, &h, surface, k, {border.r, border.g, border.b, 255})
}

@(private = "file")
cb_px :: proc(s: ^sdl.Surface, x, y: f32) -> dagda.Color {
	p := ([^]u8)(s.pixels)[i32(y) * s.pitch + i32(x) * 4:]
	return {p[0], p[1], p[2], p[3]}
}

// The menu bar's bottom line and an open menu's outline.
@(private = "file")
cb_menu :: proc(t: ^testing.T, h: ^Host, s: ^sdl.Surface, k: f32, border: dagda.Color) {
	menu_open_bar(h, 0, true)
	testing.expect(t, host_render(h))
	if !testing.expect(t, h.menu.kind == .Menu_Bar, "the menu is open") { return }
	m := menu_metrics(h)
	top := menu_level_rect(h, 0)
	mid := math.floor((top.y + top.height * 0.5) * k)
	bar := cb_px(s, 600 * k, m.bar_h * k - 1)
	edge := cb_px(s, top.x * k, mid)
	data := (^CB_App)(h.app.user_data)
	if data.palette.chrome_border.?.a == 0 {
		testing.expectf(t, bar == CB_BAR, "%vx: bar line %v, want the bar %v", k, bar, CB_BAR)
		_, surfaced := data.palette.chrome_popup_surface.?
		want := surfaced ? CB_LIGHT : CB_POPUP
		testing.expectf(t, edge == want, "%vx: menu edge %v, want %v (no border)", k, edge, want)
	} else {
		testing.expectf(t, bar == border, "%vx: bar line %v, want the border %v", k, bar, border)
		testing.expectf(t, edge == border, "%vx: menu edge %v, want the border %v", k, edge, border)
	}
}

// A tooltip on a popup surface takes the chrome border.
@(private = "file")
cb_tooltip :: proc(t: ^testing.T, h: ^Host, s: ^sdl.Surface, k: f32, border: dagda.Color) {
	el, _ := dagda.find(h.frame, CB_BOLD)
	h.tooltip.modality = .Pointer
	h.hover.has_point, h.hover.outside = true, false
	h.hover.point = {el.bounds.x + el.bounds.width * 0.5, el.bounds.y + el.bounds.height * 0.5}
	_ = tooltip_update(h, 1000)
	_ = tooltip_update(h, 1500)
	e, ok := dagda.tooltip_of(h.frame, CB_BOLD)
	if !testing.expect(t, ok && e.visible, "the tooltip is shown") { return }
	testing.expect(t, host_render(h))
	b := e.bounds
	edge := cb_px(s, b.x * k, math.floor((b.y + b.height * 0.5) * k))
	data := (^CB_App)(h.app.user_data)
	if data.palette.chrome_border.?.a == 0 {
		testing.expectf(t, edge == CB_LIGHT, "%vx: tooltip edge %v, want the surface's bevel %v", k, edge, CB_LIGHT)
	} else {
		testing.expectf(t, edge == border, "%vx: tooltip edge %v, want the border %v", k, edge, border)
	}
}

@(test)
test_chrome_border_alpha_zero_is_not_drawn :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	for k in ([?]f32{1, 2}) {
		for alpha in ([?]u8{0, 255}) {
			cb_render(t, k, alpha, false, cb_menu)
			cb_render(t, k, alpha, true, cb_menu)
			cb_render(t, k, alpha, true, cb_tooltip)
		}
	}
}
