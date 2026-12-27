#+test
package sdlhost

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// Surface shadows (#312). A canvas surface shadow replaces Graphic.shadow.
// A nil surface shadow leaves Graphic.shadow. An explicit zero surface
// shadow paints nothing. A button's active surface carries its own shadow,
// painted by the #310 cache, and pressed_offset moves the face only.

@(private = "file")
SS_BG :: dagda.Color{232, 236, 242, 255}
@(private = "file")
SS_FACE :: dagda.Color{250, 214, 90, 255}
@(private = "file")
SS_HARD :: dagda.Color{40, 48, 70, 255}
@(private = "file")
SS_SOFT :: dagda.Color{16, 24, 40, 160}
@(private = "file")
SS_RED :: dagda.Color{220, 20, 20, 255}
@(private = "file")
SS_BTN :: dagda.Color{200, 50, 40, 255}
@(private = "file")
SS_BTN_PRESS :: dagda.Color{140, 30, 24, 255}
@(private = "file")
SS_LIGHT :: dagda.Color{255, 236, 220, 255}
@(private = "file")
SS_DARK :: dagda.Color{80, 16, 16, 255}
@(private = "file")
SS_FILL :: dagda.Color{210, 60, 50, 255}

@(private = "file")
SS_PALETTE :: dagda.Palette{sheet = SS_BG}

@(private = "file")
SS_Scene :: struct {
	canvas_size: dagda.Size,
	elements:    []dagda.Canvas_Element,
	graphics:    []Graphic,
	styles:      []dagda.Button_Style_Entry,
	palette:     dagda.Palette,
}

@(private = "file")
ss_canvas :: proc(data: rawptr) -> dagda.Canvas {
	a := (^SS_Scene)(data)
	return {size = a.canvas_size, elements = a.elements}
}

@(private = "file")
ss_setup :: proc(t: ^testing.T, h: ^Host, a: ^SS_Scene, renderer: ^sdl.Renderer, viewport: dagda.Size) -> bool {
	h.renderer = renderer
	h.viewport = viewport
	h.app = {
		title         = "surface-shadow-test",
		width         = i32(viewport.width),
		height        = i32(viewport.height),
		user_data     = a,
		canvas        = ss_canvas,
		graphics      = a.graphics,
		button_styles = a.styles,
		palette       = &a.palette,
	}
	if !testing.expect(t, font_init(&h.font) && host_rebuild_frame(h)) {
		ss_destroy(h)
		return false
	}
	return true
}

