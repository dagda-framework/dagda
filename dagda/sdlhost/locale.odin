package sdlhost

import "core:os"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/driver"

// Returns temporary strings in preference order. Apps can pass an override
// or set DAGDA_LOCALE (colon-separated language tags) for headless captures.
preferred_languages :: proc(override := "") -> []string {
	prefs := override
	if prefs == "" { prefs = os.get_env("DAGDA_LOCALE", context.temp_allocator) }
	if prefs != "" { return strings.split(prefs, ":", context.temp_allocator) }
	return platform_languages()
}

@(private = "package")
locale_set_op :: proc(ctx: rawptr, frame: dagda.Frame, req: driver.Request) -> (string, bool) {
	h := (^Host)(ctx)
	if h == nil || h.app.on_locale == nil { return driver.reply_error("Locale_Unavailable"), false }
	tag, ok := req.obj["locale"].(string)
	if !ok || tag == "" { return driver.reply_error("Malformed_Request"), false }
	if !h.app.on_locale(h.app.user_data, tag) { return driver.reply_error("Unsupported_Locale"), false }
	return strings.clone(`{"ok":true}`), true
}
