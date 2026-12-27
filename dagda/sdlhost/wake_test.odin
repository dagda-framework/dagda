#+test
package sdlhost

import "core:sync"
import "core:testing"
import sdl "vendor:sdl3"

// A wake still queued when SDL_Quit drops the queue must not stop the next
// run in the same process from waking its loop (the driver waker's wakes
// were all swallowed, so every request waited the whole idle wait).
@(test)
test_host_wake_survives_a_wake_dropped_by_sdl_quit :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)

	testing.expect(t, sdl.Init({.EVENTS}))
	host_wake_init()
	host_wake() // queued, then dropped by SDL_Quit below
	testing.expect(t, sync.atomic_load(&host_wake_queued))
	sdl.Quit()

	testing.expect(t, sdl.Init({.EVENTS}))
	defer sdl.Quit()
	host_wake_init()
	host_wake()
	ev: sdl.Event
	found := false
	for sdl.PollEvent(&ev) {
		if host_is_wake_event(&ev) {
			found = true
		}
	}
	testing.expect(t, found, "host_wake after re-init must queue a wake event")
	testing.expect(t, !sync.atomic_load(&host_wake_queued))
}
