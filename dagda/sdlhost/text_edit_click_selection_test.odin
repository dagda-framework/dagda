#+test
package sdlhost

import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Unit tests for #458: double-click word selection, triple-click paragraph
// selection, and word/paragraph drag extension in editable text fields.

@(private = "file")
TE_Click_App :: struct {
	elements:     [8]dagda.Canvas_Element,
	editable:     [8]dagda.Object_Id,
	multiline:    [2]dagda.Object_Id,
	wrap:         [1]dagda.Object_Id,
	masked:       [2]dagda.Masked_Field,
	styled:       [1]dagda.Styled_Text_Entry,
	styled_spans: [1]dagda.Text_Style_Span,
	links:        [2]dagda.Text_Link,
}

TE_ID_SINGLE   :: dagda.Object_Id(10)
TE_ID_EMPTY    :: dagda.Object_Id(11)
TE_ID_MULTI    :: dagda.Object_Id(12)
TE_ID_RICH     :: dagda.Object_Id(13)
TE_ID_MASK_HID :: dagda.Object_Id(14)
TE_ID_MASK_REV :: dagda.Object_Id(15)
TE_ID_ATOMIC   :: dagda.Object_Id(16)
TE_ID_NARROW   :: dagda.Object_Id(17)

@(private = "file")
te_click_canvas :: proc(data: rawptr) -> dagda.Canvas {
	a := (^TE_Click_App)(data)
	a.elements = {
		{info = {id = TE_ID_SINGLE, role = "f.single"}, kind = .Label, text = "alpha beta gamma", bounds = {20, 20, 420, 40}},
		{info = {id = TE_ID_EMPTY, role = "f.empty"}, kind = .Label, text = "", bounds = {20, 70, 420, 40}},
		{info = {id = TE_ID_MULTI, role = "f.multi"}, kind = .Label, text = "first line words\nsecond para here\nthird para", bounds = {20, 120, 420, 120}},
		{info = {id = TE_ID_RICH, role = "f.rich"}, kind = .Label, text = "wrapping alpha beta gamma delta epsilon zeta\nnext paragraph", bounds = {20, 250, 200, 120}},
		{info = {id = TE_ID_MASK_HID, role = "f.mask_hid"}, kind = .Label, text = "secret pass word", bounds = {20, 380, 420, 40}},
		{info = {id = TE_ID_MASK_REV, role = "f.mask_rev"}, kind = .Label, text = "secret pass word", bounds = {20, 430, 420, 40}},
		{info = {id = TE_ID_ATOMIC, role = "f.atomic"}, kind = .Label, text = "hi @alice_smith and @bob", bounds = {20, 480, 420, 40}},
		{info = {id = TE_ID_NARROW, role = "f.narrow"}, kind = .Label, text = "alpha beta gamma delta epsilon", bounds = {20, 522, 160, 36}},
	}
	return {size = {480, 560}, elements = a.elements[:]}
}

@(private = "file")
te_click_setup :: proc(t: ^testing.T, h: ^Host, a: ^TE_Click_App) -> bool {
	a^ = {
		editable  = {TE_ID_SINGLE, TE_ID_EMPTY, TE_ID_MULTI, TE_ID_RICH, TE_ID_MASK_HID, TE_ID_MASK_REV, TE_ID_ATOMIC, TE_ID_NARROW},
		multiline = {TE_ID_MULTI, TE_ID_RICH},
		wrap      = {TE_ID_RICH},
		masked = {
			{id = TE_ID_MASK_HID, revealed = false},
			{id = TE_ID_MASK_REV, revealed = true},
		},
		styled_spans = {
			{start = 9, end = 14, style = {bold = true}},
		},
		links = {
			{id = TE_ID_ATOMIC, start = 3, end = 15, kind = .Entity, action_id = 9001},
			{id = TE_ID_ATOMIC, start = 20, end = 24, kind = .Entity, action_id = 9002},
		},
	}
	a.styled[0] = {id = TE_ID_RICH, spans = a.styled_spans[:]}

	h^ = {
		viewport = {480, 560},
		app = App{
			title                  = "Text Edit Click Selection Test",
			width                  = 480,
			height                 = 560,
			user_data              = a,
			canvas                 = te_click_canvas,
			text_edit              = {enabled = true},
			editable_text_targets  = a.editable[:],
			multiline_text_targets = a.multiline[:],
			wrap_text_targets      = a.wrap[:],
			masked_fields          = a.masked[:],
			styled_texts           = a.styled[:],
			text_links             = a.links[:],
		},
	}
	// Click positions are computed for DEFAULT_FONT_PATHS metrics.
	if !testing.expect(t, font_init_ex(&h.font, false, ui_font = .System)) {
		return false
	}
	if !testing.expect(t, host_rebuild_frame(h)) {
		return false
	}
	return true
}

