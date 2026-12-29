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
import "core:mem"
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
// italic style within it. tracking is the run's letter spacing (#323) in
// layout pixels, added after every grapheme cluster when the run is shaped
// (shape_line_build); it is part of the face so every shaped-line cache,
// paragraph cache and run comparison keys on it. Zero is plain text.
@(private = "package")
Run_Face :: struct {
	style:    Font_Style_Face,
	family:   u8, // 0: the UI font; otherwise Font.families[family - 1]
	tracking: f32,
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
	// A registered family wins over an installed one of the same name.
	if reg, found := registered_family(font.registered, trimmed); found {
		font_family_open(font, fam, {{path = reg.regular}, {path = reg.bold}, {path = reg.italic}, {path = reg.bold_italic}})
	}
	// A registered family whose files cannot be opened may still be installed.
	if !fam.available && font.system_families {
		refs, found_sys := platform_find_family(font.lib, trimmed)
		if found_sys {
			font_family_open(font, fam, refs)
			fam.system = fam.available
		}
		family_face_refs_destroy(&refs)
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

// Family_Face_Ref names one face of a family: a file and the face in it.
// index >= 0 is a collection face index; index < 0 matches hint (a
// PostScript or family name) among the collection's faces.
@(private = "package")
Family_Face_Ref :: struct {
	path:  string,
	index: c.long,
	hint:  string,
}

@(private = "package")
family_face_refs_destroy :: proc(refs: ^[4]Family_Face_Ref) {
	for &r in refs {
		delete(r.path)
		delete(r.hint)
		r = {}
	}
}

// font_family_open opens the family's faces (regular, bold, italic, bold
// italic, in Font_Style_Face order).
@(private = "file")
font_family_open :: proc(font: ^Font, fam: ^Font_Family_Faces, refs: [FONT_RICH_STYLES]Family_Face_Ref) {
	for r, i in refs {
		style := Font_Style_Face(i)
		if len(r.path) == 0 {
			continue
		}
		// A face named by PostScript name must be that face: unlike the UI
		// font's collection hint, a miss is no face rather than face 0.
		if r.index < 0 && len(r.hint) > 0 {
			if f, ok := font_open_face_postscript(font.lib, r.path, font.allocator, r.hint); ok {
				fam.faces[style] = f
			}
		} else if f, ok := font_open_face(font.lib, r.path, font.allocator, max(r.index, 0)); ok {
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
	// A family resolves the rich-text styles only; the UI weights take the
	// nearest of them (Medium -> Regular, Semibold -> Bold).
	style = face.style
	switch style {
	case .Medium:   style = .Regular
	case .Semibold: style = .Bold
	case .Regular, .Bold, .Italic, .Bold_Italic:
	}
	if style != .Regular && fam.faces[style].face != nil {
		return &fam.faces[style], style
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

// Family_Candidate is one installed face of a family, as a platform
// resolver found it: its style, and how far it is from the weight and width
// a style asks for (score, lower is closer; 0 is normal width at regular or
// bold weight).
@(private = "package")
Family_Candidate :: struct {
	ref:    Family_Face_Ref, // borrowed
	bold:   bool,
	italic: bool,
	score:  f32,
}

// family_pick chooses, for each style, the closest candidate with that bold
// and italic. Without an upright regular face, the closest upright face of
// any weight stands in (a family that ships only Light, say); without any
// upright face, the closest face at all. Paths and hints are cloned with
// context.allocator; ok is false without any candidate.
@(private = "package")
family_pick :: proc(cands: []Family_Candidate) -> (out: [4]Family_Face_Ref, ok: bool) {
	if len(cands) == 0 {
		return {}, false
	}
	for i in 0 ..< FONT_RICH_STYLES {
		style := Font_Style_Face(i)
		want_bold := style == .Bold || style == .Bold_Italic
		want_italic := style == .Italic || style == .Bold_Italic
		best := -1
		for cand, i in cands {
			if cand.bold != want_bold || cand.italic != want_italic {
				continue
			}
			if best < 0 || cand.score < cands[best].score {
				best = i
			}
		}
		if best < 0 && style == .Regular {
			for cand, i in cands {
				if !cand.italic && (best < 0 || cand.score < cands[best].score) { best = i }
			}
			for cand, i in cands {
				if best < 0 || (cands[best].italic && cand.score < cands[best].score) { best = i }
			}
		}
		if best < 0 {
			continue
		}
		r := cands[best].ref
		out[int(style)] = {path = strings.clone(r.path), index = r.index, hint = strings.clone(r.hint)}
	}
	return out, len(out[0].path) > 0
}

// font_open_face_postscript opens the face of the file at path whose
// PostScript name is ps, searching every face of a collection, single-face
// files and variable fonts' named instances included. Without such a face it
// opens nothing (ok = false).
@(private = "package")
font_open_face_postscript :: proc(lib: FT_Library, path: string, owner: mem.Allocator, ps: string) -> (Fallback_Face, bool) {
	if lib == nil || len(path) == 0 || len(ps) == 0 { return {}, false }
	cpath, cerr := strings.clone_to_cstring(path, context.temp_allocator)
	if cerr != nil { return {}, false }
	for idx in face_indices(lib, cpath, context.temp_allocator) {
		f: FT_Face
		if FT_New_Face(lib, cpath, idx, &f) != 0 { continue }
		name := FT_Get_Postscript_Name(f)
		if name != nil && string(name) == ps {
			owned, err := strings.clone(path, owner)
			if err != nil || len(owned) != len(path) {
				delete(owned, owner)
				FT_Done_Face(f)
				return {}, false
			}
			return {face = f, path = owned}, true
		}
		FT_Done_Face(f)
	}
	return {}, false
}

// face_indices lists every FreeType face index of the file: each face of a
// collection, and after it each of a variable face's named instances
// (index | instance << 16), so a variable family's Bold instance is found
// like a static Bold file.
@(private = "package")
face_indices :: proc(lib: FT_Library, cpath: cstring, allocator := context.allocator) -> []c.long {
	out: [dynamic]c.long
	out.allocator = allocator
	first: FT_Face
	if FT_New_Face(lib, cpath, 0, &first) != 0 { return nil }
	count := first.num_faces
	FT_Done_Face(first)
	for idx := c.long(0); idx < count; idx += 1 {
		f: FT_Face
		if FT_New_Face(lib, cpath, idx, &f) != 0 { continue }
		instances := f.style_flags >> 16
		FT_Done_Face(f)
		append(&out, idx)
		for i := c.long(1); i <= instances && i < 0x8000; i += 1 {
			append(&out, idx | i << 16)
		}
	}
	return out[:]
}

// collection_family_faces adds every face of the file at path whose own
// family name is name (without regard to case), at any face index of a
// collection or named instance of a variable face, to cands. Faces named plainly Regular, Bold, Italic or Bold
// Italic score 0, others (Light, Semibold, Condensed) 1.
@(private = "package")
collection_family_faces :: proc(lib: FT_Library, path, name: string, cands: ^[dynamic]Family_Candidate) {
	cpath, cerr := strings.clone_to_cstring(path, context.temp_allocator)
	if cerr != nil { return }
	for idx in face_indices(lib, cpath, context.temp_allocator) {
		f: FT_Face
		if FT_New_Face(lib, cpath, idx, &f) != 0 { continue }
		fam := f.family_name != nil ? string(f.family_name) : ""
		if strings.equal_fold(fam, name) {
			style := f.style_name != nil ? string(f.style_name) : ""
			plain := false
			for s in ([?]string{"Regular", "Normal", "Roman", "Book", "Bold", "Italic", "Oblique", "Bold Italic", "Bold Oblique"}) {
				if strings.equal_fold(style, s) { plain = true }
			}
			// FreeType does not set the style flags of a variable face's named
			// instance; its style name ("Bold", "SemiBold Italic") says.
			lower := strings.to_lower(style, context.temp_allocator)
			append(cands, Family_Candidate{
				ref    = {path = strings.clone(path), index = idx},
				bold   = f.style_flags & 2 != 0 || (idx >> 16 > 0 && strings.contains(lower, "bold")), // FT_STYLE_FLAG_BOLD
				italic = f.style_flags & 1 != 0 || (idx >> 16 > 0 && (strings.contains(lower, "italic") || strings.contains(lower, "oblique"))),
				score  = plain ? 0 : 1,
			})
		}
		FT_Done_Face(f)
	}
}
