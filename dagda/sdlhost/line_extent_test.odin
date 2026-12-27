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
le_host_setup :: proc(t: ^testing.T, host: ^Host, a: ^LE_Host_App, w, h: i32, graphics: []Graphic, rotations: []dagda.Element_Rotation = nil, menus: []Menu = nil, zoom: ^dagda.Canvas_Zoom = nil) -> (ok: bool) {
	if !sdl.Init({.VIDEO}) {
		testing.expect(t, false, "SDL_Init failed")
		host^ = {}
		return false
	}
	host.window = sdl.CreateWindow("le-test", w, h, {.HIDDEN})
	if host.window == nil {
		sdl.Quit()
		testing.expect(t, false, "SDL_CreateWindow failed")
		host^ = {}
		return false
	}
	host.renderer = sdl.CreateRenderer(host.window, "software")
	if host.renderer == nil {
		sdl.DestroyWindow(host.window)
		sdl.Quit()
		testing.expect(t, false, "SDL_CreateRenderer failed")
		host^ = {}
		return false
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
	host_init_window_resources(host, false)
	appearance_init(host, true)
	return true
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
	h: Host
	ok := le_host_setup(t, &h, &a, 200, 120, graphics[:])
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
	h: Host
	ok := le_host_setup(t, &h, &a, 240, 240, graphics[:], rotations[:], menus[:])
	if !ok { return }
	defer le_host_teardown(&h)

	testing.expect(t, host_rebuild_frame(&h))
	// Only IDs 0, 11, 12, 13, 18, 19 should have extents (6 entries).
	testing.expect_value(t, len(h.frame.line_extents), 6)

	// driver_frame shares line_extents with h.frame.
	df := host_driver_frame(&h)
	testing.expect(t, df == &h.driver_frame)
	testing.expect_value(t, len(df.line_extents), 6)

	// Check resolved logical half-widths and widened boxes (shifted by canvas offset y = 40).
	h0, ok0 := dagda.line_extent_of(df^, 0)
	el0, _ := dagda.find(df^, 0)
	testing.expect(t, ok0 && h0 == 2 && dagda.line_extent_bounds(df^, el0) == dagda.Rect{10, 58, 60, 4})
	h11, ok11 := dagda.line_extent_of(df^, 11)
	el11, _ := dagda.find(df^, 11)
	testing.expect(t, ok11 && h11 == 2 && dagda.line_extent_bounds(df^, el11) == dagda.Rect{20, 98, 100, 4})
	h12, ok12 := dagda.line_extent_of(df^, 12)
	el12, _ := dagda.find(df^, 12)
	testing.expect(t, ok12 && h12 == 3 && dagda.line_extent_bounds(df^, el12) == dagda.Rect{157, 70, 6, 80})
	h13, ok13 := dagda.line_extent_of(df^, 13)
	el13, _ := dagda.find(df^, 13)
	testing.expect(t, ok13 && h13 == 2 && dagda.line_extent_bounds(df^, el13) == dagda.Rect{198, 158, 4, 4})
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
	h: Host
	ok := le_host_setup(t, &h, &a, 200, 100, graphics[:], zoom = &zoom)
	if !ok { return }
	defer le_host_teardown(&h)

	testing.expect(t, host_rebuild_frame(&h))
	half, has := dagda.line_extent_of(h.frame, 1)
	testing.expect(t, has)
	testing.expect_value(t, half, f32(4))
	el, found := dagda.find(h.frame, 1)
	testing.expect(t, found)
	// Zoom 2 about region centre (100, 50): bounds become {0, 50, 200, 0},
	// stroke width 4 * 2 = 8 logical points => {0, 46, 200, 8}.
	testing.expect_value(t, dagda.line_extent_bounds(h.frame, el), dagda.Rect{0, 46, 200, 8})
}

// A geometry transition moves el.bounds between rebuilds; line_extent_bounds,
// hit_test, element_view and capture follow the animated band rather than a
// stale rebuild-time rect (#335).
@(test)
test_host_line_extent_follows_transition_slide :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	RED :: dagda.Color{255, 0, 0, 255}
	Slide_App :: struct {
		down:        bool,
		elements:    [1]dagda.Canvas_Element,
		graphics:    [1]Graphic,
		transitions: [1]dagda.Element_Transition,
	}
	build :: proc(data: rawptr) -> dagda.Canvas {
		a := (^Slide_App)(data)
		y: f32 = a.down ? 150 : 50
		a.elements = {{info = {id = 7, role = "rule"}, kind = .Line, bounds = {20, y, 200, 0}}}
		a.graphics = {{id = 7, stroke = RED, stroke_width = 4, end = {1, 0}}}
		a.transitions = {{id = 7, curve = dagda.transition_linear(200)}}
		return {size = {400, 200}, elements = a.elements[:]}
	}

	if !sdl.Init({.VIDEO}) {
		testing.expect(t, false, "SDL_Init failed")
		return
	}
	win := sdl.CreateWindow("le-slide-test", 400, 200, {.HIDDEN})
	if win == nil {
		sdl.Quit()
		testing.expect(t, false, "SDL_CreateWindow failed")
		return
	}
	ren := sdl.CreateRenderer(win, "software")
	if ren == nil {
		sdl.DestroyWindow(win)
		sdl.Quit()
		testing.expect(t, false, "SDL_CreateRenderer failed")
		return
	}
	st := Slide_App{}
	items := [?]Menu_Item{{info = {id = 101, role = "menu.quit"}, text = "Quit", enabled = true}}
	menus := [?]Menu{{text = "File", items = items[:]}}
	h: Host
	h.window = win
	h.renderer = ren
	h.viewport = {400, 200}
	h.app = {
		title          = "le-slide-test",
		width          = 400,
		height         = 200,
		user_data      = &st,
		canvas         = build,
		graphics       = st.graphics[:],
		transitions    = st.transitions[:],
		menus          = menus[:],
		reduced_motion = .Off,
	}
	_ = font_init_ex(&h.font, false)
	host_init_window_resources(&h, false)
	appearance_init(&h, true)
	defer le_host_teardown(&h)

	testing.expect(t, host_rebuild_frame(&h))
	st.down = true
	testing.expect(t, host_rebuild_frame(&h))

	// Mid-transition (100ms of 200ms): line is at y=100.
	testing.expect(t, transition_advance(&h, 100))
	el_mid, _ := dagda.find(h.frame, 7)
	testing.expect_value(t, dagda.line_extent_bounds(h.frame, el_mid), dagda.Rect{20, 98, 200, 4})
	id_mid, hit_mid := dagda.hit_test(h.frame, {100, 100})
	testing.expect(t, hit_mid && id_mid == 7)
	_, hit_old_mid := dagda.hit_test(h.frame, {100, 50})
	testing.expect(t, !hit_old_mid)

	// Finished (300ms total): line is at y=150 on both h.frame and driver_frame.
	testing.expect(t, transition_advance(&h, 200))
	el, _ := dagda.find(h.frame, 7)
	testing.expect_value(t, el.bounds, dagda.Rect{20, 150, 200, 0})
	testing.expect_value(t, dagda.line_extent_bounds(h.frame, el), dagda.Rect{20, 148, 200, 4})
	id_new, hit_new := dagda.hit_test(h.frame, {100, 150})
	testing.expect(t, hit_new && id_new == 7)
	_, hit_old := dagda.hit_test(h.frame, {100, 50})
	testing.expect(t, !hit_old)

	df := host_driver_frame(&h)
	testing.expect(t, df == &h.driver_frame)
	del, _ := dagda.find(df^, 7)
	testing.expect_value(t, dagda.line_extent_bounds(df^, del), dagda.Rect{20, 148, 200, 4})
	id_df, hit_df := dagda.hit_test(df^, {100, 150})
	testing.expect(t, hit_df && id_df == 7)
	_, hit_df_old := dagda.hit_test(df^, {100, 50})
	testing.expect(t, !hit_df_old)

	info, info_ok := host_view_info(&h)
	testing.expect(t, info_ok)
	v := driver.element_view(df^, info, del)
	testing.expect(t, v.visible)
	testing.expect_value(t, v.drawn, dagda.Rect{20, 148, 200, 4})
	testing.expect_value(t, v.drawn_pixels, driver.Pixel_Rect{20, 148, 200, 4})

	// Real capture at the new position reads the painted RED stroke band.
	vs := host_view_source(&h)
	reply := driver.dispatch_view(df^, vs, `{"op":"capture","id":7}`)
	defer delete(reply)
	parsed, perr := json.parse_string(reply)
	testing.expect_value(t, perr, json.Error.None)
	defer json.destroy_value(parsed)
	obj := parsed.(json.Object)
	testing.expect(t, obj["ok"].(json.Boolean))
	testing.expect_value(t, int(obj["width"].(json.Float)), 200)
	testing.expect_value(t, int(obj["height"].(json.Float)), 4)
	decoded, derr := base64.decode(obj["data"].(json.String))
	testing.expect(t, derr == nil)
	defer delete(decoded)
	img, ierr := png.load_from_bytes(decoded, {.alpha_add_if_missing})
	testing.expect(t, ierr == nil)
	defer png.destroy(img)
	for i := 0; i < len(img.pixels); i += 4 {
		c := dagda.Color{img.pixels[i], img.pixels[i + 1], img.pixels[i + 2], img.pixels[i + 3]}
		if !testing.expect_value(t, c, RED) { break }
	}
}

