#+test
package sdlhost

import "core:math"
import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// Vertical anchoring (#323): Label_V_Align.Bottom for labels and
// Field_Style.valign (Top, Middle, Bottom) for editable rich-text fields, in
// the shared styled layout that draws, hit-tests and places the caret.

@(private = "file")
TA_FIELD :: dagda.Object_Id(1)
@(private = "file")
TA_LABEL :: dagda.Object_Id(2)
@(private = "file")
TA_LINK :: dagda.Object_Id(50)

@(private = "file")
TA_App :: struct {
	field_text:   string,
	label_text:   string,
	elements:     [2]dagda.Canvas_Element,
	editable:     [1]dagda.Object_Id,
	wrap:         [2]dagda.Object_Id,
	spans:        [1]dagda.Text_Style_Span,
	styled:       [2]dagda.Styled_Text_Entry,
	n_styled:     int,
	field_styles: [1]dagda.Field_Style,
	label_styles: [1]dagda.Label_Style_Entry,
	links:        [1]dagda.Text_Link,
	plain_field:  bool, // no link and no wrapping: the field keeps the plain layout
}

@(private = "file")
ta_canvas :: proc(d: rawptr) -> dagda.Canvas {
	a := (^TA_App)(d)
	a.elements = {
		{info = {id = TA_FIELD, role = "anchor.field"}, kind = .Label, text = a.field_text, bounds = {20, 20, 400, 200}},
		{info = {id = TA_LABEL, role = "anchor.label"}, kind = .Label, text = a.label_text, bounds = {20, 240, 400, 160}},
	}
	return {size = {440, 420}, elements = a.elements[:]}
}

@(private = "file")
ta_host :: proc(t: ^testing.T, a: ^TA_App, h: ^Host, field_valign: Maybe(dagda.Label_V_Align), label_valign: Maybe(dagda.Label_V_Align)) -> bool {
	if len(a.field_text) == 0 { a.field_text = "First line of the field\nsecond line" }
	if len(a.label_text) == 0 { a.label_text = "Label line one\nlabel line two" }
	a.editable = {TA_FIELD}
	a.wrap = {TA_FIELD, TA_LABEL}
	a.spans = {{start = 0, end = 5, style = {bold = true}}}
	a.styled = {{id = TA_FIELD, spans = a.spans[:]}, {id = TA_LABEL, spans = a.spans[:]}}
	if a.n_styled == 0 { a.n_styled = 2 }
	a.field_styles = {{id = TA_FIELD, valign = field_valign}}
	a.label_styles = {{id = TA_LABEL, style = {font_size = 18, align = .Left, valign = label_valign}}}
	a.links = {{id = TA_FIELD, start = 6, end = 10, action_id = TA_LINK, role = "anchor.link", kind = .Link}}
	h.viewport = {440, 420}
	h.app = App{
		title = "anchor", width = 440, height = 420, user_data = a,
		canvas = ta_canvas,
		text_edit = {enabled = true, on_commit = proc(_: rawptr, _: dagda.Object_Id, _: string) -> bool { return true }},
		editable_text_targets = a.editable[:],
		multiline_text_targets = a.editable[:],
		wrap_text_targets = a.plain_field ? a.wrap[1:] : a.wrap[:],
		styled_texts = a.styled[:a.n_styled],
		field_styles = a.field_styles[:],
		label_styles = a.label_styles[:],
		text_links = a.plain_field ? nil : a.links[:],
	}
	callback_host = h
	if !font_init(&h.font) {
		testing.expect(t, false, "font_init failed")
		return false
	}
	return host_rebuild_frame(h)
}

@(private = "file")
ta_destroy :: proc(h: ^Host) {
	callback_host = nil
	font_destroy(&h.font)
	host_destroy_window_resources(h)
}

@(private = "file")
ta_field_layout :: proc(h: ^Host, composing := false, preedit := "", caret := 0) -> Styled_Text_Layout {
	rich, _ := dagda.styled_text_of(h.frame, TA_FIELD)
	el, _ := dagda.find(h.frame, TA_FIELD)
	return styled_text_layout_build(&h.font, h.frame, el.bounds, el.text, rich, LABEL_TEXT_COLOR,
		composing, preedit, caret, caret, len(preedit))
}

