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

FT_Var_Named_Style :: struct {
	coords: [^]FT_Fixed,
	strid, psid: FT_UInt,
}

FT_MM_Var :: struct {
	num_axis, num_designs, num_namedstyles: FT_UInt,
	axis: [^]FT_Var_Axis,
	namedstyle: [^]FT_Var_Named_Style,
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
	weight := font_style_weight(style) // 0 keeps the source's weight
	names := [Font_Style_Face]string{.Regular = "Regular", .Bold = "Bold", .Italic = "Italic", .Bold_Italic = "Bold Italic", .Medium = "Medium", .Semibold = "SemiBold"}
	mm: ^FT_MM_Var
	if FT_Get_MM_Var(face, &mm) != 0 { return false }
	defer FT_Done_MM_Var(lib, mm)
	coords, err := make([]FT_Fixed, mm.num_axis)
	defer delete(coords)
	if err != nil || FT_Get_Var_Design_Coordinates(source, mm.num_axis, raw_data(coords)) != 0 {
		return false
	}
	// A name such as "Bold" may describe a different width or optical size.
	// Keep those coordinates from the primary (or the italic sibling).
	for named, index in mm.namedstyle[:mm.num_namedstyles] {
		matches := true
		for axis, i in mm.axis[:mm.num_axis] {
			if (axis.tag != 0x77676874 || weight == 0) && named.coords[i] != coords[i] {
				matches = false
				break
			}
		}
		if matches && FT_Set_Named_Instance(face, FT_UInt(index + 1)) == 0 && face.style_name != nil &&
		   strings.equal_fold(string(face.style_name), names[style]) { return true }
	}
	if len(coords) > SHAPE_AXES_MAX { return false }
	has_weight := weight == 0
	has_italic := !italic || italic_source
	slant := -1
	for axis, i in mm.axis[:mm.num_axis] {
		switch axis.tag {
		case 0x77676874: // wght
			if weight > 0 {
				coords[i], has_weight = clamp(FT_Fixed(weight * 65536), axis.minimum, axis.maximum), true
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
	       FT_Set_Var_Design_Coordinates(face, mm.num_axis, raw_data(coords)) == 0
}

// Each published style owns its face. Selecting an instance must never change
// the primary's outlines or invalidate the glyphs keyed by another style.
@(private = "package")
font_try_style_variation :: proc(font: ^Font, style: Font_Style_Face, source: FT_Face, path: string, italic_source := false, allow_upright := false) {
	if font.styled_faces[style].face != nil || source == nil || source.face_flags & FT_FACE_FLAG_MULTIPLE_MASTERS == 0 { return }
	f, ok := font_open_face(font.lib, path, font.allocator, source.face_index & 0xffff)
	if !ok { return }
	selected := font_set_style_variation(font.lib, f.face, source, style, italic_source)
	if !selected && allow_upright {
		selected = font_set_style_variation(font.lib, f.face, source, .Bold, false)
	}
	if !selected {
		FT_Done_Face(f.face)
		delete(f.path, font.allocator)
		return
	}
	font_note_ink_extent(font, f.face)
	font.styled_faces[style] = f
}
