package dagda

import "core:math"

// Field_Style is an optional per-element text style for an editable field
// (#355), bound by stable element ID through a borrowed table
// (sdlhost App.field_styles, resolved into Frame.field_styles on each rebuild).
//
// Each style field is a Maybe; nil keeps the host default. For font_size, nil
// (or any non-positive or non-finite value) keeps the legacy 24-point size
// scaled by the clamped text scale. A positive finite font_size is in logical
// points (canvas units on a canvas frame, scaled by the fitted canvas scale,
// or window points on a flow frame), matching Label_Style.font_size.
//
// Field padding does not scale with font_size: horizontal padding stays at 16
// logical points and multiline vertical padding at 12 logical points (clamped
// to half the remaining box space), so mixed-size fields align vertically with
// each other, with styled-text fields, and with read-only labels.
//
// Borrowed under the same slice-borrowing contract as Label_Style_Entry,
// Button_Style_Entry and Masked_Field: keep the backing array valid until
// sdlhost.run returns and refresh entries only from the host-thread builder.
// Object_Id 0 is valid; the first valid entry wins for duplicate IDs.
Field_Style :: struct {
	id:        Object_Id,
	font_size: Maybe(f32),
}

// field_style_font_size returns the explicit font size when it is a positive
// finite number.
field_style_font_size :: proc "contextless" (s: Field_Style) -> (size: f32, ok: bool) {
	v, has := s.font_size.?
	if !has || !(v > 0) || math.is_inf(v) {
		return 0, false
	}
	return v, true
}

// field_style_is_set reports whether any optional field of s has a valid value.
field_style_is_set :: proc "contextless" (s: Field_Style) -> bool {
	_, has_size := field_style_font_size(s)
	return has_size
}

// field_style_sanitize drops an invalid font_size, leaving it omitted.
field_style_sanitize :: proc "contextless" (s: Field_Style) -> Field_Style {
	out := s
	if _, ok := field_style_font_size(s); !ok {
		out.font_size = nil
	}
	return out
}

// field_style_lookup finds the first valid entry for id in entries.
field_style_lookup :: proc "contextless" (entries: []Field_Style, id: Object_Id) -> (entry: Field_Style, ok: bool) {
	for e in entries {
		if e.id == id {
			san := field_style_sanitize(e)
			if field_style_is_set(san) {
				return san, true
			}
		}
	}
	return {}, false
}

// field_style_of returns the resolved field style for id in frame.
// Fast-paths to false when frame has no field styles.
field_style_of :: proc "contextless" (frame: Frame, id: Object_Id) -> (entry: Field_Style, ok: bool) {
	if len(frame.field_styles) == 0 {
		return {}, false
	}
	for e in frame.field_styles {
		if e.id == id {
			return e, true
		}
	}
	return {}, false
}

// field_font_size_of returns the resolved explicit font size for id in frame.
// Fast-paths to false when frame has no field styles.
field_font_size_of :: proc "contextless" (frame: Frame, id: Object_Id) -> (size: f32, ok: bool) {
	if len(frame.field_styles) == 0 {
		return 0, false
	}
	for e in frame.field_styles {
		if e.id == id {
			return field_style_font_size(e)
		}
	}
	return 0, false
}
