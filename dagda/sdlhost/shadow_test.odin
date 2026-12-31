#+test
package sdlhost

import "core:fmt"
import "core:log"
import "core:math"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// Drop shadow tests (#310).

@(private = "file")
BG :: dagda.Color{232, 236, 242, 255}
@(private = "file")
HARD :: dagda.Color{40, 48, 70, 255}
@(private = "file")
SOFT :: dagda.Color{16, 24, 40, 160}

@(private = "file")
Shadow_Test_App :: struct {
	canvas_size: dagda.Size,
	elements:    []dagda.Canvas_Element,
	graphics:    []Graphic,
	paths:       []Element_Path,
	rotations:   []dagda.Element_Rotation,
	palette:     ^dagda.Palette,
}

@(private = "file")
shadow_test_canvas :: proc(data: rawptr) -> dagda.Canvas {
	a := (^Shadow_Test_App)(data)
	return {size = a.canvas_size, elements = a.elements}
}

@(private = "file")
shadow_test_setup :: proc(t: ^testing.T, h: ^Host, a: ^Shadow_Test_App, renderer: ^sdl.Renderer, viewport: dagda.Size) -> bool {
	h.renderer = renderer
	h.viewport = viewport
	h.app = {
		title     = "shadow-test",
		width     = i32(viewport.width),
		height    = i32(viewport.height),
		user_data = a,
		canvas    = shadow_test_canvas,
		graphics  = a.graphics,
		paths     = a.paths,
		rotations = a.rotations,
		palette   = a.palette,
	}
	if !testing.expect(t, host_rebuild_frame(h)) {
		shadow_test_destroy(h)
		return false
	}
	return true
}

