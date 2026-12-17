package sdlhost

import "core:c"
import "core:fmt"
import "core:os"
import "core:strings"
import sdl "vendor:sdl3"

// Host-thread query. Returned tags and list use the temporary allocator.
preferred_languages :: proc(override := "") -> []string {
	prefs := override
	if prefs == "" { prefs = os.get_env("DAGDA_LOCALE", context.temp_allocator) }
	if prefs != "" { return strings.split(prefs, ":", context.temp_allocator) }

	list := make([dynamic]string, context.temp_allocator)
	when ODIN_OS == .Linux {
		// SDL's Unix backend reads LANG and LANGUAGE but omits the LC overrides.
		for name in ([?]string{"LC_ALL", "LC_MESSAGES"}) {
			tag := os.get_env(name, context.temp_allocator)
			if tag == "" { continue }
			tag, _, _ = strings.partition(tag, ".")
			tag, _, _ = strings.partition(tag, "@")
			tag, _ = strings.replace_all(tag, "_", "-", context.temp_allocator)
			append(&list, tag)
			break
		}
	}
	count: c.int
	locales := sdl.GetPreferredLocales(&count)
	if locales != nil {
		defer sdl.free(locales)
		for entry in locales[:count] {
			tag := string(entry.language)
			if entry.country != nil {
				tag = fmt.tprintf("%s-%s", tag, entry.country)
			} else {
				tag = strings.clone(tag, context.temp_allocator)
			}
			append(&list, tag)
		}
	}
	return list[:]
}

@(private = "package")
read_system_locale :: proc(h: ^Host) {
	tags := preferred_languages()
	s := &h.appearance
	s.system_locale_len = 0
	for tag in tags {
		if len(tag) == 0 || len(tag) > len(s.system_locale_buf) { continue }
		// Keep the platform's first choice when no catalogue matches.
		supported := h.app.supports_locale == nil || h.app.supports_locale(h.app.user_data, tag)
		if supported || s.system_locale_len == 0 {
			s.system_locale_len = copy(s.system_locale_buf[:], tag)
		}
		if supported { break }
	}
}

@(private = "package")
prepare_locale_override :: proc(h: ^Host, tag: string, mask: ^Appearance_Override_Set,
                                buf: []u8, length: ^int) -> string {
	if len(tag) > APPEARANCE_LOCALE_MAX_BYTES { return "Invalid_Preference" }
	for ch in transmute([]u8)tag {
		if ch < 0x20 || ch == 0x7f { return "Invalid_Preference" }
	}
	if tag == "" {
		mask^ -= {.Locale}
	} else {
		if h.app.supports_locale != nil && !h.app.supports_locale(h.app.user_data, tag) {
			return "Unsupported_Locale"
		}
		mask^ += {.Locale}
	}
	length^ = copy(buf, tag)
	return ""
}

// Call from an action handler. Its regular rebuild displays the change.
set_locale :: proc(tag: string) -> bool {
	h := dispatch_host != nil ? dispatch_host : callback_host
	if h == nil || !h.appearance.initialized { return false }
	s := &h.appearance
	if prepare_locale_override(h, tag, &s.override_mask, s.override_locale_buf[:], &s.override_locale_len) != "" { return false }
	_ = appearance_refresh(h)
	return true
}
