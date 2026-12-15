#+test
package sdlhost

import "core:encoding/base64"
import "core:encoding/json"
import "core:image/png"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// Level and upright .Line extents in the resolved frame and driver (#335).

@(private = "file")
LE_Host_App :: struct {
	size:     dagda.Size,
	elements: [10]dagda.Canvas_Element,
	n:        int,
}

@(private = "file")
le_host_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	a := (^LE_Host_App)(user_data)
	return {size = a.size, elements = a.elements[:a.n]}
}

@(private = "file")
le_host_setup :: proc(t: ^testing.T, a: ^LE_Host_App, w, h: i32, graphics: []Graphic, rotations: []dagda.Element_Rotation = nil, menus: []Menu = nil, zoom: ^dagda.Canvas_Zoom = nil) -> (host: Host, ok: bool) {
	if !sdl.Init({.VIDEO}) {
		testing.expect(t, false, "SDL_Init failed")
		return {}, false
	}
	host.window = sdl.CreateWindow("le-test", w, h, {.HIDDEN})
	if host.window == nil {
		sdl.Quit()
		testing.expect(t, false, "SDL_CreateWindow failed")
		return {}, false
	}
	host.renderer = sdl.CreateRenderer(host.window, "software")
	if host.renderer == nil {
		sdl.DestroyWindow(host.window)
		sdl.Quit()
		testing.expect(t, false, "SDL_CreateRenderer failed")
		return {}, false
	}
	host.viewport = {f32(w), f32(h)}
	host.app = App{
		title       = "le-test",
		width       = w,
		height      = h,
		user_data   = a,
		canvas      = le_host_canvas,
		canvas_zoom = zoom,
		graphics    = graphics,
		rotations   = rotations,
		menus       = menus,
	}
	_ = font_init_ex(&host.font, false)
	host_init_window_resources(&host, false)
	appearance_init(&host, true)
	return host, true
}

@(private = "file")
le_host_teardown :: proc(h: ^Host) {
	host_destroy_window_resources(h)
	font_destroy(&h.font)
	sdl.DestroyWindow(h.window)
	sdl.Quit()
}

// Apps with no level or upright lines allocate no line_extents and leave
// frame.line_extents nil.
@(test)
test_line_extents_empty_for_apps_without_axis_lines :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a := LE_Host_App{
		size = {200, 120},
		elements = {
			0 = {info = {id = 1, role = "rect"}, kind = .Rectangle, bounds = {10, 10, 80, 40}},
			1 = {info = {id = 2, role = "sloped"}, kind = .Line, bounds = {10, 60, 80, 40}},
		},
		n = 2,
	}
	graphics := [?]Graphic{
		{id = 1, fill = {40, 60, 80, 255}},
		{id = 2, stroke = {255, 0, 0, 255}, stroke_width = 4, start = {0, 0}, end = {1, 1}},
	}
	h, ok := le_host_setup(t, &a, 200, 120, graphics[:])
	if !ok { return }
	defer le_host_teardown(&h)

	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, len(h.frame.line_extents), 0)
	testing.expect_value(t, cap(h.line_extents), 0)
}

