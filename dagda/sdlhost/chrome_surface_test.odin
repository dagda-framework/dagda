#+test
package sdlhost

import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// #313: Palette chrome surfaces. Pixels from the real host render on the
// software renderer at 1x and 2x: a gradient bar, a tiled popup texture
// under a bevel, a bevelled highlight; the flat colours when unset and at
// high contrast; the popup surface's own shadow replacing popup_shadow;
// the driver's "chrome" report; and surface_text_contrast.

@(private = "file") CS_SIZE :: dagda.Object_Id(1)
@(private = "file") CS_OPT :: dagda.Object_Id(100)
@(private = "file") CS_ALIGN :: dagda.Object_Id(300)
@(private = "file") CS_BOLD :: dagda.Object_Id(301)
@(private = "file") CS_LEFT :: dagda.Object_Id(310)
@(private = "file") CS_CENTER :: dagda.Object_Id(311)

@(private = "file") CS_BAR_TOP :: dagda.Color{250, 240, 220, 255}
@(private = "file") CS_BAR_BOTTOM :: dagda.Color{200, 180, 140, 255}
@(private = "file") CS_TILE_A :: dagda.Color{250, 246, 236, 255}
@(private = "file") CS_TILE_B :: dagda.Color{232, 222, 200, 255}
@(private = "file") CS_POPUP_LIGHT :: dagda.Color{255, 255, 255, 255}
@(private = "file") CS_POPUP_DARK :: dagda.Color{180, 160, 120, 255}
@(private = "file") CS_HI :: dagda.Color{214, 166, 92, 255}
@(private = "file") CS_HI_LIGHT :: dagda.Color{246, 220, 168, 255}
@(private = "file") CS_HI_DARK :: dagda.Color{150, 100, 40, 255}
@(private = "file") CS_TEXT :: dagda.Color{40, 26, 10, 255}

@(private = "file")
CS_App :: struct {
	elements:  [1]dagda.Canvas_Element,
	options:   [3]dagda.Dropdown_Option,
	dropdowns: [1]dagda.Dropdown,
	format:    [2]Menu_Item,
	align:     [2]Menu_Item,
	menus:     [1]Menu,
	submenus:  [1]Submenu,
	tile:      [2 * 2 * 4]u8,
	images:    [1]Image_Source,
	bar_stops: [2]dagda.Gradient_Stop,
	palette:   dagda.Palette,
}

@(private = "file")
cs_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	a := (^CS_App)(user_data)
	a.elements = {{info = {id = CS_SIZE, role = "tb.size"}, kind = .Button, text = "14", bounds = {20, 60, 120, 32}}}
	return {size = {width = 640, height = 360}, elements = a.elements[:]}
}

@(private = "file")
cs_choose :: proc(user_data: rawptr, choice: Dropdown_Choice) -> Dropdown_Result {
	return .Accepted
}

@(private = "file")
cs_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	return true
}

// cs_palette is the chrome colours of the test, with or without surfaces.
@(private = "file")
cs_palette :: proc(a: ^CS_App, surfaces: bool) -> dagda.Palette {
	p := dagda.Palette{
		chrome_bar       = dagda.Color{230, 216, 190, 255},
		chrome_surface   = dagda.Color{248, 240, 224, 255},
		chrome_border    = dagda.Color{120, 90, 50, 255},
		chrome_text      = CS_TEXT,
		chrome_highlight = CS_HI,
	}
	if !surfaces {
		return p
	}
	a.bar_stops = {{0, CS_BAR_TOP}, {1, CS_BAR_BOTTOM}}
	p.chrome_bar_surface = dagda.Surface{
		color    = {230, 216, 190, 255},
		gradient = dagda.Gradient{kind = .Linear, angle_degrees = 90, stops = a.bar_stops[:]},
	}
	p.chrome_popup_surface = dagda.Surface{
		color = CS_TILE_A,
		image = dagda.Surface_Image{id = 1, fit = .Tile},
		bevel = dagda.Bevel{light = CS_POPUP_LIGHT, dark = CS_POPUP_DARK, width = 3, kind = .Raised},
	}
	p.chrome_highlight_surface = dagda.Surface{
		color = CS_HI,
		bevel = dagda.Bevel{light = CS_HI_LIGHT, dark = CS_HI_DARK, width = 2, kind = .Raised},
	}
	return p
}