// Fading stroke alpha or element opacity uses transition_graphic_of so a fading
// line stays reportable while painted and drops out once its effective alpha
// reaches 0 (#335).
@(test)
test_host_line_extent_follows_fading_transition :: proc(t: ^testing.T) {
	Fade_App :: struct {
		hidden:      bool,
		elements:    [2]dagda.Canvas_Element,
		graphics:    [2]Graphic,
		opacities:   [1]dagda.Element_Opacity,
		transitions: [2]dagda.Element_Transition,
	}
	build :: proc(data: rawptr) -> dagda.Canvas {
		a := (^Fade_App)(data)
		a.elements = {
			0 = {info = {id = 1, role = "stroke_fade"}, kind = .Line, bounds = {20, 40, 120, 0}},
			1 = {info = {id = 2, role = "opacity_fade"}, kind = .Line, bounds = {20, 80, 120, 0}},
		}
		a.graphics = {
			0 = {id = 1, stroke = {255, 0, 0, a.hidden ? 0 : 255}, stroke_width = 4, end = {1, 0}},
			1 = {id = 2, stroke = {0, 255, 0, 255}, stroke_width = 4, end = {1, 0}},
		}
		a.opacities = {
			0 = {id = 2, opacity = a.hidden ? 0 : 1},
		}
		a.transitions = {
			0 = {id = 1, curve = dagda.transition_linear(200), properties = {.Color}},
			1 = {id = 2, curve = dagda.transition_linear(200), properties = {.Opacity}},
		}
		return {size = {200, 120}, elements = a.elements[:]}
	}

	st := Fade_App{}
	h: Host
	h.viewport = {200, 120}
	h.app = {
		user_data      = &st,
		canvas         = build,
		graphics       = st.graphics[:],
		opacities      = st.opacities[:],
		transitions    = st.transitions[:],
		reduced_motion = .Off,
	}
	defer {
		transition_state_destroy(&h.transitions)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
		delete(h.line_extents)
	}

	// Initially visible.
	testing.expect(t, host_rebuild_frame(&h))
	_, ok1 := dagda.line_extent_of(h.frame, 1)
	_, ok2 := dagda.line_extent_of(h.frame, 2)
	testing.expect(t, ok1 && ok2)

	// Start fade-out: raw target alpha/opacity is 0, but transitioned values
	// are still visible at t=0 and t=100ms, so both lines keep their extents.
	st.hidden = true
	testing.expect(t, host_rebuild_frame(&h))
	_, ok1 = dagda.line_extent_of(h.frame, 1)
	_, ok2 = dagda.line_extent_of(h.frame, 2)
	testing.expect(t, ok1 && ok2)

	testing.expect(t, transition_advance(&h, 100))
	id1, hit1 := dagda.hit_test(h.frame, {80, 40})
	id2, hit2 := dagda.hit_test(h.frame, {80, 80})
	testing.expect(t, hit1 && id1 == 1)
	testing.expect(t, hit2 && id2 == 2)

	// Fade-out finishes: both lines paint nothing and drop their extents.
	testing.expect(t, transition_advance(&h, 200))
	_, ok1 = dagda.line_extent_of(h.frame, 1)
	_, ok2 = dagda.line_extent_of(h.frame, 2)
	testing.expect(t, !ok1 && !ok2)
	_, hit1 = dagda.hit_test(h.frame, {80, 40})
	_, hit2 = dagda.hit_test(h.frame, {80, 80})
	testing.expect(t, !hit1 && !hit2)

	// Start fade-in: still alpha 0 at t=0, becomes visible at t=100ms.
	st.hidden = false
	testing.expect(t, host_rebuild_frame(&h))
	_, ok1 = dagda.line_extent_of(h.frame, 1)
	_, ok2 = dagda.line_extent_of(h.frame, 2)
	testing.expect(t, !ok1 && !ok2)

	testing.expect(t, transition_advance(&h, 100))
	id1, hit1 = dagda.hit_test(h.frame, {80, 40})
	id2, hit2 = dagda.hit_test(h.frame, {80, 80})
	testing.expect(t, hit1 && id1 == 1)
	testing.expect(t, hit2 && id2 == 2)
}

