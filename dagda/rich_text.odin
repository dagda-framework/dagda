package dagda

import "core:math"
import "core:slice"
import "core:unicode/utf8"

// Text_Style describes optional inline character formatting on a committed
// UTF-8 byte range. Omitted (nil) fields inherit the field's default style.
// font_size is in logical points (canvas units for a canvas frame, window
// points for a flow frame); non-positive or non-finite values are treated as
// omitted.
//
// font_family names a font family for the run, such as "DejaVu Serif"
// (#219). It is matched without regard to case, and ignoring surrounding
// spaces, against the families the app registers (sdlhost.App.font_families),
// then against the system's installed families (fontconfig, Core Text or
// the Windows font registry).
//
//   - Omitted, or blank: the run inherits the element's default family
//     (sdlhost.App.text_families), or the host's UI font without one.
//   - Named but not found: the run uses the host's UI font directly, NOT the
//     element's default family.
//
// In every case characters the chosen face cannot draw come from the UI
// font's fallback chain, so text never goes missing. Bold and italic pick
// the family's bold and italic faces, or its regular face when it has none.
// The string is borrowed like the span itself.
//
// background (#291) paints a highlight behind the run's glyphs, such as a
// find match or a highlighter pen. It never changes layout: wrapping, glyph
// positions, hit-testing and the caret are the same with or without it, so
// an app can change highlights on every rebuild (a find bar updating as the
// person types) without remeasuring text. It fills the same line boxes a
// selection fills, and an active selection paints on top of it. A later
// span with a fully transparent background (alpha 0) removes an earlier
// span's highlight from its range. Curved text (App.text_paths) does not
// paint backgrounds.
//
// background_radius and background_padding (#460) shape a background into a
// rounded, horizontally padded chip (such as an @mention) in logical points
// (finite values >= 0; negative or non-finite values are treated as omitted).
// Setting either field also centres the background vertically on the glyphs'
// ascender/descender rather than the line box, and joins pieces on the same
// visual line into one rounded shape. Both are paint-only: layout, wrapping,
// glyph positions, hit-testing, caret and selection geometry are unchanged.
// When neither is set, painting is unchanged.
//
// letter_spacing (#323) adds space after every grapheme cluster of the run,
// in logical points (scaled like font_size); a negative value tightens the
// text. It changes layout: measuring, wrapping, glyph positions,
// hit-testing, the caret, selection and IME composition all include it. A
// cluster's advance never goes below zero, however negative the value.
// Optional ligatures (liga, clig) are turned off in a run with a non-zero
// spacing, so the spacing lands between the letters a ligature would have
// joined. Zero or omitted keeps today's layout; non-finite values are
// treated as omitted.
//
// strikethrough (#342) paints a bar across the run's x-height; see
// docs/styled-text.md.
Text_Style :: struct {
	bold:               Maybe(bool),
	italic:             Maybe(bool),
	underline:          Maybe(bool),
	font_size:          Maybe(f32),
	color:              Maybe(Color),
	font_family:        Maybe(string),
	background:         Maybe(Color),
	strikethrough:      Maybe(bool),
	background_radius:  Maybe(f32),
	background_padding: Maybe(f32),
	letter_spacing:     Maybe(f32),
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

// text_style_font_family returns the explicit family when it is not blank.
text_style_font_family :: proc(s: Text_Style) -> (family: string, ok: bool) {
	v, has := s.font_family.?
	if !has || len(text_family_trim(v)) == 0 {
		return "", false
	}
	return text_family_trim(v), true
}

// text_family_trim strips the ASCII spaces and tabs around a family name.
text_family_trim :: proc(name: string) -> string {
	a, b := 0, len(name)
	for a < b && (name[a] == ' ' || name[a] == '\t') { a += 1 }
	for b > a && (name[b - 1] == ' ' || name[b - 1] == '\t') { b -= 1 }
	return name[a:b]
}

// text_style_background_radius returns the explicit corner radius when it is a
// finite number of at least zero.
text_style_background_radius :: proc(s: Text_Style) -> (radius: f32, ok: bool) {
	v, has := s.background_radius.?
	if !has || !(v >= 0) || math.is_inf(v) {
		return 0, false
	}
	return v, true
}

// text_style_background_padding returns the explicit horizontal padding when
// it is a finite number of at least zero.
text_style_background_padding :: proc(s: Text_Style) -> (padding: f32, ok: bool) {
	v, has := s.background_padding.?
	if !has || !(v >= 0) || math.is_inf(v) {
		return 0, false
	}
	return v, true
}

// text_style_letter_spacing returns the explicit letter spacing in points
// when it is finite (zero included: an explicit zero overrides an earlier
// span's spacing).
text_style_letter_spacing :: proc(s: Text_Style) -> (spacing: f32, ok: bool) {
	v, has := s.letter_spacing.?
	if !has || math.is_nan(v) || math.is_inf(v) {
		return 0, false
	}
	return v, true
}

// text_style_sanitize drops invalid numeric fields (non-positive/non-finite
// font_size, negative/non-finite background_radius or background_padding) or a
// blank font_family, leaving them omitted, and trims the family name.
text_style_sanitize :: proc(s: Text_Style) -> Text_Style {
	out := s
	if _, ok := text_style_font_size(s); !ok {
		out.font_size = nil
	}
	if f, ok := text_style_font_family(s); ok {
		out.font_family = f
	} else {
		out.font_family = nil
	}
	if _, ok := text_style_background_radius(s); !ok {
		out.background_radius = nil
	}
	if _, ok := text_style_background_padding(s); !ok {
		out.background_padding = nil
	}
	if _, ok := text_style_letter_spacing(s); !ok {
		out.letter_spacing = nil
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
	_, has_family := text_style_font_family(s)
	_, has_background := s.background.?
	_, has_strike := s.strikethrough.?
	_, has_bg_radius := text_style_background_radius(s)
	_, has_bg_padding := text_style_background_padding(s)
	_, has_spacing := text_style_letter_spacing(s)
	return has_bold || has_italic || has_underline || has_size || has_color || has_family || has_background || has_strike || has_bg_radius || has_bg_padding || has_spacing
}

// Text_Highlight is one resolved background range of styled text (#291, #460):
// committed UTF-8 bytes [start, end) painted with background. color is the
// explicit text colour over the whole range, or nil where the text uses the
// element's default colour. background_radius and background_padding carry the
// resolved chip corner radius and horizontal padding when set. Ranges are
// sorted, do not overlap, and are split wherever the background, explicit text
// colour, radius, or padding changes.
Text_Highlight :: struct {
	start:              int,
	end:                int,
	background:         Color,
	color:              Maybe(Color),
	background_radius:  Maybe(f32),
	background_padding: Maybe(f32),
}

// text_style_only_background reports whether s sets a background field
// (background, background_radius, or background_padding) and no field that
// affects the glyphs (bold, italic, underline, strikethrough, a valid font
// size, colour, a non-blank family or letter spacing). Such a span never changes a run's glyph
// style, so glyph layout skips it: its boundaries are not style boundaries.
text_style_only_background :: proc(s: Text_Style) -> bool {
	_, has_bg := s.background.?
	_, has_rad := text_style_background_radius(s)
	_, has_pad := text_style_background_padding(s)
	if !has_bg && !has_rad && !has_pad {
		return false
	}
	glyph := s
	glyph.background = nil
	glyph.background_radius = nil
	glyph.background_padding = nil
	return !text_style_is_set(text_style_sanitize(glyph))
}

// text_style_spans_have_background reports whether any span sets a
// background, so callers can skip highlight work for unhighlighted text.
text_style_spans_have_background :: proc(spans: []Text_Style_Span) -> bool {
	for sp in spans {
		if _, ok := sp.style.background.?; ok {
			return true
		}
	}
	return false
}

// text_highlights_resolve appends the highlight ranges of spans to out,
// applying the span override rule (a later span's explicit background or
// colour wins over an earlier one's). spans are expected to be validated
// (Frame.styled_texts holds validated spans). A range whose winning
// background is fully transparent is not a highlight. Costs nothing when no
// span sets a background. Otherwise, for n spans that set a background or a
// colour, O(n log n + n*k), where k is the most of them covering any one
// byte: the sort, plus a scan of the spans covering each boundary. Disjoint
// find matches (k <= 2, with a colour span over each) are O(n log n).
// Scratch memory comes from scratch and is freed before returning.
text_highlights_resolve :: proc(spans: []Text_Style_Span, out: ^[dynamic]Text_Highlight, scratch := context.allocator) {
	if !text_style_spans_have_background(spans) {
		return
	}
	first := len(out)
	Event :: struct {
		pos:   int,
		index: int,
	}
	events := make([dynamic]Event, 0, 2 * len(spans), scratch)
	defer delete(events)
	for sp, i in spans {
		_, has_bg := sp.style.background.?
		_, has_col := sp.style.color.?
		_, has_rad := text_style_background_radius(sp.style)
		_, has_pad := text_style_background_padding(sp.style)
		if (has_bg || has_col || has_rad || has_pad) && sp.start < sp.end {
			append(&events, Event{sp.start, i}, Event{sp.end, i})
		}
	}
	slice.sort_by(events[:], proc(a, b: Event) -> bool { return a.pos < b.pos })
	// Spans covering the current position, by index (the last one wins).
	active := make([dynamic]int, 0, 8, scratch)
	defer delete(active)
	maybe_f32_eq :: proc(a, b: Maybe(f32)) -> bool {
		va, ha := a.?
		vb, hb := b.?
		return ha == hb && (!ha || va == vb)
	}
	for e := 0; e < len(events); {
		pos := events[e].pos
		for e < len(events) && events[e].pos == pos {
			idx := events[e].index
			sp := spans[idx]
			if sp.start == pos {
				append(&active, idx)
			} else {
				for a, k in active {
					if a == idx {
						ordered_remove(&active, k)
						break
					}
				}
			}
			e += 1
		}
		if e >= len(events) || len(active) == 0 {
			continue
		}
		next := events[e].pos
		bg_idx, col_idx, rad_idx, pad_idx := -1, -1, -1, -1
		for a in active {
			if _, ok := spans[a].style.background.?; ok && a > bg_idx { bg_idx = a }
			if _, ok := spans[a].style.color.?; ok && a > col_idx { col_idx = a }
			if _, ok := text_style_background_radius(spans[a].style); ok && a > rad_idx { rad_idx = a }
			if _, ok := text_style_background_padding(spans[a].style); ok && a > pad_idx { pad_idx = a }
		}
		if bg_idx < 0 {
			continue
		}
		bg := spans[bg_idx].style.background.?
		if bg.a == 0 {
			continue
		}
		col: Maybe(Color)
		if col_idx >= 0 {
			col = spans[col_idx].style.color.?
		}
		rad: Maybe(f32)
		if rad_idx >= 0 {
			if r, ok := text_style_background_radius(spans[rad_idx].style); ok {
				rad = r
			}
		}
		pad: Maybe(f32)
		if pad_idx >= 0 {
			if p, ok := text_style_background_padding(spans[pad_idx].style); ok {
				pad = p
			}
		}
		if n := len(out); n > first {
			last := &out[n - 1]
			lc, lhas := last.color.?
			cc, chas := col.?
			if last.end == pos && last.background == bg && lhas == chas && (!lhas || lc == cc) &&
			   maybe_f32_eq(last.background_radius, rad) && maybe_f32_eq(last.background_padding, pad) {
				last.end = next
				continue
			}
		}
		append(out, Text_Highlight{
			start              = pos,
			end                = next,
			background         = bg,
			color              = col,
			background_radius  = rad,
			background_padding = pad,
		})
	}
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
	return a == .Left || a == .Center || a == .Right || a == .Justify
}

// Paragraph_Indent sets paragraph indents for one hard-break paragraph
// (0-based index, split on '\n') of the Label element id, in logical
// points: every wrapped line starts at left, and the first line starts
// at left + first_line (first_line may be negative, a hanging indent,
// whose first line then sits left of the rest). It lives in its own
// host table (App.paragraph_indents in sdlhost), NOT in
// Styled_Text_Entry, so existing positional Styled_Text_Entry literals
// are unchanged. Invalid entries (negative paragraph, negative left, or
// non-finite values) are ignored deterministically; when several valid
// entries name the same element and paragraph, the later one wins. The
// host clamps the first line's total indent to >= 0 at layout time.
//
// App ownership: entries are keyed by stable element ID and paragraph
// index only. The host does not track paragraph identity across text
// edits, so values round-trip unchanged through edits that do not
// renumber that paragraph; an app that inserts or deletes paragraphs
// before it reassigns the indices itself on its next rebuild.
Paragraph_Indent :: struct {
	id:         Object_Id,
	paragraph:  int,
	left:       f32,
	first_line: f32,
}

paragraph_indent_valid :: proc(e: Paragraph_Indent) -> bool {
	return e.paragraph >= 0 && e.left >= 0 &&
		!math.is_nan(e.left) && !math.is_inf(e.left) &&
		!math.is_nan(e.first_line) && !math.is_inf(e.first_line)
}

// paragraph_indent_of returns the indents declared for one paragraph of
// element id in the frame's resolved table, or ok=false when none.
paragraph_indent_of :: proc(frame: Frame, id: Object_Id, paragraph: int) -> (left, first_line: f32, ok: bool) {
	for e in frame.paragraph_indents {
		if e.id == id && e.paragraph == paragraph && paragraph_indent_valid(e) {
			left, first_line, ok = e.left, e.first_line, true
		}
	}
	return
}

// Paragraph_Spacing sets line and paragraph spacing for one hard-break
// paragraph (0-based index, split on '\n') of the Label element id (#323),
// following PowerPoint's paragraph settings:
//
//   - line_spacing is a multiple of the font's line height (1.0 single,
//     1.15, 1.5, 2.0, ...); each visual line of the paragraph, wrapped ones
//     included, is that many line heights below the one before. The extra
//     space goes above the line's text, so the first line of a paragraph
//     moves down too. Values below 1 tighten the lines (the first line of
//     the text never moves above the top of the text area). 0 means single
//     spacing; other values are clamped to [0.5, 10].
//   - space_before and space_after are logical points (scaled like
//     font_size) added above the paragraph's first line and below its last.
//     Space before the text's first paragraph and after its last are kept,
//     as in PowerPoint, so they move text in a fixed box.
//
// It lives in its own host table (App.paragraph_spacings in sdlhost), like
// Paragraph_Indent, so Styled_Text_Entry is unchanged. Invalid entries
// (negative paragraph, negative or non-finite values) are ignored; when
// several valid entries name the same element and paragraph, the later one
// wins. Paragraphs are tracked by index only, as for Paragraph_Indent.
Paragraph_Spacing :: struct {
	id:           Object_Id,
	paragraph:    int,
	line_spacing: f32,
	space_before: f32,
	space_after:  f32,
}

PARAGRAPH_LINE_SPACING_MIN :: f32(0.5)
PARAGRAPH_LINE_SPACING_MAX :: f32(10)

paragraph_spacing_valid :: proc(e: Paragraph_Spacing) -> bool {
	finite :: proc(v: f32) -> bool { return !math.is_nan(v) && !math.is_inf(v) }
	return e.paragraph >= 0 && finite(e.line_spacing) && finite(e.space_before) && finite(e.space_after) &&
		e.line_spacing >= 0 && e.space_before >= 0 && e.space_after >= 0
}

// paragraph_spacing_of returns the spacing declared for one paragraph of
// element id in the frame's resolved table: line_spacing as a multiple
// (1 when none or 0 was declared, otherwise clamped), space before and after
// in points (0 when none), and ok=false when no entry names the paragraph.
paragraph_spacing_of :: proc(frame: Frame, id: Object_Id, paragraph: int) -> (line_spacing, space_before, space_after: f32, ok: bool) {
	line_spacing = 1
	for e in frame.paragraph_spacings {
		if e.id == id && e.paragraph == paragraph && paragraph_spacing_valid(e) {
			line_spacing = e.line_spacing == 0 ? 1 : clamp(e.line_spacing, PARAGRAPH_LINE_SPACING_MIN, PARAGRAPH_LINE_SPACING_MAX)
			space_before, space_after, ok = e.space_before, e.space_after, true
		}
	}
	return
}

// Tab_Stop_Align is how the field after a tab aligns to a tab stop.
Tab_Stop_Align :: enum {
	Left,    // the field starts at the stop
	Center,  // the field is centered on the stop
	Right,   // the field ends at the stop
	Decimal, // the field's decimal separator sits at the stop
}

// Tab_Stop is one explicit stop, in logical points from the inline-start
// edge of the paragraph's indented line box (the right edge for RTL).
// decimal names the separator for .Decimal (0 means '.').
Tab_Stop :: struct {
	position: f32,
	align:    Tab_Stop_Align,
	decimal:  rune,
}

// Paragraph_Tabs binds tab stops to one paragraph of one element, in
// its own host table (App.paragraph_tab_stops), following the
// Paragraph_Indent pattern: Styled_Text_Entry is unchanged. stops is
// borrowed from the app until the host resolves it. default_interval
// (points, > 0) lays out fallback stops at every multiple of it when no
// explicit stop remains; zero means no fallback (the tab keeps its
// shaped width). Invalid entries (negative paragraph/position,
// non-finite, bad align) are ignored; later entries for the same
// element and paragraph replace earlier ones.
Paragraph_Tabs :: struct {
	id:               Object_Id,
	paragraph:        int,
	stops:            []Tab_Stop,
	default_interval: f32,
}

tab_stop_valid :: proc(e: Paragraph_Tabs) -> bool {
	if e.paragraph < 0 || math.is_nan(e.default_interval) || math.is_inf(e.default_interval) || e.default_interval < 0 {
		return false
	}
	for st in e.stops {
		if st.position < 0 || math.is_nan(st.position) || math.is_inf(st.position) {
			return false
		}
		if st.align != .Left && st.align != .Center && st.align != .Right && st.align != .Decimal {
			return false
		}
	}
	return true
}

// paragraph_tabs_of returns the resolved tab stops for one paragraph of
// element id, or ok=false when none were declared.
paragraph_tabs_of :: proc(frame: Frame, id: Object_Id, paragraph: int) -> (tabs: Paragraph_Tabs, ok: bool) {
	for e in frame.paragraph_tabs {
		if e.id == id && e.paragraph == paragraph && tab_stop_valid(e) {
			tabs, ok = e, true
		}
	}
	return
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

// Text_Family_Entry gives the Label element id a default font family (#219):
// runs without their own Text_Style.font_family, and text typed or composed
// with no family in its typing style, use it. family is borrowed like the
// table that holds it (sdlhost.App.text_families).
Text_Family_Entry :: struct {
	id:     Object_Id,
	family: string,
}

// text_family_of returns the default font family of element id in frame,
// trimmed, or "" when it has none.
text_family_of :: proc(frame: Frame, id: Object_Id) -> string {
	for e in frame.text_families {
		if e.id == id {
			return text_family_trim(e.family)
		}
	}
	return ""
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
