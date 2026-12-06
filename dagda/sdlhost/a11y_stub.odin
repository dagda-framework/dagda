#+build !darwin
#+build !linux
package sdlhost

// Platform accessibility adapter seam for non-Linux targets.
// macOS NSAccessibility and Windows UI Automation adapters are not yet
// implemented; non-Linux platforms compile no-ops and retain existing behavior.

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

@(private = "package")
a11y_poll :: proc(h: ^Host) {
	_ = h
}

@(private = "package")
a11y_sync :: proc(h: ^Host) {
	_ = h
}
