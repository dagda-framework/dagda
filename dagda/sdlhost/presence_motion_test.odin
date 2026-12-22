#+test
package sdlhost

import "core:math"
import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

@(private = "file")
pm_px :: proc(s: ^sdl.Surface, x, y: i32) -> [3]u8 {
	r, g, b, a: u8
	_ = sdl.ReadSurfacePixel(s, x, y, &r, &g, &b, &a)
	return {r, g, b}
}

// #438: Enter/exit presence transitions, first-frame determinism (for --snap),
// paint-only exiting (excluded from frame, driver_frame, hit_test, and a11y),
// mid-exit retargeting, and dirty-region partial repaint parity.
@(test)
test_enter_exit_timing_retarget_and_isolation :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO}), "SDL_Init(VIDEO)") {
		return
	}
	defer sdl.Quit()

	Toast_App :: struct {
		show_initial: bool,
		show_toast:   bool,
		elements:     [3]dagda.Canvas_Element,
		graphics:     [3]Graphic,
		label_styles: [1]dagda.Label_Style_Entry,
		transitions:  [2]dagda.Element_Transition,
	}

	build :: proc(data: rawptr) -> dagda.Canvas {
		a := (^Toast_App)(data)
		n := 0
		if a.show_initial {
			a.elements[n] = {info = {id = 1, role = "initial.card"}, kind = .Rectangle, bounds = {16, 16, 120, 48}}
			n += 1
		}
		if a.show_toast {
			a.elements[n] = {info = {id = 2, role = "toast.card"}, kind = .Rectangle, bounds = {160, 40, 140, 60}}
			n += 1
			a.elements[n] = {info = {id = 3, role = "toast.label"}, kind = .Label, text = "Saved", bounds = {172, 54, 116, 32}}
			n += 1
		}
		a.graphics = {
			{id = 1, fill = {60, 120, 220, 255}},
			{id = 2, fill = {42, 180, 110, 255}, stroke = {220, 255, 235, 255}, stroke_width = 2, corner_radius = 10},
			{id = 3},
		}
		a.label_styles = {
			{id = 3, style = {box = .None, color = dagda.Color{255, 255, 255, 255}}},
		}
		a.transitions = {
			{
				id    = 1,
				curve = dagda.transition_linear(200),
				enter = dagda.transition_enter(opacity = 0, scale = 0.9, offset = {0, 16}),
			},
			{
				id    = 2,
				curve = dagda.transition_linear(200),
				enter = dagda.transition_enter(opacity = 0, scale = 0.9, offset = {0, 20}),
				exit  = dagda.transition_exit(opacity = 0, scale = 0.9, offset = {0, -20}),
			},
		}
		return {size = {340, 140}, elements = a.elements[:n]}
	}

	surf := sdl.CreateSurface(340, 140, .RGBA32)
	if !testing.expect(t, surf != nil) { return }
	defer sdl.DestroySurface(surf)
	ren := sdl.CreateSoftwareRenderer(surf)
	if !testing.expect(t, ren != nil) { return }
	defer sdl.DestroyRenderer(ren)

	state := Toast_App{show_initial = true, show_toast = false}
	h: Host
	h.renderer = ren
	h.viewport = {340, 140}
	h.app = {
		user_data      = &state,
		canvas         = build,
		graphics       = state.graphics[:],
		label_styles   = state.label_styles[:],
		transitions    = state.transitions[:],
		reduced_motion = .Off,
	}
	damage_init(&h.damage, false)
	h.damage.check_enabled = true
	h.damage.check_record_only = true
	defer {
		font_destroy(&h.font)
		damage_destroy(&h.damage)
		transition_state_destroy(&h.transitions)
		overlay_motion_destroy(&h.overlay_motion)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
		delete(h.label_styles)
	}
	if !testing.expect(t, font_init(&h.font)) { return }

	// 1. First frame: ID 1 has an enter spec, yet starts settled at opacity=1
	//    and resting bounds so --snap captures final states deterministically.
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, !transition_has_active(&h.transitions))
	testing.expect(t, math.abs(transition_opacity_of(&h, 1) - 1.0) < 0.001)
	el1, ok1 := dagda.find(h.frame, 1)
	testing.expect(t, ok1 && el1.bounds == dagda.Rect{16, 16, 120, 48})
	host_draw(&h)
	_ = sdl.RenderPresent(ren)
	bg_px := pm_px(surf, 230, 70)

	// 2. Add toast (ID 2) on frame 2: plays enter from opacity=0, scale=0.9, offset={0,+20}.
	state.show_toast = true
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, transition_has_active(&h.transitions))
	testing.expect(t, math.abs(transition_opacity_of(&h, 2) - 0.0) < 0.001)
	start_b := transition_bounds_of(&h, 2, {})
	testing.expectf(t, math.abs(start_b.width - 126) < 0.5 && math.abs(start_b.y - 63) < 0.5,
		"enter start bounds: got %v, want ~(167, 63, 126, 54)", start_b)

	// Advance 100ms (halfway): opacity ~0.5, width ~133, y ~51.5.
	testing.expect(t, transition_advance(&h, 100))
	testing.expect(t, math.abs(transition_opacity_of(&h, 2) - 0.5) < 0.02)
	mid_b := transition_bounds_of(&h, 2, {})
	testing.expectf(t, math.abs(mid_b.width - 133) < 0.5 && math.abs(mid_b.y - 51.5) < 0.5,
		"enter mid bounds: got %v", mid_b)
	host_draw(&h)
	_ = sdl.RenderPresent(ren)
	testing.expect(t, !h.damage.last_failure.failed)

	// Advance another 100ms: enter settles at opacity=1, resting bounds {160, 40, 140, 60}.
	testing.expect(t, transition_advance(&h, 100))
	testing.expect(t, !transition_has_active(&h.transitions))
	testing.expect(t, math.abs(transition_opacity_of(&h, 2) - 1.0) < 0.001)
	host_draw(&h)
	_ = sdl.RenderPresent(ren)
	testing.expect(t, pm_px(surf, 230, 70) != bg_px)

	// 3. Remove toast: ID 2 enters exiting state (paint-only!).
	state.show_toast = false
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, transition_has_active(&h.transitions))
	testing.expect_value(t, len(h.transitions.exiting_order), 1)

	// Exiting element is NOT in h.frame, NOT in driver_frame, NOT hit-testable,
	// and NOT in the accessibility model.
	_, in_frame := dagda.find(h.frame, 2)
	_, in_driver := dagda.find(host_driver_frame(&h)^, 2)
	_, hit_exit := dagda.hit_test(h.frame, {230, 70})
	testing.expect(t, !in_frame)
	testing.expect(t, !in_driver)
	testing.expect(t, !hit_exit)

	model: A11y_Model
	defer a11y_model_destroy(&model)
	_ = a11y_model_update(&h, &model)
	testing.expect(t, a11y_model_find(&model, {2, .Element}) == nil, "exiting element must not have an a11y node")

	// Advance 100ms (halfway out): still painting on screen at opacity ~0.5, shifted up.
	testing.expect(t, transition_advance(&h, 100))
	tr_mid, ok_mid := h.transitions.tracks[2]
	testing.expect(t, ok_mid && tr_mid.exiting)
	testing.expect(t, math.abs(tr_mid.opacity_cur - 0.5) < 0.02)
	testing.expect(t, tr_mid.geom_cur.y < 40)
	host_draw(&h)
	_ = sdl.RenderPresent(ren)
	testing.expect(t, !h.damage.last_failure.failed)
	mid_exit_px := pm_px(surf, 230, 62)
	testing.expect(t, mid_exit_px != bg_px, "exiting toast should still be painted mid-exit")

	// 4. Mid-exit retargeting: toast comes back at 100ms while opacity=0.5!
	//    Must retarget smoothly from opacity=0.5 (NOT restart at 0.0!).
	state.show_toast = true
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, len(h.transitions.exiting_order), 0)
	testing.expect(t, transition_has_active(&h.transitions))
	retarget_op := transition_opacity_of(&h, 2)
	testing.expectf(t, retarget_op > 0.45 && retarget_op < 0.55,
		"retargeting mid-exit should keep opacity ~0.5, got %v", retarget_op)
	testing.expect(t, transition_advance(&h, 100))
	// Halfway from 0.5 -> 1.0 = ~0.75.
	testing.expectf(t, math.abs(transition_opacity_of(&h, 2) - 0.75) < 0.03,
		"mid-retarget opacity want ~0.75, got %v", transition_opacity_of(&h, 2))
	testing.expect(t, transition_advance(&h, 120))
	testing.expect(t, !transition_has_active(&h.transitions))

	// 5. Remove toast again and let exit run to completion: pixels return to bg, track pruned.
	state.show_toast = false
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, transition_advance(&h, 220))
	testing.expect(t, !transition_has_active(&h.transitions))
	testing.expect_value(t, len(h.transitions.exiting_order), 0)
	_, still_tracked := h.transitions.tracks[2]
	testing.expect(t, !still_tracked)
	host_draw(&h)
	_ = sdl.RenderPresent(ren)
	testing.expect(t, !h.damage.last_failure.failed)
	testing.expect_value(t, pm_px(surf, 230, 70), bg_px)
}