@(private = "file")
te_click_teardown :: proc(h: ^Host) {
	delete(h.masked_fields)
	delete(h.styled_texts)
	delete(h.styled_text_spans)
	delete(h.styled_text_aligns)
	inline_text_destroy(&h.inline_text)
	text_edit_destroy(&h.text_edit)
	dagda.frame_destroy(&h.frame)
	dagda.frame_destroy(&h.driver_frame)
	font_destroy(&h.font)
}

@(private = "file")
te_single_x_for_byte :: proc(h: ^Host, id: dagda.Object_Id, byte_off: int) -> (x, y: f32) {
	el, _ := dagda.find(h.frame, id)
	text_x, _, px := text_edit_layout(h.frame, el.bounds, el.zoomed, id)
	sx := text_edit_scroll_x(&h.text_edit, id)
	adv := font_measure_width(&h.font, el.text[:byte_off], px)
	return text_x - sx + adv, el.bounds.y + el.bounds.height * 0.5
}

@(private = "file")
te_send_mouse :: proc(h: ^Host, ev_type: sdl.EventType, x, y: f32, clicks: u8 = 1, mods: Key_Mods = {}) {
	ev: sdl.Event
	ev.type = ev_type
	if ev_type == .MOUSE_MOTION {
		ev.motion.x = x
		ev.motion.y = y
	} else {
		ev.button.button = sdl.BUTTON_LEFT
		ev.button.x = x
		ev.button.y = y
		ev.button.clicks = clicks
		if mods != {} {
			ev.button.which = scoped_mods_mouse_id(mods)
		}
	}
	_ = host_dispatch_mouse_event(h, &ev)
}

@(private = "file")
te_selected_text :: proc(h: ^Host, id: dagda.Object_Id) -> string {
	el, ok := dagda.find(h.frame, id)
	if !ok {
		return ""
	}
	s, e := dagda.selection_bounds(&h.text_edit.session)
	return el.text[s:e]
}

