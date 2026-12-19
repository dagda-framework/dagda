#+build windows
package main

import win32 "core:sys/windows"

// Native message boxes for the uninstaller (user32 only, no SDL).

@(private = "file")
MB_OK :: 0x0
@(private = "file")
MB_YESNO :: 0x4
@(private = "file")
MB_ICONERROR :: 0x10
@(private = "file")
MB_ICONQUESTION :: 0x20
@(private = "file")
MB_ICONINFORMATION :: 0x40
@(private = "file")
MB_DEFBUTTON2 :: 0x100
@(private = "file")
MB_SETFOREGROUND :: 0x10000
@(private = "file")
IDYES :: 6

confirm :: proc(title, text: string) -> bool {
	t := win32.utf8_to_wstring(title, context.temp_allocator)
	m := win32.utf8_to_wstring(text, context.temp_allocator)
	return win32.MessageBoxW(nil, m, t, MB_YESNO | MB_ICONQUESTION | MB_DEFBUTTON2 | MB_SETFOREGROUND) == IDYES
}

inform :: proc(title, text: string, is_error := false) {
	t := win32.utf8_to_wstring(title, context.temp_allocator)
	m := win32.utf8_to_wstring(text, context.temp_allocator)
	icon := is_error ? MB_ICONERROR : MB_ICONINFORMATION
	_ = win32.MessageBoxW(nil, m, t, u32(MB_OK | icon | MB_SETFOREGROUND))
}
