#+build linux
package sdlhost

import "core:c"
import "core:dynlib"
import "core:math"
import "core:os"
import "core:strconv"
import "core:strings"
import "dagda:dagda"

// Linux platform system appearance and fontconfig UI font discovery.
//
// Uses SDL3 GetSystemTheme() plus dynamic library loading (libgio-2.0.so.0 for
// GSettings org.gnome.desktop.interface / org.gnome.desktop.a11y.interface, and
// libfontconfig.so.1 for the configured system UI font and fallback chain) so
// builds require zero extra -dev packages and degrade cleanly on minimal hosts.

@(private = "file")
linux_query_gsettings :: proc(out: ^dagda.System_Appearance) {
	lib, ok := dynlib.load_library("libgio-2.0.so.0")
	if !ok { return }
	defer dynlib.unload_library(lib)

	source := cast(proc "c" () -> rawptr)dynlib.symbol_address(lib, "g_settings_schema_source_get_default")
	lookup := cast(proc "c" (rawptr, cstring, i32) -> rawptr)dynlib.symbol_address(lib, "g_settings_schema_source_lookup")
	create := cast(proc "c" (rawptr, rawptr, cstring) -> rawptr)dynlib.symbol_address(lib, "g_settings_new_full")
	has := cast(proc "c" (rawptr, cstring) -> i32)dynlib.symbol_address(lib, "g_settings_schema_has_key")
	get_bool := cast(proc "c" (rawptr, cstring) -> i32)dynlib.symbol_address(lib, "g_settings_get_boolean")
	get_double := cast(proc "c" (rawptr, cstring) -> f64)dynlib.symbol_address(lib, "g_settings_get_double")
	get_string := cast(proc "c" (rawptr, cstring) -> cstring)dynlib.symbol_address(lib, "g_settings_get_string")
	release_schema := cast(proc "c" (rawptr))dynlib.symbol_address(lib, "g_settings_schema_unref")
	release := cast(proc "c" (rawptr))dynlib.symbol_address(lib, "g_object_unref")
	g_free := cast(proc "c" (rawptr))dynlib.symbol_address(lib, "g_free")
	if source == nil || lookup == nil || create == nil || has == nil || get_bool == nil ||
	   get_double == nil || get_string == nil || release_schema == nil || release == nil || g_free == nil {
		return
	}

	src := source()
	if src == nil { return }

	// 1. org.gnome.desktop.interface: color-scheme, text-scaling-factor, enable-animations, accent-color
	if schema := lookup(src, "org.gnome.desktop.interface", 1); schema != nil {
		defer release_schema(schema)
		if settings := create(schema, nil, nil); settings != nil {
			defer release(settings)
			if out.color_scheme == .Unspecified && has(schema, "color-scheme") != 0 {
				if cs := get_string(settings, "color-scheme"); cs != nil {
					s := string(cs)
					if s == "prefer-dark" {
						out.color_scheme = .Dark
					} else if s == "prefer-light" || s == "default" {
						out.color_scheme = .Light
					}
					g_free(rawptr(cs))
				}
			}
			if has(schema, "text-scaling-factor") != 0 {
				ts := get_double(settings, "text-scaling-factor")
				if ts > 0 && !math.is_nan(ts) && !math.is_inf(ts) {
					out.text_scale = f32(ts)
				}
			}
			if has(schema, "enable-animations") != 0 {
				if get_bool(settings, "enable-animations") == 0 {
					out.reduced_motion = true
				}
			}
			if !out.has_accent && has(schema, "accent-color") != 0 {
				if cs := get_string(settings, "accent-color"); cs != nil {
					s := string(cs)
					switch s {
					case "blue":   out.accent = {53, 132, 228, 255}; out.has_accent = true
					case "teal":   out.accent = {33, 144, 164, 255}; out.has_accent = true
					case "green":  out.accent = {58, 148, 74, 255};  out.has_accent = true
					case "yellow": out.accent = {200, 136, 0, 255};  out.has_accent = true
					case "orange": out.accent = {237, 91, 0, 255};   out.has_accent = true
					case "red":    out.accent = {230, 45, 66, 255};  out.has_accent = true
					case "pink":   out.accent = {213, 97, 153, 255}; out.has_accent = true
					case "purple": out.accent = {145, 65, 172, 255}; out.has_accent = true
					case "slate":  out.accent = {111, 131, 150, 255}; out.has_accent = true
					}
					g_free(rawptr(cs))
				}
			}
		}
	}

	// 2. org.gnome.desktop.a11y.interface: high-contrast
	if schema := lookup(src, "org.gnome.desktop.a11y.interface", 1); schema != nil {
		defer release_schema(schema)
		if has(schema, "high-contrast") != 0 {
			if settings := create(schema, nil, nil); settings != nil {
				defer release(settings)
				if get_bool(settings, "high-contrast") != 0 {
					out.contrast = .High
				}
			}
		}
	}
}