@(private = "file")
cs_setup :: proc(t: ^testing.T, h: ^Host, a: ^CS_App, renderer: ^sdl.Renderer, surfaces: bool) -> (ok: bool) {
	a.options = {{info = {id = CS_OPT, role = "size.12"}, text = "12"}, {info = {id = CS_OPT + 1, role = "size.14"}, text = "14"}, {info = {id = CS_OPT + 2, role = "size.18"}, text = "18"}}
	a.dropdowns = {{id = CS_SIZE, kind = .List, options = a.options[:], selected = CS_OPT + 1}}
	a.align = {{{id = CS_LEFT, role = "align.left"}, "Left", true}, {{id = CS_CENTER, role = "align.center"}, "Center", true}}
	a.format = {{{id = CS_ALIGN, role = "format.align"}, "Align", true}, {{id = CS_BOLD, role = "format.bold"}, "Bold", true}}
	a.menus = {{text = "Format", items = a.format[:]}}
	a.submenus = {{item_id = CS_ALIGN, items = a.align[:]}}
	// A 2x2 tile: A B / B A at its natural size of 2x2 points.
	for i in 0 ..< 4 {
		c := (i == 0 || i == 3) ? CS_TILE_A : CS_TILE_B
		a.tile[i * 4 + 0], a.tile[i * 4 + 1], a.tile[i * 4 + 2], a.tile[i * 4 + 3] = c.r, c.g, c.b, c.a
	}
	a.images = {{id = 1, format = .RGBA, width = 2, height = 2, bytes = a.tile[:]}}
	a.palette = cs_palette(a, surfaces)
	h^ = Host{
		app = App{
			title = "Chrome surfaces", width = 640, height = 400, user_data = a,
			canvas = cs_canvas, handle = cs_handle,
			dropdowns = a.dropdowns[:], on_dropdown = cs_choose,
			menus = a.menus[:], submenus = a.submenus[:],
			images = a.images[:],
			palette = &a.palette,
		},
		viewport = {width = 640, height = 400},
		renderer = renderer,
	}
	h.menu.highlighted = -1
	if !testing.expect(t, font_init(&h.font)) { return false }
	if !testing.expect(t, host_rebuild_frame(h)) { return false }
	return true
}

