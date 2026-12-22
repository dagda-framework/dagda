#+test
package sdlhost

import "core:c"
import "core:math"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

@(private = "file")
Physics_Scroll_App :: struct {
	elements:   [4]dagda.Canvas_Element,
	child_ids:  [3]dagda.Object_Id,
	containers: [1]dagda.Scroll_Container,
}

@(private = "file")
physics_scroll_build :: proc(d: rawptr) -> dagda.Canvas {
	a := (^Physics_Scroll_App)(d)
	a.elements[0] = {info = {1, "bg"}, kind = .Rectangle, bounds = {0, 0, 260, 180}}
	a.elements[1] = {info = {10, "row.0"}, kind = .Rectangle, bounds = {0, 0, 200, 40}}
	a.elements[2] = {info = {11, "row.1"}, kind = .Rectangle, bounds = {0, 48, 200, 40}}
	a.elements[3] = {info = {12, "row.2"}, kind = .Rectangle, bounds = {0, 96, 200, 40}}
	a.child_ids = {10, 11, 12}
	a.containers[0] = {
		id           = 50,
		role         = "list.scroll",
		viewport     = {20, 20, 220, 140},
		content_size = {220, 1200},
		child_ids    = a.child_ids[:],
	}
	return {size = {260, 180}, elements = a.elements[:]}
}

@(test)
test_scroll_physics_momentum_and_wheel_easing_in_host :: proc(t: ^testing.T) {
	a: Physics_Scroll_App
	h: Host
	h.viewport = {260, 180}
	h.scroll.physics_enabled = true
	h.scroll.os_momentum_override = false
	h.scroll.overscroll_override = false
	h.clock.driven = true
	h.app = {
		user_data         = &a,
		canvas            = physics_scroll_build,
		scroll_containers = a.containers[:],
	}
	defer {
		scroll_destroy(&h.scroll)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}
	testing.expect(t, host_rebuild_frame(&h))

	// 1. Hardware mouse-wheel notch (which = 1, whole integer -1) starts an eased step.
	wev: sdl.Event
	wev.type = .MOUSE_WHEEL
	wev.wheel.which = 1
	wev.wheel.y = -1
	wev.wheel.integer_y = -1
	wev.wheel.mouse_x = 100
	wev.wheel.mouse_y = 80
	consumed, ok := scroll_handle_wheel(&h, &wev)
	testing.expect(t, consumed && ok)
	sc0, _ := dagda.scroll_container_of(h.frame, 50)
	testing.expect_value(t, sc0.offset.y, f32(0))
	testing.expect(t, scroll_has_active_motion(&h))

	// Halfway (~55 ms) is in-flight; after another 80 ms it lands at 48.
	changed, rb_ok := scroll_tick(&h, 55)
	testing.expect(t, changed && rb_ok)
	sc_mid, _ := dagda.scroll_container_of(h.frame, 50)
	testing.expect(t, sc_mid.offset.y > 25 && sc_mid.offset.y < 47)

	_, rb_ok = scroll_tick(&h, 80)
	testing.expect(t, rb_ok)
	sc_end, _ := dagda.scroll_container_of(h.frame, 50)
	testing.expect_value(t, sc_end.offset.y, f32(48))

	// 2. Precise trackpad flick (fractional delta -0.5 -> +24 px per 16 ms) coasts after release.
	for step in 0 ..< 5 {
		h.clock.now_ms += 16
		tev: sdl.Event
		tev.type = .MOUSE_WHEEL
		tev.wheel.which = 2
		tev.wheel.y = -0.5
		tev.wheel.mouse_x = 100
		tev.wheel.mouse_y = 80
		c_t, ok_t := scroll_handle_wheel(&h, &tev)
		testing.expect(t, c_t && ok_t)
		_ = step
	}
	sc_rel, _ := dagda.scroll_container_of(h.frame, 50)
	testing.expect_value(t, sc_rel.offset.y, f32(168))

	// Step past arming gap and coast until settled.
	for _ in 0 ..< 120 {
		if !scroll_has_active_motion(&h) {
			break
		}
		_, ok_s := scroll_tick(&h, 16)
		testing.expect(t, ok_s)
	}
	sc_coast, _ := dagda.scroll_container_of(h.frame, 50)
	testing.expect(t, sc_coast.offset.y > 350, "trackpad flick should glide past release offset")
	testing.expect(t, !scroll_has_active_motion(&h))
}

