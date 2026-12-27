#+test
package sdlhost

import "core:math"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Letter spacing (#323): Text_Style.letter_spacing adds space after every
// grapheme cluster of a run. It must move measuring, wrapping, glyphs, the
// caret, hit-testing, selection and IME composition together, and leave
// unspaced text exactly as before.

@(private = "file")
LS_Field :: struct {
	text:     string,
	elements: [1]dagda.Canvas_Element,
	editable: [1]dagda.Object_Id,
	wrap:     [1]dagda.Object_Id,
	spans:    [2]dagda.Text_Style_Span,
	n_spans:  int,
	styled:   [1]dagda.Styled_Text_Entry,
	width:    f32,
	wraps:    bool,
}

@(private = "file")
ls_canvas :: proc(d: rawptr) -> dagda.Canvas {
	f := (^LS_Field)(d)
	f.styled[0] = {id = 1, spans = f.spans[:f.n_spans]}
	w := f.width > 0 ? f.width : 440
	f.elements[0] = {info = {id = 1, role = "doc.body"}, kind = .Label, text = f.text, bounds = {20, 20, w, 160}}
	return {size = {480, 220}, elements = f.elements[:]}
}

@(private = "file")
ls_host :: proc(t: ^testing.T, f: ^LS_Field, h: ^Host) -> bool {
	f.editable = {1}
	f.wrap = {1}
	h.viewport = {480, 220}
	h.app = App{
		title = "spacing", width = 480, height = 220, user_data = f,
		canvas = ls_canvas,
		text_edit = {enabled = true, on_commit = proc(_: rawptr, _: dagda.Object_Id, _: string) -> bool { return true }},
		editable_text_targets = f.editable[:],
		multiline_text_targets = f.editable[:],
		wrap_text_targets = f.wraps ? f.wrap[:] : nil,
		styled_texts = f.styled[:],
	}
	callback_host = h
	if !font_init(&h.font) {
		testing.expect(t, false, "font_init failed")
		return false
	}
	return host_rebuild_frame(h)
}

@(private = "file")
ls_destroy :: proc(h: ^Host) {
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
ls_layout :: proc(h: ^Host, composing := false, preedit := "", sel := 0, typing: Maybe(dagda.Text_Style) = nil) -> Styled_Text_Layout {
	rich, _ := dagda.styled_text_of(h.frame, 1)
	el, _ := dagda.find(h.frame, 1)
	return styled_text_layout_build(&h.font, h.frame, el.bounds, el.text, rich, LABEL_TEXT_COLOR,
		composing, preedit, sel, sel, len(preedit), typing_style = typing)
}

@(private = "file")
near :: proc(a, b: f32, eps: f32 = 0.01) -> bool {
	return math.abs(a - b) <= eps
}

@(test)
test_letter_spacing_style_fields :: proc(t: ^testing.T) {
	testing.expect(t, dagda.text_style_is_set({letter_spacing = 0}), "an explicit zero is a setting (it overrides an earlier span)")
	testing.expect(t, dagda.text_style_is_set({letter_spacing = -1.5}))
	testing.expect(t, !dagda.text_style_is_set({letter_spacing = math.nan_f32()}), "NaN is omitted")
	testing.expect(t, !dagda.text_style_is_set({letter_spacing = math.inf_f32(1)}), "infinity is omitted")
	san := dagda.text_style_sanitize({letter_spacing = math.inf_f32(-1), bold = true})
	_, has := san.letter_spacing.?
	testing.expect(t, !has, "sanitize drops a non-finite spacing")
	testing.expect(t, !dagda.text_style_only_background({letter_spacing = 2, background = dagda.Color{1, 2, 3, 255}}),
		"spacing changes glyphs, so a span with it is not background-only")
}

@(test)
test_letter_spacing_shaped_line_geometry :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) { return }
	defer sdl.Quit()
	font: Font
	if !font_init(&font) { testing.expect(t, false, "font_init failed"); return }
	defer font_destroy(&font)

	text := "Wave"
	plain := shape_line(&font, text, 20, {})
	if plain == nil { return }
	p_width := plain.width
	p_clusters := make([]Shaped_Cluster, len(plain.clusters), context.temp_allocator)
	copy(p_clusters, plain.clusters)

	spaced := shape_line(&font, text, 20, {tracking = 3})
	testing.expect(t, spaced != nil && spaced != plain, "tracking is part of the shape key")
	if spaced == nil { return }
	testing.expect_value(t, len(spaced.clusters), 4)
	// Three points after each of the four letters, the last included.
	testing.expect(t, near(spaced.width, p_width + 12), "width grows by tracking per cluster")
	for c, i in spaced.clusters {
		testing.expect(t, near(c.x0, p_clusters[i].x0 + 3 * f32(i)), "each cluster starts after the spacing of those before it")
		testing.expect(t, near(c.x1, p_clusters[i].x1 + 3 * f32(i + 1)), "the cluster's extent takes its trailing gap")
		testing.expect(t, near(shaped_caret_x(spaced, c.start, .Forward), c.x0))
	}
	testing.expect(t, near(shaped_caret_x(spaced, len(text)), spaced.width), "the end caret is after the last gap")
	// A click in the gap after a letter is on that letter's right half.
	gap_x := spaced.clusters[1].x1 - 1
	off, _ := shaped_hit_test(spaced, gap_x)
	testing.expect_value(t, off, 2)
	spans: [dynamic]Shaped_Span
	defer delete(spans)
	shaped_selection_spans(spaced, 1, 3, &spans)
	testing.expect_value(t, len(spans), 1)
	if len(spans) == 1 {
		testing.expect(t, near(spans[0].x0, spaced.clusters[1].x0) && near(spans[0].x1, spaced.clusters[2].x1),
			"a selection covers the letters and their gaps without holes")
	}

	// Negative spacing tightens; no cluster advance goes below zero.
	tight := shape_line(&font, text, 20, {tracking = -1})
	testing.expect(t, tight != nil && near(tight.width, p_width - 4))
	crushed := shape_line(&font, text, 20, {tracking = -1000})
	if crushed != nil {
		testing.expect(t, crushed.width >= 0 && crushed.width < 0.01, "a huge negative spacing collapses to zero, never below")
		for c in crushed.clusters {
			testing.expect(t, c.x1 >= c.x0)
		}
	}
}

