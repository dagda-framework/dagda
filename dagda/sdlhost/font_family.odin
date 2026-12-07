package sdlhost

// Per-run font families (#219). A run's dagda.Text_Style.font_family, or its
// element's Text_Family_Entry, names a family. The host resolves the name
// once to a small index into Font.families (registered files first, then the
// system's installed families) and carries it with the style through every
// text path: Run_Face is the key of glyph caches, shaped lines, paragraph
// caches and the shaping font stacks, so drawing, measuring, caret placement,
// hit testing, selection and IME composition all use the same faces.
//
// A family's own face is tried first for each glyph, then the host's UI font
// (with its bold and italic siblings) and its fallback chain, so text the
// family cannot draw still appears. Family 0 is the UI font itself.

import "core:c"
import "core:strings"
import "dagda:dagda"

// Font_Family registers a family by its font files, for example fonts an app
// bundles so its text looks the same on every machine. name is what runs and
// Text_Family_Entry use (matched without regard to case). regular is
// required; a missing bold, italic or bold_italic face falls back to the
// family's regular face. Paths are borrowed for the run (App.font_families).
Font_Family :: struct {
	name:        string,
	regular:     string,
	bold:        string,
	italic:      string,
	bold_italic: string,
}

// Text_Family_Entry gives a Label element a default font family (see
// dagda.Text_Family_Entry and App.text_families).
Text_Family_Entry :: dagda.Text_Family_Entry

// Run_Face selects the faces a run is drawn with: a family and the bold and
// italic style within it.
@(private = "package")
Run_Face :: struct {
	style:  Font_Style_Face,
	family: u8, // 0: the UI font; otherwise Font.families[family - 1]
}

// At most FONT_FAMILIES_MAX families resolve per Font (Run_Face.family is a
// u8). Names that were not found are remembered separately, up to
// FONT_FAMILY_MISSES_MAX, so they are not looked up again every frame and
// never use up the families' slots; when that list is full it is cleared,
// which costs only a repeated lookup.
@(private = "package")
FONT_FAMILIES_MAX :: 255
@(private = "package")
FONT_FAMILY_MISSES_MAX :: 256

// Font_Family_Faces is one resolved family; every entry in Font.families is
// available (a family that could not be found goes to Font.family_misses).
@(private = "package")
Font_Family_Faces :: struct {
	name:      string, // owned, trimmed, as first requested
	faces:     [Font_Style_Face]Fallback_Face,
	available: bool,
	system:    bool, // found among installed fonts, not App.font_families
}

// font_family_index returns the family index for name (0 when blank or not
// found, which means the UI font), opening the family's faces on first use.
@(private = "package")
font_family_index :: proc(font: ^Font, name: string) -> u8 {
	trimmed := dagda.text_family_trim(name)
	if font == nil || !font.loaded || len(trimmed) == 0 {
		return 0
	}
	for f, i in font.families {
		if strings.equal_fold(f.name, trimmed) {
			return u8(i + 1)
		}
	}
	for miss in font.family_misses {
		if strings.equal_fold(miss, trimmed) {
			return 0
		}
	}
	if len(font.families) >= FONT_FAMILIES_MAX {
		return 0
	}
	owner := font.allocator
	if owner.procedure == nil {
		owner = context.allocator
	}
	fam, err := new(Font_Family_Faces, owner)
	if err != nil || fam == nil {
		return 0
	}
	owned, ok := clone_family_name(trimmed, owner)
	if !ok {
		free(fam, owner)
		return 0
	}
	fam.name = owned
	if reg, found := registered_family(font.registered, trimmed); found {
		font_family_open(font, fam, {reg.regular, reg.bold, reg.italic, reg.bold_italic}, nil)
	}
	// A registered family whose files cannot be opened may still be installed.
	if !fam.available && font.system_families {
		paths, indices, found_sys := platform_find_family(trimmed)
		if found_sys {
			font_family_open(font, fam, paths, indices[:])
			fam.system = fam.available
		}
		for p in paths {
			delete(p)
		}
	}
	if !fam.available {
		font_family_note_miss(font, fam.name)
		fam.name = "" // now owned by family_misses (or freed)
		font_family_free(font, fam)
		return 0
	}
	if font.families.allocator.procedure == nil {
		font.families.allocator = owner
	}
	prev := len(font.families)
	if _, aerr := append(&font.families, fam); aerr != nil || len(font.families) != prev + 1 {
		font_family_free(font, fam)
		return 0
	}
	return u8(len(font.families))
}