@(test)
test_scroll_overscroll_visual_shift_and_spring_back :: proc(t: ^testing.T) {
	a: Physics_Scroll_App
	h: Host
	h.viewport = {260, 180}
	h.scroll.physics_enabled = true
	h.scroll.overscroll_override = true
	h.scroll.os_momentum_override = true
	h.clock.driven = true
	h.app = {
		user_data         = &a,
		canvas            = physics_scroll_build,
		scroll_containers = a.containers[:],
	}
	defer {
		scroll_destroy(&h.scroll)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}
	testing.expect(t, host_rebuild_frame(&h))

	row0_rest, _ := dagda.find(h.frame, 10)
	testing.expect_value(t, row0_rest.canvas_bounds.y, f32(20))

	// Pull upward past top edge (positive wheel.y = scroll up -> negative delta).
	wev: sdl.Event
	wev.type = .MOUSE_WHEEL
	wev.wheel.which = 2
	wev.wheel.y = 2.5
	wev.wheel.mouse_x = 100
	wev.wheel.mouse_y = 80
	consumed, ok := scroll_handle_wheel(&h, &wev)
	testing.expect(t, consumed && ok)

	// Logical offset stays clamped at 0 while child shifts visually downward.
	sc, _ := dagda.scroll_container_of(h.frame, 50)
	testing.expect_value(t, sc.offset.y, f32(0))
	row0_pulled, _ := dagda.find(h.frame, 10)
	testing.expect(t, row0_pulled.canvas_bounds.y > 35, "rubber-band overscroll should shift content past top edge")

	// Release and spring back cleanly to rest.
	for _ in 0 ..< 100 {
		if !scroll_has_active_motion(&h) {
			break
		}
		_, ok_s := scroll_tick(&h, 16)
		testing.expect(t, ok_s)
	}
	row0_back, _ := dagda.find(h.frame, 10)
	testing.expect(t, math.abs(row0_back.canvas_bounds.y - 20) < 0.01, "spring-back should return content to rest")
}

@(test)
test_scroll_exact_driver_wheel_and_scroll_set :: proc(t: ^testing.T) {
	a: Physics_Scroll_App
	h: Host
	h.viewport = {260, 180}
	h.scroll.physics_enabled = true
	h.scroll.overscroll_override = true
	h.scroll.os_momentum_override = false
	h.app = {
		user_data         = &a,
		canvas            = physics_scroll_build,
		scroll_containers = a.containers[:],
	}
	defer {
		scroll_destroy(&h.scroll)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}
	testing.expect(t, host_rebuild_frame(&h))

	// Exact driver wheel event (SCOPED_MODS_EXACT_WHEEL_BIT) lands immediately at 48.
	wev: sdl.Event
	wev.type = .MOUSE_WHEEL
	wev.wheel.which = SCOPED_MODS_MOUSE_ID | SCOPED_MODS_EXACT_WHEEL_BIT
	wev.wheel.y = -1
	wev.wheel.integer_y = -1
	wev.wheel.mouse_x = 100
	wev.wheel.mouse_y = 80
	consumed, ok := scroll_handle_wheel(&h, &wev)
	testing.expect(t, consumed && ok)
	sc, _ := dagda.scroll_container_of(h.frame, 50)
	testing.expect_value(t, sc.offset.y, f32(48))
	testing.expect(t, !scroll_has_active_motion(&h))

	// Driver scroll-set cancels any active physics and lands immediately.
	e := scroll_find_entry(&h.scroll, 50)
	e.physics.y.momentum_active = true
	e.physics.y.momentum_vel = 900
	e.physics.y.overscroll = -25

	req, ok_req := driver.parse_request(`{"op":"scroll-set","id":50,"y":240}`)
	testing.expect(t, ok_req)
	defer driver.request_destroy(&req)
	reply, applied := host_driver_scroll_op(&h, h.frame, req)
	defer delete(reply)
	testing.expect(t, applied)
	testing.expect(t, host_rebuild_frame(&h))
	sc2, _ := dagda.scroll_container_of(h.frame, 50)
	testing.expect_value(t, sc2.offset.y, f32(240))
	testing.expect(t, !scroll_has_active_motion(&h))
}

