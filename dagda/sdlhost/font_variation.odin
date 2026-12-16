package sdlhost

import "core:c"
import "core:strings"

when ODIN_OS == .Windows {
	foreign import freetype "system:freetype.lib"
} else {
	foreign import freetype "system:freetype"
}

FT_FACE_FLAG_MULTIPLE_MASTERS :: 1 << 8
FT_FACE_FLAG_VARIATION :: 1 << 15

FT_Var_Axis :: struct {
	name: cstring,
	minimum, def, maximum: FT_Fixed,
	tag: c.ulong,
	strid: FT_UInt,
}

FT_MM_Var :: struct {
	num_axis, num_designs, num_namedstyles: FT_UInt,
	axis: [^]FT_Var_Axis,
	namedstyle: rawptr,
}

foreign freetype {
	FT_Get_MM_Var :: proc(face: FT_Face, mm: ^^FT_MM_Var) -> FT_Error ---
	FT_Done_MM_Var :: proc(lib: FT_Library, mm: ^FT_MM_Var) -> FT_Error ---
	FT_Set_Named_Instance :: proc(face: FT_Face, instance: FT_UInt) -> FT_Error ---
	FT_Get_Var_Design_Coordinates :: proc(face: FT_Face, count: FT_UInt, coords: [^]FT_Fixed) -> FT_Error ---
	FT_Set_Var_Design_Coordinates :: proc(face: FT_Face, count: FT_UInt, coords: [^]FT_Fixed) -> FT_Error ---
}

@(private = "file")
font_set_style_variation :: proc(lib: FT_Library, face, source: FT_Face, style: Font_Style_Face, italic_source: bool) -> bool {
	italic := style == .Italic || style == .Bold_Italic
	bold := style == .Bold || style == .Bold_Italic
	names := [Font_Style_Face]string{.Regular = "Regular", .Bold = "Bold", .Italic = "Italic", .Bold_Italic = "Bold Italic"}
	for instance := FT_UInt(1); instance <= FT_UInt(source.style_flags >> 16); instance += 1 {
		if FT_Set_Named_Instance(face, instance) != 0 || face.style_name == nil { continue }
		if strings.equal_fold(string(face.style_name), names[style]) { return true }
	}

	mm: ^FT_MM_Var
	if FT_Get_MM_Var(face, &mm) != 0 { return false }
	defer FT_Done_MM_Var(lib, mm)
	coords: [SHAPE_AXES_MAX]FT_Fixed
	if mm.num_axis > len(coords) || FT_Get_Var_Design_Coordinates(source, mm.num_axis, raw_data(coords[:])) != 0 {
		return false
	}
	has_weight := !bold
	has_italic := !italic || italic_source
	slant := -1
	for axis, i in mm.axis[:mm.num_axis] {
		switch axis.tag {
		case 0x77676874: // wght
			if bold && axis.minimum <= 700 << 16 && 700 << 16 <= axis.maximum {
				coords[i], has_weight = 700 << 16, true
			}
		case 0x6974616c: // ital
			if italic && !italic_source && axis.minimum <= 1 << 16 && 1 << 16 <= axis.maximum {
				coords[i], has_italic = 1 << 16, true
			}
		case 0x736c6e74: // slnt, counter-clockwise degrees
			slant = i
		}
	}
	// Prefer ital when both axes exist, independent of their fvar order.
	if !has_italic && slant >= 0 {
		axis := mm.axis[slant]
		angle := clamp(FT_Fixed(-12 << 16), axis.minimum, axis.maximum)
		if angle == 0 { angle = axis.maximum }
		coords[slant], has_italic = angle, angle != 0
	}
	return has_weight && has_italic && FT_Set_Named_Instance(face, 0) == 0 &&
	       FT_Set_Var_Design_Coordinates(face, mm.num_axis, raw_data(coords[:])) == 0
}

// Each published style owns its face. Selecting an instance must never change
// the primary's outlines or invalidate the glyphs keyed by another style.
@(private = "package")
font_try_style_variation :: proc(font: ^Font, style: Font_Style_Face, source: FT_Face, path: string, italic_source := false) {
	if font.styled_faces[style].face != nil || source == nil || source.face_flags & FT_FACE_FLAG_MULTIPLE_MASTERS == 0 { return }
	f, ok := font_open_face(font.lib, path, font.allocator, source.face_index & 0xffff)
	if !ok { return }
	if !font_set_style_variation(font.lib, f.face, source, style, italic_source) {
		FT_Done_Face(f.face)
		delete(f.path, font.allocator)
		return
	}
	font_note_ink_extent(font, f.face)
	font.styled_faces[style] = f
}
