package dagda

// Palette overrides the colours the host paints with when an element or
// table says nothing more specific: the window background, the canvas sheet
// and letterbox, read-only labels, buttons, the keyboard focus ring and
// editable fields. Every field is a Maybe: nil keeps the host's built-in
// (dark) colour, so the zero value paints exactly as before this existed.
//
// An app passes one through sdlhost.App.palette (a borrowed pointer it may
// rewrite on the host thread, then request a rebuild, to switch themes live).
// The dagda/controls package builds one from its theme tokens.
//
// Precedence, most specific first: a per-element table (Label_Style,
// Button_Style, sdlhost Field_Editing_Colors), then App.editing_colors for
// fields, then this palette, then the host default. Toggle buttons, menus,
// popups, tooltips and scrollbars keep their built-in colours.
Palette :: struct {
	background: Maybe(Color), // window clear colour of a flow (non-canvas) frame
	letterbox:  Maybe(Color), // outside the fitted canvas
	sheet:      Maybe(Color), // the fitted canvas itself

	label_text:   Maybe(Color), // read-only label text
	label_fill:   Maybe(Color), // read-only label box fill (Label_Box.Box)
	label_border: Maybe(Color), // read-only label box border

	button_fill:    Maybe(Color),
	button_hover:   Maybe(Color),
	button_pressed: Maybe(Color),
	button_border:  Maybe(Color),
	button_text:    Maybe(Color),

	focus_ring: Maybe(Color),

	field_text:         Maybe(Color),
	field_background:   Maybe(Color),
	field_caret:        Maybe(Color),
	field_selection:    Maybe(Color),
	field_focus_border: Maybe(Color),

	// Appended in v0.10.0 (#243): a disabled button (Element.disabled), for
	// the parts its Button_Style does not set (see Button_Style for the
	// order). nil keeps the host's muted defaults.
	button_disabled_fill:   Maybe(Color),
	button_disabled_border: Maybe(Color),
	button_disabled_text:   Maybe(Color),
}

// Button_Style is an optional per-element look for a .Button, bound by ID
// through a borrowed table (sdlhost App.button_styles), like Label_Style is
// for labels. Each field is a Maybe; nil keeps the palette or host default.
//
// A button with an explicit style paints only what the style and palette
// say: a fill whose alpha is 0 paints nothing (so shapes drawn before the
// button show through and the button still takes the click), a border whose
// alpha is 0 is not drawn, and a toggle button's built-in state colours and
// bar are replaced by the style (the control draws its own indicator).
// Dropdown and colour picker buttons ignore the style.
//
// A disabled button (Element.disabled) never shows hover or pressed fills.
// Its colours, most specific first:
//   fill:   disabled_fill, else this style's fill, else
//           Palette.button_disabled_fill, else the host's muted fill;
//   border: disabled_border, else this style's border, else
//           Palette.button_disabled_border, else the host's muted border;
//   text:   disabled_text, else Palette.button_disabled_text, else the
//           host's muted text.
// So a styled button keeps its face (a transparent toolbar button stays
// transparent) and only its text dims, unless it sets disabled_* itself.
Button_Style :: struct {
	fill:          Maybe(Color),
	hover:         Maybe(Color), // fill while hovered; defaults to fill
	pressed:       Maybe(Color), // fill while pressed; defaults to hover
	border:        Maybe(Color),
	text:          Maybe(Color),
	corner_radius: Maybe(f32),   // logical points (canvas units on a canvas)
	font_size:     Maybe(f32),   // logical points; default 18, scaled like other button text
	align:         Maybe(Label_H_Align), // default .Center
	inset:         Maybe(f32),   // leading/trailing text inset for .Left/.Right, default 12
	disabled_fill:   Maybe(Color), // fill while disabled; see above for the defaults
	disabled_border: Maybe(Color),
	disabled_text:   Maybe(Color),
}

Button_Style_Entry :: struct {
	id:    Object_Id,
	style: Button_Style,
}

// button_style_is_set reports whether any field of the style is explicit.
button_style_is_set :: proc(s: Button_Style) -> bool {
	_, a := s.fill.?
	_, b := s.hover.?
	_, c := s.pressed.?
	_, d := s.border.?
	_, e := s.text.?
	_, f := s.corner_radius.?
	_, g := s.font_size.?
	_, h := s.align.?
	_, i := s.inset.?
	_, j := s.disabled_fill.?
	_, k := s.disabled_border.?
	_, l := s.disabled_text.?
	return a || b || c || d || e || f || g || h || i || j || k || l
}

// button_style_face_is_set reports whether any field other than the
// disabled_* colours is explicit. A style that sets only disabled colours
// leaves the enabled button painting exactly as an unstyled one.
button_style_face_is_set :: proc(s: Button_Style) -> bool {
	t := s
	t.disabled_fill, t.disabled_border, t.disabled_text = nil, nil, nil
	return button_style_is_set(t)
}

// button_style_of returns the resolved style for id in frame, or the zero
// (all omitted) style. The host keeps, per rebuild, the first entry with an
// explicit field for each .Button present in the frame.
button_style_of :: proc(frame: Frame, id: Object_Id) -> (Button_Style, bool) {
	for entry in frame.button_styles {
		if entry.id == id {
			return entry.style, true
		}
	}
	return {}, false
}
