#+test
package sdlhost

import "core:testing"

// Every window polls the OS appearance on the same whole-second boundaries,
// so a multi-window app's polls share one loop pass.
@(test)
test_appearance_polls_share_one_second_boundaries :: proc(t: ^testing.T) {
	a := new(Host)
	b := new(Host)
	defer free(a)
	defer free(b)
	a.appearance.last_poll_ms = 1234
	b.appearance.last_poll_ms = 1999
	testing.expect_value(t, appearance_next_poll_ms(a), u64(2000))
	testing.expect_value(t, appearance_next_poll_ms(b), u64(2000))
	b.appearance.last_poll_ms = 2000
	testing.expect_value(t, appearance_next_poll_ms(b), u64(3000))
	a.appearance.last_poll_ms = 0
	testing.expect_value(t, appearance_next_poll_ms(a), APPEARANCE_POLL_INTERVAL_MS)
}
