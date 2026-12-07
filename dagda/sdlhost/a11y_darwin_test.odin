#+test
#+build darwin
package sdlhost

import "core:testing"

@(test)
test_a11y_inactive_without_cocoa :: proc(t: ^testing.T) {
	// Under the dummy driver the host has no Cocoa window: init is a no-op
	// and every hook is safe to call.
	h: Host
	a11y_init(&h)
	testing.expect(t, !h.a11y.active)
	a11y_sync(&h)
	a11y_poll(&h)
	a11y_destroy(&h)
	testing.expect(t, !h.a11y.active && !h.a11y.rebuild_failed)
}
