#+test
package sdlhost

import "core:c"
import "core:testing"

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
