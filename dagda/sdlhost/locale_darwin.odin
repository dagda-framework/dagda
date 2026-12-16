package sdlhost

import "core:strings"
import cf "core:sys/darwin/CoreFoundation"

platform_languages :: proc() -> []string {
	array := cf.LocaleCopyPreferredLanguages()
	if array == nil { return nil }
	defer cf.Release(cf.TypeRef(array))
	list := make([dynamic]string, context.temp_allocator)
	for i in 0..<cf.ArrayGetCount(array) {
		value := cf.StringRef(cf.ArrayGetValueAtIndex(array, i))
		buf: [256]u8
		s := cstring(&buf[0])
		if cf.StringGetCString(value, s, len(buf), cf.StringEncoding(0x08000100)) {
			append(&list, strings.clone(string(s), context.temp_allocator))
		}
	}
	return list[:]
}
