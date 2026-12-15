#+build darwin
package sdlhost

import sdl "vendor:sdl3"

// macOS Secure Event Input (#347): turns on Carbon's EnableSecureEventInput
// while a masked field has keyboard focus in the active Cocoa window, so
// macOS blocks other processes from snooping keystrokes and restricts
// third-party input methods. Calls are reference-counted per process by the
// WindowServer, so os_active tracks our exact reference and guarantees a
// balanced DisableSecureEventInput on blur, window focus loss, or teardown.

foreign import carbon_secure_input "system:Carbon.framework"

@(private = "package", default_calling_convention = "c")
foreign carbon_secure_input {
	EnableSecureEventInput    :: proc() -> i32 ---
	DisableSecureEventInput   :: proc() -> i32 ---
	IsSecureEventInputEnabled :: proc() -> bool ---
}

@(private = "package")
Secure_Input_State :: struct {
	active:    bool, // logical state: masked field has focus in an active window
	os_active: bool, // true iff we called EnableSecureEventInput and owe DisableSecureEventInput
}

@(private = "package")
secure_input_os_enable :: proc() -> bool {
	return EnableSecureEventInput() == 0
}

@(private = "package")
secure_input_os_disable :: proc() {
	_ = DisableSecureEventInput()
}

@(private = "package")
secure_input_os_is_enabled :: proc() -> bool {
	return IsSecureEventInputEnabled()
}

@(private = "package")
secure_input_set :: proc(s: ^Secure_Input_State, want_active: bool, window: ^sdl.Window) {
	s.active = want_active
	drv := sdl.GetCurrentVideoDriver()
	is_cocoa := drv != nil && string(drv) == "cocoa"
	os_want := want_active && window != nil && is_cocoa
	if os_want && !s.os_active {
		if secure_input_os_enable() {
			s.os_active = true
		}
	} else if !os_want && s.os_active {
		secure_input_os_disable()
		s.os_active = false
	}
}

@(private = "package")
secure_input_release :: proc(s: ^Secure_Input_State) {
	s.active = false
	if s.os_active {
		secure_input_os_disable()
		s.os_active = false
	}
}
