package sdlhost

import "core:c"
import "core:sync"
import sdl "vendor:sdl3"

// The host wake event ends an idle SDL_WaitEventTimeout so that work
// queued outside an SDL event runs at once instead of at the next poll
// (#487): a quit signal, or a native menu item that AppKit calls inside
// the event pump. The event carries nothing; the loop's polls after the
// wait do the work. One event is in the queue at a time.

@(private = "package")
host_wake_type: u32

@(private = "package")
host_wake_queued: bool

// host_wake_init registers the event type. Host thread, after SDL_Init.
// The queue SDL_Init made is empty, so it also clears host_wake_queued: a
// wake still queued when an earlier run's SDL_Quit dropped the queue would
// otherwise leave it set, and every host_wake in a later run in the same
// process would do nothing.
@(private = "package")
host_wake_init :: proc() {
	if sync.atomic_load_explicit(&host_wake_type, .Acquire) == 0 {
		sync.atomic_store_explicit(&host_wake_type, u32(sdl.RegisterEvents(1)), .Release)
	}
	sync.atomic_store(&host_wake_queued, false)
}

// host_wake is safe from any thread, but not from a signal handler.
@(private = "package")
host_wake :: proc "contextless" () {
	t := sync.atomic_load_explicit(&host_wake_type, .Acquire)
	if t == 0 {
		return
	}
	if _, swapped := sync.atomic_compare_exchange_strong(&host_wake_queued, false, true); !swapped {
		return
	}
	ev: sdl.Event
	ev.type = sdl.EventType(t)
	if !sdl.PushEvent(&ev) {
		sync.atomic_store(&host_wake_queued, false)
	}
}

// host_is_wake_event reports whether ev is the wake event and, if so,
// lets the next host_wake queue another.
@(private = "package")
host_is_wake_event :: proc(ev: ^sdl.Event) -> bool {
	t := sync.atomic_load_explicit(&host_wake_type, .Acquire)
	if t == 0 || u32(ev.type) != t {
		return false
	}
	sync.atomic_store(&host_wake_queued, false)
	return true
}

// HOST_IDLE_WAIT_MS is the longest idle wait. Everything that arrives
// outside SDL's queue wakes the loop itself (host_wake, the a11y, tray,
// rebuild, URL and file dialog wakes) and timers shorten the wait to their
// deadline, so this only bounds how late a missed wake could run.
@(private = "package")
HOST_IDLE_WAIT_MS :: c.int(1000)

// Notification results are polled from the platform, not woken.
@(private = "package")
HOST_NOTIFY_WAIT_MS :: c.int(100)
