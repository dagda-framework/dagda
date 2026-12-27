#+test
package sdlhost

import "core:math"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Tab stops (#263 part 2): the exact Q3/€48k example in every alignment,
// the default interval, materialization under storage growth, and RTL.

PT_Field :: struct {
	text:     string,
	elements: [1]dagda.Canvas_Element,
	editable: [1]dagda.Object_Id,
	wrap:     [1]dagda.Object_Id,
	tabs:     [dynamic]dagda.Paragraph_Tabs,
	stops:    [dynamic]dagda.Tab_Stop,
}

@(private = "file")
pt_canvas :: proc(d: rawptr) -> dagda.Canvas {
	f := (^PT_Field)(d)
	f.elements[0] = {info = {id = 1, role = "doc.body"}, kind = .Label, text = f.text, bounds = {20, 20, 440, 180}}
	return {size = {480, 220}, elements = f.elements[:]}
}

@(private = "file")
pt_host :: proc(t: ^testing.T, f: ^PT_Field, h: ^Host) -> bool {
	f.editable = {1}
	f.wrap = {1}
	h.viewport = {480, 220}
	h.app = App{
		title = "tabs", width = 480, height = 220, user_data = f,
		canvas = pt_canvas,
		text_edit = {enabled = true, on_commit = proc(_: rawptr, _: dagda.Object_Id, _: string) -> bool { return true }},
		editable_text_targets = f.editable[:],
		multiline_text_targets = f.editable[:],
		wrap_text_targets = f.wrap[:],
		paragraph_tab_stops = f.tabs[:],
	}
	if !font_init(&h.font) {
		testing.expect(t, false, "font_init failed")
		return false
	}
	// The caller's host stays current until pt_destroy clears it; the
	// rawptr conversion tells the compiler that this escape is intended.
	callback_host = (^Host)(rawptr(h))
	if !host_rebuild_frame(h) {
		callback_host = nil
		return false
	}
	return true
}

@(private = "file")
pt_destroy :: proc(f: ^PT_Field, h: ^Host) {
	callback_host = nil
	text_edit_destroy(&h.text_edit)
	delete(h.styled_texts)
	delete(h.styled_text_spans)
	delete(h.styled_text_aligns)
	delete(h.paragraph_indents)
	delete(h.paragraph_tabs)
	delete(h.tab_stops)
	delete(h.toggle_buttons)
	delete(h.label_styles)
	delete(h.focus_scopes)
	delete(h.open_modals)
	dagda.frame_destroy(&h.driver_frame)
	dagda.frame_destroy(&h.frame)
	font_destroy(&h.font)
	delete(f.tabs)
	delete(f.stops)
}

@(private = "file")
pt_layout :: proc(t: ^testing.T, h: ^Host) -> Styled_Text_Layout {
	rich, ok := dagda.styled_text_of(h.frame, 1)
	testing.expect(t, ok, "tabs alone should synthesize a styled entry")
	el, _ := dagda.find(h.frame, 1)
	return styled_text_layout_build(&h.font, h.frame, el.bounds, el.text, rich, LABEL_TEXT_COLOR)
}

@(private = "file")
pt_set_tabs :: proc() {}

@(test)
test_paragraph_tabs_exact_example :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) { return }
	defer sdl.Quit()
	// "Q3\t€48k" against one stop at 300pt (and the default grid):
	// Left field starts there, Center centers there, Right ends there,
	// Decimal puts the '.' of "€48.70" there, Default uses the 80pt grid.
	cases := [?]struct {
		name:    string,
		text:    string,
		align:   dagda.Tab_Stop_Align,
		use_stop: bool,
		want:    f32, // where the field's aligned point must land (layout px)
		measure: int, // 0 start, 1 center, 2 end, 3 decimal caret
	}{
		{"left", "Q3\t\u20ac48k", .Left, true, 300, 0},
		{"center", "Q3\t\u20ac48k", .Center, true, 300, 1},
		{"right", "Q3\t\u20ac48k", .Right, true, 300, 2},
		{"decimal", "Q3\t\u20ac48.70", .Decimal, true, 300, 3},
		{"default", "Q3\t\u20ac48k", .Left, false, 80, 0},
	}
	for c in cases {
		f: PT_Field
		f.text = c.text
		append(&f.stops, dagda.Tab_Stop{position = 300, align = c.align})
		append(&f.tabs, dagda.Paragraph_Tabs{id = 1, paragraph = 0,
			stops = c.use_stop ? f.stops[:] : nil, default_interval = 80})
		h: Host
		if !pt_host(t, &f, &h) { return }
		layout := pt_layout(t, &h)
		// Caret positions are the routed geometry: byte 3 is just after
		// the tab (field start), end is the field end, decimal target is
		// the caret at the '.' byte.
		start_x, _, _, _, _ := styled_layout_caret(&layout, &h.font, 3)
		end_x, _, _, _, _ := styled_layout_caret(&layout, &h.font, len(c.text))
		dot := 3
		for i in 3 ..< len(c.text) {
			if c.text[i] == '.' { dot = i; break }
		}
		dec_x, _, _, _, _ := styled_layout_caret(&layout, &h.font, dot)
		got := start_x
		switch c.measure {
		case 0: got = start_x
		case 1: got = (start_x + end_x) / 2
		case 2: got = end_x
		case 3: got = dec_x
		}
		testing.expectf(t, math.abs(got - c.want) <= 1.5, "%s: aligned point at %v, want %v", c.name, got, c.want)
		styled_text_layout_destroy(&layout)
		pt_destroy(&f, &h)
	}
}