@(private = "package")
platform_always_show_access_keys :: proc() -> bool {
	return false
}

@(private = "package")
platform_query_appearance :: proc() -> dagda.System_Appearance {
	out := dagda.System_Appearance{
		color_scheme = appearance_sdl_color_scheme(),
		text_scale   = 1.0,
		contrast     = .Normal,
	}
	linux_query_gsettings(&out)
	if out.color_scheme != .Unspecified || out.has_accent {
		portal_desktop_palette(&out)
	}
	return dagda.appearance_normalize(out)
}

// platform_system_fonts resolves the user's configured Linux system UI
// sans-serif font and ordered fallback chain via libfontconfig.so.1.
@(private = "package")
linux_is_gnome_desktop_value :: proc(val: string) -> bool {
	if len(val) == 0 { return false }
	lower := strings.to_lower(val, context.temp_allocator)
	for tok in strings.split_iterator(&lower, ":") {
		t := strings.trim_space(tok)
		if t == "gnome" || strings.contains(t, "gnome") || t == "ubuntu" || t == "budgie" || t == "pantheon" || t == "pop" {
			return true
		}
	}
	return false
}

@(private = "file")
linux_is_gnome_desktop :: proc() -> bool {
	if v, ok := os.lookup_env("XDG_CURRENT_DESKTOP", context.allocator); ok {
		defer delete(v)
		if linux_is_gnome_desktop_value(v) { return true }
	}
	if v, ok := os.lookup_env("DESKTOP_SESSION", context.allocator); ok {
		defer delete(v)
		if linux_is_gnome_desktop_value(v) { return true }
	}
	return false
}

@(private = "file")
linux_is_pango_size_token :: proc(tok: string) -> bool {
	t := strings.trim_space(tok)
	if strings.has_suffix(t, "px") || strings.has_suffix(t, "pt") ||
	   strings.has_suffix(t, "PX") || strings.has_suffix(t, "PT") {
		t = t[:len(t) - 2]
	}
	if len(t) == 0 { return false }
	f, ok := strconv.parse_f32(t)
	return ok && f > 0
}

@(private = "file")
linux_pango_weight_fc :: proc(tok: string) -> (fc_weight: string, matched: bool) {
	l := strings.to_lower(tok, context.temp_allocator)
	switch l {
	case "thin":                                        return "thin", true
	case "ultralight", "ultra-light", "extralight", "extra-light": return "extralight", true
	case "light":                                       return "light", true
	case "semilight", "semi-light", "demilight", "book": return "book", true
	case "regular", "normal":                           return "", true
	case "medium":                                      return "medium", true
	case "semibold", "semi-bold", "demibold", "demi-bold": return "semibold", true
	case "bold":                                        return "bold", true
	case "ultrabold", "ultra-bold", "extrabold", "extra-bold": return "extrabold", true
	case "heavy", "black", "ultraheavy", "ultra-heavy": return "black", true
	}
	return "", false
}