// font_family_note_miss remembers a name that was not found; it takes
// ownership of name (allocated with font.allocator).
@(private = "file")
font_family_note_miss :: proc(font: ^Font, name: string) {
	if len(font.family_misses) >= FONT_FAMILY_MISSES_MAX {
		font_family_misses_clear(font)
	}
	if font.family_misses.allocator.procedure == nil {
		font.family_misses.allocator = font.allocator
	}
	prev := len(font.family_misses)
	if _, err := append(&font.family_misses, name); err != nil || len(font.family_misses) != prev + 1 {
		delete(name, font.allocator)
	}
}

@(private = "file")
font_family_misses_clear :: proc(font: ^Font) {
	for m in font.family_misses {
		delete(m, font.allocator)
	}
	clear(&font.family_misses)
}

@(private = "file")
registered_family :: proc(list: []Font_Family, name: string) -> (Font_Family, bool) {
	for f in list {
		if strings.equal_fold(dagda.text_family_trim(f.name), name) {
			return f, true
		}
	}
	return {}, false
}

@(private = "file")
clone_family_name :: proc(s: string, owner := context.allocator) -> (string, bool) {
	out, err := strings.clone(s, owner)
	if err != nil || len(out) != len(s) {
		delete(out, owner)
		return "", false
	}
	return out, true
}

// font_family_open opens the family's faces from paths (regular, bold,
// italic, bold italic). indices, when given, are collection face indices.
@(private = "file")
font_family_open :: proc(font: ^Font, fam: ^Font_Family_Faces, paths: [4]string, indices: []c.long) {
	for style in Font_Style_Face {
		path := paths[int(style)]
		if len(path) == 0 {
			continue
		}
		idx := c.long(0)
		if indices != nil && int(style) < len(indices) {
			idx = indices[int(style)]
		}
		if f, ok := font_open_face(font.lib, path, font.allocator, idx); ok {
			fam.faces[style] = f
		}
	}
	fam.available = fam.faces[.Regular].face != nil
	if !fam.available {
		for &f in fam.faces {
			font_family_face_close(font, &f)
		}
	}
}

@(private = "file")
font_family_face_close :: proc(font: ^Font, f: ^Fallback_Face) {
	delete(f.path, font.allocator)
	if f.face != nil {
		FT_Done_Face(f.face)
	}
	f^ = {}
}

@(private = "package")
font_family_free :: proc(font: ^Font, fam: ^Font_Family_Faces) {
	for &f in fam.faces {
		font_family_face_close(font, &f)
	}
	delete(fam.name, font.allocator)
	free(fam, font.allocator)
}

// font_families_destroy releases every resolved family. Glyphs and shaped
// lines keyed by family indices go with font_clear_metrics.
@(private = "package")
font_families_destroy :: proc(font: ^Font) {
	for fam in font.families {
		font_family_free(font, fam)
	}
	delete(font.families)
	font.families = nil
	font_family_misses_clear(font)
	delete(font.family_misses)
	font.family_misses = nil
}

// font_family_faces returns the resolved family of face, or nil for the UI font.
@(private = "package")
font_family_faces :: proc(font: ^Font, face: Run_Face) -> ^Font_Family_Faces {
	if face.family == 0 || int(face.family) > len(font.families) {
		return nil
	}
	return font.families[face.family - 1]
}

// font_family_style_face returns the family's face for the style, its
// regular face when it has no such style, or nil for the UI font. synthetic
// reports that the style was asked for but the regular face stands in.
@(private = "package")
font_family_style_face :: proc(font: ^Font, face: Run_Face) -> (f: ^Fallback_Face, style: Font_Style_Face) {
	fam := font_family_faces(font, face)
	if fam == nil {
		return nil, .Regular
	}
	if face.style != .Regular && fam.faces[face.style].face != nil {
		return &fam.faces[face.style], face.style
	}
	return &fam.faces[.Regular], .Regular
}

// font_family_name returns the resolved name of a family index ("" for the UI font).
@(private = "package")
font_family_name :: proc(font: ^Font, family: u8) -> string {
	if family == 0 || int(family) > len(font.families) {
		return ""
	}
	return font.families[family - 1].name
}

// fallback_face_size sets a face's pixel size once per size change.
@(private = "package")
fallback_face_size :: proc(f: ^Fallback_Face, px: u32) {
	if f.face != nil && f.current_px != px {
		_ = FT_Set_Pixel_Sizes(f.face, 0, px)
		f.current_px = px
	}
}

// family_face_is_new reports whether (path, index) is not already one of the
// family's faces. A face is the pair, not the file: one collection (.ttc)
// can hold the regular face at index 0 and the bold at index 1.
@(private = "package")
family_face_is_new :: proc(paths: [4]string, indices: [4]c.long, path: string, index: c.long) -> bool {
	for p, i in paths {
		if len(p) > 0 && p == path && indices[i] == index {
			return false
		}
	}
	return true
}
