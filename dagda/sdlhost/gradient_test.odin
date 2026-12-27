#+test
package sdlhost

import "core:math"
import "core:mem"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

@(private = "file")
Grad_Test_App :: struct {
	canvas_size: dagda.Size,
	elements:    []dagda.Canvas_Element,
	graphics:    []Graphic,
	paths:       []Element_Path,
	gradients:   []dagda.Element_Gradient,
	rotations:   []dagda.Element_Rotation,
}

@(private = "file")
grad_test_canvas :: proc(data: rawptr) -> dagda.Canvas {
	a := (^Grad_Test_App)(data)
	return {size = a.canvas_size, elements = a.elements}
}

@(private = "file")
grad_test_setup :: proc(t: ^testing.T, h: ^Host, a: ^Grad_Test_App, renderer: ^sdl.Renderer, viewport: dagda.Size) -> bool {
	h.renderer = renderer
	h.viewport = viewport
	h.app = {
		title     = "grad-test",
		width     = i32(viewport.width),
		height    = i32(viewport.height),
		user_data = a,
		canvas    = grad_test_canvas,
		graphics  = a.graphics,
		paths     = a.paths,
		gradients = a.gradients,
		rotations = a.rotations,
	}
	if !testing.expect(t, host_rebuild_frame(h)) {
		grad_test_destroy(h)
		return false
	}
	return true
}

@(private = "file")
grad_test_destroy :: proc(h: ^Host) {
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
	dagda.frame_destroy(&h.driver_frame)
	dagda.frame_destroy(&h.frame)
}

@(private = "file")
grad_read_pixel :: proc(surface: ^sdl.Surface, x, y: i32) -> dagda.Color {
	r, g, b, a: u8
	_ = sdl.ReadSurfacePixel(surface, x, y, &r, &g, &b, &a)
	return {r, g, b, a}
}

@(private = "file")
grad_color_close :: proc(a, b: dagda.Color, tol: int = 2) -> bool {
	return abs(int(a.r) - int(b.r)) <= tol &&
	       abs(int(a.g) - int(b.g)) <= tol &&
	       abs(int(a.b) - int(b.b)) <= tol &&
	       abs(int(a.a) - int(b.a)) <= tol
}

@(test)
test_gradient_exact_vertical_endpoints_1x_and_2x :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	TOP :: dagda.Color{0x1F, 0x3A, 0x93, 255}
	BOT :: dagda.Color{0x6F, 0xA8, 0xDC, 255}
	stops := [2]dagda.Gradient_Stop{
		{position = 0, color = TOP},
		{position = 1, color = BOT},
	}
	elems := [1]dagda.Canvas_Element{
		{info = {1, "slide.bg"}, kind = .Rectangle, bounds = {0, 0, 1280, 720}},
	}
	grads := [1]dagda.Element_Gradient{
		{id = 1, gradient = {kind = .Linear, angle_degrees = 90, stops = stops[:]}},
	}

	samples_1x: [5]dagda.Color
	samples_2x: [5]dagda.Color

	for scale in ([?]i32{1, 2}) {
		w := 1280 * scale
		h_px := 720 * scale
		surface := sdl.CreateSurface(w, h_px, .RGBA8888)
		if !testing.expect(t, surface != nil) { return }
		defer sdl.DestroySurface(surface)
		renderer := sdl.CreateSoftwareRenderer(surface)
		if !testing.expect(t, renderer != nil) { return }
		defer sdl.DestroyRenderer(renderer)

		a := Grad_Test_App{
			canvas_size = {1280, 720},
			elements    = elems[:],
			gradients   = grads[:],
		}
		h: Host
		ok := grad_test_setup(t, &h, &a, renderer, {1280, 720})
		if !ok { return }
		defer grad_test_destroy(&h)

		host_draw(&h)
		testing.expect(t, sdl.FlushRenderer(renderer))

		// Exact endpoints at left, centre, right on top and bottom rows.
		for x in ([?]i32{0, w / 2, w - 1}) {
			testing.expect_value(t, grad_read_pixel(surface, x, 0), TOP)
			testing.expect_value(t, grad_read_pixel(surface, x, h_px - 1), BOT)
		}

		// Record 5 vertical positions (0%, 25%, 50%, 75%, 100%) to compare 1x vs 2x.
		fracs := [5]f32{0, 0.25, 0.5, 0.75, 1}
		for f, i in fracs {
			y := i32(math.round(f * f32(h_px - 1)))
			c := grad_read_pixel(surface, w / 2, y)
			if scale == 1 {
				samples_1x[i] = c
			} else {
				samples_2x[i] = c
			}
		}
		// Monotonic increase in R, G, B from top to bottom.
		for i in 1 ..< 5 {
			c0 := scale == 1 ? samples_1x[i - 1] : samples_2x[i - 1]
			c1 := scale == 1 ? samples_1x[i] : samples_2x[i]
			testing.expect(t, c1.r > c0.r && c1.g > c0.g && c1.b > c0.b)
		}
	}

	// 1x and 2x match within 1 LSB at every sampled fraction (no banding drift).
	for i in 0 ..< 5 {
		testing.expect(t, grad_color_close(samples_1x[i], samples_2x[i], 1))
	}
}