@(private = "file")
linux_pango_slant_fc :: proc(tok: string) -> (fc_slant: string, matched: bool) {
	l := strings.to_lower(tok, context.temp_allocator)
	switch l {
	case "italic":  return "italic", true
	case "oblique": return "oblique", true
	case "roman":   return "", true
	}
	return "", false
}

@(private = "file")
linux_pango_extra_style :: proc(tok: string) -> bool {
	l := strings.to_lower(tok, context.temp_allocator)
	switch l {
	case "condensed", "ultra-condensed", "ultracondensed", "extra-condensed", "extracondensed",
	     "semi-condensed", "semicondensed", "semi-expanded", "semiexpanded",
	     "expanded", "extra-expanded", "extraexpanded", "ultra-expanded", "ultraexpanded",
	     "small-caps", "smallcaps", "all-small-caps":
		return true
	}
	return false
}

// linux_format_fc_pattern converts a GNOME/Pango font description (e.g.
// "Liberation Serif 13", "Noto Sans CJK JP Bold Italic 11", "Cantarell, Sans 11")
// into a Fontconfig FcNameParse pattern string.
@(private = "package")
linux_format_fc_pattern :: proc(desc: string, allocator := context.allocator) -> (pattern: string, ok: bool) {
	trimmed := strings.trim_space(desc)
	if len(trimmed) == 0 { return "", false }
	tokens := strings.fields(trimmed, context.temp_allocator)
	if len(tokens) == 0 { return "", false }

	end := len(tokens)
	if end > 0 && linux_is_pango_size_token(tokens[end - 1]) {
		end -= 1
	}

	weight := ""
	slant := ""
	for end > 1 {
		tok := tokens[end - 1]
		if sl, is_sl := linux_pango_slant_fc(tok); is_sl {
			if len(slant) == 0 && len(sl) > 0 { slant = sl }
			end -= 1
			continue
		}
		if wt, is_wt := linux_pango_weight_fc(tok); is_wt {
			if len(weight) == 0 && len(wt) > 0 { weight = wt }
			end -= 1
			continue
		}
		if linux_pango_extra_style(tok) {
			end -= 1
			continue
		}
		break
	}
	if end <= 0 { return "", false }

	raw_family := strings.join(tokens[:end], " ", context.temp_allocator)
	// Pango allows comma-separated fallback families; take the primary one.
	if comma := strings.index_byte(raw_family, ','); comma >= 0 {
		raw_family = raw_family[:comma]
	}
	family := strings.trim_space(raw_family)
	if len(family) == 0 { return "", false }

	b: strings.Builder
	strings.builder_init(&b, allocator)
	for i := 0; i < len(family); i += 1 {
		ch := family[i]
		if ch == '\\' || ch == ':' || ch == '-' || ch == ',' {
			strings.write_byte(&b, '\\')
		}
		strings.write_byte(&b, ch)
	}
	if len(weight) == 0 && len(slant) == 0 {
		strings.write_string(&b, ":style=Regular")
	} else {
		if len(weight) > 0 {
			strings.write_string(&b, ":weight=")
			strings.write_string(&b, weight)
		}
		if len(slant) > 0 {
			strings.write_string(&b, ":slant=")
			strings.write_string(&b, slant)
		}
	}
	return strings.to_string(b), true
}