@(test)
test_scroll_overlay_bars_wake_hover_fade_pixels :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: Physics_Scroll_App
	surf := sdl.CreateSurface(260, 180, .RGBA32)
	if !testing.expect(t, surf != nil) { return }
	defer sdl.DestroySurface(surf)
	ren := sdl.CreateSoftwareRenderer(surf)
	if !testing.expect(t, ren != nil) { return }
	defer sdl.DestroyRenderer(ren)

	bg := [1]Graphic{{id = 1, fill = {248, 250, 252, 255}}}
	pal := dagda.Palette{
		scrollbar_track        = dagda.Color{220, 226, 236, 255},
		scrollbar_thumb        = dagda.Color{40, 110, 230, 255},
		scrollbar_thumb_active = dagda.Color{20, 70, 200, 255},
	}

	h: Host
	h.renderer = ren
	h.viewport = {260, 180}
	h.appearance.current.scrollbar_style = .Overlay
	h.scroll.physics_enabled = true
	h.app = {
		user_data         = &a,
		canvas            = physics_scroll_build,
		graphics          = bg[:],
		scroll_containers = a.containers[:],
		palette           = &pal,
	}
	defer {
		scroll_destroy(&h.scroll)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}
	testing.expect(t, host_rebuild_frame(&h))

	count_blue_in_bar :: proc(s: ^sdl.Surface) -> int {
		// Viewport is x=[20..240], y=[20..160]; overlay bar sits at x=[226..238].
		n := 0
		for y in i32(22) ..< i32(158) {
			for x in i32(226) ..< i32(239) {
				r, g, b, al: u8
				_ = sdl.ReadSurfacePixel(s, x, y, &r, &g, &b, &al)
				if int(b) - int(r) > 60 {
					n += 1
				}
			}
		}
		return n
	}

	// 1. Initially hidden: zero overlay bar pixels drawn.
	testing.expect(t, host_render(&h))
	testing.expect_value(t, count_blue_in_bar(surf), 0)

	// 2. Scroll wakes overlay bar; stepping 100 ms fades it to full opacity.
	testing.expect(t, host_scroll_set_offset(&h, 50, {0, 120}))
	testing.expect(t, host_rebuild_frame(&h))
	_, _ = scroll_tick(&h, 100)
	testing.expect(t, host_render(&h))
	blue_awake := count_blue_in_bar(surf)
	testing.expectf(t, blue_awake > 60, "overlay thumb should paint after scroll (%d blue px)", blue_awake)

	// 3. Step past hold (900 ms) + fade-out (300 ms): overlay bar fades away completely.
	for _ in 0 ..< 28 {
		_, _ = scroll_tick(&h, 50)
	}
	testing.expect(t, host_render(&h))
	testing.expect_value(t, count_blue_in_bar(surf), 0)

	// 4. Hovering near the right edge wakes and expands the overlay bar.
	mev: sdl.Event
	mev.type = .MOUSE_MOTION
	mev.motion.x = 234
	mev.motion.y = 80
	_, _ = scroll_handle_mouse(&h, &mev)
	for _ in 0 ..< 4 {
		_, _ = scroll_tick(&h, 50)
	}
	testing.expect(t, host_render(&h))
	blue_hover := count_blue_in_bar(surf)
	testing.expectf(t, blue_hover > blue_awake, "hovered overlay bar should expand wider (%d vs %d)", blue_hover, blue_awake)
}