@(test)
test_letter_spacing_turns_off_optional_ligatures :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) { return }
	defer sdl.Quit()
	font: Font
	if !font_init(&font) { testing.expect(t, false, "font_init failed"); return }
	defer font_destroy(&font)
	spaced := shape_line(&font, "office", 20, {tracking = 2})
	if spaced == nil { return }
	// Every letter keeps a glyph of its own, so the spacing is between each.
	testing.expect_value(t, len(spaced.glyphs), 6)
	for c in spaced.clusters {
		testing.expect(t, c.x1 - c.x0 > 2, "every letter is wider than the spacing alone")
	}
}

@(test)
test_letter_spacing_mixed_runs_caret_hit_and_selection :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) { return }
	defer sdl.Quit()
	f: LS_Field
	// "plain SPACED tail": bytes [6, 12) are spaced by 4pt.
	f.text = "plain SPACED tail"
	h: Host
	defer ls_destroy(&h)
	if !ls_host(t, &f, &h) { return }
	base := ls_layout(&h)
	defer styled_text_layout_destroy(&base)

	f.spans[0] = {start = 6, end = 12, style = {letter_spacing = 4}}
	f.n_spans = 1
	testing.expect(t, host_rebuild_frame(&h))
	lay := ls_layout(&h)
	defer styled_text_layout_destroy(&lay)
	testing.expect_value(t, len(lay.lines), 1)
	testing.expect(t, near(lay.lines[0].width, base.lines[0].width + 6 * 4, 0.5), "six spaced letters add 24pt")
	caret :: proc(l: ^Styled_Text_Layout, h: ^Host, off: int) -> f32 {
		x, _, _, _, _ := styled_layout_caret(l, &h.font, off)
		return x
	}
	// Before the spaced run nothing moves; inside it each letter adds 4pt;
	// after it the whole 24pt shift holds.
	testing.expect(t, near(caret(&lay, &h, 3), caret(&base, &h, 3), 0.5))
	testing.expect(t, near(caret(&lay, &h, 6), caret(&base, &h, 6), 0.5))
	testing.expect(t, near(caret(&lay, &h, 9), caret(&base, &h, 9) + 12, 0.5))
	testing.expect(t, near(caret(&lay, &h, 12), caret(&base, &h, 12) + 24, 0.5))
	testing.expect(t, near(caret(&lay, &h, 15), caret(&base, &h, 15) + 24, 0.5))
	// Hit-testing agrees with the caret at every boundary.
	for off in 0 ..= len(f.text) {
		x := caret(&lay, &h, off)
		hit := styled_layout_hit_test_line_x(&lay, &h.font, 0, x + 0.25)
		testing.expectf(t, hit == off, "hit at caret x of %d gave %d", off, hit)
	}
	// The run boundary at the end of the spaced run carries its trailing gap.
	sp_run := -1
	for run, i in lay.runs {
		if run.byte_start == 6 { sp_run = i }
	}
	testing.expect(t, sp_run >= 0 && lay.runs[sp_run].style.tracking == 4)
	// An explicit zero in a later span turns the spacing off again.
	f.spans[1] = {start = 6, end = 12, style = {letter_spacing = 0}}
	f.n_spans = 2
	testing.expect(t, host_rebuild_frame(&h))
	off_lay := ls_layout(&h)
	defer styled_text_layout_destroy(&off_lay)
	testing.expect(t, near(off_lay.lines[0].width, base.lines[0].width, 0.01))
}