@(private = "file")
shadow_test_destroy :: proc(h: ^Host) {
	shadow_cache_destroy(&h.shadow_cache)
	gradient_cache_destroy(&h.gradient_cache)
	delete(h.shadows)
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
px_at :: proc(surface: ^sdl.Surface, x, y: i32) -> dagda.Color {
	r, g, b, a: u8
	_ = sdl.ReadSurfacePixel(surface, x, y, &r, &g, &b, &a)
	return {r, g, b, 255}
}

@(private = "file")
lum :: proc(c: dagda.Color) -> int {
	return int(c.r) + int(c.g) + int(c.b)
}

// The scene shared by the pixel tests: a background, a blurred shadow under
// a rounded rectangle with no fill (so only the shadow paints), a hard
// shadow under a solid rectangle, a shrunk blurred shadow under an ellipse
// with no fill, and a blurred shadow under a rotated path with no fill.
@(private = "file")
Scene :: struct {
	elements:  [10]dagda.Canvas_Element,
	graphics:  [10]Graphic,
	paths:     [1]Element_Path,
	rotations: [1]dagda.Element_Rotation,
	arrow:     [7]dagda.Point,
}

@(private = "file")
scene_init :: proc(s: ^Scene) {
	s.arrow = {{0, 0.3}, {0.6, 0.3}, {0.6, 0}, {1, 0.5}, {0.6, 1}, {0.6, 0.7}, {0, 0.7}}
	s.elements = {
		{info = {1, "bg"}, kind = .Rectangle, bounds = {0, 0, 480, 320}},
		{info = {2, "soft"}, kind = .Rectangle, bounds = {40, 40, 120, 80}},
		{info = {3, "hard"}, kind = .Rectangle, bounds = {220, 40, 80, 60}},
		{info = {4, "ellipse"}, kind = .Ellipse, bounds = {340, 40, 100, 80}},
		{info = {5, "path"}, kind = .Path, bounds = {60, 180, 160, 100}},
		{info = {6, "plain"}, kind = .Rectangle, bounds = {300, 190, 120, 80}},
		// Four cards close together: each shadow falls on the cards before
		// it, so batching must stop and restart between them. Sharp
		// corners: the anti-aliased edges of filled rounded shapes (#300)
		// are blended by each renderer and may differ by a level.
		{info = {7, "card.a"}, kind = .Rectangle, bounds = {240, 125, 22, 18}},
		{info = {8, "card.b"}, kind = .Rectangle, bounds = {266, 125, 22, 18}},
		{info = {9, "card.c"}, kind = .Rectangle, bounds = {240, 147, 22, 18}},
		{info = {10, "card.d"}, kind = .Rectangle, bounds = {266, 147, 22, 18}},
	}
	s.graphics = {
		{id = 1, fill = BG},
		{id = 2, corner_radius = 14, shadow = {offset = {0, 8}, blur = 16, color = SOFT}},
		{id = 3, fill = {250, 214, 90, 255}, shadow = {offset = {10, 10}, color = HARD}},
		{id = 4, shadow = {offset = {0, 6}, blur = 10, spread = -4, color = SOFT}},
		{id = 5, shadow = {offset = {4, 8}, blur = 8, color = SOFT}},
		{id = 6, fill = {150, 196, 165, 255}},
		{id = 7, fill = {255, 255, 255, 255}, shadow = {offset = {0, 3}, blur = 6, color = {0, 0, 0, 77}}},
		{id = 8, fill = {255, 255, 255, 255}, shadow = {offset = {0, 3}, blur = 6, color = {0, 0, 0, 77}}},
		{id = 9, fill = {240, 200, 120, 255}, shadow = {offset = {2, 3}, blur = 6, color = {90, 30, 140, 140}}},
		{id = 10, fill = {255, 255, 255, 255}, shadow = {offset = {0, 3}, blur = 6, color = {0, 0, 0, 77}}},
	}
	s.paths = {{id = 5, points = s.arrow[:]}}
	s.rotations = {{id = 5, angle_degrees = -20}}
}

// render_scene paints the scene at scale on r and returns the host (to be
// destroyed by the caller).
@(private = "file")
render_scene :: proc(t: ^testing.T, h: ^Host, s: ^Scene, a: ^Shadow_Test_App, renderer: ^sdl.Renderer) -> bool {
	a^ = {
		canvas_size = {480, 320},
		elements    = s.elements[:],
		graphics    = s.graphics[:],
		paths       = s.paths[:],
		rotations   = s.rotations[:],
	}
	ok := shadow_test_setup(t, h, a, renderer, {480, 320})
	if !ok {
		return false
	}
	host_draw(h)
	testing.expect(t, sdl.FlushRenderer(renderer))
	return true
}

@(test)
test_shadow_shapes_software_1x_and_2x :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	s: Scene
	scene_init(&s)
	// Samples at logical points, compared across scales.
	Sample :: struct { x, y: f32 }
	samples := [?]Sample{
		{100, 80 + 8},   // soft: under the middle of the rectangle
		{100, 120 + 8},  // soft: its bottom edge (offset)
		{100, 120 + 20}, // soft: fading below
		{390, 80 + 6},   // ellipse: centre
		{390, 120 + 6},  // ellipse: below the bottom of the shape
	}
	got: [2][len(samples)]dagda.Color
	for scale in 1 ..= 2 {
		k := f32(scale)
		surface := sdl.CreateSurface(i32(480 * scale), i32(320 * scale), .RGBA8888)
		if !testing.expect(t, surface != nil) { return }
		defer sdl.DestroySurface(surface)
		renderer := sdl.CreateSoftwareRenderer(surface)
		if !testing.expect(t, renderer != nil) { return }
		defer sdl.DestroyRenderer(renderer)
		a: Shadow_Test_App
		h: Host
		ok := render_scene(t, &h, &s, &a, renderer)
		if !ok { return }
		defer shadow_test_destroy(&h)
		at :: proc(surface: ^sdl.Surface, x, y, k: f32) -> dagda.Color {
			return px_at(surface, i32(math.floor(x * k)), i32(math.floor(y * k)))
		}

		// Away from every shadow the background is untouched.
		testing.expect_value(t, at(surface, 200, 150, k), BG)
		testing.expect_value(t, at(surface, 470, 310, k), BG)
		// The no-shadow rectangle paints exactly its fill, with background
		// right beside it.
		testing.expect_value(t, at(surface, 360, 230, k), dagda.Color{150, 196, 165, 255})
		testing.expect_value(t, at(surface, 296, 230, k), BG)

		// Hard shadow: exactly its colour where it shows, a sharp edge.
		testing.expect_value(t, at(surface, 305, 75, k), HARD)  // right of the shape
		testing.expect_value(t, at(surface, 260, 105, k), HARD) // below it
		testing.expect_value(t, at(surface, 311, 75, k), BG)    // past the 10-point offset
		testing.expect_value(t, at(surface, 225, 105, k), BG)   // left of the offset shadow
		testing.expect_value(t, at(surface, 260, 70, k), dagda.Color{250, 214, 90, 255}) // the shape on top

		// Soft shadow: darkest under the shape, fading away, symmetric.
		for sm, i in samples {
			got[scale - 1][i] = at(surface, sm.x, sm.y, k)
		}
		testing.expect(t, lum(got[scale - 1][0]) < lum(got[scale - 1][1]))
		testing.expect(t, lum(got[scale - 1][1]) < lum(got[scale - 1][2]))
		testing.expect(t, lum(got[scale - 1][2]) < lum(BG))
		testing.expect(t, lum(at(surface, 100, 120 + 40, k)) == lum(BG), "a 16-point blur fades out within 1.5 blur radii")
		// Mirror-image pixels: centres 7 points less half a pixel outside
		// the left and right edges.
		left := px_at(surface, i32(33 * scale), i32(90 * scale))
		right := px_at(surface, i32(167 * scale) - 1, i32(90 * scale))
		testing.expectf(t, left == right, "a centred soft shadow is symmetric: %v vs %v", left, right)
		testing.expect(t, lum(left) < lum(BG))
		// Rounded corner: the shadow beyond the corner is lighter than
		// beyond the middle of the side.
		testing.expect(t, lum(at(surface, 40 - 2, 40 + 2, k)) > lum(at(surface, 40 - 2, 90, k)))

		// Ellipse with negative spread: dark under its centre, background at
		// its bounding box's top corner.
		testing.expect(t, lum(got[scale - 1][3]) < lum(BG))
		testing.expect_value(t, at(surface, 341, 41, k), BG)

		// Rotated path: the shadow turns with it. Rotated -20 degrees about
		// its centre (140, 230), the arrow's tip (220, 230) rises to about
		// (215, 203); moved by the (4, 8) offset its shadow is near
		// (219, 211), outside the unrotated arrow's shadow.
		testing.expect(t, lum(at(surface, 214, 208, k)) < lum(BG), "rotated path shadow follows the rotation")
		testing.expect_value(t, at(surface, 222, 250, k), BG)
	}
	// 1x and 2x agree closely at the same logical points.
	for i in 0 ..< len(samples) {
		testing.expectf(t, abs(lum(got[0][i]) - lum(got[1][i])) <= 12, "1x/2x sample %d: %v vs %v", i, got[0][i], got[1][i])
	}
}