@(test)
test_gradient_nonsquare_angles_radial_multistop_and_alpha :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	surface := sdl.CreateSurface(420, 460, .RGBA8888)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	renderer := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, renderer != nil) { return }
	defer sdl.DestroyRenderer(renderer)

	// Unsorted 3-stop gradient for non-square 45° linear rect (400x100).
	stops_3 := [3]dagda.Gradient_Stop{
		{position = 1.0, color = {0, 0, 255, 255}},
		{position = 0.0, color = {255, 0, 0, 255}},
		{position = 0.5, color = {0, 255, 0, 255}},
	}
	// Radial gradient on non-square 400x120 with off-centre focus (0.25, 0.5).
	stops_rad := [2]dagda.Gradient_Stop{
		{position = 0.0, color = {255, 255, 255, 255}},
		{position = 1.0, color = {20, 40, 120, 255}},
	}
	// Translucent gradient over solid red backdrop.
	stops_alpha := [2]dagda.Gradient_Stop{
		{position = 0.0, color = {0, 200, 255, 255}},
		{position = 1.0, color = {0, 200, 255, 0}},
	}

	elems := [4]dagda.Canvas_Element{
		{info = {1, "lin.45"}, kind = .Rectangle, bounds = {10, 10, 400, 100}},
		{info = {2, "rad.offcenter"}, kind = .Rectangle, bounds = {10, 130, 400, 120}},
		{info = {3, "alpha.under"}, kind = .Rectangle, bounds = {10, 270, 400, 100}},
		{info = {4, "alpha.over"}, kind = .Rectangle, bounds = {10, 270, 400, 100}},
	}
	graphics := [1]Graphic{
		{id = 3, fill = {200, 40, 40, 255}},
	}
	grads := [3]dagda.Element_Gradient{
		{id = 1, gradient = {kind = .Linear, angle_degrees = 45, stops = stops_3[:]}},
		{id = 2, gradient = {kind = .Radial, center = {0.25, 0.5}, radius = 0.5, stops = stops_rad[:]}},
		{id = 4, gradient = {kind = .Linear, angle_degrees = 0, stops = stops_alpha[:]}},
	}

	a := Grad_Test_App{
		canvas_size = {420, 460},
		elements    = elems[:],
		graphics    = graphics[:],
		gradients   = grads[:],
	}
	h: Host
	ok := grad_test_setup(t, &h, &a, renderer, {420, 460})
	if !ok { return }
	defer grad_test_destroy(&h)

	host_draw(&h)
	testing.expect(t, sdl.FlushRenderer(renderer))

	// Non-square 45° linear: top-left exact red, bottom-right exact blue, centre green.
	testing.expect_value(t, grad_read_pixel(surface, 10, 10), dagda.Color{255, 0, 0, 255})
	testing.expect_value(t, grad_read_pixel(surface, 409, 109), dagda.Color{0, 0, 255, 255})
	testing.expect(t, grad_color_close(grad_read_pixel(surface, 210, 60), {0, 255, 0, 255}, 4))
	// Geometric 45° check: moving (+30, -30) from centre stays on the same iso-line (still ~green).
	testing.expect(t, grad_color_close(grad_read_pixel(surface, 240, 30), {0, 255, 0, 255}, 6))

	// Off-centre radial: focus at (10 + 100, 130 + 60) = (110, 190) is near white; far right is outer colour.
	testing.expect(t, grad_color_close(grad_read_pixel(surface, 110, 190), {255, 255, 255, 255}, 4))
	testing.expect_value(t, grad_read_pixel(surface, 400, 190), dagda.Color{20, 40, 120, 255})

	// Alpha fade over red backdrop {200, 40, 40, 255}:
	// Left edge (a=255) is cyan {0, 200, 255}; right edge (a=0) reveals pure red backdrop {200, 40, 40};
	// middle blends ~50/50.
	testing.expect_value(t, grad_read_pixel(surface, 10, 320), dagda.Color{0, 200, 255, 255})
	testing.expect_value(t, grad_read_pixel(surface, 409, 320), dagda.Color{200, 40, 40, 255})
	mid := grad_read_pixel(surface, 210, 320)
	testing.expect(t, mid.r > 80 && mid.r < 120 && mid.b > 120 && mid.b < 170)
}

