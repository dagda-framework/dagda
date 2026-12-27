#+build !darwin
#+build !linux
#+build !windows
package sdlhost

import sdl "vendor:sdl3"

// Platform accessibility adapter seam for targets without a native adapter.
// Linux uses a11y_linux.odin (AT-SPI2) and Windows uses a11y_windows.odin (UIA).

A11y_State :: struct {
	active:         bool,
	rebuild_failed: bool,
}

@(private = "package")
a11y_init :: proc(h: ^Host) {
	_ = h
}

@(private = "package")
a11y_destroy :: proc(h: ^Host) {
	_ = h
}

// a11y_needs_fast_poll reports whether the host must wake every 16 ms for
// the adapter. This adapter has no requests to poll.
@(private = "package")
a11y_needs_fast_poll :: proc(h: ^Host) -> bool {
	_ = h
	return false
}

// a11y_is_wake_event: only the macOS adapter posts wake events.
@(private = "package")
a11y_is_wake_event :: proc(h: ^Host, ev: ^sdl.Event) -> bool {
	_, _ = h, ev
	return false
}

@(private = "package")
a11y_poll :: proc(h: ^Host) {
	_ = h
}

@(private = "package")
a11y_sync :: proc(h: ^Host) {
	_ = h
}

// a11y_wait_fd: only the Linux adapter has a socket for the loop to wait on.
@(private = "package")
a11y_wait_fd :: proc(h: ^Host) -> (fd: i32, ok: bool) {
	_ = h
	return -1, false
}
