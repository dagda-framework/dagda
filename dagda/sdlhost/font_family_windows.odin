#+build windows
package sdlhost

import "core:c"
import "core:os"
import "core:strings"
import win32 "core:sys/windows"

@(private = "file")
FT_STYLE_FLAG_ITALIC :: 1
@(private = "file")
FT_STYLE_FLAG_BOLD :: 2

// platform_find_family looks up an installed family by name (#219). The
// installed fonts are the values of the Fonts registry key, machine-wide and
// per user ("Georgia Bold (TrueType)" -> georgiab.ttf). Every entry whose
// name mentions the family is opened with FreeType, and only a face whose own
// family name is name (without regard to case) counts, so an unavailable
// family falls back to the UI font. Collections are searched face by face.
// Each style takes the face with that bold and italic flag, preferring one
// whose style name is plainly Regular, Bold, Italic or Bold Italic over
// Light, Semibold, Condensed and the like.
@(private = "package")
platform_find_family :: proc(lib: FT_Library, name: string) -> (refs: [4]Family_Face_Ref, ok: bool) {
	if lib == nil || len(name) == 0 { return }
	fonts_dir := win_fonts_dir(context.temp_allocator)
	want := strings.to_lower(name, context.temp_allocator)

	cands: [dynamic]Family_Candidate
	defer {
		for cand in cands {
			delete(cand.ref.path)
			delete(cand.ref.hint)
		}
		delete(cands)
	}
	seen: [dynamic]string
	defer {
		for p in seen { delete(p) }
		delete(seen)
	}
	FONTS_KEY :: "SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion\\Fonts"
	roots := [?]win32.HKEY{win32.HKEY_LOCAL_MACHINE, win32.HKEY_CURRENT_USER}
	for root in roots {
		key: win32.HKEY
		if win32.RegOpenKeyExW(root, win32.utf8_to_wstring(FONTS_KEY, context.temp_allocator), 0, win32.KEY_READ, &key) != 0 {
			continue
		}
		defer win32.RegCloseKey(key)
		for i: u32 = 0; i < 8192; i += 1 {
			value_name: [512]u16
			value_len := u32(len(value_name))
			data: [1024]u16
			data_size := u32(size_of(data))
			kind: u32
			rc := win32.RegEnumValueW(key, i, raw_data(value_name[:]), &value_len, nil, &kind, cast(^win32.BYTE)raw_data(data[:]), &data_size)
			if rc == 259 { break } // ERROR_NO_MORE_ITEMS
			if rc != 0 || kind != win32.REG_SZ { continue }
			entry, e1 := win32.utf16_to_utf8(value_name[:value_len], context.temp_allocator)
			if e1 != nil || !strings.contains(strings.to_lower(entry, context.temp_allocator), want) { continue }
			n := int(data_size / 2)
			for n > 0 && data[n - 1] == 0 { n -= 1 }
			file, e2 := win32.utf16_to_utf8(data[:n], context.temp_allocator)
			if e2 != nil { continue }
			path := win_resolve_font_path(fonts_dir, file, context.temp_allocator)
			if len(path) == 0 || !os.exists(path) { continue }
			dup := false
			for p in seen {
				if strings.equal_fold(p, path) { dup = true }
			}
			if dup { continue }
			append(&seen, strings.clone(path))
			win_family_faces(lib, path, name, &cands)
		}
	}
	return family_pick(cands[:])
}

// win_family_faces adds the faces of the file at path whose family is name.
@(private = "file")
win_family_faces :: proc(lib: FT_Library, path, name: string, cands: ^[dynamic]Family_Candidate) {
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	face: FT_Face
	if FT_New_Face(lib, cpath, 0, &face) != 0 { return }
	count := min(face.num_faces, c.long(32))
	FT_Done_Face(face)
	for idx := c.long(0); idx < count; idx += 1 {
		f: FT_Face
		if FT_New_Face(lib, cpath, idx, &f) != 0 { continue }
		fam := f.family_name != nil ? string(f.family_name) : ""
		if strings.equal_fold(fam, name) {
			style := f.style_name != nil ? string(f.style_name) : ""
			plain := false
			for s in ([?]string{"Regular", "Normal", "Roman", "Book", "Bold", "Italic", "Oblique", "Bold Italic", "Bold Oblique"}) {
				if strings.equal_fold(style, s) { plain = true }
			}
			append(cands, Family_Candidate{
				ref    = {path = strings.clone(path), index = idx},
				bold   = f.style_flags & FT_STYLE_FLAG_BOLD != 0,
				italic = f.style_flags & FT_STYLE_FLAG_ITALIC != 0,
				score  = plain ? 0 : 1,
			})
		}
		FT_Done_Face(f)
	}
}