@(private = "file")
ta_label_layout :: proc(h: ^Host) -> Styled_Text_Layout {
	el, _ := dagda.find(h.frame, TA_LABEL)
	return label_build_styled_layout(&h.font, h.frame, el, dagda.label_style_of(h.frame, TA_LABEL), LABEL_TEXT_COLOR)
}

@(private = "file")
ta_near :: proc(a, b: f32, eps: f32 = 0.01) -> bool {
	return math.abs(a - b) <= eps
}

@(test)
test_text_anchor_field_top_middle_bottom :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) { return }
	defer sdl.Quit()
	tops: [3]f32
	view_bottom: f32
	for anchor, i in ([3]dagda.Label_V_Align{.Top, .Middle, .Bottom}) {
		a: TA_App
		h: Host
		if !ta_host(t, &a, &h, anchor, nil) { ta_destroy(&h); return }
		lay := ta_field_layout(&h)
		tops[i] = lay.first_line_y
		if anchor == .Bottom {
			view_bottom = lay.first_line_y + lay.total_height
		}
		// Top matches a field with no anchoring at all.
		if anchor == .Top {
			b: TA_App
			hb: Host
			if ta_host(t, &b, &hb, nil, nil) {
				plain := ta_field_layout(&hb)
				testing.expect_value(t, lay.first_line_y, plain.first_line_y)
				styled_text_layout_destroy(&plain)
			}
			ta_destroy(&hb)
		}
		// Caret, hit-testing and the caret position the host draws follow.
		_, cy, _, _, _ := styled_layout_caret(&lay, &h.font, 0)
		hit := styled_layout_hit_test_detail(&lay, &h.font, 0, 0, lay.text_x + 1, lay.first_line_y + lay.lines[1].y + 4)
		testing.expectf(t, hit.line_index == 1 && hit.offset == 24, "%v: hit %v", anchor, hit)
		testing.expect_value(t, cy, f32(0))
		styled_text_layout_destroy(&lay)
		ta_destroy(&h)
	}
	// The block moves down by half, then all, of the free height.
	el_pad := tops[0] - 20
	testing.expectf(t, ta_near(view_bottom, 20 + 200 - el_pad, 0.01), "bottom anchored block ends at %v", view_bottom)
	testing.expectf(t, ta_near(tops[1], tops[0] + math.round((tops[2] - tops[0]) * 0.5), 0.01), "middle %v between %v and %v", tops[1], tops[0], tops[2])
	testing.expect(t, tops[2] > tops[1] && tops[1] > tops[0])
}

@(test)
test_text_anchor_field_overflow_and_plain_fields :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) { return }
	defer sdl.Quit()
	// Text taller than the field starts at the top, as before, and scrolls.
	{
		a: TA_App
		a.field_text = "1\n2\n3\n4\n5\n6\n7\n8\n9"
		h: Host
		defer ta_destroy(&h)
		if !ta_host(t, &a, &h, .Bottom, nil) { return }
		lay := ta_field_layout(&h)
		defer styled_text_layout_destroy(&lay)
		testing.expect(t, lay.total_height > lay.view_h)
		_, first_y, _, _, _, _ := text_edit_multiline_layout(h.frame, {20, 20, 400, 200}, false, TA_FIELD)
		testing.expect_value(t, lay.first_line_y, first_y)
	}
	// A field without a styled_texts entry ignores valign.
	{
		// The label's entry only, and no link or wrapping (either makes a
		// field use the rich-text layout).
		a: TA_App
		a.plain_field = true
		h: Host
		defer ta_destroy(&h)
		if !ta_host(t, &a, &h, .Bottom, nil) { return }
		h.app.styled_texts = a.styled[1:2]
		testing.expect(t, host_rebuild_frame(&h))
		_, field_rich := dagda.styled_text_of(h.frame, TA_FIELD)
		testing.expect(t, !field_rich)
		el, _ := dagda.find(h.frame, TA_FIELD)
		lay := styled_text_layout_build(&h.font, h.frame, el.bounds, el.text, {id = TA_FIELD}, LABEL_TEXT_COLOR)
		defer styled_text_layout_destroy(&lay)
		_, first_y, _, _, _, _ := text_edit_multiline_layout(h.frame, el.bounds, false, TA_FIELD)
		testing.expect_value(t, lay.first_line_y, first_y)
	}
}

