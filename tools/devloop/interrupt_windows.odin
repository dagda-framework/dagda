#+build windows
package devloop

import "core:sync"
import win "core:sys/windows"

@(private = "file")
interrupted: bool

@(private = "file")
on_console_ctrl :: proc "system" (ctrl_type: win.DWORD) -> win.BOOL {
	switch ctrl_type {
	case win.CTRL_C_EVENT, win.CTRL_BREAK_EVENT, win.CTRL_CLOSE_EVENT:
		sync.atomic_store_explicit(&interrupted, true, .Release)
		return true
	}
	return false
}

// Ctrl+C ends `dagda dev` after the app has closed: the app shares the
// console, gets the same Ctrl+C and saves its state.
@(private)
interrupt_install :: proc() {
	_ = win.SetConsoleCtrlHandler(on_console_ctrl, true)
}

@(private)
interrupt_seen :: proc() -> bool {
	return sync.atomic_load_explicit(&interrupted, .Acquire)
}
