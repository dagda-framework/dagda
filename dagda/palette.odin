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
// fields, then this palette, then the host default for the system's light
// or dark appearance.
//
// Host chrome (#238): the menu bar, menus and submenus, dropdown and colour
// picker controls and their popups, and toggle buttons paint with the
// chrome_* and accent fields. Each one left nil derives from the fields
// above when the app sets those: chrome_surface from label_fill,
// chrome_border from label_border, chrome_text from label_text,
// chrome_highlight from field_selection, accent from field_focus_border
// (then focus_ring); dropdown triggers and Off toggles use the button_*
// colours. Colours the app picks for swatches are never themed. Tooltips
// and scrollbars keep their built-in colours.
Palette :: struct {
	background: Maybe(Color), // window clear colour of a flow (non-canvas) frame
	letterbox:  Maybe(Color), // outside the fitted canvas
	sheet:      Maybe(Color), // the fitted canvas itself

	label_text:   Maybe(Color), // read-only label text
	label_fill:   Maybe(Color), // read-only label box fill (Label_Box.Box)
	label_border: Maybe(Color), // read-only label box border and default unfocused field border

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

	// Host chrome (#238); see above for what each derives from when nil.
	chrome_bar:            Maybe(Color), // the menu bar strip; defaults to chrome_surface
	chrome_surface:        Maybe(Color), // menu, submenu, list and colour picker popups
	chrome_border:         Maybe(Color), // popup, menu bar and swatch outlines
	chrome_text:           Maybe(Color), // menu titles, items and options
	chrome_highlight:      Maybe(Color), // the hovered or keyboard row, an open menu title, an On toggle
	chrome_highlight_text: Maybe(Color), // text on chrome_highlight; defaults to chrome_text
	accent:                Maybe(Color), // selection marks, an open dropdown, On and Mixed toggle bars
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
// A dropdown or colour picker trigger (#238) takes the style's fill, hover,
// pressed, border (except while open, when the accent edge shows), text,
// corner_radius, font_size and inset (from the leading edge; the value
// always reads from there), falling back to the palette's chrome colours.
// A disabled trigger keeps its inert colours.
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
	return a || b || c || d || e || f || g || h || i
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