// #438: Under reduced motion, enter and exit suppress scale/offset completely
// and replace them with a short opacity-only fade (<= 100ms).
@(test)
test_enter_exit_reduced_motion_replaces_movement_with_short_fade :: proc(t: ^testing.T) {
	App :: struct {
		show:        bool,
		elements:    [1]dagda.Canvas_Element,
		graphics:    [1]Graphic,
		transitions: [1]dagda.Element_Transition,
	}
	build :: proc(data: rawptr) -> dagda.Canvas {
		a := (^App)(data)
		a.elements[0] = {info = {id = 10, role = "banner"}, kind = .Rectangle, bounds = {40, 40, 120, 40}}
		a.graphics[0] = {id = 10, fill = {80, 140, 240, 255}}
		a.transitions[0] = {
			id    = 10,
			curve = dagda.transition_ease_out(300),
			enter = dagda.transition_enter(opacity = 0, scale = 0.8, offset = {0, 40}),
			exit  = dagda.transition_exit(opacity = 0, scale = 0.8, offset = {0, -40}),
		}
		return {size = {200, 120}, elements = a.elements[:a.show ? 1 : 0]}
	}

	state := App{show = false}
	h: Host
	h.viewport = {200, 120}
	h.app = {
		user_data      = &state,
		canvas         = build,
		graphics       = state.graphics[:],
		transitions    = state.transitions[:],
		reduced_motion = .On,
	}
	defer host_destroy_window_resources(&h)

	testing.expect(t, host_rebuild_frame(&h)) // Frame 1 empty

	// Frame 2: banner enters under reduced motion -> NO scale/offset, short fade <= 100ms.
	state.show = true
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, transition_has_active(&h.transitions))
	el10, ok10 := dagda.find(h.frame, 10)
	testing.expect(t, ok10)
	testing.expect_value(t, transition_bounds_of(&h, 10, el10.bounds), dagda.Rect{40, 40, 120, 40})
	testing.expect(t, transition_opacity_of(&h, 10) < 0.01)

	testing.expect(t, transition_advance(&h, 50))
	testing.expect_value(t, transition_bounds_of(&h, 10, el10.bounds), dagda.Rect{40, 40, 120, 40})
	mid_op := transition_opacity_of(&h, 10)
	testing.expectf(t, mid_op > 0.4 && mid_op < 0.99, "reduced-motion short enter fade at 50ms: got %v", mid_op)

	testing.expect(t, transition_advance(&h, 60))
	testing.expect(t, !transition_has_active(&h.transitions))

	// Frame 3: banner exits under reduced motion -> NO scale/offset, short fade <= 100ms.
	state.show = false
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, transition_has_active(&h.transitions))
	testing.expect_value(t, len(h.transitions.exiting_order), 1)
	tr_ex := h.transitions.tracks[10]
	testing.expect_value(t, tr_ex.geom_cur, dagda.Rect{40, 40, 120, 40})

	testing.expect(t, transition_advance(&h, 50))
	tr_ex = h.transitions.tracks[10]
	testing.expect_value(t, tr_ex.geom_cur, dagda.Rect{40, 40, 120, 40})
	testing.expectf(t, tr_ex.opacity_cur > 0.01 && tr_ex.opacity_cur < 0.6, "reduced-motion short exit fade: %v", tr_ex.opacity_cur)

	testing.expect(t, transition_advance(&h, 60))
	testing.expect(t, !transition_has_active(&h.transitions))
	testing.expect_value(t, len(h.transitions.exiting_order), 0)
}