// A partly visible shadow is exact where it shows: painting it under a
// clip gives the same pixels there as painting it whole. A second paint of
// the same shadow reuses the cached raster.
@(test)
test_shadow_clipped_and_cached_rasters_match :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	W :: 200
	H :: 160
	paint :: proc(t: ^testing.T, clip: sdl.Rect, shape: Shadow_Shape, s: dagda.Shadow, twice := false) -> (pixels: [W * H]dagda.Color, rasters: u64) {
		surface := sdl.CreateSurface(W, H, .RGBA8888)
		if !testing.expect(t, surface != nil) { return }
		defer sdl.DestroySurface(surface)
		r := sdl.CreateSoftwareRenderer(surface)
		if !testing.expect(t, r != nil) { return }
		defer sdl.DestroyRenderer(r)
		h: Host
		h.renderer = r
		h.viewport = {W, H}
		defer shadow_cache_destroy(&h.shadow_cache)
		sdl.SetRenderDrawColor(r, BG.r, BG.g, BG.b, 255)
		sdl.RenderClear(r)
		testing.expect(t, shadow_paint(&h, shape, s, 1, 1, 1, clip, 9))
		if twice {
			// Again on a cleared target, from the cache this time.
			sdl.RenderClear(r)
			testing.expect(t, shadow_paint(&h, shape, s, 1, 1, 1, clip, 9))
			testing.expect_value(t, len(h.shadow_cache.entries), 1)
		}
		testing.expect(t, sdl.FlushRenderer(r))
		for y in 0 ..< H {
			for x in 0 ..< W {
				pixels[y * W + x] = px_at(surface, i32(x), i32(y))
			}
		}
		return pixels, h.shadow_cache.rasters
	}
	s := dagda.Shadow{offset = {3, 5}, blur = 18, spread = 2, color = SOFT}
	shapes := [?]Shadow_Shape{
		{kind = .Rectangle, b = {50.25, 40.5, 90, 60}, rx = 12, ry = 12},
		{kind = .Ellipse, b = {50, 40, 100, 70}, angle = 30},
	}
	for shape in shapes {
		full, _ := paint(t, {0, 0, W, H}, shape, s)
		clip := sdl.Rect{30, 20, 70, 50} // cuts through the shadow
		part, _ := paint(t, clip, shape, s)
		twice, rasters := paint(t, {0, 0, W, H}, shape, s, true)
		testing.expect_value(t, rasters, 1)
		in_clip, out_clip, cached := 0, 0, 0
		for y in 0 ..< H {
			for x in 0 ..< W {
				i := y * W + x
				inside := x >= int(clip.x) && x < int(clip.x + clip.w) && y >= int(clip.y) && y < int(clip.y + clip.h)
				if inside && part[i] != full[i] { in_clip += 1 }
				if !inside && part[i] != BG { out_clip += 1 }
				if twice[i] != full[i] { cached += 1 }
			}
		}
		testing.expectf(t, in_clip == 0 && out_clip == 0 && cached == 0,
			"%v: %d pixels differ inside the clip, %d painted outside it, %d differ when cached", shape.kind, in_clip, out_clip, cached)
		testing.expect(t, full[(40 + 35) * W + 95] != BG, "the shadow painted")
	}
}