@(test)
test_text_edit_double_triple_click_and_drag_single_line :: proc(t: ^testing.T) {
	a: TE_Click_App
	h: Host
	if !te_click_setup(t, &h, &a) {
		return
	}
	defer te_click_teardown(&h)

	// Measure coordinates inside "alpha", "beta", and "gamma" in "alpha beta gamma".
	// Specifically test right half of last letter 'a' of "alpha" (byte 4..5) so
	// char_offset is verified (caret offset would round to space at byte 5).
	x_a4, y := te_single_x_for_byte(&h, TE_ID_SINGLE, 4)
	x_a5, _ := te_single_x_for_byte(&h, TE_ID_SINGLE, 5)
	x_alpha_right_edge := x_a4 + (x_a5 - x_a4) * 0.8

	x_beta_lo, _ := te_single_x_for_byte(&h, TE_ID_SINGLE, 6)
	x_beta_hi, _ := te_single_x_for_byte(&h, TE_ID_SINGLE, 10)
	x_beta_mid := (x_beta_lo + x_beta_hi) * 0.5

	x_gamma_lo, _ := te_single_x_for_byte(&h, TE_ID_SINGLE, 11)
	x_gamma_hi, _ := te_single_x_for_byte(&h, TE_ID_SINGLE, 16)
	x_gamma_mid := (x_gamma_lo + x_gamma_hi) * 0.5

	// 1. Unfocused field: click 1 focuses, click 2 selects "alpha" even on right half of 'a'.
	te_send_mouse(&h, .MOUSE_BUTTON_DOWN, x_alpha_right_edge, y, 1)
	te_send_mouse(&h, .MOUSE_BUTTON_UP, x_alpha_right_edge, y, 1)
	testing.expect(t, h.text_edit.focused)
	testing.expect_value(t, h.text_edit.active_id, TE_ID_SINGLE)
	testing.expect_value(t, te_selected_text(&h, TE_ID_SINGLE), "")

	te_send_mouse(&h, .MOUSE_BUTTON_DOWN, x_alpha_right_edge, y, 2)
	te_send_mouse(&h, .MOUSE_BUTTON_UP, x_alpha_right_edge, y, 2)
	testing.expect_value(t, te_selected_text(&h, TE_ID_SINGLE), "alpha")

	// 2. Triple-click selects whole value in single-line field.
	te_send_mouse(&h, .MOUSE_BUTTON_DOWN, x_alpha_right_edge, y, 3)
	te_send_mouse(&h, .MOUSE_BUTTON_UP, x_alpha_right_edge, y, 3)
	testing.expect_value(t, te_selected_text(&h, TE_ID_SINGLE), "alpha beta gamma")

	// 3. Quadruple-click cycles back to plain caret; 5 -> word; 6 -> paragraph.
	te_send_mouse(&h, .MOUSE_BUTTON_DOWN, x_beta_mid, y, 4)
	te_send_mouse(&h, .MOUSE_BUTTON_UP, x_beta_mid, y, 4)
	testing.expect_value(t, te_selected_text(&h, TE_ID_SINGLE), "")

	te_send_mouse(&h, .MOUSE_BUTTON_DOWN, x_beta_mid, y, 5)
	te_send_mouse(&h, .MOUSE_BUTTON_UP, x_beta_mid, y, 5)
	testing.expect_value(t, te_selected_text(&h, TE_ID_SINGLE), "beta")

	te_send_mouse(&h, .MOUSE_BUTTON_DOWN, x_beta_mid, y, 6)
	te_send_mouse(&h, .MOUSE_BUTTON_UP, x_beta_mid, y, 6)
	testing.expect_value(t, te_selected_text(&h, TE_ID_SINGLE), "alpha beta gamma")

	// 4. Double-click on "beta" and drag forward to "gamma", then backward to "alpha":
	//    must extend by whole words while keeping "beta" selected.
	te_send_mouse(&h, .MOUSE_BUTTON_DOWN, x_beta_mid, y, 2)
	testing.expect_value(t, te_selected_text(&h, TE_ID_SINGLE), "beta")
	te_send_mouse(&h, .MOUSE_MOTION, x_gamma_mid, y)
	testing.expect_value(t, te_selected_text(&h, TE_ID_SINGLE), "beta gamma")
	te_send_mouse(&h, .MOUSE_MOTION, x_alpha_right_edge, y)
	testing.expect_value(t, te_selected_text(&h, TE_ID_SINGLE), "alpha beta")
	// Dragging back onto "beta" restores just "beta".
	te_send_mouse(&h, .MOUSE_MOTION, x_beta_mid, y)
	testing.expect_value(t, te_selected_text(&h, TE_ID_SINGLE), "beta")
	te_send_mouse(&h, .MOUSE_BUTTON_UP, x_beta_mid, y, 2)

	// 5. Shift+click keeps extending from existing anchor (even if clicks == 2).
	x_a0, _ := te_single_x_for_byte(&h, TE_ID_SINGLE, 0)
	te_send_mouse(&h, .MOUSE_BUTTON_DOWN, x_a0, y, 1)
	te_send_mouse(&h, .MOUSE_BUTTON_UP, x_a0, y, 1)
	te_send_mouse(&h, .MOUSE_BUTTON_DOWN, x_a5, y, 2, {.Shift})
	te_send_mouse(&h, .MOUSE_BUTTON_UP, x_a5, y, 2, {.Shift})
	testing.expect_value(t, h.text_edit.session.anchor, 0)
	testing.expect_value(t, h.text_edit.session.caret, 5)

	// 6. Click past the end of the line: double-click selects last word, triple-click whole line.
	el, _ := dagda.find(h.frame, TE_ID_SINGLE)
	x_past_end := el.bounds.x + el.bounds.width - 6
	te_send_mouse(&h, .MOUSE_BUTTON_DOWN, x_past_end, y, 2)
	te_send_mouse(&h, .MOUSE_BUTTON_UP, x_past_end, y, 2)
	testing.expect_value(t, te_selected_text(&h, TE_ID_SINGLE), "gamma")

	te_send_mouse(&h, .MOUSE_BUTTON_DOWN, x_past_end, y, 3)
	te_send_mouse(&h, .MOUSE_BUTTON_UP, x_past_end, y, 3)
	testing.expect_value(t, te_selected_text(&h, TE_ID_SINGLE), "alpha beta gamma")

	// 7. Empty field: double- and triple-click stay at (0, 0) safely.
	empty_el, _ := dagda.find(h.frame, TE_ID_EMPTY)
	te_send_mouse(&h, .MOUSE_BUTTON_DOWN, empty_el.bounds.x + 20, empty_el.bounds.y + 20, 2)
	te_send_mouse(&h, .MOUSE_BUTTON_UP, empty_el.bounds.x + 20, empty_el.bounds.y + 20, 2)
	testing.expect_value(t, h.text_edit.active_id, TE_ID_EMPTY)
	testing.expect_value(t, h.text_edit.session.anchor, 0)
	testing.expect_value(t, h.text_edit.session.caret, 0)
	te_send_mouse(&h, .MOUSE_BUTTON_DOWN, empty_el.bounds.x + 20, empty_el.bounds.y + 20, 3)
	te_send_mouse(&h, .MOUSE_BUTTON_UP, empty_el.bounds.x + 20, empty_el.bounds.y + 20, 3)
	testing.expect_value(t, h.text_edit.session.anchor, 0)
	testing.expect_value(t, h.text_edit.session.caret, 0)

	// 8. Direct double-click on an unfocused field still focuses and selects the word.
	_ = text_edit_blur(&h.text_edit, h.ime_window)
	testing.expect(t, !h.text_edit.focused)
	te_send_mouse(&h, .MOUSE_BUTTON_DOWN, x_beta_mid, y, 2)
	te_send_mouse(&h, .MOUSE_BUTTON_UP, x_beta_mid, y, 2)
	testing.expect(t, h.text_edit.focused)
	testing.expect_value(t, h.text_edit.active_id, TE_ID_SINGLE)
	testing.expect_value(t, te_selected_text(&h, TE_ID_SINGLE), "beta")
}