// #438: Default enter/exit fades on built-in overlays (menus, dropdowns) and
// eased OKLab hover/press colours on standard buttons.
@(test)
test_default_overlay_fades_and_button_hover_easing :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO}), "SDL_Init(VIDEO)") { return }
	defer sdl.Quit()

	Menu_App :: struct {
		elements: [1]dagda.Canvas_Element,
		styles:   [1]dagda.Button_Style_Entry,
		items:    [2]Menu_Item,
		menus:    [1]Menu,
	}
	build :: proc(data: rawptr) -> dagda.Canvas {
		a := (^Menu_App)(data)
		a.elements = {
			{info = {id = 1, role = "btn"}, kind = .Button, text = "Action", bounds = {20, 48, 120, 40}},
		}
		a.styles = {
			{
				id = 1,
				style = {
					fill   = dagda.Color{40, 90, 200, 255},
					hover  = dagda.Color{220, 80, 60, 255},
					border = dagda.Color{255, 255, 255, 255},
					text   = dagda.Color{255, 255, 255, 255},
				},
			},
		}
		return {size = {260, 180}, elements = a.elements[:]}
	}

	surf := sdl.CreateSurface(260, 180, .RGBA32)
	if !testing.expect(t, surf != nil) { return }
	defer sdl.DestroySurface(surf)
	ren := sdl.CreateSoftwareRenderer(surf)
	if !testing.expect(t, ren != nil) { return }
	defer sdl.DestroyRenderer(ren)

	state := Menu_App{
		items = {
			{info = {id = 10, role = "file.new"}, text = "New", enabled = true},
			{info = {id = 11, role = "file.open"}, text = "Open", enabled = true},
		},
	}
	state.menus = {{text = "File", items = state.items[:]}}

	h: Host
	h.renderer = ren
	h.viewport = {260, 180}
	h.overlay_motion.enabled = true
	h.app = {
		user_data      = &state,
		canvas         = build,
		button_styles  = state.styles[:],
		menus          = state.menus[:],
		reduced_motion = .Off,
	}
	defer {
		font_destroy(&h.font)
		transition_state_destroy(&h.transitions)
		overlay_motion_destroy(&h.overlay_motion)
		menu_submenu_index_destroy(&h.submenu_index)
		delete(h.button_styles)
		delete(h.driver_menu_checks)
		delete(h.driver_menu_tree)
		delete(h.driver_menu_labels)
		delete(h.driver_menu_access_keys)
		delete(h.menu_walk_levels)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}
	if !testing.expect(t, font_init(&h.font) && host_rebuild_frame(&h)) { return }

	// 1. Initial button draw settles immediately (no spurious transition).
	host_draw(&h)
	_ = sdl.RenderPresent(ren)
	testing.expect(t, !overlay_motion_has_active(&h.overlay_motion))

	// Hover button 1: starts 90ms OKLab ease rather than snapping immediately.
	h.has_hovered = true
	h.hovered_id = 1
	host_draw(&h)
	_ = sdl.RenderPresent(ren)
	testing.expect(t, overlay_motion_has_active(&h.overlay_motion))
	testing.expect(t, transition_advance(&h, 45))
	bc_mid := h.overlay_motion.button_colors[1]
	testing.expect(t, bc_mid.active)
	testing.expectf(t, bc_mid.fill_cur != bc_mid.fill_from && bc_mid.fill_cur != bc_mid.fill_target,
		"hovered button fill should ease mid-flight, got %v (from %v to %v)",
		bc_mid.fill_cur, bc_mid.fill_from, bc_mid.fill_target)
	testing.expect(t, transition_advance(&h, 60))
	testing.expect(t, !h.overlay_motion.button_colors[1].active)

	// 2. Menu open plays enter fade (0 -> 1 over 110ms), and close captures exit snapshot (1 -> 0 over 90ms).
	menu_open_bar(&h, 0, true)
	testing.expect(t, h.overlay_motion.menus[0].active && !h.overlay_motion.menus[0].exiting)
	testing.expect(t, h.overlay_motion.menus[0].alpha < 0.01)
	testing.expect(t, transition_advance(&h, 55))
	testing.expect(t, h.overlay_motion.menus[0].alpha > 0.5 && h.overlay_motion.menus[0].alpha < 0.99)
	host_draw(&h)
	_ = sdl.RenderPresent(ren)
	testing.expect(t, transition_advance(&h, 70))
	testing.expect(t, !h.overlay_motion.menus[0].active && h.overlay_motion.menus[0].alpha == 1)

	testing.expect(t, menu_close(&h))
	testing.expect(t, h.overlay_motion.menus[0].active && h.overlay_motion.menus[0].exiting)
	testing.expect(t, h.overlay_motion.menus[0].exit_tex != nil)
	testing.expect(t, transition_advance(&h, 45))
	host_draw(&h)
	_ = sdl.RenderPresent(ren)
	testing.expect(t, h.overlay_motion.menus[0].alpha > 0.01 && h.overlay_motion.menus[0].alpha < 0.6)
	testing.expect(t, transition_advance(&h, 60))
	testing.expect(t, !h.overlay_motion.menus[0].active && !h.overlay_motion.menus[0].exiting && h.overlay_motion.menus[0].exit_tex == nil)
	// Scratch texture is released once all overlay fades settle.
	testing.expect(t, h.overlay_motion.scratch_tex == nil)
}

