#+test
package sdlhost

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// #312. Bevel pixels are exact at 1x and 2x (nearest-side normals, y down).
// A flat colour reuses the existing fill. A gradient with no bevel matches
// the gradient painter's endpoints. Button states, the pressed offset and
// the driver tree are checked on the same host the window uses.

@(private = "file")
Surf_Scene :: struct {
	canvas_size: dagda.Size,
	elements:    []dagda.Canvas_Element,
	graphics:    []Graphic,
	paths:       []Element_Path,
	styles:      []dagda.Button_Style_Entry,
	toggles:     []dagda.Toggle_Button,
	palette:     dagda.Palette,
}

@(private = "file")
surf_canvas :: proc(data: rawptr) -> dagda.Canvas {
	a := (^Surf_Scene)(data)
	return {size = a.canvas_size, elements = a.elements}
}

@(private = "file")
surf_setup :: proc(t: ^testing.T, h: ^Host, a: ^Surf_Scene, renderer: ^sdl.Renderer, viewport: dagda.Size) -> bool {
	h.renderer = renderer
	h.viewport = viewport
	h.app = {
		title          = "surface-test",
		width          = i32(viewport.width),
		height         = i32(viewport.height),
		user_data      = a,
		canvas         = surf_canvas,
		graphics       = a.graphics,
		paths          = a.paths,
		button_styles  = a.styles,
		toggle_buttons = a.toggles,
		palette        = &a.palette,
	}
	if !testing.expect(t, font_init(&h.font) && host_rebuild_frame(h)) {
		surf_destroy(h)
		return false
	}
	return true
}

@(private = "file")
surf_destroy :: proc(h: ^Host) {
	surface_cache_destroy(&h.surface_cache)
	delete(h.surface_reports)
	gradient_cache_destroy(&h.gradient_cache)
	delete(h.gradients)
	delete(h.gradient_stops)
	delete(h.rotations)
	delete(h.label_styles)
	delete(h.button_styles)
	delete(h.toggle_buttons)
	delete(h.driver_menu_checks)
	delete(h.driver_menu_tree)
	delete(h.driver_menu_labels)
	delete(h.driver_menu_access_keys)
	delete(h.menu_walk_levels)
	menu_submenu_index_destroy(&h.submenu_index)
	font_destroy(&h.font)
	dagda.frame_destroy(&h.driver_frame)
	dagda.frame_destroy(&h.frame)
}

@(private = "file")
surf_px :: proc(surface: ^sdl.Surface, x, y: i32) -> dagda.Color {
	r, g, b, a: u8
	_ = sdl.ReadSurfacePixel(surface, x, y, &r, &g, &b, &a)
	return {r, g, b, a}
}

@(private = "file")
surf_expect :: proc(t: ^testing.T, surface: ^sdl.Surface, x, y: i32, want: dagda.Color) {
	testing.expect_value(t, surf_px(surface, x, y), want)
}

@(private = "file")
surf_contains :: proc(t: ^testing.T, reply, frag: string) {
	if !strings.contains(reply, frag) {
		fmt.eprintf("missing {} in {}\n", frag, reply)
		testing.expect(t, false)
	}
}

@(private = "file")
surf_inspect :: proc(h: ^Host, role: string) -> string {
	req := fmt.tprintf(`{{"op":"inspect","role":"{}"}}`, role)
	reply, _ := driver.dispatch(host_driver_frame(h)^, nil, nil, req)
	return reply
}

@(private = "file")
SURF_PALETTE :: dagda.Palette{
	sheet          = {26, 31, 42, 255},
	button_fill    = {52, 108, 194, 255},
	button_hover   = {64, 124, 214, 255},
	button_pressed = {46, 98, 178, 255},
	button_border  = {118, 176, 255, 255},
	button_text    = {248, 250, 255, 255},
}

