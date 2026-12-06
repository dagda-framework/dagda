package main

import "core:testing"

@(private = "file")
fixture :: proc(d: ^Doc) {
	doc_init(d, "Sales grew 20%")
	_ = toggle_flag(d, 11, 14, .Bold)
	for &u in d.undo { snapshot_destroy(&u) }
	clear(&d.undo)
}

@(private = "file")
expect_doc :: proc(t: ^testing.T, d: ^Doc, want: string, loc := #caller_location) {
	got := describe(d, context.temp_allocator)
	testing.expect_value(t, got, want, loc = loc)
}

@(test)
test_bold_mixed_toggle_undo_redo :: proc(t: ^testing.T) {
	d: Doc
	fixture(&d)
	defer doc_destroy(&d)
	expect_doc(t, &d, "[L] Sales grew *20%*")
	testing.expect_value(t, range_state(&d, 6, 14, .Bold), Flag_State.Mixed)
	testing.expect_value(t, range_state(&d, 11, 14, .Bold), Flag_State.On)
	testing.expect_value(t, range_state(&d, 0, 5, .Bold), Flag_State.Off)

	testing.expect(t, toggle_flag(&d, 6, 14, .Bold)) // Mixed -> On
	expect_doc(t, &d, "[L] Sales *grew 20%*")
	testing.expect_value(t, range_state(&d, 6, 14, .Bold), Flag_State.On)
	testing.expect(t, toggle_flag(&d, 6, 14, .Bold)) // On -> Off
	expect_doc(t, &d, "[L] Sales grew 20%")

	testing.expect(t, undo(&d))
	expect_doc(t, &d, "[L] Sales *grew 20%*")
	testing.expect(t, undo(&d))
	expect_doc(t, &d, "[L] Sales grew *20%*")
	testing.expect(t, !undo(&d))
	testing.expect(t, redo(&d))
	expect_doc(t, &d, "[L] Sales *grew 20%*")
	testing.expect_value(t, d.text, "Sales grew 20%")
}

@(test)
test_insertion_at_run_boundaries :: proc(t: ^testing.T) {
	d: Doc
	fixture(&d)
	defer doc_destroy(&d)
	replace(&d, 14, 14, "!") // after the bold run: inherits bold
	expect_doc(t, &d, "[L] Sales grew *20%!*")
	replace(&d, 11, 11, "+") // before it: inherits the plain text before
	expect_doc(t, &d, "[L] Sales grew +*20%!*")
	replace(&d, 0, 0, ">") // paragraph start: inherits the following character
	expect_doc(t, &d, "[L] >Sales grew +*20%!*")
	testing.expect(t, undo(&d))
	testing.expect(t, undo(&d))
	testing.expect(t, undo(&d))
	expect_doc(t, &d, "[L] Sales grew *20%*")
}

@(test)
test_typing_style_at_collapsed_caret :: proc(t: ^testing.T) {
	d: Doc
	fixture(&d)
	defer doc_destroy(&d)
	testing.expect(t, !toggle_flag(&d, 5, 5, .Bold)) // typing style only
	testing.expect_value(t, len(d.undo), 0)
	testing.expect_value(t, range_state(&d, 5, 5, .Bold), Flag_State.On)
	replace(&d, 5, 5, "!")
	expect_doc(t, &d, "[L] Sales*!* grew *20%*")
	testing.expect(t, !d.has_typing)
	// A typing style set elsewhere does not apply here.
	_ = toggle_flag(&d, 0, 0, .Bold)
	replace(&d, 3, 3, "x")
	expect_doc(t, &d, "[L] Salxes*!* grew *20%*")
}

@(test)
test_replacement_across_runs :: proc(t: ^testing.T) {
	d: Doc
	fixture(&d)
	defer doc_destroy(&d)
	replace(&d, 9, 13, "X") // "w 20" spans plain and bold: first replaced char's style
	testing.expect_value(t, d.text, "Sales greX%")
	expect_doc(t, &d, "[L] Sales greX*%*")
	replace(&d, 9, 11, "") // delete across the boundary to the end
	expect_doc(t, &d, "[L] Sales gre")
	testing.expect(t, undo(&d))
	testing.expect(t, undo(&d))
	expect_doc(t, &d, "[L] Sales grew *20%*")
}

@(test)
test_paragraph_split_and_join :: proc(t: ^testing.T) {
	d: Doc
	fixture(&d)
	defer doc_destroy(&d)
	set_align(&d, 0, .Center)
	replace(&d, 11, 11, "\n") // split before the bold run
	testing.expect_value(t, d.text, "Sales grew \n20%")
	expect_doc(t, &d, "[C] Sales grew  | [C] *20%*")
	set_align(&d, 12, .Right)
	expect_doc(t, &d, "[C] Sales grew  | [R] *20%*")
	replace(&d, 11, 12, "") // join: the first paragraph's alignment wins
	expect_doc(t, &d, "[C] Sales grew *20%*")
	testing.expect_value(t, len(d.paras), 1)
	testing.expect(t, undo(&d))
	expect_doc(t, &d, "[C] Sales grew  | [R] *20%*")
	testing.expect(t, redo(&d))
	expect_doc(t, &d, "[C] Sales grew *20%*")
}

@(test)
test_multibyte_insert_keeps_runs_on_boundaries :: proc(t: ^testing.T) {
	d: Doc
	fixture(&d)
	defer doc_destroy(&d)
	replace(&d, 11, 11, "日本")
	testing.expect_value(t, d.text, "Sales grew 日本20%")
	expect_doc(t, &d, "[L] Sales grew 日本*20%*")
	total := 0
	for r in d.runs { total += r.length }
	testing.expect_value(t, total, len(d.text))
}
