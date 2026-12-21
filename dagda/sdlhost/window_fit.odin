package sdlhost

import "core:c"
import "core:math"
import sdl "vendor:sdl3"

// Fitting new windows to the screen (#446).
//
// A window is created at App.width x App.height logical points, times the
// content scale on Windows (#435). On a small or highly scaled display that
// can be larger than the screen: 1280x820 points at 150% is 1920x1230
// pixels on a 1920x1080 display, so Windows centres it with the title bar
// above the top edge. A new window is therefore shrunk, if it has to be, so
// that it and its frame fit in the display's usable area (the screen minus
// the taskbar or Dock), and centred there. A size that fits is unchanged,
// and the app lays out at whatever size the window really has.
//
// Headless drivers, display simulation and fullscreen windows are left
// alone, so snapshots and tests do not depend on the machine's screen.

// Frame room assumed before the window exists, in logical points: a
// Windows 11 title bar is about 31 points and its resize borders 8; a
// macOS title bar is 28. Once the window exists its real borders are used.
@(private = "file")
WINDOW_FIT_FRAME_TOP :: f32(40)
@(private = "file")
WINDOW_FIT_FRAME_SIDE :: f32(8)

// window_fit_size shrinks a w x h window (window coordinates) so that,
// with the given frame sizes added, it fits in usable_w x usable_h.
@(private = "package")
window_fit_size :: proc(w, h, usable_w, usable_h, top, left, bottom, right: c.int) -> (fw, fh: c.int) {
	fw, fh = w, h
	max_w := usable_w - left - right
	max_h := usable_h - top - bottom
	if max_w > 0 && fw > max_w {
		fw = max_w
	}
	if max_h > 0 && fh > max_h {
		fh = max_h
	}
	return
}

// window_frame_inside reports whether a w x h client area at x, y, with
// the given frame sizes around it, lies inside usable.
@(private = "package")
window_frame_inside :: proc(x, y, w, h: c.int, usable: sdl.Rect, top, left, bottom, right: c.int) -> bool {
	return x - left >= usable.x && y - top >= usable.y &&
		x + w + right <= usable.x + usable.w && y + h + bottom <= usable.y + usable.h
}

// window_fit_enabled reports whether a window about to be created with
// flags should be fitted to its display.
@(private = "package")
window_fit_enabled :: proc(flags: sdl.WindowFlags, sim: ^Display_Sim_State) -> bool {
	if .FULLSCREEN in flags {
		return false
	}
	if sim != nil && sim.active {
		return false
	}
	return !appearance_is_headless_driver(string(sdl.GetCurrentVideoDriver()))
}

// window_fit_estimate shrinks a pw x ph window (window coordinates) about
// to be created on target (0: the primary display) using the estimated
// frame, so a window that would not fit opens at its final size.
@(private = "package")
window_fit_estimate :: proc(pw, ph: c.int, target: Display_Id, scale: f32) -> (c.int, c.int) {
	disp := target != 0 ? sdl.DisplayID(target) : sdl.GetPrimaryDisplay()
	usable: sdl.Rect
	if disp == 0 || !sdl.GetDisplayUsableBounds(disp, &usable) {
		return pw, ph
	}
	top := c.int(math.round(WINDOW_FIT_FRAME_TOP * scale))
	side := c.int(math.round(WINDOW_FIT_FRAME_SIDE * scale))
	return window_fit_size(pw, ph, usable.w, usable.h, top, side, side, side)
}

// window_fit_to_display shrinks win, if its frame does not fit in its
// display's usable area, and centres it there. Returns true if it moved.
@(private = "package")
window_fit_to_display :: proc(win: ^sdl.Window) -> bool {
	if win == nil {
		return false
	}
	disp := sdl.GetDisplayForWindow(win)
	usable: sdl.Rect
	if disp == 0 || !sdl.GetDisplayUsableBounds(disp, &usable) {
		return false
	}
	top, left, bottom, right: c.int
	if !sdl.GetWindowBordersSize(win, &top, &left, &bottom, &right) {
		s := window_content_scale(win)
		top = c.int(math.round(WINDOW_FIT_FRAME_TOP * s))
		left = c.int(math.round(WINDOW_FIT_FRAME_SIDE * s))
		bottom, right = left, left
	}
	cw, ch: c.int
	if !sdl.GetWindowSize(win, &cw, &ch) {
		return false
	}
	fw, fh := window_fit_size(cw, ch, usable.w, usable.h, top, left, bottom, right)
	if fw == cw && fh == ch {
		// The size fits, but Windows centres the client area, which can
		// still leave the title bar above the screen.
		x, y: c.int
		if !sdl.GetWindowPosition(win, &x, &y) || window_frame_inside(x, y, cw, ch, usable, top, left, bottom, right) {
			return false
		}
	} else {
		_ = sdl.SetWindowSize(win, fw, fh)
	}
	// SDL positions the client area; centre the whole frame.
	x := usable.x + left + (usable.w - left - right - fw) / 2
	y := usable.y + top + (usable.h - top - bottom - fh) / 2
	_ = sdl.SetWindowPosition(win, x, y)
	_ = sdl.SyncWindow(win)
	return true
}
