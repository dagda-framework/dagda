package sdlhost

import "core:c"
import "core:math"
import "core:os"
import "core:strconv"
import "core:fmt"
import sdl "vendor:sdl3"

// Content scale (#435): window coordinates per logical point.
//
// On macOS and Wayland, SDL window coordinates are already logical points
// and the renderer's output is larger when the display is dense, so the
// scale here is 1. On Windows with per-monitor DPI awareness, window
// coordinates are physical pixels: a 150% display reports a window
// display scale of 1.5 and a pixel density of 1. There the host divides
// window sizes and pointer positions by the content scale to get logical
// points, and multiplies logical sizes and rects by it on the way back.
//
// Only windows created with HIGH_PIXEL_DENSITY (the default for a real
// window; not --snap, headless or density .One_X) are scaled, so snapshots
// stay 1x and byte-identical whatever the machine's display setting.
//
// DAGDA_CONTENT_SCALE=<0.5..4> forces a scale on any platform, so the
// Windows path can be tested on a Linux or macOS machine without a
// high-DPI display.

@(private = "package")
CONTENT_SCALE_PROP :: "dagda.content_scale"

@(private = "package")
CONTENT_SCALE_MIN :: f32(0.5)
@(private = "package")
CONTENT_SCALE_MAX :: f32(4)

// content_scale_env_override reads DAGDA_CONTENT_SCALE.
@(private = "package")
content_scale_env_override :: proc() -> (scale: f32, ok: bool) {
	value, found := os.lookup_env("DAGDA_CONTENT_SCALE", context.temp_allocator)
	if !found || len(value) == 0 {
		return 1, false
	}
	return content_scale_parse(value)
}

@(private = "file")
content_scale_warned: bool

@(private = "package")
content_scale_parse :: proc(value: string) -> (scale: f32, ok: bool) {
	v, parsed := strconv.parse_f32(value)
	if !parsed || math.is_nan(v) || v < CONTENT_SCALE_MIN || v > CONTENT_SCALE_MAX {
		if content_scale_warned {
			return 1, false
		}
		content_scale_warned = true
		fmt.eprintf("warning: ignoring DAGDA_CONTENT_SCALE=%q (expected a number from %.1f to %.1f)\n", value, CONTENT_SCALE_MIN, CONTENT_SCALE_MAX)
		return 1, false
	}
	return v, true
}

// content_scale_from_sdl is the scale SDL implies for a window whose
// display scale and pixel density are given: the part of the display
// scale the renderer does not already provide. It is only used where
// window coordinates are physical pixels (Windows).
@(private = "package")
content_scale_from_sdl :: proc(display_scale, pixel_density: f32) -> f32 {
	if !(display_scale > 0) || !(pixel_density > 0) {
		return 1
	}
	s := display_scale / pixel_density
	if math.is_nan(s) || s < CONTENT_SCALE_MIN || s > CONTENT_SCALE_MAX {
		return 1
	}
	// Displays report scales like 1.4999999; keep logical sizes stable.
	return math.round(s * 1000) / 1000
}

// content_scale_measure is the scale a window should use now.
@(private = "package")
content_scale_measure :: proc(window: ^sdl.Window) -> f32 {
	if window == nil {
		return 1
	}
	if s, ok := content_scale_env_override(); ok {
		return s
	}
	when ODIN_OS == .Windows {
		if .HIGH_PIXEL_DENSITY in sdl.GetWindowFlags(window) {
			return content_scale_from_sdl(sdl.GetWindowDisplayScale(window), sdl.GetWindowPixelDensity(window))
		}
	}
	return 1
}

// content_scale_for_new_window is the scale a window about to be created
// on target (0: the primary display) will get, so it can be created at its
// final size instead of being resized after it appears.
@(private = "package")
content_scale_for_new_window :: proc(flags: sdl.WindowFlags, target: Display_Id) -> f32 {
	if s, ok := content_scale_env_override(); ok {
		return s
	}
	when ODIN_OS == .Windows {
		if .HIGH_PIXEL_DENSITY in flags {
			disp := target != 0 ? sdl.DisplayID(target) : sdl.GetPrimaryDisplay()
			if disp != 0 {
				return content_scale_from_sdl(sdl.GetDisplayContentScale(disp), 1)
			}
		}
	}
	return 1
}

// window_content_scale is the scale last stored for window, or 1.
@(private = "package")
window_content_scale :: proc(window: ^sdl.Window) -> f32 {
	if window == nil {
		return 1
	}
	s := sdl.GetFloatProperty(sdl.GetWindowProperties(window), CONTENT_SCALE_PROP, 1)
	return s > 0 ? s : 1
}

// window_content_scale_refresh measures window's scale and stores it.
// Returns true if it changed.
@(private = "package")
window_content_scale_refresh :: proc(window: ^sdl.Window) -> (changed: bool) {
	if window == nil {
		return false
	}
	old := window_content_scale(window)
	s := content_scale_measure(window)
	if s == old {
		return false
	}
	_ = sdl.SetFloatProperty(sdl.GetWindowProperties(window), CONTENT_SCALE_PROP, s)
	return true
}

