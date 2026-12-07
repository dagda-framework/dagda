#+build windows
package main

import win32 "core:sys/windows"

// com_balanced: this thread holds no COM reference, so the provider's open
// and destroy took and returned exactly one. A fresh CoInitializeEx then
// returns S_OK (not S_FALSE); it is undone at once.
com_balanced :: proc() -> bool {
	hr := win32.CoInitializeEx(nil, .APARTMENTTHREADED)
	if hr >= 0 {
		win32.CoUninitialize()
	}
	return hr == 0
}

// pump_messages dispatches this thread's pending window messages, which is
// how COM delivers the spell checker's asynchronous updates to an STA.
pump_messages :: proc() {
	msg: win32.MSG
	for win32.PeekMessageW(&msg, nil, 0, 0, win32.PM_REMOVE) {
		win32.TranslateMessage(&msg)
		win32.DispatchMessageW(&msg)
	}
}
