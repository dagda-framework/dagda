#+build linux
package sdlhost

import "core:c"
import "core:dynlib"
import "core:strings"

@(private = "file")
Fc_Fns :: struct {
	init_load:  proc "c" () -> rawptr,
	name_parse: proc "c" (cstring) -> rawptr,
	config_sub: proc "c" (rawptr, rawptr, c.int) -> c.int,
	default_sub: proc "c" (rawptr),
	font_match: proc "c" (rawptr, rawptr, ^c.int) -> rawptr,
	get_str:    proc "c" (rawptr, cstring, c.int, ^cstring) -> c.int,
	get_int:    proc "c" (rawptr, cstring, c.int, ^c.int) -> c.int,
	pat_destroy: proc "c" (rawptr),
	cfg_destroy: proc "c" (rawptr),
}

// platform_find_family asks fontconfig for the installed family name, in
// regular, bold, italic and bold italic (#219). Only a font whose own family
// name is the one asked for counts: fontconfig's substitutes (another family
// it considers similar) are refused, so an unavailable family falls back to
// the UI font and its fallback chain. A style the family lacks is left empty.
// Paths are allocated with context.allocator.
@(private = "package")
platform_find_family :: proc(lib: FT_Library, name: string) -> (refs: [4]Family_Face_Ref, ok: bool) {
	paths: [4]string
	indices: [4]c.long
	lib, loaded := dynlib.load_library("libfontconfig.so.1")
	if !loaded { return }
	defer dynlib.unload_library(lib)
	fc: Fc_Fns
	fc.init_load = cast(proc "c" () -> rawptr)dynlib.symbol_address(lib, "FcInitLoadConfigAndFonts")
	fc.name_parse = cast(proc "c" (cstring) -> rawptr)dynlib.symbol_address(lib, "FcNameParse")
	fc.config_sub = cast(proc "c" (rawptr, rawptr, c.int) -> c.int)dynlib.symbol_address(lib, "FcConfigSubstitute")
	fc.default_sub = cast(proc "c" (rawptr))dynlib.symbol_address(lib, "FcDefaultSubstitute")
	fc.font_match = cast(proc "c" (rawptr, rawptr, ^c.int) -> rawptr)dynlib.symbol_address(lib, "FcFontMatch")
	fc.get_str = cast(proc "c" (rawptr, cstring, c.int, ^cstring) -> c.int)dynlib.symbol_address(lib, "FcPatternGetString")
	fc.get_int = cast(proc "c" (rawptr, cstring, c.int, ^c.int) -> c.int)dynlib.symbol_address(lib, "FcPatternGetInteger")
	fc.pat_destroy = cast(proc "c" (rawptr))dynlib.symbol_address(lib, "FcPatternDestroy")
	fc.cfg_destroy = cast(proc "c" (rawptr))dynlib.symbol_address(lib, "FcConfigDestroy")
	if fc.init_load == nil || fc.name_parse == nil || fc.config_sub == nil || fc.default_sub == nil ||
	   fc.font_match == nil || fc.get_str == nil || fc.get_int == nil || fc.pat_destroy == nil || fc.cfg_destroy == nil {
		return
	}
	cfg := fc.init_load()
	if cfg == nil { return }
	defer fc.cfg_destroy(cfg)

	// fontconfig's name syntax gives '\', '-', ':' and ',' meaning; escape them.
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	for r in name {
		if r == '\\' || r == '-' || r == ':' || r == ',' {
			strings.write_byte(&b, '\\')
		}
		strings.write_rune(&b, r)
	}
	family := strings.to_string(b)
	SUFFIX := #partial [Font_Style_Face]string{
		.Regular     = ":weight=80:slant=0",
		.Bold        = ":weight=200:slant=0",
		.Italic      = ":weight=80:slant=100",
		.Bold_Italic = ":weight=200:slant=100",
	}
	for i in 0 ..< FONT_RICH_STYLES {
		style := Font_Style_Face(i)
		pattern := strings.concatenate({family, SUFFIX[style]})
		defer delete(pattern)
		cpat, cerr := strings.clone_to_cstring(pattern)
		if cerr != nil { continue }
		defer delete(cpat)
		path, idx, found := fc_match_family(&fc, cfg, cpat, name)
		if !found { continue }
		// A style the family lacks matches its regular face again. Compare
		// the face index too: one collection (.ttc) can hold the regular face
		// at index 0 and the bold at index 1.
		if !family_face_is_new(paths, indices, path, idx) {
			delete(path)
			continue
		}
		paths[int(style)], indices[int(style)] = path, idx
	}
	if len(paths[0]) == 0 {
		for p in paths { delete(p) }
		return {}, false
	}
	for i in 0 ..< 4 {
		refs[i] = {path = paths[i], index = indices[i]}
	}
	return refs, true
}

@(private = "file")
fc_match_family :: proc(fc: ^Fc_Fns, cfg: rawptr, cpat: cstring, want: string) -> (path: string, idx: c.long, ok: bool) {
	pat := fc.name_parse(cpat)
	if pat == nil { return }
	defer fc.pat_destroy(pat)
	_ = fc.config_sub(cfg, pat, 0) // FcMatchPattern
	fc.default_sub(pat)
	result: c.int
	m := fc.font_match(cfg, pat, &result)
	if m == nil { return }
	defer fc.pat_destroy(m)
	same := false
	for n := c.int(0); n < 16; n += 1 {
		fam: cstring
		if fc.get_str(m, "family", n, &fam) != 0 || fam == nil { break } // FcResultMatch = 0
		if strings.equal_fold(string(fam), want) {
			same = true
			break
		}
	}
	if !same { return }
	file: cstring
	if fc.get_str(m, "file", 0, &file) != 0 || file == nil || len(string(file)) == 0 { return }
	if strings.has_suffix(string(file), ".pcf") || strings.has_suffix(string(file), ".pcf.gz") || strings.has_suffix(string(file), ".bdf") {
		return
	}
	fi: c.int
	if fc.get_int(m, "index", 0, &fi) == 0 && fi >= 0 {
		idx = c.long(fi)
	}
	cloned, err := strings.clone(string(file))
	if err != nil { return }
	return cloned, idx, true
}
