#+test
package sdlhost

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// #312 image surfaces. Exact pixels at 1x and 2x on the software renderer:
// nine-slice corners keep their natural size on a canvas rectangle and on a
// button, the image is clipped to an ellipse and a path, Fit letterboxes
// over the colour, a translucent image blends over the colour, the bevel
// paints over the image, an unknown id paints exactly as no image, and an
// image-only surface paints the same pixels as the #311 Graphic fill.

@(private = "file")
SI_RED :: dagda.Color{200, 30, 30, 255}
@(private = "file")
SI_YEL :: dagda.Color{230, 200, 40, 255}
@(private = "file")
SI_BLU :: dagda.Color{30, 60, 200, 255}
@(private = "file")
SI_CYAN :: dagda.Color{40, 200, 200, 255}
@(private = "file")
SI_GRN :: dagda.Color{40, 150, 70, 255}
@(private = "file")
SI_WHITE :: dagda.Color{255, 255, 255, 255}
@(private = "file")
SI_LIGHT :: dagda.Color{250, 240, 220, 255}
@(private = "file")
SI_DARK :: dagda.Color{20, 20, 40, 255}
@(private = "file")
SI_SHEET :: dagda.Color{26, 31, 42, 255}

@(private = "file")
SI_Scene :: struct {
	elements: []dagda.Canvas_Element,
}

@(private = "file")
si_canvas :: proc(data: rawptr) -> dagda.Canvas {
	a := (^SI_Scene)(data)
	return {size = {260, 220}, elements = a.elements}
}

@(private = "file")
si_set :: proc(pix: []u8, w, x, y: int, c: dagda.Color) {
	off := (y * w + x) * 4
	pix[off + 0] = c.r
	pix[off + 1] = c.g
	pix[off + 2] = c.b
	pix[off + 3] = c.a
}

// si_frame draws a 12x12 frame: 4px corners, edges and a centre colour.
@(private = "file")
si_frame :: proc(pix: []u8, centre: dagda.Color) {
	for y in 0 ..< 12 {
		for x in 0 ..< 12 {
			cx := x < 4 || x >= 8
			cy := y < 4 || y >= 8
			col := centre
			if cx && cy {
				col = SI_RED
			} else if cx || cy {
				col = SI_YEL
			}
			si_set(pix, 12, x, y, col)
		}
	}
}

@(private = "file")
si_px :: proc(surface: ^sdl.Surface, x, y: i32) -> dagda.Color {
	r, g, b, a: u8
	_ = sdl.ReadSurfacePixel(surface, x, y, &r, &g, &b, &a)
	return {r, g, b, a}
}

@(private = "file")
si_expect :: proc(t: ^testing.T, surface: ^sdl.Surface, x, y: i32, want: dagda.Color, loc := #caller_location) {
	testing.expect_value(t, si_px(surface, x, y), want, loc)
}

// si_same expects the w x h region at (ax, ay) to equal the one at (bx, by).
@(private = "file")
si_same :: proc(t: ^testing.T, surface: ^sdl.Surface, ax, ay, bx, by, w, h: i32, loc := #caller_location) {
	for y in 0 ..< h {
		for x in 0 ..< w {
			a := si_px(surface, ax + x, ay + y)
			b := si_px(surface, bx + x, by + y)
			if a != b {
				fmt.eprintf("region differs at +({},{}): {} vs {}\n", x, y, a, b)
				testing.expect(t, false, "regions differ", loc = loc)
				return
			}
		}
	}
}

@(private = "file")
si_inspect :: proc(h: ^Host, role: string) -> string {
	req := fmt.tprintf(`{{"op":"inspect","role":"{}"}}`, role)
	reply, _ := driver.dispatch(host_driver_frame(h)^, nil, nil, req)
	return reply
}

@(private = "file")
si_contains :: proc(t: ^testing.T, reply, frag: string, loc := #caller_location) {
	if !strings.contains(reply, frag) {
		fmt.eprintf("missing {} in {}\n", frag, reply)
		testing.expect(t, false, "fragment missing", loc = loc)
	}
}

