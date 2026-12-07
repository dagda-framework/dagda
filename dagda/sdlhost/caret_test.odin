#+test
package sdlhost

import "core:testing"
import sdl "vendor:sdl3"

@(test)
test_caret_clock :: proc(t: ^testing.T) {
	b := Caret_Blink{on_ms = 530, off_ms = 530}
	testing.expect(t, !caret_blink_tick(&b, 529) && !b.hidden)
	testing.expect_value(t, caret_wait_ms(&b, 529, 100, true), 1)
	testing.expect(t, caret_blink_tick(&b, 530) && b.hidden)
	testing.expect(t, caret_blink_tick(&b, 1060) && !b.hidden)

	now := u64(2000)
	for kind in ([?]sdl.EventType{.KEY_DOWN, .TEXT_INPUT, .TEXT_EDITING, .MOUSE_BUTTON_DOWN, .MOUSE_MOTION}) {
		_ = caret_blink_tick(&b, now)
		testing.expect(t, b.hidden)
		ev: sdl.Event
		ev.type = kind
		if kind == .MOUSE_BUTTON_DOWN { ev.button.button = sdl.BUTTON_LEFT }
		testing.expect(t, caret_blink_event(&b, &ev, true, now) && !b.hidden)
		now += 600
	}
	_ = caret_blink_tick(&b, b.reset_ms + 9999)
	_ = caret_blink_tick(&b, b.reset_ms + 10_000)
	testing.expect(t, !b.hidden)
	testing.expect(t, !caret_blink_tick(&b, b.reset_ms + 15_500))
	ev: sdl.Event
	ev.type = .WINDOW_FOCUS_LOST
	testing.expect(t, caret_blink_event(&b, &ev, false, 20_000) && b.hidden)
	testing.expect(t, !caret_blink_tick(&b, 40_000) && b.hidden)
	ev.type = .WINDOW_FOCUS_GAINED
	testing.expect(t, caret_blink_event(&b, &ev, false, 41_000) && !b.hidden)
}
