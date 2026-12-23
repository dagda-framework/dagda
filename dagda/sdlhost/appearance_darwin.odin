#+build darwin
package sdlhost

import "base:intrinsics"
import "core:c"
import "core:os"
import "core:strings"
import cf "core:sys/darwin/CoreFoundation"
import NS "core:sys/darwin/Foundation"
import objc "core:sys/darwin/ObjectiveC"
import "dagda:dagda"

// macOS platform system appearance and Core Text system UI font resolution.
//
// Appearance:
//   - Light/Dark: SDL3 GetSystemTheme()
//   - Reduced motion / High contrast: com.apple.universalaccess
//   - Accent colour: NSGlobalDomain AppleAccentColor
//   - Text size: NSGlobalDomain UICTContentSizeCategoryName /
//     ApplePreferredContentSizeCategoryName (when set; macOS does not expose a
//     single global desktop text-scaling-factor float like GNOME/Windows).
//
// Fonts:
//   - Primary UI face: CTFontCreateUIFontForLanguage(kCTFontUIFontSystem, 0, nil)
//     -> kCTFontURLAttribute file path + CTFontCopyPostScriptName for TTC face matching.
//   - Fallback chain: CTFontCopyDefaultCascadeListForLanguages(ui_font, nil)
//     -> each descriptor's URL + PostScript name.
//   - Fixed system paths are used only as a last resort if Core Text yields nothing.

@(private = "file")
K_CT_FONT_UI_FONT_SYSTEM :: u32(2)

@(private = "file")
K_CF_STRING_ENCODING_UTF8 :: u32(0x08000100)

foreign import coretext_app "system:CoreText.framework"
foreign coretext_app {
	kCTFontURLAttribute:  rawptr
	kCTFontNameAttribute: rawptr

	CTFontCreateUIFontForLanguage :: proc "c" (uiType: u32, size: f64, language: rawptr) -> rawptr ---
	CTFontCopyAttribute :: proc "c" (font: rawptr, attribute: rawptr) -> rawptr ---
	CTFontCopyPostScriptName :: proc "c" (font: rawptr) -> rawptr ---
	CTFontCopyDefaultCascadeListForLanguages :: proc "c" (font: rawptr, languagePrefList: rawptr) -> rawptr ---
	CTFontDescriptorCopyAttribute :: proc "c" (descriptor: rawptr, attribute: rawptr) -> rawptr ---
	CTFontCreateWithFontDescriptor :: proc "c" (descriptor: rawptr, size: f64, transform: rawptr) -> rawptr ---
}

@(private = "file")
cf_string_to_buf :: proc(cf_str: rawptr, buf: []u8) -> (string, bool) {
	if cf_str == nil || len(buf) == 0 { return "", false }
	if cf.GetTypeID(cf.TypeRef(cf_str)) != cf.StringGetTypeID() { return "", false }
	if !cf.StringGetCString(cf.StringRef(cf_str), cstring(raw_data(buf)), cf.Index(len(buf)), cf.StringEncoding(K_CF_STRING_ENCODING_UTF8)) {
		return "", false
	}
	n := 0
	for n < len(buf) && buf[n] != 0 { n += 1 }
	return string(buf[:n]), n > 0
}

@(private = "file")
cf_url_to_path_buf :: proc(cf_url: rawptr, buf: []u8) -> (string, bool) {
	if cf_url == nil || len(buf) == 0 { return "", false }
	if cf.GetTypeID(cf.TypeRef(cf_url)) != cf.URLGetTypeID() { return "", false }
	if !cf.URLGetFileSystemRepresentation(cf.URLRef(cf_url), true, raw_data(buf), cf.Index(len(buf))) {
		return "", false
	}
	n := 0
	for n < len(buf) && buf[n] != 0 { n += 1 }
	return string(buf[:n]), n > 0
}

@(private = "file")
cf_pref_bool :: proc(domain: cstring, key: cstring) -> (val: bool, ok: bool) {
	k := cf.StringCreateWithCString(nil, key, cf.StringEncoding(K_CF_STRING_ENCODING_UTF8))
	if k == nil { return false, false }
	defer cf.Release(k)
	d := cf.StringCreateWithCString(nil, domain, cf.StringEncoding(K_CF_STRING_ENCODING_UTF8))
	if d == nil { return false, false }
	defer cf.Release(d)
	valid: cf.Boolean
	res := cf.PreferencesGetAppBooleanValue(k, d, &valid)
	if !valid { return false, false }
	return bool(res), true
}