@(private = "file")
cs_destroy :: proc(h: ^Host) {
	text_edit_destroy(&h.text_edit)
	dagda.frame_destroy(&h.driver_frame)
	dagda.frame_destroy(&h.frame)
	font_destroy_textures(&h.font)
	font_destroy(&h.font)
	destroy_image_cache(h)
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

@(private = "file")
cs_key :: proc(h: ^Host, key: sdl.Keycode) {
	for type in ([?]sdl.EventType{.KEY_DOWN, .KEY_UP}) {
		ev: sdl.Event
		ev.type = type
		ev.key.key = key
		if rebuild, _, _ := host_dispatch_key_event(h, &ev); rebuild {
			_ = host_rebuild_frame(h)
		}
	}
}

@(private = "file")
cs_px :: proc(s: ^sdl.Surface, x, y: f32) -> dagda.Color {
	p := ([^]u8)(s.pixels)[i32(y) * s.pitch + i32(x) * 4:]
	return {p[0], p[1], p[2], p[3]}
}

@(private = "file")
cs_inspect :: proc(h: ^Host, role: string) -> string {
	req := fmt.tprintf(`{{"op":"inspect","role":"{}"}}`, role)
	reply, _ := driver.dispatch(host_driver_frame(h)^, nil, nil, req)
	return reply
}

// cs_open_menu opens the menu and its submenu (Align, then Left lit).
@(private = "file")
cs_open_menu :: proc(h: ^Host) {
	menu_open_bar(h, 0, true)
	cs_key(h, sdl.K_RIGHT)
}

@(test)
test_chrome_surfaces_paint_at_1x_and_2x :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	for scale in ([?]f32{1, 2}) {
		k := scale
		surface := sdl.CreateSurface(i32(640 * k), i32(400 * k), .RGBA32)
		if !testing.expect(t, surface != nil) { return }
		defer sdl.DestroySurface(surface)
		r := sdl.CreateSoftwareRenderer(surface)
		if !testing.expect(t, r != nil) { return }
		defer sdl.DestroyRenderer(r)
		a: CS_App
		h: Host
		ok := cs_setup(t, &h, &a, r, true)
		defer cs_destroy(&h)
		if !ok { return }
		ch := host_chrome(&h)

		// The bar: the gradient's first stop on the top row, darker below.
		testing.expect(t, host_render(&h))
		testing.expect_value(t, cs_px(surface, 600 * k, 0), CS_BAR_TOP)
		low := cs_px(surface, 600 * k, 28 * k)
		testing.expectf(t, low.r < CS_BAR_TOP.r && low.r > CS_BAR_BOTTOM.r, "%vx: bar gradient %v", k, low)

		cs_open_menu(&h)
		testing.expect(t, host_render(&h))
		if !testing.expect_value(t, h.menu.depth, 1) { return }
		top := menu_level_rect(&h, 0)
		// The border stays the flat chrome border; the bevel is just inside.
		mid := math.floor((top.y + top.height * 0.5) * k)
		testing.expect_value(t, cs_px(surface, top.x * k, mid), dagda.Color{ch.popup_border.r, ch.popup_border.g, ch.popup_border.b, 255})
		testing.expect_value(t, cs_px(surface, top.x * k + 1, mid), CS_POPUP_LIGHT)
		// The tile under the unlit row, anchored at the popup's top-left.
		bold := menu_level_item_rect(&h, 0, top, 1)
		for dy in 0 ..< 4 {
			for dx in 0 ..< 4 {
				lx := bold.x + bold.width - 30 + f32(dx)
				ly := bold.y + 4 + f32(dy)
				tx := int(lx - top.x) % 2 // the 2x2-pixel tile is 2x2 points
				ty := int(ly - top.y) % 2
				want := tx == ty ? CS_TILE_A : CS_TILE_B
				testing.expectf(t, cs_px(surface, lx * k, ly * k) == want, "%vx: tile at (%v,%v): %v want %v", k, lx, ly, cs_px(surface, lx * k, ly * k), want)
			}
		}
		// The lit submenu row: bevel light on the left, dark on the right,
		// the surface colour inside.
		sub := menu_level_rect(&h, 1)
		left := menu_level_item_rect(&h, 1, sub, 0)
		rm := math.floor((left.y + left.height * 0.5) * k)
		testing.expect_value(t, cs_px(surface, left.x * k, rm), CS_HI_LIGHT)
		testing.expect_value(t, cs_px(surface, (left.x + left.width) * k - 1, rm), CS_HI_DARK)
		testing.expect_value(t, cs_px(surface, (left.x + left.width - 6) * k, (left.y + 3) * k), CS_HI)
		// The open title on the highlight surface.
		title := menu_bar_title_rect(&h, 0)
		testing.expect_value(t, cs_px(surface, title.x * k, (title.y + title.height * 0.5) * k), CS_HI_LIGHT)
		cs_key(&h, sdl.K_ESCAPE)
		cs_key(&h, sdl.K_ESCAPE)

		// An open list: the popup texture and the lit row's bevel.
		h.focus = {has_focus = true, focused_id = CS_SIZE}
		cs_key(&h, sdl.K_SPACE)
		cs_key(&h, sdl.K_DOWN)
		testing.expect(t, host_render(&h))
		popup, rows := dropdown_popup_rect(&h)
		testing.expect_value(t, cs_px(surface, popup.x * k + 1, (popup.y + popup.height * 0.5) * k), CS_POPUP_LIGHT)
		lit := dropdown_row_rect(&h, popup, rows, 2)
		testing.expect_value(t, cs_px(surface, lit.x * k, math.floor((lit.y + lit.height * 0.5) * k)), CS_HI_LIGHT)
		cs_key(&h, sdl.K_ESCAPE)
	}
}