@(private = "file")
linux_query_gnome_font_name :: proc(allocator := context.allocator) -> (name: string, ok: bool) {
	if !linux_is_gnome_desktop() { return "", false }
	lib, loaded := dynlib.load_library("libgio-2.0.so.0")
	if !loaded { return "", false }
	defer dynlib.unload_library(lib)

	source := cast(proc "c" () -> rawptr)dynlib.symbol_address(lib, "g_settings_schema_source_get_default")
	lookup := cast(proc "c" (rawptr, cstring, i32) -> rawptr)dynlib.symbol_address(lib, "g_settings_schema_source_lookup")
	create := cast(proc "c" (rawptr, rawptr, cstring) -> rawptr)dynlib.symbol_address(lib, "g_settings_new_full")
	has := cast(proc "c" (rawptr, cstring) -> i32)dynlib.symbol_address(lib, "g_settings_schema_has_key")
	get_string := cast(proc "c" (rawptr, cstring) -> cstring)dynlib.symbol_address(lib, "g_settings_get_string")
	release_schema := cast(proc "c" (rawptr))dynlib.symbol_address(lib, "g_settings_schema_unref")
	release := cast(proc "c" (rawptr))dynlib.symbol_address(lib, "g_object_unref")
	g_free := cast(proc "c" (rawptr))dynlib.symbol_address(lib, "g_free")
	if source == nil || lookup == nil || create == nil || has == nil ||
	   get_string == nil || release_schema == nil || release == nil || g_free == nil {
		return "", false
	}

	src := source()
	if src == nil { return "", false }
	schema := lookup(src, "org.gnome.desktop.interface", 1)
	if schema == nil { return "", false }
	defer release_schema(schema)
	if has(schema, "font-name") == 0 { return "", false }
	settings := create(schema, nil, nil)
	if settings == nil { return "", false }
	defer release(settings)
	cs := get_string(settings, "font-name")
	if cs == nil { return "", false }
	defer g_free(rawptr(cs))
	s := strings.trim_space(string(cs))
	if len(s) == 0 { return "", false }
	cloned, cerr := strings.clone(s, allocator)
	if cerr != nil || len(cloned) != len(s) {
		delete(cloned, allocator)
		return "", false
	}
	return cloned, true
}

@(private = "file")
linux_fontconfig_query :: proc(
	cfg: rawptr,
	pattern_cstr: cstring,
	fc_name_parse: proc "c" (cstring) -> rawptr,
	fc_config_sub: proc "c" (rawptr, rawptr, c.int) -> c.int,
	fc_default_sub: proc "c" (rawptr),
	fc_font_sort: proc "c" (rawptr, rawptr, c.int, ^rawptr, ^c.int) -> ^FcFontSet_Linux,
	fc_get_str: proc "c" (rawptr, cstring, c.int, ^cstring) -> c.int,
	fc_get_int: proc "c" (rawptr, cstring, c.int, ^c.int) -> c.int,
	fc_set_destroy: proc "c" (^FcFontSet_Linux),
	fc_pat_destroy: proc "c" (rawptr),
) -> (list: Platform_Font_List, ok: bool) {
	pat := fc_name_parse(pattern_cstr)
	if pat == nil { return {}, false }
	defer fc_pat_destroy(pat)

	_ = fc_config_sub(cfg, pat, 0) // FcMatchPattern = 0
	fc_default_sub(pat)

	result: c.int
	fset := fc_font_sort(cfg, pat, 1, nil, &result) // trim = FcTrue (1)
	if fset == nil || fset.nfont <= 0 || fset.fonts == nil {
		if fset != nil { fc_set_destroy(fset) }
		return {}, false
	}
	defer fc_set_destroy(fset)

	MAX_FALLBACKS :: 16
	for i in 0 ..< int(fset.nfont) {
		cfile: cstring
		if fc_get_str(fset.fonts[i], "file", 0, &cfile) != 0 || cfile == nil { // FcResultMatch = 0
			continue
		}
		path := string(cfile)
		if len(path) == 0 { continue }
		// Skip bitmap/non-outline fonts (.pcf, .bdf) that FreeType cannot scale cleanly.
		if strings.has_suffix(path, ".pcf") || strings.has_suffix(path, ".pcf.gz") || strings.has_suffix(path, ".bdf") {
			continue
		}
		face_idx: c.long = 0
		if fc_get_int != nil {
			fc_idx: c.int
			if fc_get_int(fset.fonts[i], "index", 0, &fc_idx) == 0 && fc_idx >= 0 {
				face_idx = c.long(fc_idx)
			}
		}
		if len(list.primary.path) == 0 {
			_ = platform_font_list_set_primary(&list, path, face_idx)
			continue
		}
		if len(list.fallbacks) >= MAX_FALLBACKS {
			break
		}
		_ = platform_font_list_add_fallback(&list, path, face_idx)
	}

	if len(list.primary.path) == 0 {
		platform_font_list_destroy(&list)
		return {}, false
	}
	return list, true
}