@(private = "file")
cf_pref_int :: proc(domain: cstring, key: cstring) -> (val: int, ok: bool) {
	k := cf.StringCreateWithCString(nil, key, cf.StringEncoding(K_CF_STRING_ENCODING_UTF8))
	if k == nil { return 0, false }
	defer cf.Release(k)
	d := cf.StringCreateWithCString(nil, domain, cf.StringEncoding(K_CF_STRING_ENCODING_UTF8))
	if d == nil { return 0, false }
	defer cf.Release(d)
	valid: cf.Boolean
	res := cf.PreferencesGetAppIntegerValue(k, d, &valid)
	if !valid { return 0, false }
	return int(res), true
}

@(private = "file")
cf_pref_string :: proc(domain: cstring, key: cstring, buf: []u8) -> (string, bool) {
	k := cf.StringCreateWithCString(nil, key, cf.StringEncoding(K_CF_STRING_ENCODING_UTF8))
	if k == nil { return "", false }
	defer cf.Release(k)
	d := cf.StringCreateWithCString(nil, domain, cf.StringEncoding(K_CF_STRING_ENCODING_UTF8))
	if d == nil { return "", false }
	defer cf.Release(d)
	val := cf.PreferencesCopyAppValue(k, d)
	if val == nil { return "", false }
	defer cf.Release(cf.TypeRef(val))
	return cf_string_to_buf(rawptr(val), buf)
}

// Map Apple Dynamic Type content size categories (when explicitly set in
// NSGlobalDomain) to a text scale multiplier relative to the default Large (L).
@(private = "file")
darwin_content_size_scale :: proc(cat: string) -> (scale: f32, ok: bool) {
	switch cat {
	case "UICTContentSizeCategoryXS":                return 0.82, true
	case "UICTContentSizeCategoryS":                 return 0.88, true
	case "UICTContentSizeCategoryM":                 return 0.94, true
	case "UICTContentSizeCategoryL":                 return 1.00, true
	case "UICTContentSizeCategoryXL":                return 1.12, true
	case "UICTContentSizeCategoryXXL":               return 1.24, true
	case "UICTContentSizeCategoryXXXL":              return 1.35, true
	case "UICTContentSizeCategoryAccessibilityM":    return 1.65, true
	case "UICTContentSizeCategoryAccessibilityL":    return 1.94, true
	case "UICTContentSizeCategoryAccessibilityXL":   return 2.35, true
	case "UICTContentSizeCategoryAccessibilityXXL":  return 2.76, true
	case "UICTContentSizeCategoryAccessibilityXXXL": return 3.12, true
	}
	return 1.0, false
}

@(private = "package")
platform_always_show_access_keys :: proc() -> bool {
	return false
}

