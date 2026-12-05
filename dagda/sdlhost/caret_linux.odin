package sdlhost

import "core:dynlib"

// GSettings is optional. Look up the schema before constructing a settings
// object: g_settings_new aborts on desktops without the GNOME schemas.
platform_caret_period :: proc() -> (u64, u64) {
	lib, ok := dynlib.load_library("libgio-2.0.so.0")
	if !ok { return 530, 530 }
	defer dynlib.unload_library(lib)
	source := cast(proc "c" () -> rawptr)dynlib.symbol_address(lib, "g_settings_schema_source_get_default")
	lookup := cast(proc "c" (rawptr, cstring, i32) -> rawptr)dynlib.symbol_address(lib, "g_settings_schema_source_lookup")
	create := cast(proc "c" (rawptr, rawptr, cstring) -> rawptr)dynlib.symbol_address(lib, "g_settings_new_full")
	has := cast(proc "c" (rawptr, cstring) -> i32)dynlib.symbol_address(lib, "g_settings_schema_has_key")
	get_bool := cast(proc "c" (rawptr, cstring) -> i32)dynlib.symbol_address(lib, "g_settings_get_boolean")
	get_int := cast(proc "c" (rawptr, cstring) -> i32)dynlib.symbol_address(lib, "g_settings_get_int")
	release_schema := cast(proc "c" (rawptr))dynlib.symbol_address(lib, "g_settings_schema_unref")
	release := cast(proc "c" (rawptr))dynlib.symbol_address(lib, "g_object_unref")
	if source == nil || lookup == nil || create == nil || has == nil || get_bool == nil ||
	   get_int == nil || release_schema == nil || release == nil { return 530, 530 }
	src := source()
	if src == nil { return 530, 530 }
	schema := lookup(src, "org.gnome.desktop.interface", 1)
	if schema == nil { return 530, 530 }
	defer release_schema(schema)
	if has(schema, "cursor-blink") == 0 || has(schema, "cursor-blink-time") == 0 { return 530, 530 }
	settings := create(schema, nil, nil)
	if settings == nil { return 530, 530 }
	defer release(settings)
	if get_bool(settings, "cursor-blink") == 0 { return 0, 0 }
	cycle := get_int(settings, "cursor-blink-time")
	if cycle < 2 { return 530, 530 }
	return u64(cycle/2), u64(cycle-cycle/2)
}
