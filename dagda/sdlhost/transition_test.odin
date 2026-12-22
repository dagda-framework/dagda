#+test
package sdlhost

import "core:math"
import "core:os"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

@(test)
test_transition_id_keyed_geometry_opacity_color_and_retarget :: proc(t: ^testing.T) {
	Anim_App :: struct {
		open:        bool,
		show_extra:  bool,
		elements:    [3]dagda.Canvas_Element,
		graphics:    [2]Graphic,
		label_style: [1]dagda.Label_Style_Entry,
		opacities:   [2]dagda.Element_Opacity,
		transitions: [2]dagda.Element_Transition,
	}

	build :: proc(data: rawptr) -> dagda.Canvas {
		a := (^Anim_App)(data)
		panel_w: f32 = a.open ? 240 : 80
		panel_op: f32 = a.open ? 1.0 : 0.2
		panel_fill := a.open ? dagda.Color{40, 140, 220, 255} : dagda.Color{40, 40, 60, 255}
		lbl_col := a.open ? dagda.Color{240, 240, 240, 255} : dagda.Color{100, 100, 100, 255}

		a.elements = {
			{info = {id = 1, role = "panel"}, kind = .Rectangle, bounds = {20, 20, panel_w, 120}},
			{info = {id = 2, role = "title"}, kind = .Label, text = "Panel", bounds = {30, 30, 100, 32}},
			{info = {id = 3, role = "static"}, kind = .Rectangle, bounds = {300, 20, a.open ? 80 : 40, 40}},
		}
		a.graphics = {
			{id = 1, fill = panel_fill, stroke = {255, 255, 255, 255}, stroke_width = 2},
			{id = 3, fill = {100, 100, 100, 255}},
		}
		a.label_style = {
			{id = 2, style = {color = lbl_col}},
		}
		a.opacities = {
			{id = 1, opacity = panel_op},
			{id = 2, opacity = panel_op},
		}
		a.transitions = {
			{id = 1, curve = dagda.transition_linear(200)},
			{id = 2, curve = dagda.transition_spring(stiffness = 220, damping = 22)},
		}
		n := a.show_extra ? 3 : 2
		return {size = {400, 200}, elements = a.elements[:n]}
	}

	state := Anim_App{open = false, show_extra = true}
	h: Host
	h.viewport = {400, 200}
	h.app = {
		user_data      = &state,
		canvas         = build,
		graphics       = state.graphics[:],
		label_styles   = state.label_style[:],
		opacities      = state.opacities[:],
		transitions    = state.transitions[:],
		reduced_motion = .Off,
	}
	defer {
		transition_state_destroy(&h.transitions)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
		delete(h.label_styles)
	}

	// First build: starts at initial target, nothing active.
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, !transition_has_active(&h.transitions))
	el1_init, _ := dagda.find(h.frame, 1)
	testing.expect_value(t, transition_bounds_of(&h, 1, el1_init.bounds).width, f32(80))
	testing.expect(t, math.abs(transition_opacity_of(&h, 1) - 0.2) < 0.001)

	// Toggle open: transitions start for IDs 1 & 2, while non-opted-in ID 3 snaps immediately.
	state.open = true
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, transition_has_active(&h.transitions))
	el3, _ := dagda.find(h.frame, 3)
	testing.expect_value(t, transition_bounds_of(&h, 3, el3.bounds).width, f32(80))

	// Advance 100ms (halfway for 200ms linear duration on ID 1).
	testing.expect(t, transition_advance(&h, 100))
	mid_b := transition_bounds_of(&h, 1, {})
	testing.expect(t, math.abs(mid_b.width - 160) < 0.5)
	testing.expect(t, math.abs(transition_opacity_of(&h, 1) - 0.6) < 0.01)
	mid_g := transition_graphic_of(&h, 1, state.graphics[0], 1)
	want_mid := dagda.transition_lerp_color({40, 40, 60, 255}, {40, 140, 220, 255}, 0.5)
	testing.expect_value(t, mid_g.fill, want_mid)

	// Mid-flight retarget back to closed starts from current mid-flight width (160), not 240.
	state.open = false
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, transition_advance(&h, 100))
	ret_b := transition_bounds_of(&h, 1, {})
	testing.expect(t, math.abs(ret_b.width - 120) < 0.5)

	// Advance enough for both linear and spring to settle.
	testing.expect(t, transition_advance(&h, 2500))
	testing.expect(t, !transition_has_active(&h.transitions))
	el1_done, _ := dagda.find(h.frame, 1)
	testing.expect_value(t, transition_bounds_of(&h, 1, el1_done.bounds).width, f32(80))
	testing.expect(t, math.abs(transition_opacity_of(&h, 2) - 0.2) < 0.001)

	// Removing an element prunes its track cleanly.
	state.show_extra = false
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, len(h.transitions.tracks), 2)
}