@(private = "file")
ss_destroy :: proc(h: ^Host) {
	shadow_cache_destroy(&h.shadow_cache)
	surface_cache_destroy(&h.surface_cache)
	gradient_cache_destroy(&h.gradient_cache)
	delete(h.shadows)
	delete(h.surface_reports)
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
ss_px :: proc(surface: ^sdl.Surface, x, y: i32) -> dagda.Color {
	r, g, b, a: u8
	_ = sdl.ReadSurfacePixel(surface, x, y, &r, &g, &b, &a)
	return {r, g, b, a}
}

@(private = "file")
ss_at :: proc(surface: ^sdl.Surface, x, y, k: i32) -> dagda.Color {
	return ss_px(surface, x * k, y * k)
}

@(private = "file")
ss_lum :: proc(c: dagda.Color) -> int {
	return int(c.r) + int(c.g) + int(c.b)
}

@(private = "file")
ss_draw :: proc(t: ^testing.T, h: ^Host, renderer: ^sdl.Renderer) {
	host_draw(h)
	testing.expect(t, sdl.FlushRenderer(renderer))
}

@(private = "file")
ss_inspect :: proc(h: ^Host, role: string) -> string {
	req := fmt.tprintf(`{{"op":"inspect","role":"{}"}}`, role)
	reply, _ := driver.dispatch(host_driver_frame(h)^, nil, nil, req)
	return reply
}

@(test)
test_surface_shadow_pixels_1x_and_2x :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	HARD_JSON :: `"shadow":{"offset":{"x":8,"y":8},"blur":0,"spread":0,"color":"#283046","rgba":[40,48,70,255]}`
	LIFT_JSON :: `"shadow":{"offset":{"x":0,"y":8},"blur":0,"spread":0,"color":"#283046","rgba":[40,48,70,255]}`
	PRESS_JSON :: `"shadow":{"offset":{"x":0,"y":2},"blur":0,"spread":0,"color":"#283046","rgba":[40,48,70,255]}`
	KEEP_JSON :: `"shadow":{"offset":{"x":12,"y":0},"blur":0,"spread":0,"color":"#283046","rgba":[40,48,70,255]}`

	vw, vh: i32 = 480, 320
	soft: [2][3]dagda.Color
	for scale in ([?]i32{1, 2}) {
		surface := sdl.CreateSurface(vw * scale, vh * scale, .RGBA8888)
		if !testing.expect(t, surface != nil) { return }
		defer sdl.DestroySurface(surface)
		renderer := sdl.CreateSoftwareRenderer(surface)
		if !testing.expect(t, renderer != nil) { return }
		defer sdl.DestroyRenderer(renderer)

		bev := dagda.Bevel{light = SS_LIGHT, dark = SS_DARK, width = 4, kind = .Raised}
		elems := [9]dagda.Canvas_Element{
			{info = {1, "bg"}, kind = .Rectangle, bounds = {0, 0, 480, 320}},
			{info = {2, "rect.hard"}, kind = .Rectangle, bounds = {16, 16, 80, 48}},
			{info = {3, "rect.replace"}, kind = .Rectangle, bounds = {160, 16, 50, 36}},
			{info = {4, "rect.keep"}, kind = .Rectangle, bounds = {280, 16, 50, 36}},
			{info = {5, "rect.none"}, kind = .Rectangle, bounds = {390, 16, 50, 36}},
			{info = {6, "rect.soft"}, kind = .Rectangle, bounds = {16, 100, 90, 40}},
			{info = {11, "rect.bevel"}, kind = .Rectangle, bounds = {160, 100, 48, 36}},
			{info = {7, "btn.lift"}, kind = .Button, text = "Lift", bounds = {16, 220, 100, 36}},
			{info = {8, "btn.shift"}, kind = .Button, text = "Shift", bounds = {150, 220, 90, 36}},
		}
		graphics := [7]Graphic{
			{id = 1, fill = SS_BG},
			{id = 2, surface = dagda.Surface{color = SS_FACE, shadow = dagda.Shadow{offset = {8, 8}, color = SS_HARD}}},
			{id = 3, shadow = dagda.Shadow{offset = {16, 0}, color = SS_RED}, surface = dagda.Surface{color = SS_FACE, shadow = dagda.Shadow{offset = {0, 10}, color = SS_HARD}}},
			{id = 4, shadow = dagda.Shadow{offset = {12, 0}, color = SS_HARD}, surface = dagda.Surface{color = SS_FACE}},
			{id = 5, shadow = dagda.Shadow{offset = {12, 0}, color = SS_HARD}, surface = dagda.Surface{color = SS_FACE, shadow = dagda.Shadow{}}},
			{id = 6, surface = dagda.Surface{color = SS_FACE, shadow = dagda.Shadow{offset = {0, 8}, blur = 12, color = SS_SOFT}}},
			{id = 11, surface = dagda.Surface{color = SS_FILL, bevel = bev, shadow = dagda.Shadow{offset = {10, 0}, color = SS_HARD}}},
		}
		lift := dagda.Surface{color = SS_BTN, shadow = dagda.Shadow{offset = {0, 8}, color = SS_HARD}}
		lift_press := dagda.Surface{color = SS_BTN_PRESS, shadow = dagda.Shadow{offset = {0, 2}, color = SS_HARD}}
		shift := dagda.Surface{color = SS_BTN, shadow = dagda.Shadow{offset = {0, 8}, color = SS_HARD}}
		styles := [2]dagda.Button_Style_Entry{
			{id = 7, style = {border = dagda.Color{}, surface = lift, pressed_surface = lift_press}},
			{id = 8, style = {border = dagda.Color{}, surface = shift, pressed_offset = dagda.Point{16, 0}}},
		}
		a := SS_Scene{
			canvas_size = {480, 320},
			elements    = elems[:],
			graphics    = graphics[:],
			styles      = styles[:],
			palette     = SS_PALETTE,
		}
		h: Host
		ok := ss_setup(t, &h, &a, renderer, {480, 320})
		if !ok { return }
		defer ss_destroy(&h)
		ss_draw(t, &h, renderer)
		rasters := h.shadow_cache.rasters
		ss_draw(t, &h, renderer)
		testing.expect_value(t, h.shadow_cache.rasters, rasters)
		testing.expect(t, rasters > 0)

		k := scale
		// Hard surface shadow: exact colour beside and below the shape,
		// the face on top, background past the offset.
		testing.expect_value(t, ss_at(surface, 100, 40, k), SS_HARD)
		testing.expect_value(t, ss_at(surface, 50, 68, k), SS_HARD)
		testing.expect_value(t, ss_at(surface, 40, 40, k), SS_FACE)
		testing.expect_value(t, ss_at(surface, 112, 40, k), SS_BG)
		testing.expect_value(t, ss_at(surface, 50, 76, k), SS_BG)
		// A surface shadow replaces Graphic.shadow. The red graphic shadow
		// would sit to the right; the surface shadow sits below.
		testing.expect_value(t, ss_at(surface, 218, 30, k), SS_BG)
		testing.expect_value(t, ss_at(surface, 180, 57, k), SS_HARD)
		// A surface with no shadow leaves Graphic.shadow.
		testing.expect_value(t, ss_at(surface, 336, 30, k), SS_HARD)
		testing.expect_value(t, ss_at(surface, 348, 30, k), SS_BG)
		// An explicit zero surface shadow suppresses Graphic.shadow.
		testing.expect_value(t, ss_at(surface, 446, 30, k), SS_BG)
		testing.expect_value(t, ss_at(surface, 410, 30, k), SS_FACE)
		// Soft surface shadow fades, and 1x matches 2x closely.
		soft[scale - 1][0] = ss_at(surface, 61, 144, k)
		soft[scale - 1][1] = ss_at(surface, 61, 150, k)
		soft[scale - 1][2] = ss_at(surface, 61, 156, k)
		testing.expect(t, ss_lum(soft[scale - 1][0]) < ss_lum(soft[scale - 1][1]))
		testing.expect(t, ss_lum(soft[scale - 1][1]) < ss_lum(soft[scale - 1][2]))
		testing.expect(t, ss_lum(soft[scale - 1][2]) < ss_lum(SS_BG))
		testing.expect_value(t, ss_at(surface, 61, 190, k), SS_BG)
		// Bevel paints over the shadow. The corner is the lit edge.
		testing.expect_value(t, ss_at(surface, 160, 100, k), SS_LIGHT)
		testing.expect_value(t, ss_at(surface, 172, 112, k), SS_FILL)
		testing.expect_value(t, ss_at(surface, 214, 116, k), SS_HARD)
		// Raised button: the resting shadow is the full offset. Pressed,
		// the smaller shadow of pressed_surface replaces it.
		testing.expect_value(t, ss_at(surface, 40, 260, k), SS_HARD)
		testing.expect_value(t, ss_at(surface, 40, 270, k), SS_BG)
		testing.expect_value(t, ss_at(surface, 28, 230, k), SS_BTN)
		// pressed_offset moves the face and leaves the shadow. (158, 224)
		// is above the downward shadow; (158, 232) is the face over it.
		testing.expect_value(t, ss_at(surface, 158, 224, k), SS_BTN)
		testing.expect_value(t, ss_at(surface, 158, 232, k), SS_BTN)
		testing.expect_value(t, ss_at(surface, 248, 232, k), SS_BG)
		testing.expect_value(t, ss_at(surface, 190, 260, k), SS_HARD)

		if scale == 1 {
			testing.expect_value(t, len(h.frame.shadows), 7)
			hit, hit_ok := dagda.hit_test(h.frame, {100, 40})
			testing.expect(t, hit_ok && hit == 1, "a point in the shadow hits what is beneath")
			on, on_ok := dagda.hit_test(h.frame, {40, 40})
			testing.expect(t, on_ok && on == 2)
			below, below_ok := dagda.hit_test(h.frame, {40, 260})
			testing.expect(t, below_ok && below == 1)

			hard := ss_inspect(&h, "rect.hard")
			defer delete(hard)
			testing.expect(t, strings.count(hard, HARD_JSON) == 2, hard)
			keep := ss_inspect(&h, "rect.keep")
			defer delete(keep)
			testing.expect(t, strings.count(keep, KEEP_JSON) == 1, keep)
			testing.expect(t, !strings.contains(keep, `"surface":{"state":"normal","color":{"r":250,"g":214,"b":90,"a":255},"shadow"`))
			none := ss_inspect(&h, "rect.none")
			defer delete(none)
			testing.expect(t, !strings.contains(none, `"shadow"`), none)
			lift_rep := ss_inspect(&h, "btn.lift")
			defer delete(lift_rep)
			testing.expect(t, strings.count(lift_rep, LIFT_JSON) == 2, lift_rep)
			testing.expect(t, strings.contains(lift_rep, `"surface":{"state":"normal"`))

			info, info_ok := host_view_info(&h)
			testing.expect(t, info_ok)
			btn, _ := dagda.find(h.frame, 7)
			v := driver.element_view(h.frame, info, btn)
			_, sh_px, sh_ok := driver.element_shadow_pixels(h.frame, info, btn, v)
			testing.expect(t, sh_ok && sh_px.y + sh_px.height > 256, "capture --shadow extends below the button")

			h.has_pressed = true
			h.pressed_id = 7
			ss_draw(t, &h, renderer)
			testing.expect_value(t, ss_at(surface, 40, 260, k), SS_BG)
			testing.expect_value(t, ss_at(surface, 40, 257, k), SS_HARD)
			testing.expect_value(t, ss_at(surface, 28, 230, k), SS_BTN_PRESS)
			pressed := ss_inspect(&h, "btn.lift")
			defer delete(pressed)
			testing.expect(t, strings.count(pressed, PRESS_JSON) == 2, pressed)

			h.pressed_id = 8
			ss_draw(t, &h, renderer)
			// The face slid right. Above the shadow the sheet shows; where
			// the face had covered the shadow, the shadow remains.
			testing.expect_value(t, ss_at(surface, 158, 224, k), SS_BG)
			testing.expect_value(t, ss_at(surface, 158, 232, k), SS_HARD)
			testing.expect_value(t, ss_at(surface, 248, 232, k), SS_BTN)
			testing.expect_value(t, ss_at(surface, 190, 260, k), SS_HARD)
			shifted := ss_inspect(&h, "btn.shift")
			defer delete(shifted)
			testing.expect(t, strings.contains(shifted, `"pressed_offset":{"x":16,"y":0}`), shifted)
			testing.expect(t, strings.count(shifted, LIFT_JSON) == 2, shifted)
		}
	}
	for i in 0 ..< 3 {
		testing.expectf(t, abs(ss_lum(soft[0][i]) - ss_lum(soft[1][i])) <= 12, "1x/2x soft sample %d: %v vs %v", i, soft[0][i], soft[1][i])
	}
}