@(test)
test_surface_image_pixels_1x_and_2x :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	frame_px: [12 * 12 * 4]u8
	frame_hover_px: [12 * 12 * 4]u8
	checker_px: [2 * 2 * 4]u8
	semi_px: [2 * 2 * 4]u8
	si_frame(frame_px[:], SI_BLU)
	si_frame(frame_hover_px[:], SI_CYAN)
	si_set(checker_px[:], 2, 0, 0, SI_RED)
	si_set(checker_px[:], 2, 1, 0, SI_BLU)
	si_set(checker_px[:], 2, 0, 1, SI_BLU)
	si_set(checker_px[:], 2, 1, 1, SI_RED)
	for y in 0 ..< 2 {
		for x in 0 ..< 2 {
			si_set(semi_px[:], 2, x, y, {0, 0, 255, 128})
		}
	}
	nine :: proc(id: u64) -> dagda.Surface_Image {
		return {id = id, fit = .Nine_Slice, slice_left = 4, slice_top = 4, slice_right = 4, slice_bottom = 4}
	}

	for scale in ([?]i32{1, 2}) {
		s := scale
		surface := sdl.CreateSurface(260 * s, 220 * s, .RGBA8888)
		if !testing.expect(t, surface != nil) { return }
		defer sdl.DestroySurface(surface)
		renderer := sdl.CreateSoftwareRenderer(surface)
		if !testing.expect(t, renderer != nil) { return }
		defer sdl.DestroyRenderer(renderer)

		tri := [3]dagda.Point{{0, 0}, {1, 0}, {0, 1}}
		elems := [11]dagda.Canvas_Element{
			{info = {1, "rect.nine"}, kind = .Rectangle, bounds = {10, 10, 60, 40}},
			{info = {2, "ellipse.tile"}, kind = .Ellipse, bounds = {90, 10, 60, 40}},
			{info = {3, "path.stretch"}, kind = .Path, bounds = {170, 10, 60, 40}},
			{info = {4, "rect.fit"}, kind = .Rectangle, bounds = {10, 60, 80, 40}},
			{info = {5, "rect.semi"}, kind = .Rectangle, bounds = {110, 60, 40, 40}},
			{info = {6, "rect.bevel"}, kind = .Rectangle, bounds = {170, 60, 40, 40}},
			{info = {7, "btn.nine"}, kind = .Button, bounds = {10, 110, 100, 40}},
			{info = {8, "rect.unknown"}, kind = .Rectangle, bounds = {130, 110, 40, 40}},
			{info = {9, "rect.noimg"}, kind = .Rectangle, bounds = {190, 110, 40, 40}},
			{info = {10, "rect.only"}, kind = .Rectangle, bounds = {10, 160, 60, 40}},
			{info = {11, "img.graphic"}, kind = .Image, bounds = {90, 160, 60, 40}},
		}
		graphics := [10]Graphic{
			{id = 1, surface = dagda.Surface{color = SI_GRN, image = nine(1)}},
			{id = 2, surface = dagda.Surface{color = SI_GRN, image = dagda.Surface_Image{id = 3, fit = .Tile}}},
			{id = 3, surface = dagda.Surface{color = SI_GRN, image = dagda.Surface_Image{id = 1, fit = .Stretch}}},
			{id = 4, surface = dagda.Surface{color = SI_GRN, image = dagda.Surface_Image{id = 1, fit = .Fit}}},
			{id = 5, surface = dagda.Surface{color = SI_WHITE, image = dagda.Surface_Image{id = 4, fit = .Stretch}}},
			{id = 6, surface = dagda.Surface{
				color = SI_GRN,
				image = nine(1),
				bevel = dagda.Bevel{light = SI_LIGHT, dark = SI_DARK, width = 3, kind = .Raised},
			}},
			{id = 8, corner_radius = 8, surface = dagda.Surface{color = SI_GRN, image = dagda.Surface_Image{id = 999, fit = .Tile}}},
			{id = 9, corner_radius = 8, surface = dagda.Surface{color = SI_GRN}},
			{id = 10, surface = dagda.Surface{image = nine(1)}},
			{id = 11, image_id = 1, image_fit = .Nine_Slice, slice_left = 4, slice_top = 4, slice_right = 4, slice_bottom = 4},
		}
		paths := [1]Element_Path{{id = 3, points = tri[:]}}
		styles := [1]dagda.Button_Style_Entry{
			{id = 7, style = {
				border = dagda.Color{},
				surface = dagda.Surface{image = nine(1)},
				hover_surface = dagda.Surface{image = nine(2)},
			}},
		}
		images := [4]Image_Source{
			{id = 1, format = .RGBA, width = 12, height = 12, bytes = frame_px[:]},
			{id = 2, format = .RGBA, width = 12, height = 12, bytes = frame_hover_px[:]},
			{id = 3, format = .RGBA, width = 2, height = 2, bytes = checker_px[:]},
			{id = 4, format = .RGBA, width = 2, height = 2, bytes = semi_px[:]},
		}
		palette := dagda.Palette{sheet = SI_SHEET}
		scene := SI_Scene{elements = elems[:]}

		h: Host
		h.renderer = renderer
		h.viewport = {260, 220}
		h.app = {
			title         = "surface-image-test",
			width         = 260,
			height        = 220,
			user_data     = &scene,
			canvas        = si_canvas,
			graphics      = graphics[:],
			paths         = paths[:],
			button_styles = styles[:],
			images        = images[:],
			palette       = &palette,
		}
		defer {
			surface_cache_destroy(&h.surface_cache)
			image_fill_cache_destroy(&h.image_fill_cache)
			destroy_image_cache(&h)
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
		if !testing.expect(t, font_init(&h.font) && host_rebuild_frame(&h)) { return }
		host_draw(&h)
		testing.expect(t, sdl.FlushRenderer(renderer))

		// Nine-slice rectangle: 4pt corners at every scale, edges, centre.
		si_expect(t, surface, 10*s, 10*s, SI_RED)
		si_expect(t, surface, 14*s - 1, 14*s - 1, SI_RED)
		si_expect(t, surface, 14*s, 10*s, SI_YEL)
		si_expect(t, surface, 10*s, 14*s, SI_YEL)
		si_expect(t, surface, 40*s, 30*s, SI_BLU)
		si_expect(t, surface, 66*s, 30*s, SI_YEL)
		si_expect(t, surface, 70*s - 1, 50*s - 1, SI_RED)
		// Tiled ellipse: the bounding-box corner is outside the shape.
		si_expect(t, surface, 90*s, 10*s, SI_SHEET)
		si_expect(t, surface, 120*s, 30*s, SI_RED)
		si_expect(t, surface, 121*s, 30*s, SI_BLU)
		// Stretched path: the triangle clips the image.
		si_expect(t, surface, 170*s, 10*s, SI_RED)
		si_expect(t, surface, 195*s, 15*s, SI_YEL)
		si_expect(t, surface, 230*s - 1, 50*s - 1, SI_SHEET)
		// Fit letterboxes a square image over the colour.
		si_expect(t, surface, 12*s, 80*s, SI_GRN)
		si_expect(t, surface, 88*s, 80*s, SI_GRN)
		si_expect(t, surface, 30*s, 60*s, SI_RED)
		si_expect(t, surface, 50*s, 80*s, SI_BLU)
		// A half-alpha blue over white.
		si_expect(t, surface, 130*s, 80*s, {127, 127, 255, 255})
		// The bevel paints over the image; the image shows inside the band.
		si_expect(t, surface, 171*s, 80*s, SI_LIGHT)
		si_expect(t, surface, 210*s - 1, 80*s, SI_DARK)
		si_expect(t, surface, 173*s, 80*s, SI_YEL)
		si_expect(t, surface, 190*s, 80*s, SI_BLU)
		// Nine-slice button face.
		si_expect(t, surface, 10*s, 110*s, SI_RED)
		si_expect(t, surface, 14*s - 1, 114*s - 1, SI_RED)
		si_expect(t, surface, 14*s, 110*s, SI_YEL)
		si_expect(t, surface, 60*s, 130*s, SI_BLU)
		si_expect(t, surface, 110*s - 1, 150*s - 1, SI_RED)
		// An unknown image id paints exactly as the same surface without one.
		si_same(t, surface, 130*s, 110*s, 190*s, 110*s, 40*s, 40*s)
		testing.expect(t, si_px(surface, 150*s, 130*s) == SI_GRN)
		// An image-only surface paints the #311 nine-slice fill.
		si_same(t, surface, 10*s, 160*s, 90*s, 160*s, 60*s, 40*s)
		si_expect(t, surface, 40*s, 180*s, SI_BLU)

		if scale == 1 {
			nine_tree := si_inspect(&h, "rect.nine")
			defer delete(nine_tree)
			si_contains(t, nine_tree, `"image":{"id":1,"fit":"nine_slice","slice":{"left":4,"top":4,"right":4,"bottom":4,"tile_center":false}}`)
			unknown := si_inspect(&h, "rect.unknown")
			defer delete(unknown)
			si_contains(t, unknown, `"image":{"id":999,"fit":"tile"`)
			noimg := si_inspect(&h, "rect.noimg")
			defer delete(noimg)
			testing.expect(t, !strings.contains(noimg, `"image"`))

			entries := len(h.surface_cache.entries)
			host_draw(&h)
			testing.expect_value(t, len(h.surface_cache.entries), entries)
		}

		// Hover swaps the button's image; the corners keep their size.
		h.has_hovered = true
		h.hovered_id = 7
		host_draw(&h)
		testing.expect(t, sdl.FlushRenderer(renderer))
		si_expect(t, surface, 60*s, 130*s, SI_CYAN)
		si_expect(t, surface, 14*s - 1, 114*s - 1, SI_RED)
		si_expect(t, surface, 14*s, 114*s, SI_CYAN)
		hover := si_inspect(&h, "btn.nine")
		defer delete(hover)
		si_contains(t, hover, `"surface":{"state":"hover","color":{"r":0,"g":0,"b":0,"a":0},"image":{"id":2,"fit":"nine_slice"`)
	}
}