// popover_follow_anchor moves a caret popover's content between rebuilds; a
// level .Line inside the popover keeps accurate hit-test and drawn bounds at
// the repositioned coordinates (#335).
@(test)
test_host_line_extent_follows_popover_reposition :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	FIELD_ID :: dagda.Object_Id(1)
	POP_ID   :: dagda.Object_Id(50)
	ROW_TOP  :: dagda.Object_Id(100)
	SEP_ID   :: dagda.Object_Id(101)
	ROW_BOT  :: dagda.Object_Id(102)

	Pop_Line_App :: struct {
		text:     string,
		elements: [4]dagda.Canvas_Element,
		editable: [1]dagda.Object_Id,
		content:  [3]dagda.Object_Id,
		items:    [2]dagda.Object_Id,
		popovers: [1]dagda.Popover,
		graphics: [1]Graphic,
	}
	build :: proc(data: rawptr) -> dagda.Canvas {
		a := (^Pop_Line_App)(data)
		a.elements = {
			0 = {info = {id = FIELD_ID, role = "field"}, kind = .Label, text = a.text, bounds = {20, 20, 560, 44}},
			1 = {info = {id = ROW_TOP, role = "row.top"}, kind = .Label, text = "Top", bounds = {4, 4, 152, 24}},
			2 = {info = {id = SEP_ID, role = "row.sep"}, kind = .Line, bounds = {8, 32, 144, 0}},
			3 = {info = {id = ROW_BOT, role = "row.bot"}, kind = .Label, text = "Bottom", bounds = {4, 36, 152, 24}},
		}
		a.content = {ROW_TOP, SEP_ID, ROW_BOT}
		a.items = {ROW_TOP, ROW_BOT}
		a.popovers = {{
			info      = {id = POP_ID, role = "menu.popover"},
			anchor    = .Caret,
			anchor_id = FIELD_ID,
			size      = {160, 68},
			content   = a.content[:],
			items     = a.items[:],
		}}
		a.graphics = {{id = SEP_ID, stroke = {255, 0, 0, 255}, stroke_width = 4, end = {1, 0}}}
		return {size = {640, 300}, elements = a.elements[:]}
	}
	on_pop :: proc(user_data: rawptr, ev: Popover_Event) -> bool { return false }

	a := Pop_Line_App{
		text     = "WWWWWWWWWWWWWWWWWWWW",
		editable = {FIELD_ID},
	}
	h := Host{
		app = App{
			title                 = "Popover Line Test",
			width                 = 640,
			height                = 300,
			user_data             = &a,
			canvas                = build,
			text_edit             = {enabled = true},
			editable_text_targets = a.editable[:],
			popovers              = a.popovers[:],
			on_popover            = on_pop,
			graphics              = a.graphics[:],
		},
		viewport = {640, 300},
	}
	h.menu.highlighted = -1
	if !testing.expect(t, font_init_ex(&h.font, false)) { return }
	defer {
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
		text_edit_destroy(&h.text_edit)
		font_destroy(&h.font)
		delete(h.focus_scopes)
		delete(h.open_modals)
		delete(h.toolbar_memory)
		delete(h.label_styles)
		delete(h.tooltips)
		delete(h.toggle_buttons)
		delete(h.styled_texts)
		delete(h.styled_text_spans)
		delete(h.styled_text_aligns)
		delete(h.line_extents)
	}

	testing.expect(t, host_rebuild_frame(&h))
	_ = text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, FIELD_ID, h.app.editable_text_targets)
	testing.expect(t, h.text_edit.focused)
	dagda.set_caret(&h.text_edit.session, a.text, 0, false)
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, popover_is_open(&h))

	el_before, found_before := dagda.find(h.frame, SEP_ID)
	testing.expect(t, found_before)
	ext_before := dagda.line_extent_bounds(h.frame, el_before)
	testing.expect_value(t, ext_before.height, f32(4))
	id_b, hit_b := dagda.hit_test(h.frame, {ext_before.x + 10, ext_before.y + 2})
	testing.expect(t, hit_b && id_b == SEP_ID)

	// Move the caret to the end of the long string and reposition without a rebuild.
	dagda.set_caret(&h.text_edit.session, a.text, len(a.text), false)
	popover_follow_anchor(&h)

	el_after, found_after := dagda.find(h.frame, SEP_ID)
	testing.expect(t, found_after)
	dx := el_after.bounds.x - el_before.bounds.x
	testing.expect(t, dx > 160) // shifted completely past the old popover x span
	ext_after := dagda.line_extent_bounds(h.frame, el_after)
	testing.expect_value(t, ext_after, dagda.Rect{
		x      = ext_before.x + dx,
		y      = ext_before.y + (el_after.bounds.y - el_before.bounds.y),
		width  = ext_before.width,
		height = 4,
	})

	// New stroke band hits SEP_ID; old stroke band no longer hits it.
	id_a, hit_a := dagda.hit_test(h.frame, {ext_after.x + 10, ext_after.y + 2})
	testing.expect(t, hit_a && id_a == SEP_ID)
	id_old, hit_old := dagda.hit_test(h.frame, {ext_before.x + 10, ext_before.y + 2})
	testing.expect(t, !hit_old || id_old != SEP_ID)

	// element_view reports the repositioned band.
	info := driver.View_Info{window = {640, 300}, pixel_width = 640, pixel_height = 300, frame_serial = h.frame_serial}
	v := driver.element_view(h.frame, info, el_after)
	testing.expect(t, v.visible)
	testing.expect_value(t, v.drawn, ext_after)
}