// Batching (one read-back for a run of sibling shadows) changes no pixel:
// the parity scene, whose last cards' shadows fall on the cards before
// them, at 1x and 2x, with batching on and off. It also takes fewer
// read-backs than shadows.
@(test)
test_shadow_batching_changes_no_pixel :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	s: Scene
	scene_init(&s)
	for scale in 1 ..= 2 {
		w := i32(480 * scale)
		hp := i32(320 * scale)
		shots: [2][]dagda.Color
		readbacks: [2]u64
		for batch, i in ([2]bool{true, false}) {
			surface := sdl.CreateSurface(w, hp, .RGBA8888)
			if !testing.expect(t, surface != nil) { return }
			defer sdl.DestroySurface(surface)
			renderer := sdl.CreateSoftwareRenderer(surface)
			if !testing.expect(t, renderer != nil) { return }
			defer sdl.DestroyRenderer(renderer)
			shadow_batching = batch
			a: Shadow_Test_App
			h: Host
			ok := render_scene(t, &h, &s, &a, renderer)
			shadow_batching = true
			if !ok { return }
			defer shadow_test_destroy(&h)
			readbacks[i] = h.shadow_cache.readbacks
			shots[i] = make([]dagda.Color, int(w * hp))
			for y in 0 ..< hp {
				for x in 0 ..< w {
					shots[i][y * w + x] = px_at(surface, x, y)
				}
			}
		}
		defer delete(shots[0])
		defer delete(shots[1])
		diffs := 0
		for c, i in shots[0] {
			if c != shots[1][i] { diffs += 1 }
		}
		testing.expectf(t, diffs == 0, "%dx: %d pixels change with batching", scale, diffs)
		testing.expect_value(t, readbacks[1], 8) // one per visible shadow
		testing.expectf(t, readbacks[0] > 1 && readbacks[0] < readbacks[1], "%dx: %d read-backs batched, %d unbatched", scale, readbacks[0], readbacks[1])
	}
}

// Opaque shapes skip compositing the shadow under themselves; that must
// change no pixel, with fills, strokes, rounded corners and ellipses, at 1x
// and at a fractional scale.
@(test)
test_shadow_occluder_changes_no_pixel :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	elems := [?]dagda.Canvas_Element{
		{info = {1, "bg"}, kind = .Rectangle, bounds = {0, 0, 400, 260}},
		{info = {2, "card"}, kind = .Rectangle, bounds = {30.5, 30.25, 150, 90}},
		{info = {3, "ring"}, kind = .Ellipse, bounds = {220, 40, 140, 100}},
		{info = {4, "sharp"}, kind = .Rectangle, bounds = {60, 160, 120, 60}},
		{info = {5, "glass"}, kind = .Rectangle, bounds = {230, 160, 120, 60}},
	}
	graphics := [?]Graphic{
		{id = 1, fill = BG},
		{id = 2, fill = {255, 255, 255, 255}, corner_radius = 16, stroke = {30, 40, 60, 160}, stroke_width = 3,
		 shadow = {offset = {0, 6}, blur = 14, color = SOFT}},
		{id = 3, fill = {110, 170, 245, 255}, stroke = {0, 0, 0, 90}, stroke_width = 2, shadow = {offset = {4, 8}, blur = 10, color = SOFT}},
		{id = 4, fill = {250, 214, 90, 255}, shadow = {offset = {-6, 6}, blur = 6, spread = 2, color = HARD}},
		{id = 5, fill = {255, 255, 255, 120}, shadow = {offset = {0, 8}, blur = 12, color = SOFT}}, // translucent: no occluder
	}
	for size in ([?][2]i32{{400, 260}, {600, 390}}) {
		shots: [2][]dagda.Color
		for occlude, i in ([2]bool{true, false}) {
			surface := sdl.CreateSurface(size[0], size[1], .RGBA8888)
			if !testing.expect(t, surface != nil) { return }
			defer sdl.DestroySurface(surface)
			renderer := sdl.CreateSoftwareRenderer(surface)
			if !testing.expect(t, renderer != nil) { return }
			defer sdl.DestroyRenderer(renderer)
			a := Shadow_Test_App{canvas_size = {400, 260}, elements = elems[:], graphics = graphics[:]}
			h: Host
			ok := shadow_test_setup(t, &h, &a, renderer, {f32(size[0]), f32(size[1])})
			if !ok { return }
			defer shadow_test_destroy(&h)
			shadow_occlusion = occlude
			host_draw(&h)
			shadow_occlusion = true
			testing.expect(t, sdl.FlushRenderer(renderer))
			shots[i] = make([]dagda.Color, int(size[0] * size[1]))
			for y in 0 ..< size[1] {
				for x in 0 ..< size[0] {
					shots[i][y * size[0] + x] = px_at(surface, x, y)
				}
			}
		}
		defer delete(shots[0])
		defer delete(shots[1])
		diffs := 0
		for c, i in shots[0] {
			if c != shots[1][i] { diffs += 1 }
		}
		testing.expectf(t, diffs == 0, "%v: %d pixels change with the occluder", size, diffs)
	}
}

