#+test
package sdlhost

import "core:testing"
import sdl "vendor:sdl3"

// With no window the interval is 60 Hz: 16,666,666 ns.
PACE_TEST_INTERVAL_NS :: u64(16_666_666)

@(test)
test_present_pace_presents_when_off_or_first :: proc(t: ^testing.T) {
	h: Host
	testing.expect_value(t, present_pace_hold_ns(&h), u64(0))
	h.present_pace.last_ns = sdl.GetTicksNS()
	testing.expect_value(t, present_pace_hold_ns(&h), u64(0)) // vsync off: never held
	h.present_pace = {enabled = true}
	testing.expect_value(t, present_pace_hold_ns(&h), u64(0)) // nothing presented yet
}

@(test)
test_present_pace_holds_a_present_inside_the_interval :: proc(t: ^testing.T) {
	h: Host
	// SDL's clock starts at its first read, so the first reads in a process
	// can return 0. last_ns must be nonzero (0 means never presented) and no
	// later than the reads inside present_pace_hold_ns.
	if sdl.GetTicksNS() < 1_000_000 {
		sdl.DelayNS(1_000_000)
	}
	h.present_pace = {enabled = true, last_ns = sdl.GetTicksNS()}
	hold := present_pace_hold_ns(&h)
	testing.expectf(t, hold > PRESENT_PACE_SLACK_NS && hold <= PACE_TEST_INTERVAL_NS, "hold %d ns", hold)

	// The wait is cut to the hold only while a drawn frame is pending.
	testing.expect_value(t, present_pace_wait_ms(&h, 1000), 1000)
	h.present_pace.pending = true
	wait := present_pace_wait_ms(&h, 1000)
	testing.expectf(t, wait >= 1 && wait <= 17, "wait %d ms", wait)
	testing.expect_value(t, present_pace_wait_ms(&h, 0), 0)
}

@(test)
test_present_pace_presents_near_or_after_the_interval :: proc(t: ^testing.T) {
	h: Host
	now := sdl.GetTicksNS()
	if now < 2 * PACE_TEST_INTERVAL_NS {
		sdl.DelayNS(2 * PACE_TEST_INTERVAL_NS)
		now = sdl.GetTicksNS()
	}
	h.present_pace = {enabled = true, last_ns = now - PACE_TEST_INTERVAL_NS}
	testing.expect_value(t, present_pace_hold_ns(&h), u64(0))
	// Within the slack of the interval: present rather than hold.
	h.present_pace.last_ns = now - (PACE_TEST_INTERVAL_NS - PRESENT_PACE_SLACK_NS / 2)
	testing.expect_value(t, present_pace_hold_ns(&h), u64(0))
	h.present_pace.pending = true
	testing.expect_value(t, present_pace_wait_ms(&h, 1000), 1000)
}