@(test)
test_text_edit_multiline_and_rich_word_paragraph_selection :: proc(t: ^testing.T) {
	a: TE_Click_App
	h: Host
	if !te_click_setup(t, &h, &a) {
		return
	}
	defer te_click_teardown(&h)

	// Plain multiline field: "first line words\nsecond para here\nthird para"
	mel, _ := dagda.find(h.frame, TE_ID_MULTI)
	text_x, first_y, px, line_h, _, _ := text_edit_multiline_layout(h.frame, mel.bounds, mel.zoomed, TE_ID_MULTI)
	y_line0 := first_y + line_h * 0.5
	y_line1 := first_y + line_h * 1.5
	y_line2 := first_y + line_h * 2.5

	// Double-click "para" on line 1 ("second para here").
	x_para := text_x + font_measure_width(&h.font, "second pa", px)
	te_send_mouse(&h, .MOUSE_BUTTON_DOWN, x_para, y_line1, 2)
	te_send_mouse(&h, .MOUSE_BUTTON_UP, x_para, y_line1, 2)
	testing.expect_value(t, te_selected_text(&h, TE_ID_MULTI), "para")

	// Triple-click on line 1 selects only paragraph 1 (excluding '\n').
	te_send_mouse(&h, .MOUSE_BUTTON_DOWN, x_para, y_line1, 3)
	testing.expect_value(t, te_selected_text(&h, TE_ID_MULTI), "second para here")

	// Drag down into paragraph 2 -> extends through end of paragraph 2.
	te_send_mouse(&h, .MOUSE_MOTION, text_x + 12, y_line2)
	testing.expect_value(t, te_selected_text(&h, TE_ID_MULTI), "second para here\nthird para")

	// Drag up into paragraph 0 -> flips backward while keeping paragraph 1 selected.
	te_send_mouse(&h, .MOUSE_MOTION, text_x + 12, y_line0)
	testing.expect_value(t, te_selected_text(&h, TE_ID_MULTI), "first line words\nsecond para here")
	te_send_mouse(&h, .MOUSE_BUTTON_UP, text_x + 12, y_line0, 3)

	// Rich wrapped field: "wrapping alpha beta gamma delta epsilon zeta\nnext paragraph"
	rel, _ := dagda.find(h.frame, TE_ID_RICH)
	rich, has_rich := dagda.styled_text_of(h.frame, TE_ID_RICH)
	testing.expect(t, has_rich)
	layout := styled_text_layout_build(&h.font, h.frame, rel.bounds, rel.text, rich, LABEL_TEXT_COLOR)
	defer styled_text_layout_destroy(&layout)
	testing.expect(t, len(layout.lines) >= 3) // first paragraph wraps onto >=2 visual lines

	// Double-click the bold word "alpha" (bytes 9..14) via layout geometry.
	alpha_x := layout.text_x + font_measure_width(&h.font, "wrapping al", layout.base_px)
	alpha_y := layout.first_line_y + layout.lines[0].y + layout.lines[0].height * 0.5
	te_send_mouse(&h, .MOUSE_BUTTON_DOWN, alpha_x, alpha_y, 2)
	te_send_mouse(&h, .MOUSE_BUTTON_UP, alpha_x, alpha_y, 2)
	testing.expect_value(t, h.text_edit.active_id, TE_ID_RICH)
	testing.expect_value(t, te_selected_text(&h, TE_ID_RICH), "alpha")

	// Triple-click on visual line 1 (still inside the first hard-break paragraph)
	// selects the whole first hard-break paragraph across its wrapped lines.
	wrapped_y := layout.first_line_y + layout.lines[1].y + layout.lines[1].height * 0.5
	te_send_mouse(&h, .MOUSE_BUTTON_DOWN, layout.text_x + 10, wrapped_y, 3)
	te_send_mouse(&h, .MOUSE_BUTTON_UP, layout.text_x + 10, wrapped_y, 3)
	testing.expect_value(t, h.text_edit.active_id, TE_ID_RICH)
	testing.expect_value(t, te_selected_text(&h, TE_ID_RICH), "wrapping alpha beta gamma delta epsilon zeta")
}