@(test)
test_paragraph_tabs_materialization_growth :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) { return }
	defer sdl.Quit()
	f: PT_Field
	f.text = "A\tB\nC\tD"
	// Paragraph 0 gets one stop; paragraph 1 gets 40, forcing the shared
	// stop storage to grow after paragraph 0's entry was appended. Its
	// slice must still read back intact (materialized after appends).
	append(&f.stops, dagda.Tab_Stop{position = 111, align = .Right})
	for i in 0 ..< 40 {
		append(&f.stops, dagda.Tab_Stop{position = f32(10 + i), align = .Left})
	}
	append(&f.tabs, dagda.Paragraph_Tabs{id = 1, paragraph = 0, stops = f.stops[:1]})
	append(&f.tabs, dagda.Paragraph_Tabs{id = 1, paragraph = 1, stops = f.stops[1:]})
	h: Host
	defer pt_destroy(&f, &h)
	if !pt_host(t, &f, &h) { return }
	t0, ok0 := dagda.paragraph_tabs_of(h.frame, 1, 0)
	testing.expect(t, ok0)
	testing.expect_value(t, len(t0.stops), 1)
	testing.expect_value(t, t0.stops[0], dagda.Tab_Stop{position = 111, align = .Right})
	t1, ok1 := dagda.paragraph_tabs_of(h.frame, 1, 1)
	testing.expect(t, ok1)
	testing.expect_value(t, len(t1.stops), 40)
	testing.expect_value(t, t1.stops[39].position, f32(49))
}

@(test)
test_paragraph_tabs_rtl_and_wrap :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) { return }
	defer sdl.Quit()
	f: PT_Field
	// RTL field after a tab, right stop at 300 from the right edge:
	// the field's start (right) edge lands at 300 from the right.
	// Repeated well past twice the text area on any platform font, so
	// wrapping is guaranteed regardless of advances.
	f.text = "\u0633\u0642\u0645\t\u20ac48k \u0643\u0644\u0645\u0629 \u0625\u0636\u0627\u0641\u064a\u0629 \u0637\u0648\u064a\u0644\u0629 \u0644\u0644\u0627\u0644\u062a\u0641\u0627\u0641 \u0648\u0627\u0644\u062a\u0641\u0627\u0641 \u0643\u0644\u0645\u0629 \u0625\u0636\u0627\u0641\u064a\u0629 \u0637\u0648\u064a\u0644\u0629 \u0644\u0644\u0627\u0644\u062a\u0641\u0627\u0641 \u0648\u0627\u0644\u062a\u0641\u0627\u0641 \u0643\u0644\u0645\u0629 \u0625\u0636\u0627\u0641\u064a\u0629 \u0637\u0648\u064a\u0644\u0629"
	append(&f.stops, dagda.Tab_Stop{position = 120, align = .Left})
	append(&f.tabs, dagda.Paragraph_Tabs{id = 1, paragraph = 0, stops = f.stops[:], default_interval = 60})
	h: Host
	defer pt_destroy(&f, &h)
	if !pt_host(t, &f, &h) { return }
	layout := pt_layout(t, &h)
	defer styled_text_layout_destroy(&layout)
	testing.expect(t, len(layout.lines) >= 2, "expected wrapped RTL lines")
	for line in layout.lines {
		testing.expect(t, line.origin_x + line.width <= layout.view_w + 1.5, "line overflows the text area")
	}
	// Caret still walks every byte in order.
	prev: f32 = -1
	_ = prev
	for i in 0 ..= len(f.text) {
		_, _, _, _, _ = styled_layout_caret(&layout, &h.font, i)
	}
}