@(test)
test_letter_spacing_wraps_and_measures :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) { return }
	defer sdl.Quit()
	f: LS_Field
	f.text = "one two three four five six seven"
	f.width = 300
	f.wraps = true
	h: Host
	defer ls_destroy(&h)
	if !ls_host(t, &f, &h) { return }
	plain := ls_layout(&h)
	defer styled_text_layout_destroy(&plain)
	f.spans[0] = {start = 0, end = len(f.text), style = {letter_spacing = 6}}
	f.n_spans = 1
	testing.expect(t, host_rebuild_frame(&h))
	lay := ls_layout(&h)
	defer styled_text_layout_destroy(&lay)
	testing.expect(t, len(lay.lines) > len(plain.lines), "spacing makes the paragraph wrap sooner")
	for line in lay.lines {
		// A soft line's hanging space may pass the edge; its last letter may not.
		testing.expect(t, line.origin_x + line.width <= lay.view_w + 6 + 8, "wrapped lines fit the text area")
	}
	// The caret at the start of a wrapped line sits at that line's start.
	if len(lay.lines) > 1 {
		x, y, _, _, li := styled_layout_caret(&lay, &h.font, lay.lines[1].byte_start)
		testing.expect_value(t, li, 1)
		testing.expect(t, near(x, lay.lines[1].origin_x, 0.5) && near(y, lay.lines[1].y))
	}
	// Measuring (App.measure_text and layout) sees the spacing too.
	rich, _ := dagda.styled_text_of(h.frame, 1)
	m_plain, ok1 := measure_styled_text_with_font(&h.font, f.text, 16, {id = 1}, nil, 0)
	m_spaced, ok2 := measure_styled_text_with_font(&h.font, f.text, 16, rich, nil, 0)
	if ok1 && ok2 {
		testing.expect(t, m_spaced.size.width > m_plain.size.width + 6 * 30, "measured width includes the spacing")
	}
	// The measure cache keys on the spacing: a new value on the same span
	// is measured again, not served from the cache.
	narrow_spans := [1]dagda.Text_Style_Span{{start = 0, end = len(f.text), style = {letter_spacing = 2}}}
	m_narrow, ok3 := measure_styled_text_with_font(&h.font, f.text, 16, {id = 1, spans = narrow_spans[:]}, nil, 0)
	if ok2 && ok3 {
		testing.expect(t, m_narrow.size.width < m_spaced.size.width - 4 * 30, "a smaller spacing measures narrower")
		testing.expect(t, m_narrow.size.width > m_plain.size.width + 2 * 30)
	}
}