@(test)
test_text_edit_masked_field_hides_word_boundaries :: proc(t: ^testing.T) {
	a: TE_Click_App
	h: Host
	if !te_click_setup(t, &h, &a) {
		return
	}
	defer te_click_teardown(&h)

	// Hidden masked field: "secret pass word" — double-click MUST select the whole
	// value rather than exposing word boundaries, and dragging must keep all of it.
	hid, _ := dagda.find(h.frame, TE_ID_MASK_HID)
	hx := hid.bounds.x + 30
	hy := hid.bounds.y + hid.bounds.height * 0.5
	te_send_mouse(&h, .MOUSE_BUTTON_DOWN, hx, hy, 2)
	testing.expect_value(t, te_selected_text(&h, TE_ID_MASK_HID), "secret pass word")
	te_send_mouse(&h, .MOUSE_MOTION, hx + 60, hy)
	testing.expect_value(t, te_selected_text(&h, TE_ID_MASK_HID), "secret pass word")
	te_send_mouse(&h, .MOUSE_BUTTON_UP, hx + 60, hy, 2)

	// Revealed masked field: double-click behaves normally and selects one word.
	rx_lo, ry := te_single_x_for_byte(&h, TE_ID_MASK_REV, 7)
	rx_hi, _ := te_single_x_for_byte(&h, TE_ID_MASK_REV, 11)
	te_send_mouse(&h, .MOUSE_BUTTON_DOWN, (rx_lo + rx_hi) * 0.5, ry, 2)
	te_send_mouse(&h, .MOUSE_BUTTON_UP, (rx_lo + rx_hi) * 0.5, ry, 2)
	testing.expect_value(t, te_selected_text(&h, TE_ID_MASK_REV), "pass")
}