// window_logical_size is the window's size in logical points.
@(private = "package")
window_logical_size :: proc(window: ^sdl.Window) -> (w: f32, h: f32, ok: bool) {
	if window == nil {
		return 0, 0, false
	}
	_ = window_content_scale_refresh(window)
	iw, ih: c.int
	if !sdl.GetWindowSize(window, &iw, &ih) {
		return 0, 0, false
	}
	s := window_content_scale(window)
	return f32(iw) / s, f32(ih) / s, true
}

// to_window_px converts a logical length to window coordinates.
@(private = "package")
to_window_px :: proc(window: ^sdl.Window, v: c.int) -> c.int {
	s := window_content_scale(window)
	if s == 1 {
		return v
	}
	return c.int(math.round(f32(v) * s))
}

// set_window_logical_size sizes window to w x h logical points.
@(private = "package")
set_window_logical_size :: proc(window: ^sdl.Window, w, h: c.int) -> bool {
	return sdl.SetWindowSize(window, to_window_px(window, w), to_window_px(window, h))
}

// window_point_from_logical converts a logical point to window
// coordinates, for input the host queues for SDL to deliver back.
@(private = "package")
window_point_from_logical :: proc(window: ^sdl.Window, x, y: f32) -> (wx: f32, wy: f32) {
	s := window_content_scale(window)
	return x * s, y * s
}

// mouse_state_logical is sdl.GetMouseState in logical points of window,
// the window that has mouse focus.
@(private = "package")
mouse_state_logical :: proc(window: ^sdl.Window, x, y: ^f32) {
	_ = sdl.GetMouseState(x, y)
	s := window_content_scale(window)
	if s != 1 {
		x^ /= s
		y^ /= s
	}
}

// set_text_input_area_logical is sdl.SetTextInputArea for a rect in
// logical points, so the IME candidate window lands under the caret.
@(private = "package")
set_text_input_area_logical :: proc(window: ^sdl.Window, area: sdl.Rect, cursor: c.int) -> bool {
	s := window_content_scale(window)
	r := area
	cur := cursor
	if s != 1 {
		r = sdl.Rect{
			x = c.int(math.round(f32(area.x) * s)),
			y = c.int(math.round(f32(area.y) * s)),
			w = c.int(math.round(f32(area.w) * s)),
			h = c.int(math.round(f32(area.h) * s)),
		}
		cur = c.int(math.round(f32(cursor) * s))
	}
	return sdl.SetTextInputArea(window, &r, cur)
}

// event_to_logical rewrites the window coordinates in a pointer, wheel,
// pen or drop event that SDL delivered into logical points, so every
// handler downstream sees the same units as the frame. Touch fingers are
// normalised (0..1) and are left alone.
@(private = "package")
event_to_logical :: proc(ev: ^sdl.Event) {
	#partial switch ev.type {
	case .MOUSE_MOTION:
		s := window_content_scale(sdl.GetWindowFromID(ev.motion.windowID))
		if s != 1 {
			ev.motion.x /= s
			ev.motion.y /= s
			ev.motion.xrel /= s
			ev.motion.yrel /= s
		}
	case .MOUSE_BUTTON_DOWN, .MOUSE_BUTTON_UP:
		s := window_content_scale(sdl.GetWindowFromID(ev.button.windowID))
		if s != 1 {
			ev.button.x /= s
			ev.button.y /= s
		}
	case .MOUSE_WHEEL:
		s := window_content_scale(sdl.GetWindowFromID(ev.wheel.windowID))
		if s != 1 {
			ev.wheel.mouse_x /= s
			ev.wheel.mouse_y /= s
		}
	case .DROP_BEGIN, .DROP_FILE, .DROP_TEXT, .DROP_COMPLETE, .DROP_POSITION:
		s := window_content_scale(sdl.GetWindowFromID(ev.drop.windowID))
		if s != 1 {
			ev.drop.x /= s
			ev.drop.y /= s
		}
	case .PEN_MOTION:
		s := window_content_scale(sdl.GetWindowFromID(ev.pmotion.windowID))
		if s != 1 {
			ev.pmotion.x /= s
			ev.pmotion.y /= s
		}
	case .PEN_DOWN, .PEN_UP:
		s := window_content_scale(sdl.GetWindowFromID(ev.ptouch.windowID))
		if s != 1 {
			ev.ptouch.x /= s
			ev.ptouch.y /= s
		}
	case .PEN_BUTTON_DOWN, .PEN_BUTTON_UP:
		s := window_content_scale(sdl.GetWindowFromID(ev.pbutton.windowID))
		if s != 1 {
			ev.pbutton.x /= s
			ev.pbutton.y /= s
		}
	case .PEN_AXIS:
		s := window_content_scale(sdl.GetWindowFromID(ev.paxis.windowID))
		if s != 1 {
			ev.paxis.x /= s
			ev.paxis.y /= s
		}
	}
}
