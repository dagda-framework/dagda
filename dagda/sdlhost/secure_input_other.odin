#+build !darwin
package sdlhost

import sdl "vendor:sdl3"

// Non-macOS stub for Secure_Input_State (#347). Tracks the logical secure
// input state without platform-specific Carbon calls.

@(private = "package")
Secure_Input_State :: struct {
	active:    bool,
	os_active: bool,
}

@(private = "package")
secure_input_set :: proc(s: ^Secure_Input_State, want_active: bool, window: ^sdl.Window) {
	_ = window
	s.active = want_active
}

@(private = "package")
secure_input_release :: proc(s: ^Secure_Input_State) {
	s.active = false
	s.os_active = false
}