@(private = "package")
platform_query_appearance :: proc() -> dagda.System_Appearance {
	out := dagda.System_Appearance{
		color_scheme    = appearance_sdl_color_scheme(),
		text_scale      = 1.0,
		contrast        = .Normal,
		scrollbar_style = .Overlay,
	}
	sb_buf: [64]u8
	if sb, ok := cf_pref_string("NSGlobalDomain", "AppleShowScrollBars", sb_buf[:]); ok {
		if sb == "Always" {
			out.scrollbar_style = .Always
		}
	}
	if rm, ok := cf_pref_bool("com.apple.universalaccess", "reduceMotion"); ok && rm {
		out.reduced_motion = true
	}
	if rt, ok := cf_pref_bool("com.apple.universalaccess", "reduceTransparency"); ok && rt {
		out.reduce_transparency = true
	} else {
		NS.scoped_autoreleasepool()
		if ws_cls := (^NS.Object)(objc.objc_lookUpClass("NSWorkspace")); ws_cls != nil {
			if ws := intrinsics.objc_send(^NS.Object, ws_cls, "sharedWorkspace"); ws != nil {
				if bool(intrinsics.objc_send(NS.BOOL, ws, "accessibilityDisplayShouldReduceTransparency")) {
					out.reduce_transparency = true
				}
			}
		}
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
	cat_buf: [128]u8
	if cat, ok := cf_pref_string("NSGlobalDomain", "UICTContentSizeCategoryName", cat_buf[:]); ok {
		if sc, sc_ok := darwin_content_size_scale(cat); sc_ok {
			out.text_scale = sc
		}
	} else if cat2, ok2 := cf_pref_string("NSGlobalDomain", "ApplePreferredContentSizeCategoryName", cat_buf[:]); ok2 {
		if sc, sc_ok := darwin_content_size_scale(cat2); sc_ok {
			out.text_scale = sc
		}
	}
	return dagda.appearance_normalize(out)
}

@(private = "file")
darwin_ct_font_to_ref :: proc(ct_font: rawptr, path_buf: []u8, ps_buf: []u8) -> (path: string, ps: string, ok: bool) {
	if ct_font == nil { return "", "", false }
	url := CTFontCopyAttribute(ct_font, kCTFontURLAttribute)
	if url == nil { return "", "", false }
	defer cf.Release(cf.TypeRef(url))
	p, p_ok := cf_url_to_path_buf(url, path_buf)
	if !p_ok || !os.exists(p) { return "", "", false }
	ps_name: string
	if cf_ps := CTFontCopyPostScriptName(ct_font); cf_ps != nil {
		defer cf.Release(cf.TypeRef(cf_ps))
		if s, s_ok := cf_string_to_buf(cf_ps, ps_buf); s_ok {
			ps_name = s
		}
	}
	return p, ps_name, true
}

@(private = "package")
platform_system_fonts :: proc(follow_desktop := false, include_fallbacks := true) -> (list: Platform_Font_List, ok: bool) {
	_ = follow_desktop // the platform UI font is the desktop font here
	path_buf: [1024]u8
	ps_buf: [256]u8

	// 1. Primary + cascade list from Core Text (language-aware OS selection).
	ui_font := CTFontCreateUIFontForLanguage(K_CT_FONT_UI_FONT_SYSTEM, 0.0, nil)
	if ui_font != nil {
		defer cf.Release(cf.TypeRef(ui_font))
		if p, ps, p_ok := darwin_ct_font_to_ref(ui_font, path_buf[:], ps_buf[:]); p_ok {
			// Use face_index = -1 with PostScript hint so TTC collections open the exact OS face.
			face_idx := len(ps) > 0 ? c.long(-1) : c.long(0)
			_ = platform_font_list_set_primary(&list, p, face_idx, ps)
		}
		cascade := include_fallbacks ? CTFontCopyDefaultCascadeListForLanguages(ui_font, nil) : nil
		if cascade != nil {
			defer cf.Release(cf.TypeRef(cascade))
			MAX_FALLBACKS :: 20
			arr := cf.ArrayRef(cascade)
			count := cf.ArrayGetCount(arr)
			for i := cf.Index(0); i < count && len(list.fallbacks) < MAX_FALLBACKS; i += 1 {
				desc := cf.ArrayGetValueAtIndex(arr, i)
				if desc == nil { continue }
				// Try direct descriptor URL first; if absent, realize the CTFont.
				fb_path: string
				fb_ps: string
				fb_ok := false
				if url := CTFontDescriptorCopyAttribute(desc, kCTFontURLAttribute); url != nil {
					defer cf.Release(cf.TypeRef(url))
					if p, p_ok := cf_url_to_path_buf(url, path_buf[:]); p_ok && os.exists(p) {
						fb_path = p
						fb_ok = true
					}
				}
				if fb_ok {
					if nm := CTFontDescriptorCopyAttribute(desc, kCTFontNameAttribute); nm != nil {
						defer cf.Release(cf.TypeRef(nm))
						if s, s_ok := cf_string_to_buf(nm, ps_buf[:]); s_ok {
							fb_ps = s
						}
					}
				} else if fb_font := CTFontCreateWithFontDescriptor(desc, 0.0, nil); fb_font != nil {
					defer cf.Release(cf.TypeRef(fb_font))
					fb_path, fb_ps, fb_ok = darwin_ct_font_to_ref(fb_font, path_buf[:], ps_buf[:])
				}
				if fb_ok {
					face_idx := len(fb_ps) > 0 ? c.long(-1) : c.long(0)
					_ = platform_font_list_add_fallback(&list, fb_path, face_idx, fb_ps)
				}
			}
		}
	}

	// 2. Last-resort fallback only if Core Text did not yield a primary font.
	if len(list.primary.path) == 0 {
		primaries := [?]string{
			"/System/Library/Fonts/SFNS.ttf",
			"/System/Library/Fonts/SFNSText.ttf",
			"/System/Library/Fonts/HelveticaNeue.ttc",
			"/System/Library/Fonts/Supplemental/Arial.ttf",
		}
		for p in primaries {
			if os.exists(p) {
				if platform_font_list_set_primary(&list, p, 0) {
					break
				}
			}
		}
	}
	if len(list.primary.path) == 0 {
		platform_font_list_destroy(&list)
		return {}, false
	}
	if include_fallbacks && len(list.fallbacks) == 0 {
		fallbacks := [?]string{
			"/System/Library/Fonts/GeezaPro.ttc",
			"/System/Library/Fonts/AppleSDGothicNeo.ttc",
			"/System/Library/Fonts/Hiragino Sans GB.ttc",
			"/System/Library/Fonts/PingFang.ttc",
			"/System/Library/Fonts/Supplemental/Arial Unicode.ttf",
		}
		for fb in fallbacks {
			if os.exists(fb) {
				_ = platform_font_list_add_fallback(&list, fb, 0)
			}
		}
	}
	return list, true
}