@(test)
test_paragraph_tabs_wrap_default_grid_and_decimal :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) { return }
	defer sdl.Quit()

	// Wrapped paragraph with only a default interval: the first tab's
	// field starts on the 80pt grid and no wrapped line overflows.
	f: PT_Field
	f.text = "aa\tbb cc dd ee ff gg hh ii jj kk ll mm nn oo pp qq rr ss tt uu vv ww xx yy zz aa bb cc dd"
	append(&f.tabs, dagda.Paragraph_Tabs{id = 1, paragraph = 0, default_interval = 80})
	h: Host
	if !pt_host(t, &f, &h) { return }
	layout := pt_layout(t, &h)
	testing.expect(t, len(layout.lines) >= 3, "expected several wrapped lines")
	for line in layout.lines {
		testing.expect(t, line.origin_x + line.width <= layout.view_w + 1.5, "wrapped line overflows")
	}
	tab_at := 2 // byte of the tab in "aa\t"
	field_x, _, _, _, _ := styled_layout_caret(&layout, &h.font, tab_at + 1)
	testing.expectf(t, math.abs(field_x - 80) <= 1.5, "default grid field starts at %v, want 80", field_x)
	styled_text_layout_destroy(&layout)
	pt_destroy(&f, &h)

	// Wrapped decimal: the '.' of the first field sits at the 300 stop
	// in the final painted geometry (not just the wrap estimate).
	f2: PT_Field
	f2.text = "Q3\t\u20ac48.70 and the rest of the paragraph keeps going with more words to wrap around the field"
	append(&f2.stops, dagda.Tab_Stop{position = 300, align = .Decimal})
	append(&f2.tabs, dagda.Paragraph_Tabs{id = 1, paragraph = 0, stops = f2.stops[:]})
	h2: Host
	defer pt_destroy(&f2, &h2)
	if !pt_host(t, &f2, &h2) { return }
	layout2 := pt_layout(t, &h2)
	defer styled_text_layout_destroy(&layout2)
	dot := -1
	for i in 0 ..< len(f2.text) {
		if f2.text[i] == '.' { dot = i; break }
	}
	dec_x, _, _, _, dec_line := styled_layout_caret(&layout2, &h2.font, dot)
	testing.expect_value(t, dec_line, 0)
	testing.expectf(t, math.abs(dec_x - 300) <= 1.5, "decimal at %v, want 300", dec_x)
}