// Unset surfaces and high contrast paint the flat chrome colours: the same
// pixels as a palette without surfaces.
@(test)
test_chrome_surfaces_unset_and_high_contrast_are_flat :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	render :: proc(t: ^testing.T, surfaces, high: bool, out: []u8) -> bool {
		surface := sdl.CreateSurface(640, 400, .RGBA32)
		if surface == nil { return false }
		defer sdl.DestroySurface(surface)
		r := sdl.CreateSoftwareRenderer(surface)
		if r == nil { return false }
		defer sdl.DestroyRenderer(r)
		a: CS_App
		h: Host
		ok := cs_setup(t, &h, &a, r, surfaces)
		defer cs_destroy(&h)
		if !ok { return false }
		if high {
			h.appearance.initialized = true
			h.appearance.current = dagda.appearance_default()
			h.appearance.current.contrast = .High
		}
		cs_open_menu(&h)
		if !host_render(&h) { return false }
		if high && surfaces {
			_, has := chrome_surface(&h, .Popup)
			testing.expect(t, !has, "high contrast ignores the popup surface")
			reply := cs_inspect(&h, "format.bold")
			defer delete(reply)
			testing.expect(t, !strings.contains(reply, `"chrome"`))
		}
		for y in 0 ..< 400 {
			row := ([^]u8)(surface.pixels)[i32(y) * surface.pitch:]
			copy(out[y * 640 * 4:(y + 1) * 640 * 4], row[:640 * 4])
		}
		return true
	}
	flat := make([]u8, 640 * 400 * 4)
	defer delete(flat)
	other := make([]u8, 640 * 400 * 4)
	defer delete(other)
	if !testing.expect(t, render(t, false, false, flat)) { return }
	if !testing.expect(t, render(t, true, false, other)) { return }
	testing.expect(t, string(flat) != string(other), "surfaces change the menu")
	if !testing.expect(t, render(t, false, true, flat)) { return }
	if !testing.expect(t, render(t, true, true, other)) { return }
	testing.expect(t, string(flat) == string(other), "high contrast paints the flat colours")
}

// A popup surface's own shadow replaces Palette.popup_shadow; an explicit
// shadow that paints nothing removes it; none set keeps popup_shadow.
@(test)
test_chrome_popup_surface_shadow_replaces_popup_shadow :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	RED :: dagda.Color{200, 0, 0, 255}
	BLUE :: dagda.Color{0, 0, 200, 255}
	Case :: struct {
		own:  Maybe(dagda.Shadow),
		want: Maybe(dagda.Color), // nil: the window background
	}
	cases := [3]Case{
		{own = nil, want = RED},
		{own = dagda.Shadow{offset = {0, 8}, color = BLUE}, want = BLUE},
		{own = dagda.Shadow{offset = {0, 8}, color = {}}, want = nil},
	}
	for c, i in cases {
		surface := sdl.CreateSurface(640, 400, .RGBA32)
		if !testing.expect(t, surface != nil) { return }
		defer sdl.DestroySurface(surface)
		r := sdl.CreateSoftwareRenderer(surface)
		if !testing.expect(t, r != nil) { return }
		defer sdl.DestroyRenderer(r)
		a: CS_App
		h: Host
		ok := cs_setup(t, &h, &a, r, true)
		defer cs_destroy(&h)
		if !ok { return }
		a.palette.popup_shadow = dagda.Shadow{offset = {0, 8}, color = RED}
		ps := a.palette.chrome_popup_surface.?
		ps.shadow = c.own
		a.palette.chrome_popup_surface = ps
		// Below the popup's right end, clear of the toolbar: the window as
		// it is with the menu closed, or a hard shadow colour.
		testing.expect(t, host_render(&h))
		menu_open_bar(&h, 0, false)
		top := menu_level_rect(&h, 0)
		at := [2]f32{top.x + top.width - 8, top.y + top.height + 4}
		_ = menu_close(&h)
		testing.expect(t, host_render(&h))
		closed := cs_px(surface, at.x, at.y)
		menu_open_bar(&h, 0, false)
		testing.expect(t, host_render(&h))
		got := cs_px(surface, at.x, at.y)
		want := c.want.? or_else closed
		testing.expectf(t, got == want, "case %d: below the popup %v, want %v", i, got, want)
	}
}