@(test)
test_dropping_transition_spec_does_not_exit_live_element :: proc(t: ^testing.T) {
	Drop_App :: struct {
		show_card: bool,
		els:       [2]dagda.Canvas_Element,
		n:         int,
	}
	build :: proc(data: rawptr) -> dagda.Canvas {
		a := (^Drop_App)(data)
		a.n = 0
		a.els[a.n] = {info = {id = 1, role = "bg"}, kind = .Rectangle, bounds = {0, 0, 200, 120}}
		a.n += 1
		if a.show_card {
			a.els[a.n] = {info = {id = 2, role = "card"}, kind = .Rectangle, bounds = {20, 10, 100, 40}}
			a.n += 1
		}
		return {size = {200, 120}, elements = a.els[:a.n]}
	}
	state := Drop_App{show_card = true}
	specs := [?]dagda.Element_Transition{
		{
			id    = 2,
			curve = dagda.transition_ease_out(200),
			exit  = {enabled = true, opacity = 0, offset = {0, -20}, curve = dagda.transition_ease_out(200)},
		},
	}
	h: Host
	h.viewport = {200, 120}
	h.app = {
		user_data      = &state,
		canvas         = build,
		transitions    = specs[:],
		reduced_motion = .Off,
	}
	defer host_destroy_window_resources(&h)
	testing.expect(t, host_rebuild_frame(&h))

	// Drop transition spec while element 2 stays live: must NOT start exit or move element 2.
	h.app.transitions = nil
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, len(h.transitions.exiting_order), 0)
	_ = transition_advance(&h, 100)
	testing.expect_value(t, transition_opacity_of(&h, 2), f32(1))
	el2, ok2 := dagda.find(h.frame, 2)
	testing.expect(t, ok2)
	testing.expect_value(t, el2.bounds.y, f32(10))

	// Now re-attach spec, remove element 2 so it starts exiting, then re-add element 2 WITHOUT a spec.
	h.app.transitions = specs[:]
	testing.expect(t, host_rebuild_frame(&h))
	state.show_card = false
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, len(h.transitions.exiting_order), 1)
	_ = transition_advance(&h, 80)

	state.show_card = true
	h.app.transitions = nil
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, len(h.transitions.exiting_order), 0)
	testing.expect_value(t, transition_opacity_of(&h, 2), f32(1))
	el2_reused, ok_r := dagda.find(h.frame, 2)
	testing.expect(t, ok_r)
	testing.expect_value(t, el2_reused.bounds.y, f32(10))
}