@(test)
test_surface_bevel_gradient_pixels_1x_and_2x :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	FILL :: dagda.Color{210, 60, 50, 255}
	LIGHT :: dagda.Color{255, 230, 210, 255}
	DARK :: dagda.Color{90, 20, 20, 255}
	ELLIPSE :: dagda.Color{40, 90, 200, 255}
	PATH0 :: dagda.Color{255, 80, 40, 255}
	PATH1 :: dagda.Color{40, 80, 220, 255}
	IN_FILL :: dagda.Color{40, 90, 160, 255}
	IN_LIGHT :: dagda.Color{220, 240, 255, 255}
	IN_DARK :: dagda.Color{10, 20, 50, 255}
	BTN_FILL :: dagda.Color{40, 140, 90, 255}
	BTN_LIGHT :: dagda.Color{230, 255, 230, 255}
	BTN_DARK :: dagda.Color{10, 60, 20, 255}
	GRAD0 :: dagda.Color{255, 0, 0, 255}
	GRAD1 :: dagda.Color{0, 0, 255, 255}

	raised_bev := dagda.Bevel{light = LIGHT, dark = DARK, width = 6, kind = .Raised}
	inset_bev := dagda.Bevel{light = IN_LIGHT, dark = IN_DARK, width = 6, kind = .Inset}
	btn_bev := dagda.Bevel{light = BTN_LIGHT, dark = BTN_DARK, width = 6, kind = .Raised}

	for scale in ([?]i32{1, 2}) {
		vw, vh: i32 = 400, 320
		surface := sdl.CreateSurface(vw * scale, vh * scale, .RGBA8888)
		if !testing.expect(t, surface != nil) { return }
		defer sdl.DestroySurface(surface)
		renderer := sdl.CreateSoftwareRenderer(surface)
		if !testing.expect(t, renderer != nil) { return }
		defer sdl.DestroyRenderer(renderer)

		path_stops := [2]dagda.Gradient_Stop{{0, PATH0}, {1, PATH1}}
		grad_stops := [2]dagda.Gradient_Stop{{0, GRAD0}, {1, GRAD1}}
		path_pts := [4]dagda.Point{{0, 0}, {1, 0}, {1, 1}, {0, 1}}
		elems := [6]dagda.Canvas_Element{
			{info = {1, "rect.bevel"}, kind = .Rectangle, bounds = {16, 16, 96, 64}},
			{info = {2, "ellipse.flat"}, kind = .Ellipse, bounds = {140, 16, 80, 64}},
			{info = {3, "path.grad"}, kind = .Path, bounds = {250, 16, 120, 80}},
			{info = {4, "rect.inset"}, kind = .Rectangle, bounds = {16, 200, 48, 48}},
			{info = {5, "btn.raised"}, kind = .Button, bounds = {16, 260, 100, 36}},
			{info = {6, "btn.grad"}, kind = .Button, bounds = {140, 260, 80, 36}},
		}
		graphics := [4]Graphic{
			{id = 1, surface = dagda.Surface{color = FILL, bevel = raised_bev}},
			{id = 2, surface = dagda.Surface{color = ELLIPSE}},
			{id = 3, surface = dagda.Surface{gradient = dagda.Gradient{kind = .Linear, angle_degrees = 90, stops = path_stops[:]}}},
			{id = 4, surface = dagda.Surface{color = IN_FILL, bevel = inset_bev}},
		}
		paths := [1]Element_Path{{id = 3, points = path_pts[:]}}
		styles := [2]dagda.Button_Style_Entry{
			{id = 5, style = {border = dagda.Color{}, surface = dagda.Surface{color = BTN_FILL, bevel = btn_bev}}},
			{id = 6, style = {border = dagda.Color{}, surface = dagda.Surface{gradient = dagda.Gradient{kind = .Linear, angle_degrees = 90, stops = grad_stops[:]}}}},
		}
		a := Surf_Scene{
			canvas_size = {400, 320},
			elements    = elems[:],
			graphics    = graphics[:],
			paths       = paths[:],
			styles      = styles[:],
			palette     = SURF_PALETTE,
		}
		h: Host
		ok := surf_setup(t, &h, &a, renderer, {400, 320})
		if !ok { return }
		defer surf_destroy(&h)

		host_draw(&h)
		testing.expect(t, sdl.FlushRenderer(renderer))

		s := scale
		// Raised rect. Top and left are light; bottom-right is dark; the
		// centre and the pixel just inside the band are the fill.
		surf_expect(t, surface, 16*s, 16*s, LIGHT)
		surf_expect(t, surface, 16*s, 40*s, LIGHT)
		surf_expect(t, surface, 60*s, 16*s, LIGHT)
		surf_expect(t, surface, 112*s - 1, 80*s - 1, DARK)
		surf_expect(t, surface, 60*s, 40*s, FILL)
		surf_expect(t, surface, 21*s, 40*s, LIGHT)
		surf_expect(t, surface, 22*s, 40*s, FILL)
		// Flat ellipse centre.
		surf_expect(t, surface, 180*s, 48*s, ELLIPSE)
		// Path gradient endpoints, and the inset swap.
		surf_expect(t, surface, 310*s, 16*s, PATH0)
		surf_expect(t, surface, 310*s, 96*s - 1, PATH1)
		surf_expect(t, surface, 16*s, 200*s, IN_DARK)
		surf_expect(t, surface, 64*s - 1, 248*s - 1, IN_LIGHT)
		surf_expect(t, surface, 28*s, 212*s, IN_FILL)
		// Button bevel and a vertical gradient through the button painter.
		surf_expect(t, surface, 16*s, 260*s, BTN_LIGHT)
		surf_expect(t, surface, 116*s - 1, 296*s - 1, BTN_DARK)
		surf_expect(t, surface, 28*s, 272*s, BTN_FILL)
		surf_expect(t, surface, 144*s, 260*s, GRAD0)
		surf_expect(t, surface, 144*s, 296*s - 1, GRAD1)

		if scale == 1 {
			// Two bevelled rects, the bevelled button and the gradient path: a path
			// gets edge coverage, so it is no longer handed to the gradient
			// painter (#312 edges).
			testing.expect_value(t, len(h.surface_cache.entries), 4)
			host_draw(&h)
			testing.expect_value(t, len(h.surface_cache.entries), 4)
			changed := graphics[0].surface.? or_else dagda.Surface{}
			bev := changed.bevel.? or_else dagda.Bevel{}
			bev.light = {1, 2, 3, 255}
			changed.bevel = bev
			graphics[0].surface = changed
			host_draw(&h)
			testing.expect(t, sdl.FlushRenderer(renderer))
			testing.expect_value(t, len(h.surface_cache.entries), 4)
			surf_expect(t, surface, 16, 16, {1, 2, 3, 255})
		}
	}
}

