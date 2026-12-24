package sdlhost

import "core:c"
import "core:os"
import "core:strings"
import "dagda:dagda"

when ODIN_OS == .Windows {
	foreign import freetype "system:freetype.lib"
} else {
	foreign import freetype "system:freetype"
}

@(default_calling_convention = "c")
foreign freetype {
	FT_New_Memory_Face :: proc(library: FT_Library, file_base: [^]u8, file_size: FT_Long, face_index: FT_Long, aface: ^FT_Face) -> FT_Error ---
}

// Dagda's bundled interface font (assets/fonts/inter, Inter 4.1 under the
// SIL Open Font License 1.1). The bytes are compiled into the executable and
// opened in place with FT_New_Memory_Face; nothing is written to disk.
// Build with -define:DAGDA_BUNDLED_FONT=false to leave them out entirely:
// the host then starts from the platform font and DEFAULT_FONT_PATHS, as
// App.ui_font = .System does.
DAGDA_BUNDLED_FONT :: #config(DAGDA_BUNDLED_FONT, true)

// The bundled faces have stable pseudo paths, so Font.font_path, the styled
// sibling patterns (InterVariable.ttf -> InterVariable-Italic.ttf), the
// driver's "font_path", dagda doctor and the inspector name them like any
// font file. No file exists at these paths.
BUNDLED_UI_FONT_PATH :: dagda.BUNDLED_UI_FONT_PATH
BUNDLED_UI_FONT_ITALIC_PATH :: dagda.BUNDLED_UI_FONT_ITALIC_PATH

// Ui_Font_Source picks the face for text that names no family (labels,
// buttons, fields, menus and other host chrome). Fonts for document and
// user content (App.font_families, Text_Style.font_family) are independent
// of it, as are the fallback faces for scripts and emoji the UI font lacks.
Ui_Font_Source :: dagda.Ui_Font_Source

when DAGDA_BUNDLED_FONT {
	@(rodata, private = "file")
	bundled_inter_roman := #load("../../assets/fonts/inter/InterVariable.ttf", []u8)
	@(rodata, private = "file")
	bundled_inter_italic := #load("../../assets/fonts/inter/InterVariable-Italic.ttf", []u8)
}

// font_bundled_bytes returns the compiled-in bytes behind a bundled pseudo
// path (static data, never freed), or false for any other path and for every
// path in a build without the bundled font.
@(private = "package")
font_bundled_bytes :: proc(path: string) -> ([]u8, bool) {
	when DAGDA_BUNDLED_FONT {
		switch path {
		case BUNDLED_UI_FONT_PATH:        return bundled_inter_roman, true
		case BUNDLED_UI_FONT_ITALIC_PATH: return bundled_inter_italic, true
		}
	}
	return nil, false
}

// font_bundled_available reports whether this build carries the bundled UI font.
font_bundled_available :: proc "contextless" () -> bool {
	return DAGDA_BUNDLED_FONT
}

// font_new_face opens face_index of a font file, or of the bundled font's
// bytes when path is a bundled pseudo path.
@(private = "package")
font_new_face :: proc(lib: FT_Library, path: string, cpath: cstring, face_index: c.long, face: ^FT_Face) -> FT_Error {
	if bytes, ok := font_bundled_bytes(path); ok {
		return FT_New_Memory_Face(lib, raw_data(bytes), FT_Long(len(bytes)), FT_Long(face_index), face)
	}
	return FT_New_Face(lib, cpath, face_index, face)
}

// ui_font_source_resolve applies DAGDA_UI_FONT (system|bundled) over the
// app's choice. App.follow_desktop_font asks for the desktop's font, so it
// implies .System.
@(private = "package")
ui_font_source_resolve :: proc(app_source: Ui_Font_Source, follow_desktop: bool) -> Ui_Font_Source {
	v, ok := os.lookup_env("DAGDA_UI_FONT", context.allocator)
	defer if ok { delete(v) }
	return ui_font_source_pick(app_source, follow_desktop, v, ok)
}

@(private = "package")
ui_font_source_pick :: proc(app_source: Ui_Font_Source, follow_desktop: bool, env: string, has_env: bool) -> Ui_Font_Source {
	source := follow_desktop ? Ui_Font_Source.System : app_source
	if has_env {
		v := strings.trim_space(env)
		if strings.equal_fold(v, "system") {
			source = .System
		} else if strings.equal_fold(v, "bundled") {
			source = .Bundled
		}
	}
	return source
}