@(test)
test_exiting_element_with_shadow_clears_dirty_regions :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	Shadow_App :: struct {
		show_card: bool,
		els:       [2]dagda.Canvas_Element,
		n:         int,
	}
	build :: proc(data: rawptr) -> dagda.Canvas {
		a := (^Shadow_App)(data)
		a.n = 0
		a.els[a.n] = {info = {id = 1, role = "bg"}, kind = .Rectangle, bounds = {0, 0, 240, 220}}
		a.n += 1
		if a.show_card {
			a.els[a.n] = {info = {id = 2, role = "card"}, kind = .Rectangle, bounds = {40, 30, 120, 60}}
			a.n += 1
		}
		return {size = {240, 220}, elements = a.els[:a.n]}
	}

	surf := sdl.CreateSurface(240, 220, .RGBA32)
	if !testing.expect(t, surf != nil) { return }
	defer sdl.DestroySurface(surf)
	ren := sdl.CreateSoftwareRenderer(surf)
	if !testing.expect(t, ren != nil) { return }
	defer sdl.DestroyRenderer(ren)

	state := Shadow_App{show_card = true}
	graphics := [?]Graphic{
		{id = 1, fill = {26, 31, 42, 255}},
		{
			id            = 2,
			fill          = {220, 230, 245, 255},
			corner_radius = 8,
			shadow        = dagda.Shadow{offset = {0, 60}, blur = 24, color = {0, 0, 0, 180}},
		},
	}
	specs := [?]dagda.Element_Transition{
		{
			id    = 2,
			curve = dagda.transition_ease_out(160),
			exit  = {enabled = true, opacity = 0, curve = dagda.transition_ease_out(160)},
		},
	}

	h: Host
	h.renderer = ren
	h.viewport = {240, 220}
	h.damage.check_enabled = true
	h.damage.check_record_only = true
	h.app = {
		user_data      = &state,
		canvas         = build,
		graphics       = graphics[:],
		transitions    = specs[:],
		reduced_motion = .Off,
	}
	defer {
		damage_destroy(&h.damage)
		shadow_cache_destroy(&h.shadow_cache)
		delete(h.shadows)
		transition_state_destroy(&h.transitions)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, host_present(&h))
	testing.expect(t, !h.damage.last_failure.failed, "initial frame damage check failed")

	// Dismiss card with long offset shadow and step through entire exit + settle.
	state.show_card = false
	testing.expect(t, host_rebuild_frame(&h))
	for step in 0 ..< 8 {
		_ = transition_advance(&h, 30)
		testing.expect(t, host_present(&h))
		testing.expectf(t, !h.damage.last_failure.failed, "exit step %d left shadow ghost at (%d,%d)",
			step, h.damage.last_failure.pixel_x, h.damage.last_failure.pixel_y)
	}
	testing.expect_value(t, len(h.transitions.exiting_order), 0)
}