@(private = "file")
FcFontSet_Linux :: struct {
	nfont: c.int,
	sfont: c.int,
	fonts: [^]rawptr,
}

@(private = "package")
platform_system_fonts :: proc() -> (list: Platform_Font_List, ok: bool) {
	lib, loaded := dynlib.load_library("libfontconfig.so.1")
	if !loaded { return {}, false }
	defer dynlib.unload_library(lib)

	fc_init_load := cast(proc "c" () -> rawptr)dynlib.symbol_address(lib, "FcInitLoadConfigAndFonts")
	fc_name_parse := cast(proc "c" (cstring) -> rawptr)dynlib.symbol_address(lib, "FcNameParse")
	fc_config_sub := cast(proc "c" (rawptr, rawptr, c.int) -> c.int)dynlib.symbol_address(lib, "FcConfigSubstitute")
	fc_default_sub := cast(proc "c" (rawptr))dynlib.symbol_address(lib, "FcDefaultSubstitute")
	fc_font_sort := cast(proc "c" (rawptr, rawptr, c.int, ^rawptr, ^c.int) -> ^FcFontSet_Linux)dynlib.symbol_address(lib, "FcFontSort")
	fc_get_str := cast(proc "c" (rawptr, cstring, c.int, ^cstring) -> c.int)dynlib.symbol_address(lib, "FcPatternGetString")
	fc_get_int := cast(proc "c" (rawptr, cstring, c.int, ^c.int) -> c.int)dynlib.symbol_address(lib, "FcPatternGetInteger")
	fc_set_destroy := cast(proc "c" (^FcFontSet_Linux))dynlib.symbol_address(lib, "FcFontSetDestroy")
	fc_pat_destroy := cast(proc "c" (rawptr))dynlib.symbol_address(lib, "FcPatternDestroy")
	fc_cfg_destroy := cast(proc "c" (rawptr))dynlib.symbol_address(lib, "FcConfigDestroy")
	if fc_init_load == nil || fc_name_parse == nil || fc_config_sub == nil || fc_default_sub == nil ||
	   fc_font_sort == nil || fc_get_str == nil || fc_set_destroy == nil || fc_pat_destroy == nil || fc_cfg_destroy == nil {
		return {}, false
	}

	cfg := fc_init_load()
	if cfg == nil { return {}, false }
	defer fc_cfg_destroy(cfg)

	// 1. Respect GNOME org.gnome.desktop.interface font-name when on a GNOME desktop.
	if gnome_desc, has_gnome := linux_query_gnome_font_name(context.allocator); has_gnome {
		defer delete(gnome_desc)
		if fc_pat_str, pat_ok := linux_format_fc_pattern(gnome_desc, context.allocator); pat_ok {
			defer delete(fc_pat_str)
			if cpat, cerr := strings.clone_to_cstring(fc_pat_str, context.allocator); cerr == nil {
				defer delete(cpat)
				if gl, gok := linux_fontconfig_query(cfg, cpat, fc_name_parse, fc_config_sub, fc_default_sub, fc_font_sort, fc_get_str, fc_get_int, fc_set_destroy, fc_pat_destroy); gok {
					return gl, true
				}
			}
		}
	}

	// 2. Fallback to fontconfig's configured sans-serif UI face + ordered fallback chain.
	return linux_fontconfig_query(cfg, "sans-serif:style=Regular", fc_name_parse, fc_config_sub, fc_default_sub, fc_font_sort, fc_get_str, fc_get_int, fc_set_destroy, fc_pat_destroy)
}
