#+test
package sdlhost

import "core:c"
import "core:testing"
import sdl "vendor:sdl3"

@(test)
test_window_fit_size :: proc(t: ^testing.T) {
	// #446: 1280x820 points at 150% on a 1920x1080 display whose taskbar
	// leaves 1920x1008, with a 45px title bar and 12px borders.
	fw, fh := window_fit_size(1920, 1230, 1920, 1008, 45, 12, 12, 12)
	testing.expect_value(t, fw, c.int(1896))
	testing.expect_value(t, fh, c.int(951))

	// A window that fits, frame included, is unchanged.
	fw, fh = window_fit_size(1280, 820, 1920, 1008, 45, 12, 12, 12)
	testing.expect_value(t, fw, c.int(1280))
	testing.expect_value(t, fh, c.int(820))

	// Exactly fitting is still unchanged; one pixel over is trimmed.
	fw, fh = window_fit_size(1896, 951, 1920, 1008, 45, 12, 12, 12)
	testing.expect_value(t, fw, c.int(1896))
	testing.expect_value(t, fh, c.int(951))
	fw, fh = window_fit_size(1897, 952, 1920, 1008, 45, 12, 12, 12)
	testing.expect_value(t, fw, c.int(1896))
	testing.expect_value(t, fh, c.int(951))

	// Only the dimension that does not fit shrinks.
	fw, fh = window_fit_size(800, 2000, 1920, 1008, 45, 12, 12, 12)
	testing.expect_value(t, fw, c.int(800))
	testing.expect_value(t, fh, c.int(951))

	// No usable area (unknown display) leaves the size alone.
	fw, fh = window_fit_size(1920, 1230, 0, 0, 45, 12, 12, 12)
	testing.expect_value(t, fw, c.int(1920))
	testing.expect_value(t, fh, c.int(1230))
}

@(test)
test_window_frame_inside :: proc(t: ^testing.T) {
	usable := sdl.Rect{0, 0, 1024, 768}
	// Seen on Windows: 1008x720 fits, but centring the client area put it
	// at y=24 under a 36px title bar, 12px above the screen.
	testing.expect(t, !window_frame_inside(8, 24, 1008, 720, usable, 36, 8, 8, 8))
	// Centred as a whole frame it is inside.
	testing.expect(t, window_frame_inside(8, 38, 1008, 720, usable, 36, 8, 8, 8))
	// Off the right edge, or on another display's area.
	testing.expect(t, !window_frame_inside(100, 100, 1000, 300, usable, 36, 8, 8, 8))
	testing.expect(t, !window_frame_inside(1100, 100, 300, 300, usable, 36, 8, 8, 8))
	// A usable area that does not start at 0,0 (taskbar on the left/top).
	testing.expect(t, !window_frame_inside(10, 60, 300, 300, sdl.Rect{48, 40, 976, 728}, 36, 8, 8, 8))
	testing.expect(t, window_frame_inside(60, 80, 300, 300, sdl.Rect{48, 40, 976, 728}, 36, 8, 8, 8))
}