@(test)
test_shadow_resolve_inspect_capture_and_hit_test :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	surface := sdl.CreateSurface(480, 320, .RGBA8888)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	renderer := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, renderer != nil) { return }
	defer sdl.DestroyRenderer(renderer)

	elems := [?]dagda.Canvas_Element{
		{info = {1, "bg"}, kind = .Rectangle, bounds = {0, 0, 480, 320}},
		{info = {2, "card"}, kind = .Rectangle, bounds = {100, 100, 100, 60}},
		{info = {3, "line"}, kind = .Line, bounds = {250, 100, 100, 60}},
		{info = {4, "nan"}, kind = .Rectangle, bounds = {300, 200, 40, 40}},
		{info = {5, "second"}, kind = .Rectangle, bounds = {20, 200, 40, 40}},
		{info = {0, "zero"}, kind = .Ellipse, bounds = {380, 20, 40, 40}},
	}
	graphics := [?]Graphic{
		{id = 1, fill = BG},
		{id = 2, fill = {255, 255, 255, 255}, shadow = {offset = {0, 10}, blur = 12, color = SOFT}},
		{id = 3, stroke = {0, 0, 0, 255}, stroke_width = 2, shadow = {blur = 4, color = SOFT}},   // lines take none
		{id = 4, fill = {255, 0, 0, 255}, shadow = {blur = math.nan_f32(), color = SOFT}},           // invalid
		{id = 5, fill = {0, 0, 255, 255}},                                                          // first wins:
		{id = 5, fill = {0, 0, 255, 255}, shadow = {blur = 4, color = SOFT}},                       // no shadow
		{id = 0, shadow = {offset = {1, 1}, color = {0, 0, 0, 255}}},
	}
	a := Shadow_Test_App{canvas_size = {480, 320}, elements = elems[:], graphics = graphics[:]}
	h: Host
	ok := shadow_test_setup(t, &h, &a, renderer, {480, 320})
	if !ok { return }
	defer shadow_test_destroy(&h)

	testing.expect_value(t, len(h.frame.shadows), 2)
	card, has_card := dagda.shadow_of(h.frame, 2)
	testing.expect(t, has_card && card.blur == 12 && card.offset.y == 10)
	_, has_zero := dagda.shadow_of(h.frame, 0)
	testing.expect(t, has_zero, "Object_Id 0 is a valid element")
	for id in ([?]dagda.Object_Id{1, 3, 4, 5}) {
		_, has := dagda.shadow_of(h.frame, id)
		testing.expectf(t, !has, "element %d has no shadow", id)
	}

	// The shadow is not part of the element: a point in it hits what is
	// beneath, and the bounds are unchanged.
	host_draw(&h)
	testing.expect(t, sdl.FlushRenderer(renderer))
	testing.expect(t, lum(px_at(surface, 150, 166)) < lum(BG), "the card's shadow shows below it")
	hit, hit_ok := dagda.hit_test(h.frame, {150, 166})
	testing.expect(t, hit_ok && hit == 1)
	el, _ := dagda.find(h.frame, 2)
	testing.expect_value(t, el.bounds, dagda.Rect{100, 100, 100, 60})

	// inspect reports it as a property; elements without one omit the key.
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	driver.write_resolved_element(&b, h.frame, el)
	testing.expect(t, strings.contains(strings.to_string(b), `"shadow":{"offset":{"x":0,"y":10},"blur":12,"spread":0,"color":"#101828A0","rgba":[16,24,40,160]}`), strings.to_string(b))
	strings.builder_reset(&b)
	bg_el, _ := dagda.find(h.frame, 1)
	driver.write_resolved_element(&b, h.frame, bg_el)
	testing.expect(t, !strings.contains(strings.to_string(b), `"shadow"`))

	// capture: drawn stays the element; the shadow rectangle covers every
	// painted shadow pixel.
	info, info_ok := host_view_info(&h)
	testing.expect(t, info_ok)
	v := driver.element_view(h.frame, info, el)
	testing.expect_value(t, v.drawn, dagda.Rect{100, 100, 100, 60})
	_, sh_px, sh_ok := driver.element_shadow_pixels(h.frame, info, el, v)
	testing.expect(t, sh_ok)
	for y in 0 ..< i32(320) {
		for x in 0 ..< i32(480) {
			in_el := x >= 100 && x < 200 && y >= 100 && y < 160
			in_sh := int(x) >= sh_px.x && int(x) < sh_px.x + sh_px.width && int(y) >= sh_px.y && int(y) < sh_px.y + sh_px.height
			if x < 240 && y < 190 && !in_el && !in_sh && px_at(surface, x, y) != BG {
				testing.expectf(t, false, "shadow pixel (%d, %d) outside the capture rectangle %v", x, y, sh_px)
				return
			}
		}
	}
	reply := driver.dispatch_view(h.frame, host_view_source(&h), `{"op":"capture","id":2,"shadow":true}`)
	defer delete(reply)
	testing.expect(t, strings.contains(reply, fmt.tprintf(`"rect_pixels":{{"x":%d,"y":%d,"width":%d,"height":%d}}`, sh_px.x, sh_px.y, sh_px.width, sh_px.height)), reply[:min(len(reply), 400)])
	plain := driver.dispatch_view(h.frame, host_view_source(&h), `{"op":"capture","id":2}`)
	defer delete(plain)
	testing.expect(t, strings.contains(plain, `"rect_pixels":{"x":100,"y":100,"width":100,"height":60}`), plain[:min(len(plain), 400)])
}