@(test)
test_menu_bar_switch_no_refade_clock_count_and_button_prune :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	// Driven-clock and headless/--snap disable overlay motion by default so
	// snapshots and agent captures never freeze at alpha 0.
	testing.expect(t, !overlay_motion_should_enable("", false, true, false))
	testing.expect(t, !overlay_motion_should_enable("", true, false, false))
	testing.expect(t, !overlay_motion_should_enable("script.json", false, false, false))
	testing.expect(t, !overlay_motion_should_enable("", false, false, true))
	testing.expect(t, overlay_motion_should_enable("", false, false, false))

	Switch_App :: struct {
		show_btn: bool,
		els:      [1]dagda.Canvas_Element,
		styles:   [1]dagda.Button_Style_Entry,
		file:     [1]Menu_Item,
		edit:     [1]Menu_Item,
		menus:    [2]Menu,
	}
	build :: proc(data: rawptr) -> dagda.Canvas {
		a := (^Switch_App)(data)
		if !a.show_btn {
			return {size = {260, 180}}
		}
		a.els = {{info = {id = 1, role = "btn.ok"}, kind = .Button, text = "OK", bounds = {20, 60, 100, 32}}}
		a.styles = {{id = 1, style = {fill = dagda.Color{40, 80, 160, 255}, hover = dagda.Color{80, 140, 240, 255}, text = dagda.Color{255, 255, 255, 255}}}}
		return {size = {260, 180}, elements = a.els[:]}
	}

	surf := sdl.CreateSurface(260, 180, .RGBA32)
	if !testing.expect(t, surf != nil) { return }
	defer sdl.DestroySurface(surf)
	ren := sdl.CreateSoftwareRenderer(surf)
	if !testing.expect(t, ren != nil) { return }
	defer sdl.DestroyRenderer(ren)

	state := Switch_App{
		show_btn = true,
		file = {{info = {id = 10, role = "file.new"}, text = "New", enabled = true}},
		edit = {{info = {id = 11, role = "edit.cut"}, text = "Cut", enabled = true}},
	}
	state.menus = {
		{text = "File", items = state.file[:]},
		{text = "Edit", items = state.edit[:]},
	}

	h: Host
	h.renderer = ren
	h.viewport = {260, 180}
	h.overlay_motion.enabled = true
	h.app = {
		user_data      = &state,
		canvas         = build,
		button_styles  = state.styles[:],
		menus          = state.menus[:],
		reduced_motion = .Off,
	}
	defer {
		font_destroy(&h.font)
		transition_state_destroy(&h.transitions)
		overlay_motion_destroy(&h.overlay_motion)
		menu_submenu_index_destroy(&h.submenu_index)
		delete(h.button_styles)
		delete(h.driver_menu_checks)
		delete(h.driver_menu_tree)
		delete(h.driver_menu_labels)
		delete(h.driver_menu_access_keys)
		delete(h.menu_walk_levels)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}
	if !testing.expect(t, font_init(&h.font) && host_rebuild_frame(&h)) { return }

	// Opening File from closed fades in and is counted in clock reply's active_transitions.
	menu_open_bar(&h, 0, true)
	testing.expect(t, h.overlay_motion.menus[0].active)
	reply := clock_reply_json(&h)
	defer delete(reply)
	testing.expect(t, strings.contains(reply, `"active_transitions":1`), reply)

	// Switching from File to Edit while bar is already open stays immediately opaque (no blank re-fade).
	menu_open_bar(&h, 1, true)
	testing.expect(t, !h.overlay_motion.menus[0].active)
	testing.expect_value(t, h.overlay_motion.menus[0].alpha, f32(1))

	// Real-clock driver capture settles active overlay fades so immediate
	// invoke+capture never reads a half-faded menu/popover.
	testing.expect(t, menu_close(&h))
	_ = transition_advance(&h, 120)
	menu_open_bar(&h, 0, true)
	testing.expect(t, h.overlay_motion.menus[0].active && h.overlay_motion.menus[0].alpha < 0.01)
	png, ok_cap := host_capture_png(&h, {0, 0, 260, 180})
	testing.expect(t, ok_cap && len(png) > 0)
	delete(png)
	testing.expect(t, !h.overlay_motion.menus[0].active && h.overlay_motion.menus[0].alpha == 1)

	// Button colour cache is pruned when button leaves the frame.
	host_draw(&h)
	_ = sdl.RenderPresent(ren)
	testing.expect(t, 1 in h.overlay_motion.button_colors)
	state.show_btn = false
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, 1 not_in h.overlay_motion.button_colors)
}

