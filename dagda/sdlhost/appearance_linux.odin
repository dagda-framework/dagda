#+build linux
package sdlhost

import "core:c"
import "core:dynlib"
import "core:math"
import "core:strings"
import "dagda:dagda"

// Linux platform system appearance and fontconfig UI font discovery.
//
// Uses dynamic library loading (libgio-2.0.so.0 for GSettings, libdbus-1.so.3
// for XDG Desktop Portal org.freedesktop.appearance, and libfontconfig.so.1
// for the configured system sans-serif font and fallback chain) so builds
// require zero extra -dev packages and degrade cleanly on minimal containers.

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
platform_query_appearance :: proc() -> dagda.System_Appearance {
	out := dagda.System_Appearance{
		color_scheme = appearance_sdl_color_scheme(),
		text_scale   = 1.0,
		contrast     = .Normal,
	}
	linux_query_gsettings(&out)
	return dagda.appearance_normalize(out)
}

// platform_system_fonts resolves the user's configured Linux system UI
// sans-serif font and ordered fallback chain via libfontconfig.so.1.
@(private = "package")
platform_system_fonts :: proc() -> (list: Platform_Font_List, ok: bool) {
	lib, loaded := dynlib.load_library("libfontconfig.so.1")
	if !loaded { return {}, false }
	defer dynlib.unload_library(lib)

	FcFontSet :: struct {
		nfont: c.int,
		sfont: c.int,
		fonts: [^]rawptr,
	}

	fc_init_load := cast(proc "c" () -> rawptr)dynlib.symbol_address(lib, "FcInitLoadConfigAndFonts")
	fc_name_parse := cast(proc "c" (cstring) -> rawptr)dynlib.symbol_address(lib, "FcNameParse")
	fc_config_sub := cast(proc "c" (rawptr, rawptr, c.int) -> c.int)dynlib.symbol_address(lib, "FcConfigSubstitute")
	fc_default_sub := cast(proc "c" (rawptr))dynlib.symbol_address(lib, "FcDefaultSubstitute")
	fc_font_sort := cast(proc "c" (rawptr, rawptr, c.int, ^rawptr, ^c.int) -> ^FcFontSet)dynlib.symbol_address(lib, "FcFontSort")
	fc_get_str := cast(proc "c" (rawptr, cstring, c.int, ^cstring) -> c.int)dynlib.symbol_address(lib, "FcPatternGetString")
	fc_get_int := cast(proc "c" (rawptr, cstring, c.int, ^c.int) -> c.int)dynlib.symbol_address(lib, "FcPatternGetInteger")
	fc_set_destroy := cast(proc "c" (^FcFontSet))dynlib.symbol_address(lib, "FcFontSetDestroy")
	fc_pat_destroy := cast(proc "c" (rawptr))dynlib.symbol_address(lib, "FcPatternDestroy")
	fc_cfg_destroy := cast(proc "c" (rawptr))dynlib.symbol_address(lib, "FcConfigDestroy")
	if fc_init_load == nil || fc_name_parse == nil || fc_config_sub == nil || fc_default_sub == nil ||
	   fc_font_sort == nil || fc_get_str == nil || fc_set_destroy == nil || fc_pat_destroy == nil || fc_cfg_destroy == nil {
		return {}, false
	}

	cfg := fc_init_load()
	if cfg == nil { return {}, false }
	defer fc_cfg_destroy(cfg)

	pat := fc_name_parse("sans-serif:style=Regular")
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