@(test)
test_text_edit_atomic_range_and_ime_click_selection :: proc(t: ^testing.T) {
	a: TE_Click_App
	h: Host
	if !te_click_setup(t, &h, &a) {
		return
	}
	defer te_click_teardown(&h)

	// Atomic field: "hi @alice_smith and @bob" where "@alice_smith" is [3, 15) and "@bob" is [20, 24).
	// Double-clicking on '@' (start of entity) OR inside "alice" selects all of "@alice_smith".
	x_at, y := te_single_x_for_byte(&h, TE_ID_ATOMIC, 3)
	x_a, _ := te_single_x_for_byte(&h, TE_ID_ATOMIC, 4)
	x_mid, _ := te_single_x_for_byte(&h, TE_ID_ATOMIC, 10)
	x_and, _ := te_single_x_for_byte(&h, TE_ID_ATOMIC, 17)

	te_send_mouse(&h, .MOUSE_BUTTON_DOWN, (x_at + x_a) * 0.5, y, 2)
	te_send_mouse(&h, .MOUSE_BUTTON_UP, (x_at + x_a) * 0.5, y, 2)
	testing.expect_value(t, te_selected_text(&h, TE_ID_ATOMIC), "@alice_smith")

	te_send_mouse(&h, .MOUSE_BUTTON_DOWN, x_mid, y, 2)
	te_send_mouse(&h, .MOUSE_BUTTON_UP, x_mid, y, 2)
	testing.expect_value(t, te_selected_text(&h, TE_ID_ATOMIC), "@alice_smith")

	// Double-click on "and" and drag backward into the middle of "@alice_smith":
	// selection must include all of "@alice_smith", never landing inside it.
	te_send_mouse(&h, .MOUSE_BUTTON_DOWN, x_and, y, 2)
	testing.expect_value(t, te_selected_text(&h, TE_ID_ATOMIC), "and")
	te_send_mouse(&h, .MOUSE_MOTION, x_mid, y)
	testing.expect_value(t, te_selected_text(&h, TE_ID_ATOMIC), "@alice_smith and")
	te_send_mouse(&h, .MOUSE_BUTTON_UP, x_mid, y, 2)

	// Double-click past end of line ending in "@bob" selects all of "@bob".
	ael, _ := dagda.find(h.frame, TE_ID_ATOMIC)
	te_send_mouse(&h, .MOUSE_BUTTON_DOWN, ael.bounds.x + ael.bounds.width - 4, y, 2)
	te_send_mouse(&h, .MOUSE_BUTTON_UP, ael.bounds.x + ael.bounds.width - 4, y, 2)
	testing.expect_value(t, te_selected_text(&h, TE_ID_ATOMIC), "@bob")

	// IME composition: a double-click during active composition in the same field
	// cancels composition cleanly; clicking another field while composing is ignored.
	sx_lo, sy := te_single_x_for_byte(&h, TE_ID_SINGLE, 6)
	sx_hi, _ := te_single_x_for_byte(&h, TE_ID_SINGLE, 10)
	te_send_mouse(&h, .MOUSE_BUTTON_DOWN, sx_lo, sy, 1)
	te_send_mouse(&h, .MOUSE_BUTTON_UP, sx_lo, sy, 1)
	testing.expect_value(t, dagda.begin_composition(&h.text_edit.session, "ni", 2, 0), dagda.Edit_Error.None)
	testing.expect(t, dagda.is_composing(&h.text_edit.session))

	// Double-click on a different field while composing leaves focus & preedit untouched.
	te_send_mouse(&h, .MOUSE_BUTTON_DOWN, x_mid, y, 2)
	te_send_mouse(&h, .MOUSE_BUTTON_UP, x_mid, y, 2)
	testing.expect_value(t, h.text_edit.active_id, TE_ID_SINGLE)
	testing.expect(t, dagda.is_composing(&h.text_edit.session))

	// Double-click on the composing field itself cancels composition.
	te_send_mouse(&h, .MOUSE_BUTTON_DOWN, (sx_lo + sx_hi) * 0.5, sy, 2)
	te_send_mouse(&h, .MOUSE_BUTTON_UP, (sx_lo + sx_hi) * 0.5, sy, 2)
	testing.expect(t, !dagda.is_composing(&h.text_edit.session))
	testing.expect_value(t, te_selected_text(&h, TE_ID_SINGLE), "beta")
}