@(test)
test_transition_reduced_motion_and_pixel_rendering :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO}), "SDL_Init(VIDEO)") {
		return
	}
	defer sdl.Quit()

	Panel_App :: struct {
		open:        bool,
		elements:    [1]dagda.Canvas_Element,
		graphics:    [1]Graphic,
		opacities:   [1]dagda.Element_Opacity,
		transitions: [1]dagda.Element_Transition,
	}

	build :: proc(data: rawptr) -> dagda.Canvas {
		a := (^Panel_App)(data)
		a.elements = {
			{info = {id = 1, role = "box"}, kind = .Rectangle, bounds = {10, 10, a.open ? 180 : 40, 60}},
		}
		a.graphics = {
			{id = 1, fill = a.open ? dagda.Color{40, 200, 80, 255} : dagda.Color{200, 40, 40, 255}},
		}
		a.opacities = {
			{id = 1, opacity = a.open ? 1.0 : 0.4},
		}
		a.transitions = {
			{id = 1, curve = dagda.transition_linear(200)},
		}
		return {size = {200, 80}, elements = a.elements[:]}
	}

	surf := sdl.CreateSurface(200, 80, .RGBA32)
	if !testing.expect(t, surf != nil) {
		return
	}
	defer sdl.DestroySurface(surf)
	ren := sdl.CreateSoftwareRenderer(surf)
	if !testing.expect(t, ren != nil) {
		return
	}
	defer sdl.DestroyRenderer(ren)

	state: Panel_App
	h: Host
	h.renderer = ren
	h.viewport = {200, 80}
	h.app = {
		user_data      = &state,
		canvas         = build,
		graphics       = state.graphics[:],
		opacities      = state.opacities[:],
		transitions    = state.transitions[:],
		reduced_motion = .Off,
	}
	defer {
		transition_state_destroy(&h.transitions)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}

	read_px :: proc(s: ^sdl.Surface, x, y: i32) -> [3]u8 {
		r, g, b, a: u8
		_ = sdl.ReadSurfacePixel(s, x, y, &r, &g, &b, &a)
		return {r, g, b}
	}

	// Start closed -> toggle open -> advance 100ms (width = 110, x=10..120).
	testing.expect(t, host_rebuild_frame(&h))
	state.open = true
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, transition_advance(&h, 100))
	host_draw(&h)
	_ = sdl.RenderPresent(ren)

	// Pixel at x=100 is inside the mid-transition box (10..120), x=150 is still canvas bg.
	px_in := read_px(surf, 100, 40)
	px_out := read_px(surf, 150, 40)
	testing.expect(t, px_in != px_out)

	// Reduced motion via system_reduced_motion (coordinated with #170) snaps immediately.
	h.app.reduced_motion = .Auto
	prev_env, had_env := os.lookup_env_alloc("DAGDA_REDUCED_MOTION", context.allocator)
	_ = os.unset_env("DAGDA_REDUCED_MOTION")
	defer {
		if had_env {
			_ = os.set_env("DAGDA_REDUCED_MOTION", prev_env)
			delete(prev_env)
		} else {
			_ = os.unset_env("DAGDA_REDUCED_MOTION")
		}
	}
	h.system_reduced_motion = true
	state.open = false
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, !transition_has_active(&h.transitions))
	el1_rm, _ := dagda.find(h.frame, 1)
	testing.expect_value(t, transition_bounds_of(&h, 1, el1_rm.bounds).width, f32(40))
}