// Two sibling buttons share one read-back. The pixels match compositing
// each shadow on its own.
@(test)
test_surface_shadow_button_batching :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	defer shadow_batching = true
	vw, vh: i32 = 200, 80
	for scale in ([?]i32{1, 2}) {
		shots: [2][]dagda.Color
		readbacks: [2]u64
		w := vw * scale
		hp := vh * scale
		for batch, i in ([2]bool{true, false}) {
			surface := sdl.CreateSurface(w, hp, .RGBA8888)
			if !testing.expect(t, surface != nil) { return }
			defer sdl.DestroySurface(surface)
			renderer := sdl.CreateSoftwareRenderer(surface)
			if !testing.expect(t, renderer != nil) { return }
			defer sdl.DestroyRenderer(renderer)
			elems := [3]dagda.Canvas_Element{
				{info = {1, "bg"}, kind = .Rectangle, bounds = {0, 0, 200, 80}},
				{info = {2, "btn.a"}, kind = .Button, bounds = {16, 16, 40, 28}},
				{info = {3, "btn.b"}, kind = .Button, bounds = {90, 16, 40, 28}},
			}
			graphics := [1]Graphic{{id = 1, fill = SS_BG}}
			face := dagda.Surface{color = SS_BTN, shadow = dagda.Shadow{offset = {0, 6}, color = SS_HARD}}
			styles := [2]dagda.Button_Style_Entry{
				{id = 2, style = {border = dagda.Color{}, surface = face}},
				{id = 3, style = {border = dagda.Color{}, surface = face}},
			}
			a := SS_Scene{
				canvas_size = {200, 80},
				elements    = elems[:],
				graphics    = graphics[:],
				styles      = styles[:],
				palette     = SS_PALETTE,
			}
			shadow_batching = batch
			h: Host
			ok := ss_setup(t, &h, &a, renderer, {200, 80})
			shadow_batching = true
			if !ok { return }
			defer ss_destroy(&h)
			shadow_batching = batch
			ss_draw(t, &h, renderer)
			shadow_batching = true
			readbacks[i] = h.shadow_cache.readbacks
			shots[i] = make([]dagda.Color, int(w * hp))
			for y in 0 ..< hp {
				for x in 0 ..< w {
					shots[i][y * w + x] = ss_px(surface, x, y)
				}
			}
		}
		defer delete(shots[0])
		defer delete(shots[1])
		diffs := 0
		for c, i in shots[0] {
			if c != shots[1][i] { diffs += 1 }
		}
		testing.expectf(t, diffs == 0, "%dx: %d pixels change with button batching", scale, diffs)
		testing.expect_value(t, readbacks[1], 2)
		testing.expect_value(t, readbacks[0], 1)
		// The shadow under the first button is the hard colour.
		testing.expect_value(t, shots[0][(48 * scale) * w + 30 * scale], SS_HARD)
	}
}