// The driver reports the chrome surface under titles and rows.
@(test)
test_chrome_surfaces_driver_report :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	for surfaces in ([?]bool{true, false}) {
		surface := sdl.CreateSurface(640, 400, .RGBA32)
		if !testing.expect(t, surface != nil) { return }
		defer sdl.DestroySurface(surface)
		r := sdl.CreateSoftwareRenderer(surface)
		if !testing.expect(t, r != nil) { return }
		defer sdl.DestroyRenderer(r)
		a: CS_App
		h: Host
		ok := cs_setup(t, &h, &a, r, surfaces)
		defer cs_destroy(&h)
		if !ok { return }
		title := cs_inspect(&h, "menu.title")
		cs_open_menu(&h)
		testing.expect(t, host_render(&h))
		bold := cs_inspect(&h, "format.bold")
		align := cs_inspect(&h, "format.align")
		left := cs_inspect(&h, "align.left")
		open_title := cs_inspect(&h, "menu.title")
		defer {
			delete(title)
			delete(bold)
			delete(align)
			delete(left)
			delete(open_title)
		}
		if !surfaces {
			for reply in ([?]string{title, bold, align, left, open_title}) {
				testing.expectf(t, !strings.contains(reply, `"surface"`), "no surfaces, no report: %s", reply)
			}
			continue
		}
		testing.expectf(t, strings.contains(title, `"surface":{"state":"normal","chrome":"bar","color":`), "%s", title)
		testing.expectf(t, strings.contains(title, `"gradient":`), "%s", title)
		testing.expectf(t, strings.contains(bold, `"chrome":"popup"`) && strings.contains(bold, `"image":{"id":1,"fit":"tile"`), "%s", bold)
		testing.expectf(t, strings.contains(align, `"chrome":"highlight"`), "Align stays lit while its submenu is open: %s", align)
		testing.expectf(t, strings.contains(left, `"chrome":"highlight"`) && strings.contains(left, `"bevel":{"kind":"raised","width":2`), "%s", left)
		testing.expectf(t, strings.contains(open_title, `"chrome":"highlight"`), "%s", open_title)
	}
}

// surface_text_contrast: the worst pixel under the text, after the bevel,
// with images as drawn and translucency over the backdrop.
@(test)
test_surface_text_contrast :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	surface := sdl.CreateSurface(64, 64, .RGBA32)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	r := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, r != nil) { return }
	defer sdl.DestroyRenderer(r)
	BLACK :: dagda.Color{0, 0, 0, 255}
	WHITE :: dagda.Color{255, 255, 255, 255}
	checker: [2 * 2 * 4]u8
	for i in 0 ..< 4 {
		v := u8((i == 0 || i == 3) ? 255 : 0)
		checker[i * 4 + 0], checker[i * 4 + 1], checker[i * 4 + 2], checker[i * 4 + 3] = v, v, v, 255
	}
	images := [1]Image_Source{{id = 7, format = .RGBA, width = 2, height = 2, bytes = checker[:]}}
	h: Host
	h.renderer = r
	h.viewport = {64, 64}
	h.app.images = images[:]
	defer destroy_image_cache(&h)

	near :: proc(a, b: f64) -> bool { return math.abs(a - b) < 0.01 }
	size := dagda.Size{100, 30}
	all := dagda.Rect{0, 0, 100, 30}

	c, worst, ok := surface_text_contrast(&h, {color = WHITE}, BLACK, size, all)
	testing.expect(t, ok && near(c, 21), "black on white")
	testing.expect_value(t, worst, WHITE)

	stops := [2]dagda.Gradient_Stop{{0, BLACK}, {1, WHITE}}
	grad := dagda.Surface{color = WHITE, gradient = dagda.Gradient{kind = .Linear, stops = stops[:]}}
	c, _, ok = surface_text_contrast(&h, grad, WHITE, size, all)
	testing.expectf(t, ok && near(c, 1), "white text reaches the white end: %v", c)
	c, _, ok = surface_text_contrast(&h, grad, WHITE, size, {0, 0, 10, 30})
	testing.expectf(t, ok && c > 10, "only the dark end under the text: %v", c)

	// The bevel paints over the colour: dark text on a dark edge.
	bev := dagda.Surface{color = WHITE, bevel = dagda.Bevel{light = {20, 20, 20, 255}, dark = {20, 20, 20, 255}, width = 2}}
	c, _, ok = surface_text_contrast(&h, bev, BLACK, size, {10, 10, 20, 10})
	testing.expect(t, ok && near(c, 21), "inside the bevel")
	c, worst, ok = surface_text_contrast(&h, bev, BLACK, size, {0, 10, 20, 10})
	testing.expectf(t, ok && c < 1.3, "over the bevel: %v", c)
	testing.expect_value(t, worst, dagda.Color{20, 20, 20, 255})

	// A tiled image as drawn: black and white squares.
	tiled := dagda.Surface{color = WHITE, image = dagda.Surface_Image{id = 7, fit = .Tile}}
	c, _, ok = surface_text_contrast(&h, tiled, BLACK, size, {4, 4, 10, 10})
	testing.expectf(t, ok && near(c, 1), "a black tile under black text: %v", c)
	c, _, ok = surface_text_contrast(&h, tiled, BLACK, size, {0, 0, 1, 1})
	testing.expectf(t, ok && near(c, 21), "only the white corner tile: %v", c)
	c, _, ok = surface_text_contrast(&h, tiled, BLACK, size, {0, 0, 1, 1}, scale = 2)
	testing.expectf(t, ok && near(c, 21), "at 2x the tile keeps its size: %v", c)

	// A translucent surface over the backdrop.
	c, worst, ok = surface_text_contrast(&h, {color = {255, 255, 255, 0}}, WHITE, size, all, backdrop = BLACK)
	testing.expect(t, ok && near(c, 21), "a clear surface shows the backdrop")
	testing.expect_value(t, worst, BLACK)

	// Nothing to measure.
	_, _, ok = surface_text_contrast(&h, {color = WHITE}, BLACK, size, {200, 0, 10, 10})
	testing.expect(t, !ok, "text outside the surface")
	_, _, ok = surface_text_contrast(&h, {color = WHITE}, BLACK, {0, 30}, all)
	testing.expect(t, !ok, "an empty surface")
}

