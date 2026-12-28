#+test
#+build !windows
package driver

import "core:sync"
import "core:testing"
import "core:time"

@(private = "file")
waker_test_wakes: int

@(private = "file")
waker_test_wake :: proc "contextless" () {
	sync.atomic_add(&waker_test_wakes, 1)
}

// If the waker thread's poll() fails, the thread wakes the loop once and
// waker_arm reports false from then on, so the host falls back to polling
// the driver sockets every 16 ms instead of sleeping its whole idle wait.
@(test)
test_waker_reports_a_failed_thread_so_the_host_polls :: proc(t: ^testing.T) {
	sync.atomic_store(&waker_test_wakes, 0)
	sync.atomic_store(&waker_test_fail_poll, false)
	defer sync.atomic_store(&waker_test_fail_poll, false)

	srv: Server // inactive: the waker waits on its control pipe alone
	w: Waker
	testing.expect(t, waker_start(&w, waker_test_wake))
	defer waker_stop(&w)
	testing.expect(t, waker_arm(&w, &srv), "a live waker arms")

	sync.atomic_store(&waker_test_fail_poll, true)
	// An arm with a changed set writes the control pipe, so the thread's
	// poll() returns and sees the forced failure. Disarming changes the set.
	sync.mutex_lock(&w.mutex)
	w.armed = false
	sync.mutex_unlock(&w.mutex)
	_ = waker_arm(&w, &srv)

	deadline := time.tick_now()
	for !sync.atomic_load(&w.failed) && time.tick_since(deadline) < 5 * time.Second {
		time.sleep(time.Millisecond)
	}
	testing.expect(t, sync.atomic_load(&w.failed), "the thread records its failure")
	testing.expect(t, sync.atomic_load(&waker_test_wakes) >= 1, "the failing thread wakes the loop")
	testing.expect(t, !waker_arm(&w, &srv), "a failed waker must make the host poll")
}