when INSPECTOR_ENABLED {
// Dev inspector picker uses the same stroked extent as hit_test for level and
// upright lines (#335).
@(test)
test_host_inspector_pick_uses_line_extent :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a := LE_Host_App{
		size = {200, 120},
		elements = {
			0 = {info = {id = 1, role = "level"}, kind = .Line, bounds = {20, 40, 100, 0}},
			1 = {info = {id = 2, role = "upright"}, kind = .Line, bounds = {150, 20, 0, 80}},
		},
		n = 2,
	}
	graphics := [?]Graphic{
		{id = 1, stroke = {255, 0, 0, 255}, stroke_width = 4, end = {1, 0}},
		{id = 2, stroke = {0, 255, 0, 255}, stroke_width = 6, end = {0, 1}},
	}
	h: Host
	ok := le_host_setup(t, &h, &a, 200, 120, graphics[:])
	if !ok { return }
	defer le_host_teardown(&h)

	testing.expect(t, host_rebuild_frame(&h))
	id1, ok1 := inspector_pick(&h, {70, 40})
	testing.expect(t, ok1 && id1 == 1)
	_, miss1 := inspector_pick(&h, {70, 45})
	testing.expect(t, !miss1)
	id2, ok2 := inspector_pick(&h, {150, 60})
	testing.expect(t, ok2 && id2 == 2)
	_, miss2 := inspector_pick(&h, {145, 60})
	testing.expect(t, !miss2)
}
}