@(test)
test_surface_image_over_blend :: proc(t: ^testing.T) {
	// Over opaque: the gradient readback blend. Over transparent: the
	// image pixel. Fully transparent image: the colour.
	testing.expect_value(t, surface_image_over({255, 255, 255, 255}, {0, 0, 255, 128}), dagda.Color{127, 127, 255, 255})
	testing.expect_value(t, surface_image_over({}, {10, 20, 30, 128}), dagda.Color{10, 20, 30, 128})
	testing.expect_value(t, surface_image_over({1, 2, 3, 200}, {9, 9, 9, 0}), dagda.Color{1, 2, 3, 200})
	testing.expect_value(t, surface_image_over({1, 2, 3, 200}, {9, 9, 9, 255}), dagda.Color{9, 9, 9, 255})
	// Half over half: alpha 0.5 + 0.5 * 0.5 = 0.75, colour weighted 2:1.
	got := surface_image_over({0, 0, 0, 128}, {255, 255, 255, 128})
	testing.expect(t, got.a == 191 || got.a == 192)
	testing.expect(t, got.r == 170 || got.r == 171)
}

@(test)
test_image_fill_map_stretch_and_fit :: proc(t: ^testing.T) {
	pix: [4 * 2 * 4]u8
	item := Cached_Image{width = 4, height = 2, pixels = pix[:], scale = 1}
	// Stretch: the box maps onto the whole image.
	m := image_fill_map(item, .Stretch, 0, 0, 0, 0, false, 40, 40)
	off, ok := image_fill_map_offset(m, item, 0.5, 0.5)
	testing.expect(t, ok && off == 0)
	off, ok = image_fill_map_offset(m, item, 39.5, 39.5)
	testing.expect(t, ok && off == (1 * 4 + 3) * 4)
	// Fit: a 4x2 image in a 40x40 box is 40x20, centred, rows 10..30.
	m = image_fill_map(item, .Fit, 0, 0, 0, 0, false, 40, 40)
	_, ok = image_fill_map_offset(m, item, 20, 5)
	testing.expect(t, !ok)
	_, ok = image_fill_map_offset(m, item, 20, 35)
	testing.expect(t, !ok)
	off, ok = image_fill_map_offset(m, item, 0.5, 10.5)
	testing.expect(t, ok && off == 0)
	off, ok = image_fill_map_offset(m, item, 39.5, 29.5)
	testing.expect(t, ok && off == (1 * 4 + 3) * 4)
}