@(test)
test_letter_spacing_ime_composition :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) { return }
	defer sdl.Quit()
	f: LS_Field
	f.text = "abcd"
	h: Host
	defer ls_destroy(&h)
	f.spans[0] = {start = 0, end = 4, style = {letter_spacing = 5}}
	f.n_spans = 1
	if !ls_host(t, &f, &h) { return }
	// Composing at the end inherits the preceding letter's spacing.
	lay := ls_layout(&h, true, "xy", 4)
	defer styled_text_layout_destroy(&lay)
	pre := -1
	for run, i in lay.runs {
		if run.is_preedit { pre = i }
	}
	testing.expect(t, pre >= 0)
	if pre < 0 { return }
	run := lay.runs[pre]
	testing.expect_value(t, run.style.tracking, f32(5))
	want := font_measure_width_face(&h.font, "xy", run.px, run.style)
	testing.expect(t, near(run.width, want, 0.5) && run.width > font_measure_width_face(&h.font, "xy", run.px, {}) + 9,
		"the preedit is measured with the spacing it will commit with")
	x, _, _, _, _ := styled_layout_caret(&lay, &h.font, 4)
	testing.expect(t, near(x, lay.lines[0].origin_x + run.x + run.width, 0.5), "the caret follows the spaced preedit")
	// A typing style sets the spacing of text composed at an empty caret.
	f.n_spans = 0
	f.text = ""
	testing.expect(t, host_rebuild_frame(&h))
	lay2 := ls_layout(&h, true, "xy", 0, dagda.Text_Style{letter_spacing = -0.5})
	defer styled_text_layout_destroy(&lay2)
	for r in lay2.runs {
		if r.is_preedit {
			testing.expect_value(t, r.style.tracking, f32(-0.5))
		}
	}
}

@(test)
test_letter_spacing_moves_accessibility_link_bounds :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: IL_Test_App
	h: Host
	il_test_setup(&h, &a)
	m: A11y_Model
	defer {
		a11y_model_destroy(&m)
		il_test_cleanup(&h, &a)
	}
	if !font_init(&h.font) { return }
	// "Read Docs and @alice now": the Docs link is [5, 9), @alice [14, 20).
	a.spans[0] = {start = 0, end = 4, style = {bold = false}}
	testing.expect(t, host_rebuild_frame(&h))
	_ = a11y_model_update(&h, &m)
	link := a11y_model_find(&m, {101, .Text_Link})
	mention := a11y_model_find(&m, {102, .Text_Link})
	testing.expect(t, link != nil && mention != nil)
	if link == nil || mention == nil { return }
	link_w, mention_x := link.bounds.width, mention.bounds.x

	// Space the link's four letters by 5pt: the a11y node widens by 20pt
	// and the mention after it moves right by the same.
	a.spans[0] = {start = 5, end = 9, style = {letter_spacing = 5}}
	testing.expect(t, host_rebuild_frame(&h))
	_ = a11y_model_update(&h, &m)
	link = a11y_model_find(&m, {101, .Text_Link})
	mention = a11y_model_find(&m, {102, .Text_Link})
	testing.expect(t, link != nil && mention != nil)
	if link == nil || mention == nil { return }
	testing.expectf(t, near(link.bounds.width, link_w + 20, 1), "link width %v, was %v", link.bounds.width, link_w)
	testing.expectf(t, near(mention.bounds.x, mention_x + 20, 1), "mention x %v, was %v", mention.bounds.x, mention_x)
}