@(test)
test_gradient_shapes_rounded_ellipse_path_rotated_and_backgrounds :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	surface := sdl.CreateSurface(520, 320, .RGBA8888)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	renderer := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, renderer != nil) { return }
	defer sdl.DestroyRenderer(renderer)

	BG :: dagda.Color{20, 20, 20, 255}
	stops_v := [2]dagda.Gradient_Stop{
		{position = 0, color = {240, 80, 40, 255}},
		{position = 1, color = {40, 180, 240, 255}},
	}
	stops_r := [2]dagda.Gradient_Stop{
		{position = 0, color = {255, 240, 120, 255}},
		{position = 1, color = {140, 40, 180, 255}},
	}
	// Concave L-shape polygon in normalized 0..1 coordinates.
	l_pts := [6]dagda.Point{
		{0.0, 0.0}, {1.0, 0.0}, {1.0, 0.35},
		{0.35, 0.35}, {0.35, 1.0}, {0.0, 1.0},
	}

	elems := [7]dagda.Canvas_Element{
		{info = {1, "bg"}, kind = .Rectangle, bounds = {0, 0, 520, 320}},
		{info = {2, "rounded"}, kind = .Rectangle, bounds = {20, 20, 120, 100}},
		{info = {3, "ellipse"}, kind = .Ellipse, bounds = {160, 20, 140, 100}},
		{info = {4, "path.l"}, kind = .Path, bounds = {320, 20, 120, 100}},
		{info = {5, "rot.rect"}, kind = .Rectangle, bounds = {40, 160, 100, 100}},
		{info = {6, "label.bg"}, kind = .Label, text = "", bounds = {180, 160, 140, 60}},
		{info = {7, "solid.fallback"}, kind = .Rectangle, bounds = {350, 160, 120, 60}},
	}
	graphics := [4]Graphic{
		{id = 1, fill = BG},
		{id = 2, corner_radius = 24, stroke = {255, 255, 255, 255}, stroke_width = 2},
		{id = 4, stroke = {255, 255, 255, 255}, stroke_width = 2},
		{id = 7, fill = {60, 140, 80, 255}},
	}
	paths := [1]Element_Path{
		{id = 4, points = l_pts[:]},
	}
	rotations := [1]dagda.Element_Rotation{
		{id = 5, angle_degrees = 45},
	}
	// Include an invalid gradient (< 2 stops) on ID 7 to verify solid default is preserved.
	grads := [6]dagda.Element_Gradient{
		{id = 2, gradient = {kind = .Linear, angle_degrees = 90, stops = stops_v[:]}},
		{id = 3, gradient = {kind = .Radial, center = {0.5, 0.5}, radius = 0.5, stops = stops_r[:]}},
		{id = 4, gradient = {kind = .Linear, angle_degrees = 90, stops = stops_v[:]}},
		{id = 5, gradient = {kind = .Linear, angle_degrees = 90, stops = stops_v[:]}},
		{id = 6, gradient = {kind = .Linear, angle_degrees = 0, stops = stops_v[:]}},
		{id = 7, gradient = {kind = .Linear, angle_degrees = 90, stops = stops_v[:1]}},
	}

	a := Grad_Test_App{
		canvas_size = {520, 320},
		elements    = elems[:],
		graphics    = graphics[:],
		paths       = paths[:],
		gradients   = grads[:],
		rotations   = rotations[:],
	}
	h: Host
	ok := grad_test_setup(t, &h, &a, renderer, {520, 320})
	if !ok { return }
	defer grad_test_destroy(&h)

	host_draw(&h)
	testing.expect(t, sdl.FlushRenderer(renderer))

	// Rounded rect: top-left bounding corner (20, 20) outside corner arc -> BG; interior top/bottom -> gradient.
	testing.expect_value(t, grad_read_pixel(surface, 20, 20), BG)
	testing.expect(t, grad_color_close(grad_read_pixel(surface, 80, 24), stops_v[0].color, 12))
	testing.expect(t, grad_color_close(grad_read_pixel(surface, 80, 115), stops_v[1].color, 12))

	// Ellipse: bounding corner (160, 20) -> BG; centre (230, 70) -> inner stop; edge -> outer stop.
	testing.expect_value(t, grad_read_pixel(surface, 160, 20), BG)
	testing.expect(t, grad_color_close(grad_read_pixel(surface, 230, 70), stops_r[0].color, 6))
	testing.expect(t, grad_color_close(grad_read_pixel(surface, 295, 70), stops_r[1].color, 12))

	// Concave L-path: inside top bar (400, 35) -> near top stop; inside left leg (335, 105) -> near bottom stop;
	// inside concave cutout (410, 95) -> BG!
	testing.expect(t, grad_color_close(grad_read_pixel(surface, 400, 35), stops_v[0].color, 40))
	testing.expect(t, grad_color_close(grad_read_pixel(surface, 335, 105), stops_v[1].color, 40))
	testing.expect_value(t, grad_read_pixel(surface, 410, 95), BG)

	// Rotated 45° rect: centre (90, 210) is midpoint; unrotated corner (41, 161) is outside diamond -> BG.
	testing.expect_value(t, grad_read_pixel(surface, 41, 161), BG)
	testing.expect(t, grad_color_close(grad_read_pixel(surface, 90, 210), {140, 130, 140, 255}, 6))

	// Full-element Label background (default box=.Box): 1px border preserved on edge,
	// interior paints gradient from stop 0 (left) to stop 1 (right).
	testing.expect_value(t, grad_read_pixel(surface, 180, 190), dagda.Color{56, 65, 84, 255})
	testing.expect_value(t, grad_read_pixel(surface, 319, 190), dagda.Color{56, 65, 84, 255})
	testing.expect(t, grad_color_close(grad_read_pixel(surface, 181, 190), stops_v[0].color, 4))
	testing.expect(t, grad_color_close(grad_read_pixel(surface, 318, 190), stops_v[1].color, 4))

	// Invalid gradient on ID 7 preserves solid fill {60, 140, 80, 255} and is omitted from frame.gradients.
	testing.expect_value(t, grad_read_pixel(surface, 400, 190), dagda.Color{60, 140, 80, 255})
	_, has_invalid := dagda.gradient_of(host_driver_frame(&h)^, 7)
	testing.expect(t, !has_invalid)
	_, has_valid := dagda.gradient_of(host_driver_frame(&h)^, 2)
	testing.expect(t, has_valid)
}

