#+build windows
package main

import win "core:sys/windows"

@(private = "file")
on_console_ctrl :: proc "system" (ctrl_type: win.DWORD) -> win.BOOL {
	switch ctrl_type {
	case win.CTRL_C_EVENT, win.CTRL_BREAK_EVENT, win.CTRL_CLOSE_EVENT:
		mark_cancelled()
		return true
	}
	return false
}

install_signals :: proc() {
	_ = win.SetConsoleCtrlHandler(on_console_ctrl, true)
}