@(test)
test_text_anchor_field_ime_grows_upward :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) { return }
	defer sdl.Quit()
	a: TA_App
	a.field_text = "Short"
	h: Host
	defer ta_destroy(&h)
	if !ta_host(t, &a, &h, .Bottom, nil) { return }
	base := ta_field_layout(&h, caret = 5)
	defer styled_text_layout_destroy(&base)
	testing.expect_value(t, len(base.lines), 1)
	bottom := base.first_line_y + base.total_height
	// A long composition wraps onto more lines; the block keeps its bottom
	// edge and grows upward, and the caret ends the preedit on the last line.
	long := strings.repeat("composition ", 6, context.temp_allocator)
	comp := ta_field_layout(&h, true, long, 5)
	defer styled_text_layout_destroy(&comp)
	testing.expect(t, len(comp.lines) >= 2, "the composition wraps")
	testing.expect(t, ta_near(comp.first_line_y + comp.total_height, bottom, 0.01), "the anchored block keeps its bottom edge")
	testing.expect(t, comp.first_line_y < base.first_line_y, "and grows upward")
	_, cy, _, _, cl := styled_layout_caret(&comp, &h.font, 5)
	testing.expect_value(t, cl, len(comp.lines) - 1)
	testing.expect_value(t, cy, comp.lines[len(comp.lines) - 1].y)
}

@(test)
test_text_anchor_label_bottom :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) { return }
	defer sdl.Quit()
	top_y, bottom_y: f32
	total: f32
	for anchor in ([2]dagda.Label_V_Align{.Top, .Bottom}) {
		a: TA_App
		h: Host
		if !ta_host(t, &a, &h, nil, anchor) { ta_destroy(&h); return }
		lay := ta_label_layout(&h)
		if anchor == .Top { top_y = lay.first_line_y } else { bottom_y = lay.first_line_y; total = lay.total_height }
		// Hit-testing a point on the second drawn line finds it.
		hit := styled_layout_hit_test_detail(&lay, &h.font, 0, 0, lay.text_x + 1, lay.first_line_y + lay.lines[1].y + 4)
		testing.expectf(t, hit.line_index == 1 && hit.offset == 15, "%v: hit %v", anchor, hit)
		styled_text_layout_destroy(&lay)
		ta_destroy(&h)
	}
	// Mirror images: the gap above a Top block equals the gap below a Bottom one.
	gap_top := top_y - 240
	gap_bottom := 240 + 160 - (bottom_y + total)
	testing.expectf(t, ta_near(gap_top, gap_bottom, 0.01), "top gap %v, bottom gap %v", gap_top, gap_bottom)
	// A plain single-line label sits on the same bottom padding.
	y := label_bottom_line_y({0, 0, 200, 100}, 20, 12)
	testing.expect_value(t, y, f32(100 - 12 - 27))
	testing.expect_value(t, label_bottom_line_y({0, 0, 200, 30}, 20, 12), f32(30 - 1.5 - 27))
}

@(test)
test_text_anchor_moves_accessibility_and_driver_json :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) { return }
	defer sdl.Quit()
	link_y, block_y: [2]f32
	for anchor, i in ([2]dagda.Label_V_Align{.Top, .Bottom}) {
		a: TA_App
		h: Host
		m: A11y_Model
		if !ta_host(t, &a, &h, anchor, .Bottom) { ta_destroy(&h); return }
		_ = a11y_model_update(&h, &m)
		link := a11y_model_find(&m, {TA_LINK, .Text_Link})
		testing.expect(t, link != nil, "the field's link has an accessibility node")
		if link != nil {
			link_y[i] = link.bounds.y
		}
		lay := ta_field_layout(&h)
		block_y[i] = lay.first_line_y
		styled_text_layout_destroy(&lay)
		// The driver reports both anchors.
		rep, _ := driver.dispatch(host_driver_frame(&h)^, nil, nil, `{"op":"inspect"}`)
		if anchor == .Bottom {
			testing.expect(t, strings.contains(rep, `"field_style":{"valign":"bottom"}`), "inspect reports the field's anchor")
		}
		testing.expect(t, strings.contains(rep, `"valign":"bottom"`), "inspect reports the label's anchor")
		delete(rep)
		a11y_model_destroy(&m)
		ta_destroy(&h)
	}
	// The link's node moves with the anchored text.
	testing.expect(t, block_y[1] > block_y[0] + 50)
	testing.expectf(t, ta_near(link_y[1] - link_y[0], block_y[1] - block_y[0], 0.5), "link moved %v, text %v", link_y[1] - link_y[0], block_y[1] - block_y[0])
}