@(test)
test_gradient_resolve_oom_and_zero_id :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	stops := [2]dagda.Gradient_Stop{
		{position = 1.5, color = {0, 0, 255, 255}},
		{position = -0.2, color = {255, 0, 0, 255}},
	}
	elems := [1]dagda.Canvas_Element{
		{info = {0, "zero.bg"}, kind = .Rectangle, bounds = {0, 0, 100, 100}},
	}
	grads := [1]dagda.Element_Gradient{
		{id = 0, gradient = {kind = .Linear, angle_degrees = 90, stops = stops[:]}},
	}
	a := Grad_Test_App{
		canvas_size = {100, 100},
		elements    = elems[:],
		gradients   = grads[:],
	}
	h: Host
	ok := grad_test_setup(t, &h, &a, nil, {100, 100})
	if !ok { return }
	defer grad_test_destroy(&h)

	// Object_Id 0 resolved, stops clamped to [0, 1] and sorted ascending.
	got, found := dagda.gradient_of(host_driver_frame(&h)^, 0)
	testing.expect(t, found)
	testing.expect_value(t, len(got.stops), 2)
	testing.expect_value(t, got.stops[0].position, f32(0))
	testing.expect_value(t, got.stops[0].color, dagda.Color{255, 0, 0, 255})
	testing.expect_value(t, got.stops[1].position, f32(1))
	testing.expect_value(t, got.stops[1].color, dagda.Color{0, 0, 255, 255})

	// OOM during host_resolve_gradients returns false cleanly with zero leaks.
	delete(h.gradient_stops)
	h.gradient_stops = make([dynamic]dagda.Gradient_Stop, 0, 0, mem.nil_allocator())
	testing.expect(t, !host_resolve_gradients(&h))
	testing.expect_value(t, len(h.frame.gradients), 0)
	delete(h.gradient_stops)
	h.gradient_stops = nil
	testing.expect(t, host_resolve_gradients(&h))
	testing.expect_value(t, len(h.frame.gradients), 1)
}

