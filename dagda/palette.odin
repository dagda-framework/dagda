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
// keep their built-in colours, except that a tooltip on
// chrome_popup_surface (#313) takes the chrome text and border colours.
// Scrollbars (#340) follow scrollbar_track / scrollbar_thumb /
// scrollbar_thumb_active, deriving from the palette when nil and keeping the
// built-in appearance colours when no palette sets them.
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

	// Appended in v0.10.0 (#243): a disabled button (Element.disabled), for
	// the parts its Button_Style does not set (see Button_Style for the
	// order). nil keeps the host's inert colours for the current appearance.
	button_disabled_fill:   Maybe(Color),
	button_disabled_border: Maybe(Color),
	button_disabled_text:   Maybe(Color),

	// Appended in v0.17.0 (#310): a drop shadow under host popups (menus,
	// submenus, dropdown lists, the colour picker, the spelling menu, the
	// command palette and tooltips), in logical points. nil paints none.
	// Popups are drawn inside the window, so their shadows stop at its edge.
	popup_shadow: Maybe(Shadow),

	// Appended in v0.17.0 (#313): surfaces (#312) for host chrome. nil keeps
	// the flat chrome colours above. chrome_bar_surface paints the menu bar;
	// chrome_popup_surface paints menus, submenus, dropdown lists, the colour
	// picker popup, tooltips, KeyTip badges and the command palette;
	// chrome_highlight_surface paints the hovered or keyboard row and an open
	// or KeyTip-focused menu title. A popup surface's own shadow, when set,
	// replaces popup_shadow for those popups. High contrast ignores all three
	// and paints the flat colours. See docs/host-chrome.md.
	chrome_bar_surface:       Maybe(Surface),
	chrome_popup_surface:     Maybe(Surface),
	chrome_highlight_surface: Maybe(Surface),

	// Appended in v0.18.0 (#340): scrollbars. nil derives from the palette's
	// field_background / chrome_surface, chrome_border / label_border, and
	// accent when set, or keeps the host's built-in colours for the current
	// appearance (legacy dark colours when dark or headless).
	scrollbar_track:        Maybe(Color),
	scrollbar_thumb:        Maybe(Color),
	scrollbar_thumb_active: Maybe(Color), // thumb while dragging

	// Appended (#449): the system title bar, so it matches the app's theme
	// (see docs/host-chrome.md). nil leaves the system's colour; while all
	// three are nil the title bar is not touched at all.
	//   title_bar:        the bar's background (Windows 11; macOS through a
	//                     transparent title bar). Its lightness also picks
	//                     light or dark window buttons and title text
	//                     (Windows 10 and 11 dark mode, macOS appearance).
	//   title_bar_text:   the title (Windows 11); defaults to white on a dark
	//                     title_bar and black on a light one.
	//   title_bar_border: the 1-pixel window border (Windows 11).
	title_bar:        Maybe(Color),
	title_bar_text:   Maybe(Color),
	title_bar_border: Maybe(Color),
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
//
// A disabled button (Element.disabled, #243) never shows hover or pressed
// fills. Its colours, most specific first:
//   fill:   disabled_fill, else (an ordinary button only) this style's fill,
//           else Palette.button_disabled_fill, else the host's inert fill;
//   border: disabled_border, else (an ordinary button only) this style's
//           border, else Palette.button_disabled_border, else the inert one;
//   text:   disabled_text, else Palette.button_disabled_text, else the
//           host's inert text (also the trigger's chevron).
// So a styled ordinary button keeps its face (a transparent toolbar button
// stays transparent) and only its text dims, while a disabled dropdown or
// colour picker trigger shows the inert look unless the style sets
// disabled_*. The inert colours follow the appearance and palette (see
// docs/host-chrome.md).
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
	// Surfaces (#312), appended so earlier fields keep their order. A nil
	// hover_surface defaults to surface and a nil pressed_surface to hover's,
	// unless that state sets its own colour above (see button_surface_for). Normal and a
	// toggled On or Mixed button share surface. pressed_offset shifts the
	// painted face while pressed; nil leaves it in place. disabled_surface
	// and pressed_offset are not a face (see button_style_face_is_set).
	surface:          Maybe(Surface),
	hover_surface:    Maybe(Surface),
	pressed_surface:  Maybe(Surface),
	disabled_surface: Maybe(Surface),
	pressed_offset:   Maybe(Point),
	// Corner curve style (#441), appended last so earlier fields keep their order.
	corner_style:       Corner_Style,
	// Optional vector icon drawn inside the button (#442), appended last.
	icon_image_id:      u64,
	icon_size:          f32,          // logical points; <= 0 defaults to 16
	icon_tint:          Maybe(Color), // defaults to button text colour
	icon_hover_tint:    Maybe(Color), // defaults to icon_tint
	icon_disabled_tint: Maybe(Color), // defaults to button disabled_text colour
	// Text weight (see Font_Weight), appended last. nil keeps the regular face.
	weight:             Maybe(Font_Weight),
	// icon_trailing puts the icon after the text instead of before it, as
	// for a "Continue →" button. Ignored for an icon-only button.
	icon_trailing:      bool,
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
	_, m := s.surface.?
	_, n := s.hover_surface.?
	_, o := s.pressed_surface.?
	_, p := s.disabled_surface.?
	_, q := s.pressed_offset.?
	_, r := s.icon_tint.?
	_, u := s.icon_hover_tint.?
	_, v := s.icon_disabled_tint.?
	_, w := s.weight.?
	return a || b || c || d || e || f || g || h || i || j || k || l || m || n || o || p || q ||
		s.icon_image_id != 0 || r || u || v || w
}

// button_style_face_is_set reports whether any face/surface field (excluding
// disabled_* colours, pressed_offset, and icon_* fields) is explicit. A style
// that sets only icon_* or disabled_* fields leaves an unstyled button or
// toggle keeping its native face while still painting the icon.
button_style_face_is_set :: proc(s: Button_Style) -> bool {
	t := s
	t.disabled_fill, t.disabled_border, t.disabled_text = nil, nil, nil
	t.disabled_surface = nil
	t.pressed_offset = nil
	t.icon_image_id = 0
	t.icon_size = 0
	t.icon_tint, t.icon_hover_tint, t.icon_disabled_tint = nil, nil, nil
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