@(test)
test_surface_button_states_offset_and_tree :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	RED :: dagda.Color{200, 40, 40, 255}
	GREEN :: dagda.Color{40, 180, 60, 255}
	BLUE :: dagda.Color{40, 60, 200, 255}
	GRAY :: dagda.Color{120, 120, 120, 255}
	ORANGE :: dagda.Color{220, 140, 20, 255}
	TOGGLE :: dagda.Color{40, 160, 90, 255}
	PLAIN :: dagda.Color{52, 108, 194, 255}
	SHEET :: dagda.Color{26, 31, 42, 255}

	surface := sdl.CreateSurface(420, 140, .RGBA8888)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	renderer := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, renderer != nil) { return }
	defer sdl.DestroyRenderer(renderer)

	orange_stops := [2]dagda.Gradient_Stop{{0, ORANGE}, {1, ORANGE}}
	elems := [6]dagda.Canvas_Element{
		{info = {10, "btn.multi"}, kind = .Button, bounds = {20, 16, 110, 44}},
		{info = {11, "btn.disabled"}, kind = .Button, bounds = {140, 16, 110, 44}, disabled = true},
		{info = {12, "btn.only"}, kind = .Button, bounds = {260, 16, 110, 44}},
		{info = {13, "btn.toggle"}, kind = .Button, bounds = {20, 80, 110, 44}},
		{info = {14, "btn.plain"}, kind = .Button, bounds = {140, 80, 110, 44}},
		{info = {15, "btn.offset"}, kind = .Button, bounds = {260, 80, 110, 44}},
	}
	styles := [5]dagda.Button_Style_Entry{
		{id = 10, style = {
			surface = dagda.Surface{color = RED},
			hover_surface = dagda.Surface{color = GREEN},
			pressed_surface = dagda.Surface{color = BLUE},
		}},
		{id = 11, style = {disabled_surface = dagda.Surface{color = GRAY}}},
		{id = 12, style = {surface = dagda.Surface{color = RED}}},
		{id = 13, style = {surface = dagda.Surface{color = TOGGLE}}},
		{id = 15, style = {
			border = dagda.Color{},
			pressed_offset = dagda.Point{8, 0},
			surface = dagda.Surface{gradient = dagda.Gradient{kind = .Linear, stops = orange_stops[:]}},
			pressed_surface = dagda.Surface{gradient = dagda.Gradient{kind = .Linear, stops = orange_stops[:]}},
		}},
	}
	toggles := [1]dagda.Toggle_Button{{id = 13, state = .On}}
	a := Surf_Scene{
		canvas_size = {420, 140},
		elements    = elems[:],
		styles      = styles[:],
		toggles     = toggles[:],
		palette     = SURF_PALETTE,
	}
	h: Host
	ok := surf_setup(t, &h, &a, renderer, {420, 140})
	if !ok { return }
	defer surf_destroy(&h)

	draw := proc(t: ^testing.T, h: ^Host, renderer: ^sdl.Renderer) {
		host_draw(h)
		testing.expect(t, sdl.FlushRenderer(renderer))
	}
	draw(t, &h, renderer)

	// Resting colours. Samples sit inside the face, clear of the border.
	surf_expect(t, surface, 36, 28, RED)
	surf_expect(t, surface, 148, 24, GRAY)
	surf_expect(t, surface, 268, 24, RED)
	surf_expect(t, surface, 28, 92, TOGGLE)
	surf_expect(t, surface, 144, 84, PLAIN)
	surf_expect(t, surface, 260, 100, ORANGE)

	multi := surf_inspect(&h, "btn.multi")
	defer delete(multi)
	surf_contains(t, multi, `"surface":{"state":"normal","color":{"r":200,"g":40,"b":40,"a":255}}`)
	testing.expect(t, !strings.contains(multi, `"pressed_offset"`))

	dis := surf_inspect(&h, "btn.disabled")
	defer delete(dis)
	surf_contains(t, dis, `"surface":{"state":"disabled","color":{"r":120,"g":120,"b":120,"a":255}}`)
	testing.expect(t, !strings.contains(dis, `"pressed_offset"`))

	tog := surf_inspect(&h, "btn.toggle")
	defer delete(tog)
	surf_contains(t, tog, `"surface":{"state":"toggled","color":{"r":40,"g":160,"b":90,"a":255}}`)

	plain := surf_inspect(&h, "btn.plain")
	defer delete(plain)
	testing.expect(t, !strings.contains(plain, `"surface"`))

	off := surf_inspect(&h, "btn.offset")
	defer delete(off)
	surf_contains(t, off, `"surface":{"state":"normal"`)
	testing.expect(t, !strings.contains(off, `"pressed_offset"`))

	// Hover uses hover_surface. A button with only surface keeps that
	// surface while hovered, and the tree reports it.
	h.has_hovered = true
	h.hovered_id = 10
	draw(t, &h, renderer)
	surf_expect(t, surface, 36, 28, GREEN)
	hover := surf_inspect(&h, "btn.multi")
	defer delete(hover)
	surf_contains(t, hover, `"surface":{"state":"hover","color":{"r":40,"g":180,"b":60,"a":255}}`)

	h.hovered_id = 12
	draw(t, &h, renderer)
	surf_expect(t, surface, 268, 24, RED)
	only := surf_inspect(&h, "btn.only")
	defer delete(only)
	surf_contains(t, only, `"surface":{"state":"hover","color":{"r":200,"g":40,"b":40,"a":255}}`)

	// Pressed wins over hover, and the offset shifts a hard-edged face.
	h.has_hovered = false
	h.has_pressed = true
	h.pressed_id = 10
	draw(t, &h, renderer)
	surf_expect(t, surface, 36, 28, BLUE)
	pressed := surf_inspect(&h, "btn.multi")
	defer delete(pressed)
	surf_contains(t, pressed, `"surface":{"state":"pressed","color":{"r":40,"g":60,"b":200,"a":255}}`)

	h.pressed_id = 15
	draw(t, &h, renderer)
	surf_expect(t, surface, 260, 100, SHEET)
	surf_expect(t, surface, 276, 100, ORANGE)
	shifted := surf_inspect(&h, "btn.offset")
	defer delete(shifted)
	surf_contains(t, shifted, `"surface":{"state":"pressed","pressed_offset":{"x":8,"y":0}`)

	// Disabled stays disabled while the pointer is down on it.
	h.pressed_id = 11
	h.has_hovered = true
	h.hovered_id = 11
	draw(t, &h, renderer)
	surf_expect(t, surface, 148, 24, GRAY)
	still := surf_inspect(&h, "btn.disabled")
	defer delete(still)
	surf_contains(t, still, `"state":"disabled"`)
}
