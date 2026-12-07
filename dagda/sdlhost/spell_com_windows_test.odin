#+build windows
package sdlhost

import win32 "core:sys/windows"

// spell_com_balanced reports whether this thread holds no COM reference: the
// provider's open and destroy took and returned exactly one. A fresh
// CoInitializeEx then returns S_OK (not S_FALSE); it is undone at once.
spell_com_balanced :: proc() -> bool {
	hr := win32.CoInitializeEx(nil, .APARTMENTTHREADED)
	if hr >= 0 {
		win32.CoUninitialize()
	}
	return hr == 0
}
