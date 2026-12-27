package sdlhost

import "core:c"
import sdl "vendor:sdl3"

// Present pacing. With vsync on, a present less than one refresh interval
// after the last one blocks the host thread until the display can take it
// (in nextDrawable, or in SDL's simulated vsync). Nothing else runs on the
// host thread meanwhile: a driver request that arrives just after an invoke
// waited a whole frame for a value that was ready at once. So the loop holds
// back such a present, keeps serving events and the driver, and presents
// when the interval is up. The frame is still drawn at once, so the window
// state a driver read reports (materials, drawn bounds, IME area) is the
// new frame's; only RenderPresent and on_present wait. Animations that
// already arrive one interval apart present as before.

// A present is held back only when more than this much of the interval is
// left; for less, blocking in the present costs no more than waiting.
@(private = "package")
PRESENT_PACE_SLACK_NS :: u64(2_000_000)

@(private = "package")
Present_Pace :: struct {
	enabled: bool, // vsync is on for this window
	last_ns: u64, // when the last present returned; set by host_render
	pending: bool, // a frame is drawn but held back from presenting
	draw_start: u64, // when the pending frame started drawing
	drawn_ok: bool, // whether drawing the pending frame succeeded
}

// present_pace_interval_ns is the refresh interval of the window's display.
@(private = "file")
present_pace_interval_ns :: proc(h: ^Host) -> u64 {
	hz: f32 = 60
	if h.window != nil {
		if display := sdl.GetDisplayForWindow(h.window); display != 0 {
			if mode := sdl.GetCurrentDisplayMode(display); mode != nil && mode.refresh_rate > 1 {
				hz = mode.refresh_rate
			}
		}
	}
	return u64(1e9 / f64(hz))
}

// present_pace_hold_ns reports how long to hold back a present now: 0 means
// present.
@(private = "package")
present_pace_hold_ns :: proc(h: ^Host) -> u64 {
	if !h.present_pace.enabled || h.present_pace.last_ns == 0 {
		return 0
	}
	now := sdl.GetTicksNS()
	next := h.present_pace.last_ns + present_pace_interval_ns(h)
	if now >= next || next - now <= PRESENT_PACE_SLACK_NS {
		return 0
	}
	return next - now
}

// present_pace_present draws a frame that needs it, then presents unless the
// present is held back, in which case the drawn frame stays pending for a
// later pass. A frame redrawn while pending replaces the pending one.
@(private = "package")
present_pace_present :: proc(h: ^Host) {
	if h.needs_redraw {
		h.present_pace.drawn_ok, h.present_pace.draw_start = host_render_draw(h)
		h.present_pace.pending = true
	}
	if !h.present_pace.pending || present_pace_hold_ns(h) > 0 {
		return
	}
	// host_render_submit records when the present returned and clears pending.
	ok := host_render_submit(h, h.present_pace.draw_start, h.present_pace.drawn_ok)
	if ok && h.app.on_present != nil {
		h.app.on_present(h.app.user_data)
	}
}

// present_pace_wait_ms bounds an event wait so a held-back present runs
// when its interval is up.
@(private = "package")
present_pace_wait_ms :: proc(h: ^Host, wait: c.int) -> c.int {
	if !h.present_pace.pending {
		return wait
	}
	hold := present_pace_hold_ns(h)
	if hold == 0 {
		return wait
	}
	ms := c.int((hold + 999_999) / 1_000_000)
	return min(wait, max(ms, 1))
}