@(test)
test_gradient_editable_label_border_focus_and_rotated :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	surface := sdl.CreateSurface(420, 260, .RGBA8888)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	renderer := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, renderer != nil) { return }
	defer sdl.DestroyRenderer(renderer)

	TOP :: dagda.Color{0x1F, 0x3A, 0x93, 255}
	BOT :: dagda.Color{0x6F, 0xA8, 0xDC, 255}
	stops := [2]dagda.Gradient_Stop{
		{position = 0, color = TOP},
		{position = 1, color = BOT},
	}
	elems := [3]dagda.Canvas_Element{
		{info = {1, "field.edit"}, kind = .Label, text = "Hi", bounds = {20, 20, 160, 100}},
		{info = {2, "label.nobox"}, kind = .Label, text = "", bounds = {200, 20, 160, 100}},
		{info = {3, "field.rot"}, kind = .Label, text = "", bounds = {20, 140, 100, 100}},
	}
	grads := [3]dagda.Element_Gradient{
		{id = 1, gradient = {kind = .Linear, angle_degrees = 90, stops = stops[:]}},
		{id = 2, gradient = {kind = .Linear, angle_degrees = 90, stops = stops[:]}},
		{id = 3, gradient = {kind = .Linear, angle_degrees = 90, stops = stops[:]}},
	}
	editable := [2]dagda.Object_Id{1, 3}
	label_styles := [1]dagda.Label_Style_Entry{
		{id = 2, style = {box = .None}},
	}
	rotations := [1]dagda.Element_Rotation{
		{id = 3, angle_degrees = 90},
	}
	commit :: proc(data: rawptr, id: dagda.Object_Id, text: string) -> bool { return true }

	a := Grad_Test_App{
		canvas_size = {420, 260},
		elements    = elems[:],
		gradients   = grads[:],
		rotations   = rotations[:],
	}
	h: Host
	h.renderer = renderer
	h.viewport = {420, 260}
	h.app = {
		title                 = "grad-edit-test",
		width                 = 420,
		height                = 260,
		user_data             = &a,
		canvas                = grad_test_canvas,
		gradients             = a.gradients,
		rotations             = a.rotations,
		label_styles          = label_styles[:],
		editable_text_targets = editable[:],
		text_edit             = {enabled = true, on_commit = commit},
	}
	defer {
		text_edit_destroy(&h.text_edit)
		grad_test_destroy(&h)
	}
	if !testing.expect(t, host_rebuild_frame(&h)) { return }

	// Unfocused editable label: border preserved on edge, gradient visible inside top/bottom.
	host_draw(&h)
	testing.expect(t, sdl.FlushRenderer(renderer))
	testing.expect(t, grad_color_close(grad_read_pixel(surface, 100, 22), TOP, 6))
	testing.expect(t, grad_color_close(grad_read_pixel(surface, 100, 117), BOT, 6))
	// Unfocused border on edge differs from TOP.
	testing.expect(t, grad_read_pixel(surface, 100, 20) != TOP)

	// Regular label with box=.None: no border, exact TOP/BOT on top and bottom edges.
	testing.expect_value(t, grad_read_pixel(surface, 280, 20), TOP)
	testing.expect_value(t, grad_read_pixel(surface, 280, 119), BOT)

	// Rotated 90° editable label: vertical gradient rotated 90° clockwise puts TOP on right, BOT on left.
	testing.expect(t, grad_color_close(grad_read_pixel(surface, 116, 190), TOP, 10))
	testing.expect(t, grad_color_close(grad_read_pixel(surface, 23, 190), BOT, 10))

	// Focus editable label ID 1: focus border paints on outer ring while gradient remains visible inside.
	focus_cfg := h.app.text_edit
	focus_cfg.target_id = 1
	testing.expect(t, text_edit_focus(&h.text_edit, nil, &h.font, h.frame, focus_cfg, h.app.editable_text_targets, h.app.multiline_text_targets))
	host_draw(&h)
	testing.expect(t, sdl.FlushRenderer(renderer))
	focus_edge := grad_read_pixel(surface, 100, 20)
	testing.expect(t, focus_edge != TOP && focus_edge != dagda.Color{56, 65, 84, 255})
	testing.expect(t, grad_color_close(grad_read_pixel(surface, 100, 23), TOP, 8))
	testing.expect(t, grad_color_close(grad_read_pixel(surface, 100, 116), BOT, 8))
}