@(test)
test_transition_color_spring_small_delta_and_midflight_agreement :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO}), "SDL_Init(VIDEO)") {
		return
	}
	defer sdl.Quit()

	// 1. Small 1-unit color delta (100 -> 101) with default spring (k=180, c=20)
	//    stepped in 16ms frames must converge to 101 and drop active_count to 0.
	Small_App :: struct {
		stepped:     bool,
		btn_clicks:  int,
		elements:    [3]dagda.Canvas_Element,
		editable:    [1]dagda.Object_Id,
		graphics:    [1]Graphic,
		transitions: [3]dagda.Element_Transition,
	}

	build :: proc(data: rawptr) -> dagda.Canvas {
		a := (^Small_App)(data)
		bx: f32 = a.stepped ? 220 : 20
		a.elements = {
			{info = {id = 1, role = "swatch"}, kind = .Rectangle, bounds = {10, 10, 40, 40}},
			{info = {id = 2, role = "move.btn"}, kind = .Button, text = "Go", bounds = {bx, 60, 80, 36}},
			{info = {id = 3, role = "move.field"}, kind = .Label, text = "Edit", bounds = {bx, 110, 100, 36}},
		}
		a.editable = {3}
		a.graphics = {
			{id = 1, fill = {a.stepped ? 101 : 100, 100, 100, 255}},
		}
		a.transitions = {
			{id = 1, properties = {.Color}, curve = dagda.transition_spring()},
			{id = 2, properties = {.Geometry}, curve = dagda.transition_linear(200)},
			{id = 3, properties = {.Geometry}, curve = dagda.transition_linear(200)},
		}
		return {size = {360, 180}, elements = a.elements[:]}
	}

	on_handle :: proc(data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
		a := (^Small_App)(data)
		if id == 2 && action == .Activate {
			a.btn_clicks += 1
			return true
		}
		return false
	}

	surf := sdl.CreateSurface(360, 180, .RGBA32)
	if !testing.expect(t, surf != nil) {
		return
	}
	defer sdl.DestroySurface(surf)
	ren := sdl.CreateSoftwareRenderer(surf)
	if !testing.expect(t, ren != nil) {
		return
	}
	defer sdl.DestroyRenderer(ren)

	state: Small_App
	h: Host
	h.renderer = ren
	h.viewport = {360, 180}
	h.app = {
		user_data             = &state,
		canvas                = build,
		handle                = on_handle,
		graphics              = state.graphics[:],
		transitions           = state.transitions[:],
		text_edit             = {enabled = true},
		editable_text_targets = state.editable[:],
		reduced_motion        = .Off,
	}
	defer {
		transition_state_destroy(&h.transitions)
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}

	testing.expect(t, host_rebuild_frame(&h))
	state.stepped = true
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, transition_has_active(&h.transitions))

	// Advance 100ms (halfway for 200ms linear move: x = 20 -> 220, mid x = 120).
	testing.expect(t, transition_advance(&h, 100))
	host_draw(&h)
	_ = sdl.RenderPresent(ren)

	// Painted bounds, driver frame, and hit-test all agree at x=120 mid-transition!
	btn_el, ok_btn := dagda.find(host_driver_frame(&h)^, 2)
	fld_el, ok_fld := dagda.find(host_driver_frame(&h)^, 3)
	testing.expect(t, ok_btn && ok_fld)
	testing.expect(t, math.abs(btn_el.bounds.x - 120) < 0.5)
	testing.expect(t, math.abs(fld_el.bounds.x - 120) < 0.5)

	// Driver hit-test at old x=40 misses; mid-flight x=150 hits moving button (2) and moving editable label (3).
	_, hit_old := dagda.hit_test(h.frame, {40, 78})
	hit_btn, ok_hit_btn := dagda.hit_test(h.frame, {150, 78})
	hit_fld, ok_hit_fld := dagda.hit_test(h.frame, {150, 128})
	testing.expect(t, !hit_old)
	testing.expect(t, ok_hit_btn && hit_btn == 2)
	testing.expect(t, ok_hit_fld && hit_fld == 3)

	// Pointer click on the moving editable label at its mid-flight position focuses it.
	click_fld: sdl.Event
	click_fld.type = .MOUSE_BUTTON_DOWN
	click_fld.button.button = sdl.BUTTON_LEFT
	click_fld.button.clicks = 1
	click_fld.button.x = 150
	click_fld.button.y = 128
	testing.expect(t, host_dispatch_mouse_event(&h, &click_fld))
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == 3)

	// Rendered pixel at mid-flight button border (x=120, y=78) differs from canvas background at x=119.
	r_bg, g_bg, b_bg, a_bg: u8
	r_ed, g_ed, b_ed, a_ed: u8
	_ = sdl.ReadSurfacePixel(surf, 119, 78, &r_bg, &g_bg, &b_bg, &a_bg)
	_ = sdl.ReadSurfacePixel(surf, 120, 78, &r_ed, &g_ed, &b_ed, &a_ed)
	testing.expect(t, r_ed != r_bg || g_ed != g_bg || b_ed != b_bg)

	// Step 16ms frames and verify the 100 -> 101 color spring converges cleanly with active_count == 0.
	for _ in 0 ..< 150 {
		if !transition_has_active(&h.transitions) {
			break
		}
		_ = transition_advance(&h, 16)
	}
	testing.expect_value(t, h.transitions.active_count, 0)
	final_g := transition_graphic_of(&h, 1, state.graphics[0], 1)
	testing.expect_value(t, final_g.fill.r, u8(101))
}

