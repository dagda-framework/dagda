#+build darwin
package sdlhost

import "core:os"
import "core:strings"
import cf "core:sys/darwin/CoreFoundation"
import "dagda:dagda"

// macOS platform system appearance and system UI font defaults.
//
// Queries SDL3 GetSystemTheme() plus CoreFoundation preferences
// (com.apple.universalaccess for reduceMotion / increaseContrast, and
// NSGlobalDomain AppleAccentColor) without extra framework links.

@(private = "file")
cf_pref_bool :: proc(domain: cstring, key: cstring) -> (val: bool, ok: bool) {
	k := cf.StringCreateWithCString(nil, key, cf.StringEncoding(0x08000100))
	if k == nil { return false, false }
	defer cf.Release(k)
	d := cf.StringCreateWithCString(nil, domain, cf.StringEncoding(0x08000100))
	if d == nil { return false, false }
	defer cf.Release(d)
	valid: cf.Boolean
	res := cf.PreferencesGetAppBooleanValue(k, d, &valid)
	if !valid { return false, false }
	return bool(res), true
}

@(private = "file")
cf_pref_int :: proc(domain: cstring, key: cstring) -> (val: int, ok: bool) {
	k := cf.StringCreateWithCString(nil, key, cf.StringEncoding(0x08000100))
	if k == nil { return 0, false }
	defer cf.Release(k)
	d := cf.StringCreateWithCString(nil, domain, cf.StringEncoding(0x08000100))
	if d == nil { return 0, false }
	defer cf.Release(d)
	valid: cf.Boolean
	res := cf.PreferencesGetAppIntegerValue(k, d, &valid)
	if !valid { return 0, false }
	return int(res), true
}

@(private = "package")
platform_query_appearance :: proc() -> dagda.System_Appearance {
	out := dagda.System_Appearance{
		color_scheme = appearance_sdl_color_scheme(),
		text_scale   = 1.0,
		contrast     = .Normal,
	}
	if rm, ok := cf_pref_bool("com.apple.universalaccess", "reduceMotion"); ok && rm {
		out.reduced_motion = true
	}
	if ic, ok := cf_pref_bool("com.apple.universalaccess", "increaseContrast"); ok && ic {
		out.contrast = .High
	}
	// macOS AppleAccentColor values in NSGlobalDomain:
	// -1 graphite, 0 red, 1 orange, 2 yellow, 3 green, 4 blue, 5 purple, 6 pink
	if ac, ok := cf_pref_int("NSGlobalDomain", "AppleAccentColor"); ok {
		switch ac {
		case -1: out.accent = {142, 142, 147, 255}; out.has_accent = true
		case 0:  out.accent = {255, 59, 48, 255};   out.has_accent = true
		case 1:  out.accent = {255, 149, 0, 255};   out.has_accent = true
		case 2:  out.accent = {255, 204, 0, 255};   out.has_accent = true
		case 3:  out.accent = {52, 199, 89, 255};   out.has_accent = true
		case 4:  out.accent = {0, 122, 255, 255};   out.has_accent = true
		case 5:  out.accent = {175, 82, 222, 255};  out.has_accent = true
		case 6:  out.accent = {255, 45, 85, 255};   out.has_accent = true
		}
	}
	return dagda.appearance_normalize(out)
}

@(private = "package")
platform_system_fonts :: proc() -> (list: Platform_Font_List, ok: bool) {
	primaries := [?]string{
		"/System/Library/Fonts/SFNS.ttf",
		"/System/Library/Fonts/SFNSText.ttf",
		"/System/Library/Fonts/HelveticaNeue.ttc",
		"/System/Library/Fonts/Supplemental/Arial.ttf",
	}
	for p in primaries {
		if os.exists(p) {
			if cloned, cerr := strings.clone(p); cerr == nil && len(cloned) == len(p) {
				list.primary = cloned
				break
			}
		}
	}
	if len(list.primary) == 0 {
		return {}, false
	}
	fallbacks := [?]string{
		"/System/Library/Fonts/GeezaPro.ttc",
		"/System/Library/Fonts/AppleSDGothicNeo.ttc",
		"/System/Library/Fonts/Hiragino Sans GB.ttc",
		"/System/Library/Fonts/PingFang.ttc",
		"/System/Library/Fonts/Supplemental/Arial Unicode.ttf",
	}
	for fb in fallbacks {
		if fb != list.primary && os.exists(fb) {
			if cloned, cerr := strings.clone(fb); cerr == nil && len(cloned) == len(fb) {
				append(&list.fallbacks, cloned)
			}
		}
	}
	return list, true
}
