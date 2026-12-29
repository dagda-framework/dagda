package dagda

import "core:math"

// Field_Box chooses whether an editable field paints its box (background fill,
// resting border, and focus border) (#397).
Field_Box :: enum u8 {
	Box,  // the host's field fill, resting border, and focus border (default)
	None, // no fill, no resting border, and no focus border (caret, selection, and preedit still show focus)
}

// Field_Style is an optional per-element style for an editable field (#355,
// #397), bound by stable element ID through a borrowed table (sdlhost
// App.field_styles, resolved into Frame.field_styles on each rebuild).
//
// Each style field is a Maybe; nil keeps the host default:
//   font_size      nil (or <= 0 / non-finite) keeps the legacy 24-point size
//                  scaled by the clamped text scale; a positive finite value
//                  is in logical points (canvas units on a canvas frame,
//                  scaled by the fitted canvas scale, or window points on a
//                  flow frame), matching Label_Style.font_size.
//   corner_radius  nil (or < 0 / non-finite) keeps sharp 90-degree corners;
//                  a finite value >= 0 is in logical points (canvas units on a
//                  canvas frame, matching Button_Style.corner_radius and
//                  Graphic.corner_radius). Zero paints sharp corners
//                  identically to nil. Positive radii round the background
//                  fill, resting border, focus border, and selection, and clip
//                  the caret and text to the rounded inner box.
//   box            nil or .Box paints the field fill, resting border, and
//                  focus border; .None paints none of those (including no
//                  default focus rectangle) so apps can place an editable
//                  field inside their own rounded container while the caret,
//                  selection highlight, and IME preedit still indicate focus.
//   valign         (#323) nil or .Top keeps text at the top padding; .Middle
//                  centres the text block and .Bottom sits it on the bottom
//                  padding, as a slide's text box anchors. It applies to
//                  fields laid out as rich text (an App.styled_texts entry,
//                  which may have no spans, wrapping, links, inline images,
//                  paragraph settings or a text family), while the text
//                  fits; text taller than the field starts at the top and
//                  scrolls as before. Other fields keep .Top. Caret, selection, hit-testing, IME
//                  and accessibility bounds follow the anchored text.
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
	id:            Object_Id,
	font_size:     Maybe(f32),
	corner_radius: Maybe(f32),
	box:           Maybe(Field_Box),
	// Corner curve style (#441), appended last.
	corner_style:  Corner_Style,
	// Vertical anchoring of rich text (#323), appended last.
	valign:        Maybe(Label_V_Align),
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

// field_style_corner_radius returns the explicit corner radius when it is a
// finite number of at least zero.
field_style_corner_radius :: proc "contextless" (s: Field_Style) -> (radius: f32, ok: bool) {
	v, has := s.corner_radius.?
	if !has || !(v >= 0) || math.is_inf(v) {
		return 0, false
	}
	return v, true
}

// field_style_is_set reports whether any optional field of s has a valid value.
field_style_is_set :: proc "contextless" (s: Field_Style) -> bool {
	_, has_size := field_style_font_size(s)
	_, has_radius := field_style_corner_radius(s)
	_, has_box := s.box.?
	_, has_valign := s.valign.?
	return has_size || has_radius || has_box || s.corner_style != .Circular || has_valign
}

// field_style_sanitize drops an invalid font_size or corner_radius, leaving it
// omitted.
field_style_sanitize :: proc "contextless" (s: Field_Style) -> Field_Style {
	out := s
	if _, ok := field_style_font_size(s); !ok {
		out.font_size = nil
	}
	if _, ok := field_style_corner_radius(s); !ok {
		out.corner_radius = nil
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

// field_corner_radius_of returns the resolved explicit corner radius for id in
// frame. Fast-paths to false when frame has no field styles.
field_corner_radius_of :: proc "contextless" (frame: Frame, id: Object_Id) -> (radius: f32, ok: bool) {
	if len(frame.field_styles) == 0 {
		return 0, false
	}
	for e in frame.field_styles {
		if e.id == id {
			return field_style_corner_radius(e)
		}
	}
	return 0, false
}

// field_box_of returns the resolved box mode for id in frame, defaulting to
// .Box when omitted. Fast-paths to .Box when frame has no field styles.
field_box_of :: proc "contextless" (frame: Frame, id: Object_Id) -> Field_Box {
	if len(frame.field_styles) == 0 {
		return .Box
	}
	for e in frame.field_styles {
		if e.id == id {
			return e.box.? or_else .Box
		}
	}
	return .Box
}
