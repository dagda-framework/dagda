#+test
package main

import "core:testing"

@(private = "file")
fixture :: proc(d: ^Doc) {
	// "Title" (H1), then a body paragraph with "grew" bold.
	doc_init(d, "Title\nSales grew 20%")
	_ = set_para_style(d, 0, 5, .Heading_1)
	_ = toggle_flag(d, 12, 16, .Bold)
	forget_history(d)
}

@(private = "file")
expect_doc :: proc(t: ^testing.T, d: ^Doc, want: string, loc := #caller_location) {
	testing.expect_value(t, describe(d, context.temp_allocator), want, loc = loc)
}

@(test)
test_heading_bold_comes_from_the_paragraph_style :: proc(t: ^testing.T) {
	d: Doc
	fixture(&d)
	defer doc_destroy(&d)
	expect_doc(t, &d, "[L H1] *Title* | [L P] Sales *grew* 20%")
	testing.expect_value(t, range_state(&d, 0, 5, .Bold), Flag_State.On)
	// Turning bold off in a heading is direct formatting over the style.
	testing.expect(t, toggle_flag(&d, 0, 5, .Bold))
	expect_doc(t, &d, "[L H1] Title | [L P] Sales *grew* 20%")
	// Re-applying a paragraph style clears direct bold, italic and size.
	testing.expect(t, set_para_style(&d, 0, 0, .Heading_1))
	expect_doc(t, &d, "[L H1] *Title* | [L P] Sales *grew* 20%")
	testing.expect(t, undo(&d))
	testing.expect(t, undo(&d))
	expect_doc(t, &d, "[L H1] *Title* | [L P] Sales *grew* 20%")
}

@(test)
test_mixed_across_runs_and_paragraphs :: proc(t: ^testing.T) {
	d: Doc
	fixture(&d)
	defer doc_destroy(&d)
	testing.expect_value(t, range_state(&d, 6, 16, .Bold), Flag_State.Mixed)
	testing.expect_value(t, range_state(&d, 12, 16, .Bold), Flag_State.On)
	// Heading (bold by style) plus body text: mixed.
	testing.expect_value(t, range_state(&d, 0, 11, .Bold), Flag_State.Mixed)
	look, uniform := range_look(&d, 0, 11)
	testing.expect(t, !uniform[.Size]) // 28 and 15
	_ = look
	testing.expect(t, toggle_flag(&d, 6, 16, .Bold)) // Mixed -> On
	expect_doc(t, &d, "[L H1] *Title* | [L P] *Sales grew* 20%")
}

@(test)
test_attributes_underline_strike_size_color :: proc(t: ^testing.T) {
	d: Doc
	fixture(&d)
	defer doc_destroy(&d)
	testing.expect(t, toggle_flag(&d, 6, 11, .Underline))
	testing.expect(t, toggle_flag(&d, 17, 20, .Strike))
	testing.expect(t, set_size(&d, 6, 11, 18))
	testing.expect(t, set_color(&d, 17, 20, {0xA4, 0x1E, 0x22, 255}))
	testing.expect(t, set_highlight(&d, 12, 16, {0xFF, 0xE8, 0x6B, 255}))
	expect_doc(t, &d, "[L H1] *Title* | [L P] {s=18}+Sales+{} {h=FFE86B}*grew*{} {c=A41E22}~20%~{}")
	look, uniform := range_look(&d, 6, 11)
	testing.expect(t, uniform[.Size])
	testing.expect_value(t, look.size, u8(18))
	for _ in 0 ..< 5 { testing.expect(t, undo(&d)) }
	expect_doc(t, &d, "[L H1] *Title* | [L P] Sales *grew* 20%")
}

@(test)
test_alignment_and_return_after_heading :: proc(t: ^testing.T) {
	d: Doc
	fixture(&d)
	defer doc_destroy(&d)
	testing.expect(t, set_align(&d, 0, 8, .Center)) // both paragraphs
	expect_doc(t, &d, "[C H1] *Title* | [C P] Sales *grew* 20%")
	testing.expect(t, !set_align(&d, 0, 0, .Center)) // no change, no transaction
	// Return at the end of a heading starts a Body paragraph.
	replace(&d, 5, 5, "\n")
	expect_doc(t, &d, "[C H1] *Title* | [C P] | [C P] Sales *grew* 20%")
	testing.expect(t, undo(&d))
	testing.expect(t, undo(&d))
	expect_doc(t, &d, "[L H1] *Title* | [L P] Sales *grew* 20%")
}

@(test)
test_typing_style_at_caret :: proc(t: ^testing.T) {
	d: Doc
	fixture(&d)
	defer doc_destroy(&d)
	testing.expect(t, !toggle_flag(&d, 11, 11, .Italic)) // typing style only
	testing.expect_value(t, len(d.undo), 0)
	testing.expect_value(t, range_state(&d, 11, 11, .Italic), Flag_State.On)
	replace(&d, 11, 11, "x")
	expect_doc(t, &d, "[L H1] *Title* | [L P] Sales_x_ *grew* 20%")
}