@(test)
test_gradient_cache_reuse_eviction_and_byte_budget :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	surface := sdl.CreateSurface(256, 256, .RGBA8888)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	renderer := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, renderer != nil) { return }
	defer sdl.DestroyRenderer(renderer)

	stops := [2]dagda.Gradient_Stop{
		{position = 0, color = {0x1F, 0x3A, 0x93, 255}},
		{position = 1, color = {0x6F, 0xA8, 0xDC, 255}},
	}
	elems := [1]dagda.Canvas_Element{
		{info = {1, "bg"}, kind = .Rectangle, bounds = {0, 0, 120, 80}},
	}
	grads := [1]dagda.Element_Gradient{
		{id = 1, gradient = {kind = .Linear, angle_degrees = 90, stops = stops[:]}},
	}
	a := Grad_Test_App{
		canvas_size = {256, 256},
		elements    = elems[:],
		gradients   = grads[:],
	}
	h: Host
	ok := grad_test_setup(t, &h, &a, renderer, {256, 256})
	if !ok { return }
	defer grad_test_destroy(&h)

	clip := sdl.Rect{0, 0, 256, 256}
	el := h.frame.elements[0]
	grad, _ := dagda.gradient_of(h.frame, 1)

	// 1. Same size & opacity across repeated draws reuses the exact cached texture.
	testing.expect(t, draw_gradient_fill(&h, el, {0, 0, 120, 80}, grad, 0, nil, 1, 1, 0, 1, clip))
	testing.expect_value(t, len(h.gradient_cache.entries), 1)
	testing.expect_value(t, h.gradient_cache.total_bytes, i64(120 * 80 * 4))
	var_tex: ^sdl.Texture
	for _, entry in h.gradient_cache.entries {
		var_tex = entry.texture
	}
	testing.expect(t, var_tex != nil)
	testing.expect(t, draw_gradient_fill(&h, el, {0, 0, 120, 80}, grad, 0, nil, 1, 1, 0, 1, clip))
	testing.expect_value(t, len(h.gradient_cache.entries), 1)
	for _, entry in h.gradient_cache.entries {
		testing.expect_value(t, entry.texture, var_tex)
	}

	// 2. Resizing and fading the same element across 80 frames evicts obsolete entries
	// for that element instead of retaining 64+ stale sizes/opacities.
	for i in 0 ..< 80 {
		w := f32(60 + (i % 120))
		h_box := f32(40 + (i % 100))
		op := f32(0.25) + 0.75 * f32(i) / 79.0
		testing.expect(t, draw_gradient_fill(&h, el, {0, 0, w, h_box}, grad, 0, nil, 1, 1, 0, op, clip))
		testing.expect(t, len(h.gradient_cache.entries) <= 1)
		testing.expect_value(t, h.gradient_cache.total_bytes, i64(w) * i64(h_box) * 4)
	}

	// 3. Retained byte budget prunes oldest entries across distinct elements.
	gradient_cache_destroy(&h.gradient_cache)
	chunk := GRADIENT_CACHE_MAX_BYTES / 3 + 1024
	for i in 0 ..< 6 {
		k := Gradient_Cache_Key{id = dagda.Object_Id(100 + i), w = 10, h = 10}
		h.gradient_cache.tick += 1
		h.gradient_cache.entries[k] = Gradient_Cache_Entry{bytes = chunk, last_use = h.gradient_cache.tick}
		h.gradient_cache.total_bytes += chunk
		gradient_cache_prune(&h.gradient_cache)
		testing.expect(t, h.gradient_cache.total_bytes <= GRADIENT_CACHE_MAX_BYTES)
	}
	testing.expect(t, len(h.gradient_cache.entries) <= 2)
}