@(test)
test_scroll_departed_container_settles_and_invisible_overlay_does_not_steal_clicks :: proc(t: ^testing.T) {
	a: Physics_Scroll_App
	h: Host
	h.viewport = {260, 180}
	h.appearance.current.scrollbar_style = .Overlay
	h.scroll.physics_enabled = true
	h.scroll.os_momentum_override = false
	h.scroll.overscroll_override = false
	h.clock.driven = true
	h.app = {
		user_data         = &a,
		canvas            = physics_scroll_build,
		scroll_containers = a.containers[:],
	}
	defer {
		scroll_destroy(&h.scroll)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}
	testing.expect(t, host_rebuild_frame(&h))

	// Bug 2: In overlay mode with alpha == 0, a click 10 px from the right
	// edge must NOT grab the invisible scrollbar.
	down: sdl.Event
	down.type = .MOUSE_BUTTON_DOWN
	down.button.button = sdl.BUTTON_LEFT
	down.button.x = 232 // viewport right edge is 240 -> 8 px from edge
	down.button.y = 80
	consumed, _ := scroll_handle_mouse(&h, &down)
	testing.expect(t, !consumed, "invisible overlay scrollbar must not steal clicks")
	testing.expect(t, !h.scroll.dragging)

	// Start a wheel notch (wakes overlay bar + wheel ease), then remove the
	// container from the view (e.g. tab switch or closed popup).
	wev: sdl.Event
	wev.type = .MOUSE_WHEEL
	wev.wheel.which = 1
	wev.wheel.y = -1
	wev.wheel.integer_y = -1
	wev.wheel.mouse_x = 100
	wev.wheel.mouse_y = 80
	c_w, ok_w := scroll_handle_wheel(&h, &wev)
	testing.expect(t, c_w && ok_w)
	testing.expect(t, scroll_has_active_motion(&h))

	// While wheel ease is active, scroll_has_active_frame_animation is true and
	// scroll_wait_ms paces at 16 ms; once wheel ease and fade-in finish (two
	// 60 ms steps > 110 ms) and only static overlay hold remains,
	// scroll_has_active_frame_animation is false (so a wheel notch during the
	// hold resets last_anim_tick instead of jumping) and scroll_wait_ms does
	// not force 16 ms polling.
	h.clock.driven = false
	testing.expect(t, scroll_has_active_frame_animation(&h))
	testing.expect_value(t, scroll_wait_ms(&h, 100), c.int(16))
	_, _ = scroll_tick(&h, 60)
	_, _ = scroll_tick(&h, 60)
	testing.expect(t, scroll_has_active_motion(&h))
	testing.expect(t, !scroll_has_active_frame_animation(&h))
	testing.expect_value(t, scroll_wait_ms(&h, 100), c.int(100))
	h.clock.driven = true

	// Bug 1: Remove container from App.scroll_containers and rebuild.
	h.app.scroll_containers = nil
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, !scroll_has_active_motion(&h), "departed scroll container must not keep motion active")

	_, steps, settled, capped, _, failed := host_clock_settle(&h, 10000, 500)
	testing.expect(t, !failed)
	testing.expect(t, settled && !capped, "clock settle must settle once container departs")
	testing.expect_value(t, steps, 0)

	// Restore container, verify clicking inside viewport stops an active fling,
	// and grabbing the visible overlay bar starts dragging cleanly.
	h.app.scroll_containers = a.containers[:]
	testing.expect(t, host_rebuild_frame(&h))
	e := scroll_ensure_entry(&h.scroll, 50)
	e.physics.y.momentum_active = true
	e.physics.y.momentum_vel = 900
	e.overlay.alpha = 0 // hidden overlay bar
	click_mid: sdl.Event
	click_mid.type = .MOUSE_BUTTON_DOWN
	click_mid.button.button = sdl.BUTTON_LEFT
	click_mid.button.x = 100
	click_mid.button.y = 80
	c_mid, _ := scroll_handle_mouse(&h, &click_mid)
	testing.expect(t, !c_mid, "viewport click should pass through to content")
	testing.expect(t, !e.physics.y.momentum_active, "viewport click should stop active fling")

	// Wake overlay bar and click on its visible right edge -> grabs bar.
	e.overlay.alpha = 1
	c_bar, _ := scroll_handle_mouse(&h, &down)
	testing.expect(t, c_bar, "visible overlay scrollbar should accept clicks")
	testing.expect(t, h.scroll.dragging)
}

@(test)
test_wheel_events_merge_respects_discrete_vs_precise :: proc(t: ^testing.T) {
	disc := sdl.MouseWheelEvent{windowID = 1, which = 1, y = -1, integer_y = -1}
	prec1 := sdl.MouseWheelEvent{windowID = 1, which = 1, y = -0.5, integer_y = 0}
	prec2 := sdl.MouseWheelEvent{windowID = 1, which = 1, y = -0.5, integer_y = 0}
	testing.expect(t, !wheel_events_merge(disc, prec1), "discrete notch must not merge with precise event")
	testing.expect(t, wheel_events_merge(prec1, prec2), "same-direction precise events should merge")
}