// Palette.popup_shadow paints under host popups, follows App.palette over
// the base palette, and is clipped at the window edge.
@(test)
test_shadow_popup_palette :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	base := dagda.Palette{}
	top := dagda.Palette{popup_shadow = dagda.Shadow{offset = {0, 4}, blur = 8, color = {0, 0, 0, 128}}}
	merged := palette_over(top, base)
	ms, has := merged.popup_shadow.?
	testing.expect(t, has && ms.blur == 8)
	_, none := palette_over({}, base).popup_shadow.?
	testing.expect(t, !none)

	surface := sdl.CreateSurface(200, 120, .RGBA8888)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	r := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, r != nil) { return }
	defer sdl.DestroyRenderer(r)
	h: Host
	h.renderer = r
	h.viewport = {200, 120}
	defer shadow_cache_destroy(&h.shadow_cache)
	clear_bg :: proc(r: ^sdl.Renderer) {
		sdl.SetRenderDrawColor(r, BG.r, BG.g, BG.b, 255)
		sdl.RenderClear(r)
	}
	win := sdl.Rect{0, 0, 200, 120}
	popup := dagda.Rect{120, 60, 70, 60} // runs off the bottom of the window

	// No palette: nothing painted.
	clear_bg(r)
	popup_shadow_draw(&h, popup, win, 1, 1, .Menu)
	testing.expect(t, sdl.FlushRenderer(r))
	testing.expect_value(t, px_at(surface, 155, 119), BG)
	testing.expect_value(t, h.shadow_cache.rasters, 0)

	h.app.palette = &top
	clear_bg(r)
	popup_shadow_draw(&h, popup, win, 1, 1, .Menu)
	testing.expect(t, sdl.FlushRenderer(r))
	testing.expect(t, lum(px_at(surface, 115, 90)) < lum(BG), "shadow beside the popup")
	testing.expect(t, lum(px_at(surface, 194, 90)) < lum(BG), "shadow on its right")
	testing.expect_value(t, px_at(surface, 100, 30), BG)
	testing.expect_value(t, h.shadow_cache.rasters, 1)
}

