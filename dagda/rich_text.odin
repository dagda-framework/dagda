package dagda

import "core:math"
import "core:unicode/utf8"

// Text_Style describes optional inline character formatting on a committed
// UTF-8 byte range. Omitted (nil) fields inherit the field's default style.
// font_size is in logical points (canvas units for a canvas frame, window
// points for a flow frame); non-positive or non-finite values are treated as
// omitted.
Text_Style :: struct {
	bold:      Maybe(bool),
	italic:    Maybe(bool),
	underline: Maybe(bool),
	font_size: Maybe(f32),
	color:     Maybe(Color),
}

// Text_Style_Span applies style to committed UTF-8 byte range [start, end).
// Both endpoints must satisfy 0 <= start < end <= len(text) and lie on
// grapheme cluster boundaries of the element's committed text. Invalid, empty,
// out-of-range, or mid-grapheme spans are ignored deterministically. When
// multiple valid spans overlap, later spans override earlier spans
// field-by-field (only explicit non-nil fields override).
Text_Style_Span :: struct {
	start: int,
	end:   int,
	style: Text_Style,
}

// Text_Paragraph_Align sets horizontal alignment for one hard-break paragraph
// (0-based index, split on '\n'). Invalid or out-of-range paragraph indices
// are ignored; later entries for the same paragraph win.
Text_Paragraph_Align :: struct {
	paragraph: int,
	align:     Label_H_Align,
}

// Styled_Text_Entry binds optional inline style spans and per-paragraph
// alignments to a stable Label element ID (editable or read-only).
//
// Storage lifetime: App.styled_texts, each entry's spans slice, and each
// entry's paragraph_aligns slice are borrowed under the host's slice-borrowing
// contract. Keep their backing arrays valid until sdlhost.run returns, and
// refresh entries only from the host-thread view/canvas builder. The host
// copies validated spans and alignments into frame-owned buffers on each
// rebuild. Leaving both spans and paragraph_aligns empty leaves a slot unbound
// (Object_Id 0 is valid).
Styled_Text_Entry :: struct {
	id:               Object_Id,
	spans:            []Text_Style_Span,
	paragraph_aligns: []Text_Paragraph_Align,
}

// text_style_font_size returns the explicit font size when positive and finite.
text_style_font_size :: proc(s: Text_Style) -> (size: f32, ok: bool) {
	v, has := s.font_size.?
	if !has || !(v > 0) || math.is_inf(v) {
		return 0, false
	}
	return v, true
}

// text_style_sanitize drops an invalid font_size, leaving it omitted.
text_style_sanitize :: proc(s: Text_Style) -> Text_Style {
	out := s
	if _, ok := text_style_font_size(s); !ok {
		out.font_size = nil
	}
	return out
}

// text_style_is_set reports whether at least one field of s is explicit.
text_style_is_set :: proc(s: Text_Style) -> bool {
	_, has_bold := s.bold.?
	_, has_italic := s.italic.?
	_, has_underline := s.underline.?
	_, has_size := text_style_font_size(s)
	_, has_color := s.color.?
	return has_bold || has_italic || has_underline || has_size || has_color
}

// text_style_span_valid reports whether span names a non-empty grapheme-aligned
// UTF-8 byte range inside text with at least one valid explicit style field.
text_style_span_valid :: proc(text: string, span: Text_Style_Span) -> bool {
	if !utf8.valid_string(text) {
		return false
	}
	if span.start < 0 || span.start >= span.end || span.end > len(text) {
		return false
	}
	if clamp_grapheme_boundary(text, span.start) != span.start {
		return false
	}
	if clamp_grapheme_boundary(text, span.end) != span.end {
		return false
	}
	return text_style_is_set(text_style_sanitize(span.style))
}

// label_h_align_valid reports whether a is one of the defined horizontal alignments.
label_h_align_valid :: proc(a: Label_H_Align) -> bool {
	return a == .Left || a == .Center || a == .Right
}

// styled_text_of returns the resolved Styled_Text_Entry for id in frame, or
// ({}, false) when the element uses plain unstyled text layout.
styled_text_of :: proc(frame: Frame, id: Object_Id) -> (entry: Styled_Text_Entry, ok: bool) {
	for item in frame.styled_texts {
		if item.id == id {
			return item, true
		}
	}
	return {}, false
}

// text_wraps reports whether the element soft-wraps its paragraphs into
// visual lines no wider than its text area (sdlhost.App.wrap_text_targets).
text_wraps :: proc(frame: Frame, id: Object_Id) -> bool {
	for item in frame.wrap_text_targets {
		if item == id {
			return true
		}
	}
	return false
}

// styled_text_align_of returns the resolved horizontal alignment for a
// hard-break paragraph index, or default_align if none was declared.
styled_text_align_of :: proc(entry: Styled_Text_Entry, paragraph: int, default_align: Label_H_Align = .Left) -> Label_H_Align {
	align := default_align
	for pa in entry.paragraph_aligns {
		if pa.paragraph == paragraph && label_h_align_valid(pa.align) {
			align = pa.align
		}
	}
	return align
}