@(test)
test_transition_opacity_across_image_shared_cache_editable_rotated_and_button :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO}), "SDL_Init(VIDEO)") {
		return
	}
	defer sdl.Quit()

	red_rgba := [16]u8{
		255, 0, 0, 255, 255, 0, 0, 255,
		255, 0, 0, 255, 255, 0, 0, 255,
	}

	Op_App :: struct {
		half:      bool,
		elements:  [5]dagda.Canvas_Element,
		images:    [1]Image_Source,
		graphics:  [2]Graphic,
		editable:  [1]dagda.Object_Id,
		rotations: [1]dagda.Element_Rotation,
		opacities: [5]dagda.Element_Opacity,
	}

	build :: proc(data: rawptr) -> dagda.Canvas {
		a := (^Op_App)(data)
		op: f32 = a.half ? 0.5 : 1.0
		a.elements = {
			{info = {id = 1, role = "img.a"}, kind = .Image, bounds = {10, 10, 40, 40}},
			{info = {id = 2, role = "img.b"}, kind = .Image, bounds = {60, 10, 40, 40}},
			{info = {id = 3, role = "edit.lbl"}, kind = .Label, text = "Edit", bounds = {10, 60, 90, 36}},
			{info = {id = 4, role = "rot.lbl"}, kind = .Label, text = "Rot", bounds = {120, 60, 90, 36}},
			{info = {id = 5, role = "btn.ring"}, kind = .Button, text = "Btn", bounds = {120, 10, 90, 36}},
		}
		a.graphics = {
			{id = 1, image_id = 77},
			{id = 2, image_id = 77}, // shares the SAME cached texture as id=1
		}
		a.editable = {3}
		a.rotations = {{id = 4, angle_degrees = 12}}
		// id=2 stays at 1.0 to prove id=1's 0.5 alpha does not leak on the shared cached texture.
		a.opacities = {
			{id = 1, opacity = op},
			{id = 2, opacity = 1.0},
			{id = 3, opacity = op},
			{id = 4, opacity = op},
			{id = 5, opacity = op},
		}
		return {size = {240, 120}, elements = a.elements[:]}
	}

	surf := sdl.CreateSurface(240, 120, .RGBA32)
	if !testing.expect(t, surf != nil) {
		return
	}
	defer sdl.DestroySurface(surf)
	ren := sdl.CreateSoftwareRenderer(surf)
	if !testing.expect(t, ren != nil) {
		return
	}
	defer sdl.DestroyRenderer(ren)

	state := Op_App{
		images = {{id = 77, format = .RGBA, width = 2, height = 2, bytes = red_rgba[:]}},
	}
	h: Host
	h.renderer = ren
	h.viewport = {240, 120}
	h.focus = {has_focus = true, focused_id = 5}
	h.app = {
		user_data             = &state,
		canvas                = build,
		images                = state.images[:],
		graphics              = state.graphics[:],
		editable_text_targets = state.editable[:],
		rotations             = state.rotations[:],
		opacities             = state.opacities[:],
		text_edit             = {enabled = true},
	}
	defer {
		destroy_image_cache(&h)
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
		delete(h.rotations)
	}

	px :: proc(s: ^sdl.Surface, x, y: i32) -> [3]u8 {
		r, g, b, a: u8
		_ = sdl.ReadSurfacePixel(s, x, y, &r, &g, &b, &a)
		return {r, g, b}
	}

	// Render at opacity = 1.0
	state.half = false
	testing.expect(t, host_rebuild_frame(&h))
	host_draw(&h)
	_ = sdl.RenderPresent(ren)
	img_a_full := px(surf, 30, 30)
	edit_full := px(surf, 15, 78)
	rot_full := px(surf, 165, 78)
	btn_full := px(surf, 125, 28)
	ring_full := px(surf, 117, 28)

	// Render at opacity = 0.5 (img.b stays at 1.0 on the same cached texture)
	state.half = true
	testing.expect(t, host_rebuild_frame(&h))
	host_draw(&h)
	_ = sdl.RenderPresent(ren)
	img_a_half := px(surf, 30, 30)
	img_b_after := px(surf, 80, 30)
	edit_half := px(surf, 15, 78)
	rot_half := px(surf, 165, 78)
	btn_half := px(surf, 125, 28)
	ring_half := px(surf, 117, 28)

	// 1. Image at 0.5 blends red down from 255; shared cached image at 1.0 stays pure (255, 0, 0).
	testing.expect_value(t, img_a_full, [3]u8{255, 0, 0})
	testing.expect(t, img_a_half[0] < 180 && img_a_half != img_a_full)
	testing.expect_value(t, img_b_after, [3]u8{255, 0, 0})

	// 2. Editable label, rotated label, button, and focus ring all fade at 0.5.
	testing.expect(t, edit_half != edit_full)
	testing.expect(t, rot_half != rot_full)
	testing.expect(t, btn_half != btn_full)
	testing.expect(t, ring_half != ring_full)
}