// The final-frame audit lists text on chrome surfaces with its contrast,
// including a closed menu measured at the size it opens at; an app with no
// chrome surface keeps its audit unchanged.
@(test)
test_chrome_surfaces_audit :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	for surfaces in ([?]bool{true, false}) {
		surface := sdl.CreateSurface(640, 400, .RGBA32)
		if !testing.expect(t, surface != nil) { return }
		defer sdl.DestroySurface(surface)
		r := sdl.CreateSoftwareRenderer(surface)
		if !testing.expect(t, r != nil) { return }
		defer sdl.DestroyRenderer(r)
		a: CS_App
		h: Host
		ok := cs_setup(t, &h, &a, r, surfaces)
		defer cs_destroy(&h)
		if !ok { return }
		if surfaces {
			// Dark tiles under the dark text fail.
			ps := a.palette.chrome_popup_surface.?
			ps.color = {60, 40, 20, 255}
			ps.image = nil
			a.palette.chrome_popup_surface = ps
		}
		testing.expect(t, host_render(&h))
		b := strings.builder_make()
		defer strings.builder_destroy(&b)
		testing.expect(t, write_audit(&h, &b))
		out := strings.to_string(b)
		if !surfaces {
			testing.expect(t, !strings.contains(out, "chrome_text"), "no chrome surfaces, no chrome_text")
			continue
		}
		testing.expectf(t, strings.contains(out, `"chrome_text":[{"surface":"bar","role":"menu.title","id":null,"text":"Format","open":true`), "%s", out)
		testing.expectf(t, strings.contains(out, `{"surface":"popup","role":"menu.item","id":301,"text":"Bold","open":false`), "%s", out)
		testing.expectf(t, strings.contains(out, `{"surface":"highlight","role":"menu.item","id":301,"text":"Bold","open":false`), "%s", out)
		// The popup row fails; the highlight passes.
		doc, err := json.parse_string(out)
		defer json.destroy_value(doc)
		if !testing.expect(t, err == nil) { return }
		for v in doc.(json.Object)["chrome_text"].(json.Array) {
			e := v.(json.Object)
			if e["text"].(json.String) != "Bold" { continue }
			contrast := f64(e["contrast"].(json.Float))
			switch e["surface"].(json.String) {
			case "popup":     testing.expectf(t, contrast < 4.5, "popup %v", contrast)
			case "highlight": testing.expectf(t, contrast >= 4.5, "highlight %v", contrast)
			}
		}
	}
}
