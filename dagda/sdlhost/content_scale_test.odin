#+test
package sdlhost

import "core:math"
import "core:sync"
import "core:testing"
import sdl "vendor:sdl3"

@(test)
content_scale_from_sdl_cases :: proc(t: ^testing.T) {
	// Windows at 150%: window coordinates are pixels, density 1.
	testing.expect_value(t, content_scale_from_sdl(1.5, 1), f32(1.5))
	testing.expect_value(t, content_scale_from_sdl(1.25, 1), f32(1.25))
	testing.expect_value(t, content_scale_from_sdl(2, 1), f32(2))
	// The renderer already supplies a 2x density (macOS Retina style).
	testing.expect_value(t, content_scale_from_sdl(2, 2), f32(1))
	// Display rounding noise does not leak into logical sizes.
	testing.expect_value(t, content_scale_from_sdl(1.4999999, 1), f32(1.5))
	// Nonsense falls back to 1.
	testing.expect_value(t, content_scale_from_sdl(0, 1), f32(1))
	testing.expect_value(t, content_scale_from_sdl(1.5, 0), f32(1))
	testing.expect_value(t, content_scale_from_sdl(-2, 1), f32(1))
	testing.expect_value(t, content_scale_from_sdl(f32(math.nan_f32()), 1), f32(1))
	testing.expect_value(t, content_scale_from_sdl(40, 1), f32(1))
}

@(test)
content_scale_parse_cases :: proc(t: ^testing.T) {
	s, ok := content_scale_parse("1.5")
	testing.expect(t, ok)
	testing.expect_value(t, s, f32(1.5))
	s, ok = content_scale_parse("2")
	testing.expect(t, ok)
	testing.expect_value(t, s, f32(2))
	for bad in ([?]string{"0", "0.25", "9", "abc", "nan", "-1.5"}) {
		s, ok = content_scale_parse(bad)
		testing.expectf(t, !ok && s == 1, "%q should be refused", bad)
	}
}

@(test)
content_scale_converts_pointer_events :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO})) {
		return
	}
	defer sdl.Quit()
	win := sdl.CreateWindow("content-scale-test", 540, 270, {.HIDDEN})
	if !testing.expect(t, win != nil) {
		return
	}
	defer sdl.DestroyWindow(win)
	id := sdl.GetWindowID(win)

	// No scale stored: events pass through unchanged.
	ev: sdl.Event
	ev.type = .MOUSE_BUTTON_DOWN
	ev.button.windowID = id
	ev.button.x, ev.button.y = 270, 177
	event_to_logical(&ev)
	testing.expect_value(t, ev.button.x, f32(270))
	testing.expect_value(t, ev.button.y, f32(177))

	testing.expect(t, sdl.SetFloatProperty(sdl.GetWindowProperties(win), CONTENT_SCALE_PROP, 1.5))
	testing.expect_value(t, window_content_scale(win), f32(1.5))

	ev = {}
	ev.type = .MOUSE_BUTTON_UP
	ev.button.windowID = id
	ev.button.x, ev.button.y = 270, 177
	event_to_logical(&ev)
	testing.expect_value(t, ev.button.x, f32(180))
	testing.expect_value(t, ev.button.y, f32(118))

	ev = {}
	ev.type = .MOUSE_MOTION
	ev.motion.windowID = id
	ev.motion.x, ev.motion.y, ev.motion.xrel, ev.motion.yrel = 30, 60, 3, -6
	event_to_logical(&ev)
	testing.expect_value(t, ev.motion.x, f32(20))
	testing.expect_value(t, ev.motion.y, f32(40))
	testing.expect_value(t, ev.motion.xrel, f32(2))
	testing.expect_value(t, ev.motion.yrel, f32(-4))

	ev = {}
	ev.type = .MOUSE_WHEEL
	ev.wheel.windowID = id
	ev.wheel.mouse_x, ev.wheel.mouse_y = 300, 450
	ev.wheel.y = -3
	event_to_logical(&ev)
	testing.expect_value(t, ev.wheel.mouse_x, f32(200))
	testing.expect_value(t, ev.wheel.mouse_y, f32(300))
	testing.expect_value(t, ev.wheel.y, f32(-3)) // scroll amounts are not positions

	ev = {}
	ev.type = .DROP_POSITION
	ev.drop.windowID = id
	ev.drop.x, ev.drop.y = 15, 30
	event_to_logical(&ev)
	testing.expect_value(t, ev.drop.x, f32(10))
	testing.expect_value(t, ev.drop.y, f32(20))

	ev = {}
	ev.type = .PEN_MOTION
	ev.pmotion.windowID = id
	ev.pmotion.x, ev.pmotion.y = 3, 6
	event_to_logical(&ev)
	testing.expect_value(t, ev.pmotion.x, f32(2))
	testing.expect_value(t, ev.pmotion.y, f32(4))

	// Queued control input goes out in window coordinates and comes back
	// as the logical point it started as.
	wx, wy := window_point_from_logical(win, 180, 118)
	testing.expect_value(t, wx, f32(270))
	testing.expect_value(t, wy, f32(177))
	testing.expect_value(t, to_window_px(win, 360), 540)

	// A key event carries no position and is left alone.
	ev = {}
	ev.type = .KEY_DOWN
	ev.key.windowID = id
	ev.key.key = sdl.K_A
	event_to_logical(&ev)
	testing.expect_value(t, ev.key.key, sdl.K_A)
}
