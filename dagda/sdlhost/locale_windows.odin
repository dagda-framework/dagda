package sdlhost

import win32 "core:sys/windows"

foreign import locale_kernel "system:kernel32.lib"
foreign locale_kernel {
	GetUserPreferredUILanguages :: proc "system" (flags: u32, count: ^u32, languages: [^]u16, size: ^u32) -> win32.BOOL ---
}

platform_languages :: proc() -> []string {
	MUI_LANGUAGE_NAME :: 8
	count, size: u32
	if !GetUserPreferredUILanguages(MUI_LANGUAGE_NAME, &count, nil, &size) || size == 0 { return nil }
	buf := make([]u16, size, context.temp_allocator)
	if !GetUserPreferredUILanguages(MUI_LANGUAGE_NAME, &count, raw_data(buf), &size) { return nil }
	list := make([dynamic]string, context.temp_allocator)
	start := 0
	for c, i in buf {
		if c != 0 { continue }
		if start == i { break }
		if tag, err := win32.utf16_to_utf8(buf[start:i], context.temp_allocator); err == nil {
			append(&list, tag)
		}
		start = i+1
	}
	return list[:]
}