@(test)
test_gradient_rotated_and_faded_label_single_pass_alpha :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	surface := sdl.CreateSurface(320, 180, .RGBA8888)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	renderer := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, renderer != nil) { return }
	defer sdl.DestroyRenderer(renderer)

	BG :: dagda.Color{40, 80, 160, 255}
	// Constant translucent white (a=128) gradient to check exact single-pass alpha blend
	// (no double-blending through intermediate target textures).
	alpha_stops := [2]dagda.Gradient_Stop{
		{position = 0, color = {255, 255, 255, 128}},
		{position = 1, color = {255, 255, 255, 128}},
	}
	elems := [3]dagda.Canvas_Element{
		{info = {1, "bg"}, kind = .Rectangle, bounds = {0, 0, 320, 180}},
		{info = {2, "rot.nobox"}, kind = .Label, text = "", bounds = {20, 30, 120, 120}},
		{info = {3, "fade.edit"}, kind = .Label, text = "", bounds = {170, 30, 120, 120}},
	}
	graphics := [1]Graphic{
		{id = 1, fill = BG},
	}
	grads := [2]dagda.Element_Gradient{
		{id = 2, gradient = {kind = .Linear, angle_degrees = 90, stops = alpha_stops[:]}},
		{id = 3, gradient = {kind = .Linear, angle_degrees = 90, stops = alpha_stops[:]}},
	}
	rotations := [1]dagda.Element_Rotation{
		{id = 2, angle_degrees = 90},
	}
	label_styles := [1]dagda.Label_Style_Entry{
		{id = 2, style = {box = .None}},
	}
	editable := [1]dagda.Object_Id{3}
	commit :: proc(data: rawptr, id: dagda.Object_Id, text: string) -> bool { return true }

	a := Grad_Test_App{
		canvas_size = {320, 180},
		elements    = elems[:],
		graphics    = graphics[:],
		gradients   = grads[:],
		rotations   = rotations[:],
	}
	h: Host
	h.renderer = renderer
	h.viewport = {320, 180}
	h.app = {
		title                 = "grad-rot-fade-test",
		width                 = 320,
		height                = 180,
		user_data             = &a,
		canvas                = grad_test_canvas,
		graphics              = a.graphics,
		gradients             = a.gradients,
		rotations             = a.rotations,
		label_styles          = label_styles[:],
		editable_text_targets = editable[:],
		text_edit             = {enabled = true, on_commit = commit},
	}
	defer {
		text_edit_destroy(&h.text_edit)
		grad_test_destroy(&h)
	}
	if !testing.expect(t, host_rebuild_frame(&h)) { return }

	// 1. Rotated 90° no-box translucent label: exact single-pass blend of a=128 white over BG.
	host_draw(&h)
	testing.expect(t, sdl.FlushRenderer(renderer))
	fa := f32(128) / 255.0
	want_rot := dagda.Color{
		r = u8(math.floor(255.0 * fa + f32(BG.r) * (1.0 - fa) + 0.5)),
		g = u8(math.floor(255.0 * fa + f32(BG.g) * (1.0 - fa) + 0.5)),
		b = u8(math.floor(255.0 * fa + f32(BG.b) * (1.0 - fa) + 0.5)),
		a = 255,
	}
	testing.expect_value(t, grad_read_pixel(surface, 80, 90), want_rot)

	// 2. Non-rotated faded editable label (opacity = 0.5): draw_label_with_opacity paints
	// gradient once onto the window with scaled alpha (round(128 * 0.5) = 64).
	sdl.SetRenderDrawColor(renderer, BG.r, BG.g, BG.b, 255)
	sdl.RenderClear(renderer)
	el_edit := h.frame.elements[2]
	edit_px := sdl.FRect{el_edit.bounds.x, el_edit.bounds.y, el_edit.bounds.width, el_edit.bounds.height}
	testing.expect(t, draw_label_with_opacity(&h, el_edit, el_edit.bounds, edit_px, true, false, 1, 1, 0.5))
	testing.expect(t, sdl.FlushRenderer(renderer))
	fa_fade := f32(64) / 255.0
	want_fade := dagda.Color{
		r = u8(math.floor(255.0 * fa_fade + f32(BG.r) * (1.0 - fa_fade) + 0.5)),
		g = u8(math.floor(255.0 * fa_fade + f32(BG.g) * (1.0 - fa_fade) + 0.5)),
		b = u8(math.floor(255.0 * fa_fade + f32(BG.b) * (1.0 - fa_fade) + 0.5)),
		a = 255,
	}
	testing.expect_value(t, grad_read_pixel(surface, 230, 90), want_fade)
	// Border is preserved on the faded editable label's outer edge.
	testing.expect(t, grad_read_pixel(surface, 230, 30) != want_fade)
}
