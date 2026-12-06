#+build !darwin
#+build !linux
#+build !windows
package sdlhost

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

@(private = "package")
a11y_poll :: proc(h: ^Host) {
	_ = h
}

@(private = "package")
a11y_sync :: proc(h: ^Host) {
	_ = h
}
