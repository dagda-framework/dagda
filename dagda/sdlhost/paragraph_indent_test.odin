#+test
package sdlhost

import "core:math"
import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Per-paragraph indents (#263, part 1): wrapped geometry, hanging
// indents, RTL mirroring, and indent-only invalidation at one revision.

PI_Field :: struct {
	text:     string,
	elements: [1]dagda.Canvas_Element,
	editable: [1]dagda.Object_Id,
	wrap:     [1]dagda.Object_Id,
	indents:  [1]dagda.Paragraph_Indent,
}

@(private = "file")
pi_canvas :: proc(d: rawptr) -> dagda.Canvas {
	f := (^PI_Field)(d)
	f.elements[0] = {info = {id = 1, role = "doc.body"}, kind = .Label, text = f.text, bounds = {20, 20, 440, 180}}
	return {size = {480, 220}, elements = f.elements[:]}
}

@(private = "file")
pi_host :: proc(t: ^testing.T, f: ^PI_Field, h: ^Host) -> bool {
	f.editable = {1}
	f.wrap = {1}
	h.viewport = {480, 220}
	h.app = App{
		title = "indents", width = 480, height = 220, user_data = f,
		canvas = pi_canvas,
		text_edit = {enabled = true, on_commit = proc(_: rawptr, _: dagda.Object_Id, _: string) -> bool { return true }},
		editable_text_targets = f.editable[:],
		multiline_text_targets = f.editable[:],
		wrap_text_targets = f.wrap[:],
		paragraph_indents = f.indents[:],
	}
	callback_host = h
	if !font_init(&h.font) {
		testing.expect(t, false, "font_init failed")
		return false
	}
	return host_rebuild_frame(h)
}

@(private = "file")
pi_destroy :: proc(h: ^Host) {
	callback_host = nil
	text_edit_destroy(&h.text_edit)
	delete(h.styled_texts)
	delete(h.styled_text_spans)
	delete(h.styled_text_aligns)
	delete(h.paragraph_indents)
	delete(h.toggle_buttons)
	delete(h.label_styles)
	delete(h.focus_scopes)
	delete(h.open_modals)
	dagda.frame_destroy(&h.driver_frame)
	dagda.frame_destroy(&h.frame)
	font_destroy(&h.font)
}

@(private = "file")
pi_layout :: proc(t: ^testing.T, h: ^Host) -> Styled_Text_Layout {
	rich, ok := dagda.styled_text_of(h.frame, 1)
	testing.expect(t, ok, "indents alone should synthesize a styled entry")
	el, _ := dagda.find(h.frame, 1)
	layout := styled_text_layout_build(&h.font, h.frame, el.bounds, el.text, rich, LABEL_TEXT_COLOR)
	return layout
}

@(test)
test_paragraph_indent_wrapped_geometry_and_invalidation :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) { return }
	defer sdl.Quit()
	f: PI_Field
	// Long enough to wrap at 440pt wide with a 36pt indent.
	f.text = "\u2022 Revenue grew strongly this quarter and kept growing across every region and segment we report"
	f.indents = {{id = 1, paragraph = 0, left = 36, first_line = -18}}
	h: Host
	defer pi_destroy(&h)
	if !pi_host(t, &f, &h) { return }

	layout := pi_layout(t, &h)
	defer styled_text_layout_destroy(&layout)
	testing.expect(t, len(layout.lines) >= 2, "expected a wrapped line")
	// Bullet (first line) at 36-18=18pt, wrapped lines at 36pt.
	testing.expect_value(t, layout.lines[0].origin_x, f32(18))
	testing.expect_value(t, layout.lines[1].origin_x, f32(36))
	for line in layout.lines[1:] {
		testing.expect(t, line.origin_x == 36)
		// A soft-wrapped line keeps its trailing space, which may hang past
		// the edge; its ink must fit.
		ink := strings.trim_right_space(line.display[line.byte_start:line.byte_end])
		testing.expect(t, line.origin_x + font_measure_width(&h.font, ink, line.max_px) <= layout.view_w + 0.5)
	}

	// Indent-only update at the same text revision: geometry must move
	// (the paragraph cache serves clusters, never origins).
	layout2 := pi_layout(t, &h)
	styled_text_layout_destroy(&layout2)
	f.indents = {{id = 1, paragraph = 0, left = 72, first_line = -18}}
	testing.expect(t, host_rebuild_frame(&h))
	layout3 := pi_layout(t, &h)
	defer styled_text_layout_destroy(&layout3)
	testing.expect_value(t, layout3.lines[0].origin_x, f32(54))
	testing.expect_value(t, layout3.lines[1].origin_x, f32(72))
}