@(test)
test_enabling_exit_later_clones_gradient_stops :: proc(t: ^testing.T) {
	Grad_App :: struct {
		els:      [1]dagda.Canvas_Element,
		stops:    [2]dagda.Gradient_Stop,
		graphics: [1]Graphic,
		specs:    [1]dagda.Element_Transition,
	}
	build :: proc(data: rawptr) -> dagda.Canvas {
		a := (^Grad_App)(data)
		a.els[0] = {info = {id = 2, role = "card"}, kind = .Rectangle, bounds = {10, 10, 120, 60}}
		return {size = {200, 120}, elements = a.els[:]}
	}
	state: Grad_App
	state.stops = {
		{position = 0, color = {255, 0, 0, 255}},
		{position = 1, color = {0, 0, 255, 255}},
	}
	state.graphics = {
		{
			id      = 2,
			surface = dagda.Surface{
				gradient = dagda.Gradient{
					kind          = .Linear,
					angle_degrees = 90,
					stops         = state.stops[:],
				},
			},
		},
	}
	state.specs = {{id = 2, curve = dagda.transition_ease_out(160)}}

	h: Host
	h.viewport = {200, 120}
	h.app = {
		user_data      = &state,
		canvas         = build,
		graphics       = state.graphics[:],
		transitions    = state.specs[:],
		reduced_motion = .Off,
	}
	defer host_destroy_window_resources(&h)

	// Rebuild twice with exit disabled: no owned stop clones yet.
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, host_rebuild_frame(&h))
	tr0 := h.transitions.tracks[2]
	testing.expect_value(t, len(tr0.snap_owned_stops), 0)
	testing.expect(t, !tr0.snap_stops_owned)

	// Enable exit later and rebuild: stops MUST be cloned into snap_owned_stops (never aliasing app stops).
	state.specs[0].exit = dagda.transition_exit(160)
	testing.expect(t, host_rebuild_frame(&h))
	tr1 := h.transitions.tracks[2]
	testing.expect_value(t, len(tr1.snap_owned_stops), 1)
	testing.expect(t, tr1.snap_stops_owned)
	surf1, has_s := tr1.snap_graphic.surface.?
	testing.expect(t, has_s)
	grad1, has_g := surf1.gradient.?
	testing.expect(t, has_g)
	testing.expect(t, raw_data(grad1.stops) != raw_data(state.stops[:]), "exit snapshot must not alias app stops")
}