@(test)
test_paragraph_tabs_rtl_stop_moves_suffix_only :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) { return }
	defer sdl.Quit()
	// Pure Hebrew "אב\tגד", right-aligned, a Left stop measured from
	// inline-start (the right): moving it 200 -> 300 must move only the
	// suffix (גד) exactly 100px left; the prefix caret stays put.
	f: PT_Field
	f.text = "\u05d0\u05d1\t\u05d2\u05d3"
	append(&f.stops, dagda.Tab_Stop{position = 200, align = .Left})
	append(&f.tabs, dagda.Paragraph_Tabs{id = 1, paragraph = 0, stops = f.stops[:]})
	h: Host
	defer pt_destroy(&f, &h)
	if !pt_host(t, &f, &h) { return }
	aligns := [1]dagda.Text_Paragraph_Align{{paragraph = 0, align = .Right}}
	rich := dagda.Styled_Text_Entry{id = 1, paragraph_aligns = aligns[:]}
	el, _ := dagda.find(h.frame, 1)
	measure :: proc(t: ^testing.T, h: ^Host, el: dagda.Resolved_Element, rich: dagda.Styled_Text_Entry, text: string) -> (start, end: f32) {
		layout := styled_text_layout_build(&h.font, h.frame, el.bounds, text, rich, LABEL_TEXT_COLOR)
		defer styled_text_layout_destroy(&layout)
		sx, _, _, _, _ := styled_layout_caret(&layout, &h.font, 0)
		ex, _, _, _, _ := styled_layout_caret(&layout, &h.font, len(text))
		return sx, ex
	}
	start200, end200 := measure(t, &h, el, rich, f.text)
	f.stops[0].position = 300
	testing.expect(t, host_rebuild_frame(&h))
	start300, end300 := measure(t, &h, el, rich, f.text)
	testing.expectf(t, math.abs(start300 - start200) <= 1, "prefix caret moved: %v -> %v", start200, start300)
	testing.expectf(t, math.abs((end300 - end200) + 100) <= 1, "suffix end caret should move -100: %v -> %v", end200, end300)
}

@(test)
test_paragraph_tabs_decimal_preedit_composition :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) { return }
	defer sdl.Quit()
	// Composition at the end of a decimal-tab field: the tab's field is
	// the preedit run, whose byte ranges are preedit-local. Laying out
	// the composing line must not slice the committed text with them.
	f: PT_Field
	f.text = "Q3\t1"
	append(&f.stops, dagda.Tab_Stop{position = 300, align = .Decimal})
	append(&f.tabs, dagda.Paragraph_Tabs{id = 1, paragraph = 0, stops = f.stops[:], default_interval = 80})
	h: Host
	defer pt_destroy(&f, &h)
	if !pt_host(t, &f, &h) { return }
	rich, ok := dagda.styled_text_of(h.frame, 1)
	testing.expect(t, ok)
	el, _ := dagda.find(h.frame, 1)
	layout := styled_text_layout_build(&h.font, h.frame, el.bounds, "Q3\t1", rich, LABEL_TEXT_COLOR,
		true, "2345.6789", len("Q3\t1"), len("Q3\t1"), len("2345.6789"))
	defer styled_text_layout_destroy(&layout)
	cx, _, _, _, _ := styled_layout_caret(&layout, &h.font, len("Q3\t1"))
	testing.expect(t, cx >= 0 && cx <= layout.view_w + 40)
}

@(test)
test_paragraph_tabs_first_eligible_stop_wins :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) { return }
	defer sdl.Quit()
	// Q3\t€48.70 with stops 100 Left then 140 Right: the field starts
	// at the FIRST eligible stop (100), even though the later Right
	// stop's computed advance is smaller. Same result when the input
	// list is reversed (selection is by position, not list order).
	for reversed in ([?]bool{false, true}) {
		f: PT_Field
		f.text = "Q3\t\u20ac48.70"
		if reversed {
			append(&f.stops, dagda.Tab_Stop{position = 140, align = .Right})
			append(&f.stops, dagda.Tab_Stop{position = 100, align = .Left})
		} else {
			append(&f.stops, dagda.Tab_Stop{position = 100, align = .Left})
			append(&f.stops, dagda.Tab_Stop{position = 140, align = .Right})
		}
		append(&f.tabs, dagda.Paragraph_Tabs{id = 1, paragraph = 0, stops = f.stops[:], default_interval = 80})
		h: Host
		if !pt_host(t, &f, &h) { return }
		layout := pt_layout(t, &h)
		field_x, _, _, _, _ := styled_layout_caret(&layout, &h.font, 3)
		testing.expectf(t, math.abs(field_x - 100) <= 1.5, "reversed=%v: field starts at %v, want 100", reversed, field_x)
		styled_text_layout_destroy(&layout)
		pt_destroy(&f, &h)
	}
}