// Resolution rules: level, upright, point/dot, ID 0, duplicate Graphic
// (first wins), invisible stroke, zero stroke, sloped line (skipped), zoom
// scale, letterbox clip, menu driver_frame sharing, and real pixel capture.
@(test)
test_host_resolve_line_extents_capture_and_hit_test :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	RED   :: dagda.Color{255, 0, 0, 255}
	GREEN :: dagda.Color{0, 255, 0, 255}
	BLUE  :: dagda.Color{0, 128, 255, 255}

	a := LE_Host_App{
		size = {240, 160},
		elements = {
			0 = {info = {id = 0, role = "zero_id_level"}, kind = .Line, bounds = {10, 20, 60, 0}},
			1 = {info = {id = 11, role = "level"}, kind = .Line, bounds = {20, 60, 100, 0}},
			2 = {info = {id = 12, role = "upright"}, kind = .Line, bounds = {160, 30, 0, 80}},
			3 = {info = {id = 13, role = "dot"}, kind = .Line, bounds = {200, 120, 0, 0}},
			4 = {info = {id = 14, role = "sloped"}, kind = .Line, bounds = {20, 100, 80, 40}},
			5 = {info = {id = 15, role = "transparent"}, kind = .Line, bounds = {20, 80, 80, 0}},
			6 = {info = {id = 16, role = "zero_width"}, kind = .Line, bounds = {20, 90, 80, 0}},
			7 = {info = {id = 17, role = "dup_first_off"}, kind = .Line, bounds = {20, 145, 80, 0}},
			8 = {info = {id = 18, role = "edge_top"}, kind = .Line, bounds = {0, 0, 100, 0}},
			9 = {info = {id = 19, role = "rotated"}, kind = .Line, bounds = {140, 140, 40, 0}},
		},
		n = 10,
	}
	graphics := [?]Graphic{
		{id = 0, stroke = BLUE, stroke_width = 4, end = {1, 0}},
		{id = 11, stroke = RED, stroke_width = 4, end = {1, 0}},
		{id = 12, stroke = GREEN, stroke_width = 6, end = {0, 1}},
		{id = 13, stroke = BLUE, stroke_width = 4},
		{id = 14, stroke = RED, stroke_width = 4, end = {1, 1}},
		{id = 15, stroke = {255, 0, 0, 0}, stroke_width = 4, end = {1, 0}},
		{id = 16, stroke = RED, stroke_width = 0, end = {1, 0}},
		// First Graphic for 17 has alpha 0; second has visible stroke.
		// graphic_draw picks the first, so 17 must NOT get a line extent.
		{id = 17, stroke = {0, 0, 0, 0}, stroke_width = 4, end = {1, 0}},
		{id = 17, stroke = RED, stroke_width = 4, end = {1, 0}},
		{id = 18, stroke = RED, stroke_width = 6, end = {1, 0}},
		{id = 19, stroke = BLUE, stroke_width = 4, end = {1, 0}},
	}
	rotations := [?]dagda.Element_Rotation{
		{id = 19, angle_degrees = 90},
	}
	// Include a menu so host_driver_frame uses h.driver_frame.
	items := [?]Menu_Item{{info = {id = 101, role = "menu.quit"}, text = "Quit", enabled = true}}
	menus := [?]Menu{{text = "File", items = items[:]}}

	// 240 x 160 canvas in a 240 x 240 window -> scale 1, letterbox offset y = 40
	// (cleanly below the 32pt menu bar).
	h, ok := le_host_setup(t, &a, 240, 240, graphics[:], rotations[:], menus[:])
	if !ok { return }
	defer le_host_teardown(&h)

	testing.expect(t, host_rebuild_frame(&h))
	// Only IDs 0, 11, 12, 13, 18, 19 should have extents (6 entries).
	testing.expect_value(t, len(h.frame.line_extents), 6)

	// driver_frame shares line_extents with h.frame.
	df := host_driver_frame(&h)
	testing.expect(t, df == &h.driver_frame)
	testing.expect_value(t, len(df.line_extents), 6)

	// Check resolved logical boxes (shifted by canvas offset y = 40).
	ext0, ok0 := dagda.line_extent_of(df^, 0)
	testing.expect(t, ok0 && ext0 == dagda.Rect{10, 58, 60, 4})
	ext11, ok11 := dagda.line_extent_of(df^, 11)
	testing.expect(t, ok11 && ext11 == dagda.Rect{20, 98, 100, 4})
	ext12, ok12 := dagda.line_extent_of(df^, 12)
	testing.expect(t, ok12 && ext12 == dagda.Rect{157, 70, 6, 80})
	ext13, ok13 := dagda.line_extent_of(df^, 13)
	testing.expect(t, ok13 && ext13 == dagda.Rect{198, 158, 4, 4})
	_, ok14 := dagda.line_extent_of(df^, 14)
	testing.expect(t, !ok14) // sloped
	_, ok15 := dagda.line_extent_of(df^, 15)
	testing.expect(t, !ok15) // alpha 0
	_, ok16 := dagda.line_extent_of(df^, 16)
	testing.expect(t, !ok16) // stroke_width 0
	_, ok17 := dagda.line_extent_of(df^, 17)
	testing.expect(t, !ok17) // first Graphic is transparent

	// Hit-testing on driver_frame reaches 0, 11, 12, 13, 18 (inside canvas), 19 (rotated).
	hit_id, hit := dagda.hit_test(df^, {40, 60})
	testing.expect(t, hit && hit_id == 0)
	hit_id, hit = dagda.hit_test(df^, {70, 100})
	testing.expect(t, hit && hit_id == 11)
	hit_id, hit = dagda.hit_test(df^, {160, 110})
	testing.expect(t, hit && hit_id == 12)
	hit_id, hit = dagda.hit_test(df^, {200, 160})
	testing.expect(t, hit && hit_id == 13)
	// Edge line (18) at canvas y=0 -> window y=40; top half in letterbox (y=38) misses, inner half (y=41) hits.
	_, hit_lb := dagda.hit_test(df^, {50, 38})
	testing.expect(t, !hit_lb)
	hit_id, hit = dagda.hit_test(df^, {50, 41})
	testing.expect(t, hit && hit_id == 18)
	// Rotated level line (19) at canvas (140,140,40,0) -> window centre (160,180), rotated 90 deg -> upright y in [160,200).
	hit_id, hit = dagda.hit_test(df^, {160, 165})
	testing.expect(t, hit && hit_id == 19)

	// Real driver capture of element 11 (level line) returns a 100x4 all-RED PNG.
	vs := host_view_source(&h)
	reply := driver.dispatch_view(df^, vs, `{"op":"capture","id":11}`)
	defer delete(reply)
	parsed, perr := json.parse_string(reply)
	testing.expect_value(t, perr, json.Error.None)
	defer json.destroy_value(parsed)
	obj := parsed.(json.Object)
	testing.expect(t, obj["ok"].(json.Boolean))
	testing.expect_value(t, int(obj["width"].(json.Float)), 100)
	testing.expect_value(t, int(obj["height"].(json.Float)), 4)
	decoded, derr := base64.decode(obj["data"].(json.String))
	testing.expect(t, derr == nil)
	defer delete(decoded)
	img, ierr := png.load_from_bytes(decoded, {.alpha_add_if_missing})
	testing.expect(t, ierr == nil)
	defer png.destroy(img)
	testing.expect_value(t, img.width, 100)
	testing.expect_value(t, img.height, 4)
	for i := 0; i < len(img.pixels); i += 4 {
		c := dagda.Color{img.pixels[i], img.pixels[i + 1], img.pixels[i + 2], img.pixels[i + 3]}
		if !testing.expect_value(t, c, RED) { break }
	}

	// Capture of element 12 (upright line) returns a 6x80 all-GREEN PNG.
	reply12 := driver.dispatch_view(df^, vs, `{"op":"capture","id":12}`)
	defer delete(reply12)
	parsed12, perr12 := json.parse_string(reply12)
	testing.expect_value(t, perr12, json.Error.None)
	defer json.destroy_value(parsed12)
	obj12 := parsed12.(json.Object)
	testing.expect(t, obj12["ok"].(json.Boolean))
	testing.expect_value(t, int(obj12["width"].(json.Float)), 6)
	testing.expect_value(t, int(obj12["height"].(json.Float)), 80)
	decoded12, derr12 := base64.decode(obj12["data"].(json.String))
	testing.expect(t, derr12 == nil)
	defer delete(decoded12)
	img12, ierr12 := png.load_from_bytes(decoded12, {.alpha_add_if_missing})
	testing.expect(t, ierr12 == nil)
	defer png.destroy(img12)
	for i := 0; i < len(img12.pixels); i += 4 {
		c := dagda.Color{img12.pixels[i], img12.pixels[i + 1], img12.pixels[i + 2], img12.pixels[i + 3]}
		if !testing.expect_value(t, c, GREEN) { break }
	}
}

// Zoomed canvas scales the line's stroke width by zoom_transform.scale.
@(test)
test_host_line_extent_scales_with_canvas_zoom :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a := LE_Host_App{
		size = {200, 100},
		elements = {
			0 = {info = {id = 1, role = "level"}, kind = .Line, bounds = {50, 50, 100, 0}},
		},
		n = 1,
	}
	zoom := dagda.Canvas_Zoom{scale = 2, region = {0, 0, 200, 100}}
	graphics := [?]Graphic{
		{id = 1, stroke = {255, 0, 0, 255}, stroke_width = 4, end = {1, 0}},
	}
	h, ok := le_host_setup(t, &a, 200, 100, graphics[:], zoom = &zoom)
	if !ok { return }
	defer le_host_teardown(&h)

	testing.expect(t, host_rebuild_frame(&h))
	ext, has := dagda.line_extent_of(h.frame, 1)
	testing.expect(t, has)
	// Zoom 2 about region centre (100, 50): bounds become {0, 50, 200, 0},
	// stroke width 4 * 2 = 8 logical points => {0, 46, 200, 8}.
	testing.expect_value(t, ext, dagda.Rect{0, 46, 200, 8})
}