// #438: Partial-repaint damage verification (DAGDA_DAMAGE_CHECK) across button
// hover, press, style/skin change, mid-ease frames, and overlay_motion_settle_all.
@(test)
test_button_color_motion_damage_check :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO}), "SDL_Init(VIDEO)") { return }
	defer sdl.Quit()

	surf := sdl.CreateSurface(260, 140, .RGBA32)
	if !testing.expect(t, surf != nil) { return }
	defer sdl.DestroySurface(surf)
	ren := sdl.CreateSoftwareRenderer(surf)
	if !testing.expect(t, ren != nil) { return }
	defer sdl.DestroyRenderer(ren)

	Btn_App :: struct {
		alt_skin: bool,
		elements: [2]dagda.Canvas_Element,
		styles:   [1]dagda.Button_Style_Entry,
	}
	build :: proc(data: rawptr) -> dagda.Canvas {
		a := (^Btn_App)(data)
		a.elements = {
			{info = {id = 1, role = "bg"}, kind = .Rectangle, bounds = {0, 0, 260, 140}},
			{info = {id = 18, role = "gallery.theme.system"}, kind = .Button, text = "System", bounds = {40, 40, 120, 40}},
		}
		base_fill := a.alt_skin ? dagda.Color{26, 36, 35, 255} : dagda.Color{27, 34, 39, 255}
		a.styles = {
			{
				id = 18,
				style = {
					fill    = base_fill,
					hover   = dagda.Color{54, 72, 96, 255},
					pressed = dagda.Color{90, 48, 64, 255},
					border  = dagda.Color{100, 110, 120, 255},
					text    = dagda.Color{240, 244, 248, 255},
				},
			},
		}
		return {size = {260, 140}, elements = a.elements[:]}
	}

	state: Btn_App
	bg := [?]Graphic{{id = 1, fill = {18, 22, 26, 255}}}
	h: Host
	h.renderer = ren
	h.viewport = {260, 140}
	h.overlay_motion.enabled = true
	damage_init(&h.damage, false)
	h.damage.check_enabled = true
	h.damage.check_record_only = true
	h.app = {
		user_data      = &state,
		canvas         = build,
		graphics       = bg[:],
		button_styles  = state.styles[:],
		reduced_motion = .Off,
	}
	defer {
		font_destroy(&h.font)
		host_destroy_window_resources(&h)
	}
	if !testing.expect(t, font_init(&h.font) && host_rebuild_frame(&h)) { return }

	// Frame 1: rest state.
	host_draw(&h)
	testing.expect(t, !h.damage.last_failure.failed, "frame 1 rest damage check")

	// Frame 2: skin switch changes button target colour -> starts ease before hashing.
	state.alt_skin = true
	testing.expect(t, host_rebuild_frame(&h))
	host_draw(&h)
	testing.expect(t, !h.damage.last_failure.failed, "frame 2 skin-switch damage check")

	// Frame 3: settle_all (as live capture does) -> must dirty button tile and match full draw.
	overlay_motion_settle_all(&h)
	host_draw(&h)
	testing.expect(t, !h.damage.last_failure.failed, "frame 3 settle-all damage check")

	// Frames 4-6: hover -> mid-ease -> press -> settle.
	h.has_hovered = true
	h.hovered_id = 18
	host_draw(&h)
	testing.expect(t, !h.damage.last_failure.failed, "frame 4 hover-start damage check")

	_ = overlay_motion_advance(&h, 45)
	host_draw(&h)
	testing.expect(t, !h.damage.last_failure.failed, "frame 5 hover-mid damage check")

	h.has_pressed = true
	h.pressed_id = 18
	host_draw(&h)
	testing.expect(t, !h.damage.last_failure.failed, "frame 6 press-start damage check")

	_ = overlay_motion_advance(&h, 80)
	host_draw(&h)
	testing.expect(t, !h.damage.last_failure.failed, "frame 7 press-settled damage check")
}