// Software against a GPU renderer: every pixel equal at 1x and 2x. Runs
// when DAGDA_GPU_RENDERER names an SDL render driver (metal, opengl,
// vulkan, direct3d11, ...) and SDL_VIDEODRIVER can open a window for it, for
// example SDL_VIDEODRIVER=cocoa DAGDA_GPU_RENDERER=metal on macOS (with
// -define:ODIN_TEST_INLINE=true, since Cocoa windows open on the main
// thread only) or SDL_VIDEODRIVER=offscreen DAGDA_GPU_RENDERER=opengl on
// Linux. Otherwise it logs why it did not run. 2x is a 2x output under the
// same logical viewport, as on a high-density display.
@(test)
test_shadow_gpu_parity :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	gpu := os.get_env("DAGDA_GPU_RENDERER", context.temp_allocator)
	if len(gpu) == 0 {
		log.infof("skipped: set DAGDA_GPU_RENDERER (and SDL_VIDEODRIVER) to compare a GPU renderer")
		return
	}
	if !sdl.Init({.VIDEO}) {
		// macOS opens windows on the main thread only: add
		// -define:ODIN_TEST_INLINE=true there.
		log.warnf("skipped: SDL_Init(VIDEO) failed: %s", sdl.GetError())
		return
	}
	defer sdl.Quit()
	s: Scene
	scene_init(&s)
	for scale in 1 ..= 2 {
		w := i32(480 * scale)
		h_px := i32(320 * scale)
		// Software reference.
		surface := sdl.CreateSurface(w, h_px, .RGBA8888)
		if !testing.expect(t, surface != nil) { return }
		defer sdl.DestroySurface(surface)
		sw := sdl.CreateSoftwareRenderer(surface)
		if !testing.expect(t, sw != nil) { return }
		a1: Shadow_Test_App
		h1: Host
		ok1 := render_scene(t, &h1, &s, &a1, sw)
		if !ok1 { sdl.DestroyRenderer(sw); return }
		shadow_test_destroy(&h1)
		sdl.DestroyRenderer(sw)

		// The GPU renderer on a hidden window of the same pixel size.
		window := sdl.CreateWindow("shadow-gpu", w, h_px, {.HIDDEN})
		if window == nil {
			log.warnf("skipped: CreateWindow: %s", sdl.GetError())
			return
		}
		defer sdl.DestroyWindow(window)
		cname := strings.clone_to_cstring(gpu, context.temp_allocator)
		gr := sdl.CreateRenderer(window, cname)
		if gr == nil {
			log.warnf("skipped: CreateRenderer(%s): %s", gpu, sdl.GetError())
			return
		}
		defer sdl.DestroyRenderer(gr)
		ow, oh: i32
		testing.expect(t, sdl.GetCurrentRenderOutputSize(gr, &ow, &oh))
		if !testing.expectf(t, ow == w && oh == h_px, "GPU output %dx%d, want %dx%d", ow, oh, w, h_px) { return }
		// The read-back blend is exact; the GPU's own blend (the default on a
		// GPU renderer) may be one level off in a channel, and must not read
		// the backbuffer back.
		for gpu_blend in ([?]bool{false, true}) {
			shadow_gpu_blend = gpu_blend
			defer shadow_gpu_blend = true
			a2: Shadow_Test_App
			h2: Host
			ok2 := render_scene(t, &h2, &s, &a2, gr)
			if !ok2 { return }
			defer shadow_test_destroy(&h2)
			area := sdl.Rect{0, 0, w, h_px}
			read := sdl.RenderReadPixels(gr, &area)
			if !testing.expectf(t, read != nil, "RenderReadPixels: %s", sdl.GetError()) { return }
			defer sdl.DestroySurface(read)
			tolerance := gpu_blend ? 1 : 0
			diffs, worst := 0, 0
			first: [2]i32
			for y in 0 ..< h_px {
				for x in 0 ..< w {
					a, b := px_at(read, x, y), px_at(surface, x, y)
					d := max(abs(int(a.r) - int(b.r)), abs(int(a.g) - int(b.g)), abs(int(a.b) - int(b.b)), abs(int(a.a) - int(b.a)))
					worst = max(worst, d)
					if d > tolerance {
						if diffs == 0 { first = {x, y} }
						diffs += 1
					}
				}
			}
			testing.expectf(t, diffs == 0, "%s %dx gpu_blend=%v: %d pixels differ from software by more than %d, first at %v: %v vs %v",
				gpu, scale, gpu_blend, diffs, tolerance, first, px_at(read, first.x, first.y), px_at(surface, first.x, first.y))
			if gpu_blend {
				testing.expectf(t, h2.shadow_cache.gpu_blends > 0 && h2.shadow_cache.readbacks == 0,
					"%s %dx: %d GPU blends, %d read-backs", gpu, scale, h2.shadow_cache.gpu_blends, h2.shadow_cache.readbacks)
			}
			log.infof("%s %dx gpu_blend=%v: largest channel difference from software %d", gpu, scale, gpu_blend, worst)
		}
	}
}

