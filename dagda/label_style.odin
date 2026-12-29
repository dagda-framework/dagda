package dagda

import "core:math"

// Color is an 8-bit-per-channel straight-alpha RGBA color.
Color :: struct {
	r, g, b, a: u8,
}

// Label_Box chooses whether a read-only label paints its panel.
Label_Box :: enum u8 {
	Box,  // the host's label fill and 1-point border
	None, // text only, over whatever is behind the label
}

// Label_H_Align is a paragraph's horizontal alignment. Justify (#323)
// stretches every soft-wrapped line of a paragraph to the full text width by
// widening its spaces, except the paragraph's last line, which sits at the
// paragraph's start edge (left, or right in a right-to-left paragraph), as
// does a line with no space to widen. Justify applies to styled text
// (sdlhost.App.styled_texts and the tables that give an element the styled
// layout); a plain single-line label treats it as Left.
Label_H_Align :: enum u8 {
	Left,
	Center,
	Right,
	Justify,
}

// Label_V_Align places a text block vertically in its box: at the top
// padding, centred, or (#323, appended last) at the bottom padding, so the
// last line's box ends where a .Top block's first line begins from the
// other edge. Editable fields take it through Field_Style.valign.
Label_V_Align :: enum u8 {
	Top,
	Middle,
	Bottom,
}

// Font_Weight picks the face a label or button draws its text with. The host
// measures and draws with the same face. Bold uses the UI font's bold sibling
// or variation (the face rich text uses for bold runs); a font without one
// falls back to its regular face. Medium and Semibold use the matching
// instance of a variable font; a font without them uses the nearest of its
// regular and bold faces.
Font_Weight :: enum u8 {
	Regular,
	Bold,
	Medium,
	Semibold,
}

// Label_Style is an optional per-element style for read-only Label
// rendering, supplied by ID through a borrowed table (sdlhost App.label_styles)
// so element definitions keep their existing shape. Every field is a Maybe: nil means "omitted", and an omitted
// field keeps the host's current default for that label. The zero value
// (all nil) paints exactly as before this field existed. Explicit values are
// honored independently, so setting only one field changes only that aspect.
//
// Host defaults for omitted fields:
//   box        .Box (fill and border)
//   color      the host's label text color
//   font_size  24 points scaled like other host text (clamped canvas scale)
//   align      single-line: centered (at least 12 points from the left edge)
//              with hard line breaks: .Left
//   valign     single-line: .Middle; with hard line breaks: .Top. .Bottom
//              (#323) sits the text block on the bottom padding; a block
//              taller than the box overflows above it
//   inset      16 points scaled like the omitted font size (at least 10
//              window points, 4 when zoomed), whether or not the box paints
//
// inset is the horizontal distance, in the same logical points as font_size,
// between each side of the label and its text: where .Left text starts and
// .Right text ends, the left/right padding of multiline lines, and the
// minimum left margin of single-line text with align omitted (which is 12
// points when inset is omitted). .Center ignores it, and the vertical padding
// is unchanged. measure_canvas_element sizes a label with the same inset, so
// inset = 0 with box = .None measures and paints a label flush with its text,
// such as a status bar item. A negative or non-finite inset is treated as
// omitted. Rich-text labels (App.styled_texts) keep the field padding.
//
// font_size is in logical points: canvas units for a canvas frame (it scales
// with the fitted canvas, unclamped) and window points for a flow frame. A
// value that is not a positive finite number is treated as omitted.
//
// The style applies only to read-only labels. Buttons, decorations and
// editable fields (App.text_edit targets) ignore it and paint as before.
Label_Style :: struct {
	box:       Maybe(Label_Box),
	color:     Maybe(Color),
	font_size: Maybe(f32),
	align:     Maybe(Label_H_Align),
	valign:    Maybe(Label_V_Align),
	inset:     Maybe(f32),
	// Text weight, appended last. nil keeps the regular face.
	weight:    Maybe(Font_Weight),
}

// label_style_is_set reports whether any field of the style is explicit.
label_style_is_set :: proc(s: Label_Style) -> bool {
	_, has_box := s.box.?
	_, has_color := s.color.?
	_, has_size := label_style_font_size(s)
	_, has_align := s.align.?
	_, has_valign := s.valign.?
	_, has_inset := label_style_inset(s)
	_, has_weight := s.weight.?
	return has_box || has_color || has_size || has_align || has_valign || has_inset || has_weight
}

// font_weight_bold reports whether an explicit weight asks for the bold face.
font_weight_bold :: proc "contextless" (w: Maybe(Font_Weight)) -> bool {
	v, ok := w.?
	return ok && (v == .Bold || v == .Semibold)
}

// label_style_font_size returns the explicit font size when it is a positive
// finite number.
label_style_font_size :: proc(s: Label_Style) -> (size: f32, ok: bool) {
	v, has := s.font_size.?
	if !has || !(v > 0) || math.is_inf(v) {
		return 0, false
	}
	return v, true
}

// Label_Style_Entry binds a style to a stable element ID.
Label_Style_Entry :: struct {
	id:    Object_Id,
	style: Label_Style,
}

// label_style_inset returns the explicit horizontal inset when it is a
// finite number of at least zero.
label_style_inset :: proc(s: Label_Style) -> (inset: f32, ok: bool) {
	v, has := s.inset.?
	if !has || !(v >= 0) || math.is_inf(v) {
		return 0, false
	}
	return v, true
}

// label_style_sanitize drops an invalid font_size or inset, leaving it omitted.
label_style_sanitize :: proc(s: Label_Style) -> Label_Style {
	out := s
	if _, ok := label_style_font_size(s); !ok {
		out.font_size = nil
	}
	if _, ok := label_style_inset(s); !ok {
		out.inset = nil
	}
	return out
}

// label_style_of returns the resolved style for id in frame, or the zero
// (all omitted) style. The host resolves the table once per rebuild: it keeps
// only read-only Label elements present in that frame, with a sanitized style
// that has at least one explicit field, and the first entry wins for an ID
// listed twice. Rendering and driver inspect both read this table.
label_style_of :: proc(frame: Frame, id: Object_Id) -> Label_Style {
	for entry in frame.label_styles {
		if entry.id == id {
			return entry.style
		}
	}
	return {}
}