// Double-clicking a word cut off at the field's right edge scrolls the field to
// show its end, so the pointer is then over the next word. A tiny movement
// before the release must keep the word; a deliberate drag still extends.
@(test)
test_text_edit_double_click_at_clipped_edge_ignores_jitter :: proc(t: ^testing.T) {
	a: TE_Click_App
	h: Host
	if !te_click_setup(t, &h, &a) {
		return
	}
	defer te_click_teardown(&h)

	el, _ := dagda.find(h.frame, TE_ID_NARROW)
	vis := text_edit_visible_rect(h.frame, el.bounds, el.zoomed)
	edge := vis.x + vis.width
	// The word cut off by the right edge, pressed just inside that edge.
	word, next: string
	word_lo: int
	words := []string{"alpha", "beta", "gamma", "delta", "epsilon"}
	at := 0
	for w, i in words {
		lo, _ := te_single_x_for_byte(&h, TE_ID_NARROW, at)
		hi, _ := te_single_x_for_byte(&h, TE_ID_NARROW, at + len(w))
		if lo < edge - 3 && hi > edge + 3 && i + 1 < len(words) {
			word, next, word_lo = w, words[i + 1], at
		}
		at += len(w) + 1
	}
	if !testing.expect(t, word != "", "the fixture needs a word cut off at the right edge") {
		return
	}
	x := edge - 2
	y := el.bounds.y + el.bounds.height * 0.5

	te_send_mouse(&h, .MOUSE_BUTTON_DOWN, x, y, 2)
	testing.expect_value(t, te_selected_text(&h, TE_ID_NARROW), word)
	testing.expect(t, text_edit_scroll_x(&h.text_edit, TE_ID_NARROW) > 0, "the press must scroll the field for this test to mean anything")
	te_send_mouse(&h, .MOUSE_MOTION, x + 1, y)
	testing.expect_value(t, te_selected_text(&h, TE_ID_NARROW), word)
	te_send_mouse(&h, .MOUSE_MOTION, x - 3, y + 2)
	testing.expect_value(t, te_selected_text(&h, TE_ID_NARROW), word)
	te_send_mouse(&h, .MOUSE_BUTTON_UP, x + 1, y, 2)
	testing.expect_value(t, te_selected_text(&h, TE_ID_NARROW), word)
	testing.expect(t, !h.text_edit.dragging)

	// A deliberate drag past the edge still adds the next word. Start again from
	// an unscrolled field.
	_ = text_edit_blur(&h.text_edit, h.ime_window)
	delete_key(&h.text_edit.scroll_offsets, TE_ID_NARROW)
	te_send_mouse(&h, .MOUSE_BUTTON_DOWN, x, y, 2)
	testing.expect_value(t, te_selected_text(&h, TE_ID_NARROW), word)
	te_send_mouse(&h, .MOUSE_MOTION, edge + 20, y)
	s, e := dagda.selection_bounds(&h.text_edit.session)
	testing.expect_value(t, s, word_lo)
	testing.expect(t, e >= word_lo + len(word) + 1 + len(next), "a deliberate drag must extend by whole words")
	te_send_mouse(&h, .MOUSE_BUTTON_UP, edge + 20, y, 2)
}