// The frame-time check from the review of #310: a 480 x 320 panel with a
// 24-point shadow, resized every frame, so every frame re-rasterizes the
// shadow. Logs the time spent painting the shadow per frame (median of 60
// frames, measured inside shadow_paint so other load on the machine does
// not count) and the whole frame with and without the shadow, and checks
// that the cache keeps one raster for the resized panel and that a panel
// without a shadow does no shadow work. The budget is asserted in optimized
// builds only (-define:DAGDA_SHADOW_BENCH=true with -o:speed, as CI runs
// it); a debug test build only logs the timing.
@(test)
test_shadow_resize_frame_time :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	FRAMES :: 60
	Result :: struct {
		frame, shadow: time.Duration, // medians per frame; shadow is time in shadow_paint
		rasters:       u64,
		entries:       int,
	}
	median :: proc(d: []time.Duration) -> time.Duration {
		slice.sort(d)
		return d[len(d) / 2]
	}
	run :: proc(t: ^testing.T, with_shadow: bool, scale: int, resize := true) -> (res: Result) {
		surface := sdl.CreateSurface(i32(960 * scale), i32(640 * scale), .RGBA8888)
		if !testing.expect(t, surface != nil) { return }
		defer sdl.DestroySurface(surface)
		renderer := sdl.CreateSoftwareRenderer(surface)
		if !testing.expect(t, renderer != nil) { return }
		defer sdl.DestroyRenderer(renderer)
		elems := [?]dagda.Canvas_Element{
			{info = {1, "bg"}, kind = .Rectangle, bounds = {0, 0, 960, 640}},
			{info = {2, "panel"}, kind = .Rectangle, bounds = {120, 120, 480, 320}},
		}
		graphics := [?]Graphic{
			{id = 1, fill = BG},
			{id = 2, fill = {255, 255, 255, 255}, corner_radius = 12},
		}
		if with_shadow {
			graphics[1].shadow = {offset = {0, 12}, blur = 24, color = {0, 0, 0, 96}}
		}
		a := Shadow_Test_App{canvas_size = {960, 640}, elements = elems[:], graphics = graphics[:]}
		h: Host
		ok := shadow_test_setup(t, &h, &a, renderer, {960, 640})
		if !ok { return }
		defer shadow_test_destroy(&h)
		frames, shadows: [FRAMES]time.Duration
		for f in 0 ..< FRAMES {
			if resize {
				elems[1].bounds.width = 480 + f32(f)
				elems[1].bounds.height = 320 + f32(f) * 0.5
			}
			if !testing.expect(t, host_rebuild_frame(&h)) { return }
			before := h.shadow_cache.paint_time
			start := time.tick_now()
			host_draw(&h)
			_ = sdl.FlushRenderer(renderer)
			frames[f] = time.tick_since(start)
			shadows[f] = h.shadow_cache.paint_time - before
		}
		return {median(frames[:]), median(shadows[:]), h.shadow_cache.rasters, len(h.shadow_cache.entries)}
	}
	ms :: time.duration_milliseconds
	for scale in 1 ..= 2 {
		plain := run(t, false, scale)
		resized := run(t, true, scale)
		still := run(t, true, scale, false)
		testing.expect_value(t, plain.rasters, 0)
		testing.expect_value(t, plain.shadow, 0) // no shadow, no shadow work
		testing.expect_value(t, resized.rasters, FRAMES)
		testing.expect_value(t, resized.entries, 1)
		testing.expect_value(t, still.rasters, 1)
		log.infof("%dx, 480x320 panel, 24-point shadow: frame %.3f ms without a shadow, %.3f ms resized every frame (shadow %.3f ms), %.3f ms at a fixed size (shadow %.3f ms, cached)",
			scale, ms(plain.frame), ms(resized.frame), ms(resized.shadow), ms(still.frame), ms(still.shadow))
		when #config(DAGDA_SHADOW_BENCH, false) {
			// Relative to the same machine's frame without a shadow, so the
			// check means the same on a fast laptop and a slow CI runner:
			// re-rasterizing the shadow on every resized frame costs at most
			// half of what the rest of that frame costs.
			testing.expectf(t, ms(resized.shadow) <= 0.5 * ms(plain.frame),
				"%dx: the shadow takes %.3f ms per resized frame, over half of the %.3f ms frame without it",
				scale, ms(resized.shadow), ms(plain.frame))
		}
	}
}