@(test)
test_paragraph_indent_index_reassignment :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) { return }
	defer sdl.Quit()
	f: PI_Field
	f.text = "Styled paragraph follows"
	f.indents = {{id = 1, paragraph = 0, left = 36, first_line = 0}}
	h: Host
	defer pi_destroy(&h)
	if !pi_host(t, &f, &h) { return }
	// The app inserts a hard paragraph before the styled one and, owning
	// the assignment, moves its indent entry to the new index in the
	// same rebuild. The geometry must follow the styled paragraph, not
	// stick to the old index or leak onto the inserted one.
	f.text = "Inserted first\nStyled paragraph follows"
	f.indents = {{id = 1, paragraph = 1, left = 36, first_line = 0}}
	testing.expect(t, host_rebuild_frame(&h))
	layout := pi_layout(t, &h)
	defer styled_text_layout_destroy(&layout)
	testing.expect_value(t, len(layout.lines), 2)
	testing.expect_value(t, layout.lines[0].origin_x, f32(0))
	testing.expect_value(t, layout.lines[1].origin_x, f32(36))
}

@(test)
test_paragraph_indent_rtl_mirrored :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) { return }
	defer sdl.Quit()
	f: PI_Field
	// Short, unwrapped RTL text with explicit right alignment: a stable
	// proof that does not depend on which wrapped line is widest in a
	// given font. The indent mirrors to the right (inline-start) edge.
	f.text = "\u0645\u0631\u062d\u0628\u0627 \u0628\u0627\u0644\u0639\u0627\u0644\u0645"
	f.indents = {{id = 1, paragraph = 0, left = 0, first_line = 0}}
	h: Host
	defer pi_destroy(&h)
	if !pi_host(t, &f, &h) { return }
	aligns := [1]dagda.Text_Paragraph_Align{{paragraph = 0, align = .Right}}
	rich := dagda.Styled_Text_Entry{id = 1, paragraph_aligns = aligns[:]}
	el, _ := dagda.find(h.frame, 1)

	baseline := styled_text_layout_build(&h.font, h.frame, el.bounds, el.text, rich, LABEL_TEXT_COLOR)
	defer styled_text_layout_destroy(&baseline)
	testing.expect_value(t, len(baseline.lines), 1)
	base_edge := baseline.lines[0].origin_x + baseline.lines[0].width
	testing.expect(t, math.abs(base_edge - baseline.view_w) < 0.5, "unindented right edge should be the text area edge")

	f.indents = {{id = 1, paragraph = 0, left = 36, first_line = 0}}
	testing.expect(t, host_rebuild_frame(&h))
	indented := styled_text_layout_build(&h.font, h.frame, el.bounds, el.text, rich, LABEL_TEXT_COLOR)
	defer styled_text_layout_destroy(&indented)
	testing.expect_value(t, len(indented.lines), 1)
	edge := indented.lines[0].origin_x + indented.lines[0].width
	testing.expect(t, math.abs(edge - (base_edge - 36)) < 0.5, "RTL right edge should sit exactly 36pt in from baseline")
	testing.expect_value(t, indented.lines[0].origin_x, edge - indented.lines[0].width)
}
