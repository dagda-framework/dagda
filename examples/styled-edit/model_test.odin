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

// Review finding 1: offsets observed before a rebuild can be past the end.
@(test)
test_stale_offsets_after_shrinking_are_clamped :: proc(t: ^testing.T) {
	d: Doc
	fixture(&d)
	defer doc_destroy(&d)
	replace(&d, 13, 14, "") // Backspace at the end
	expect_doc(t, &d, "[L] Sales grew *20*")
	testing.expect_value(t, range_state(&d, 14, 14, .Bold), Flag_State.On) // stale caret
	testing.expect_value(t, insertion_style(&d, 14, 14), Style{.Bold})
	testing.expect_value(t, range_state(&d, 6, 99, .Bold), Flag_State.Mixed)
	testing.expect(t, !toggle_flag(&d, 14, 14, .Italic))
	set_align(&d, 14, .Right)
	replace(&d, 13, 13, "!")
	testing.expect(t, undo(&d))
	testing.expect(t, undo(&d))
	testing.expect(t, undo(&d))
	expect_doc(t, &d, "[L] Sales grew *20%*")
	replace(&d, 14, 14, "!!")
	testing.expect(t, undo(&d)) // to a shorter document: caret 16 is stale
	testing.expect_value(t, range_state(&d, 16, 16, .Bold), Flag_State.On)
	testing.expect_value(t, range_state(&d, 6, 16, .Bold), Flag_State.Mixed) // stale end clamped to 14
}

// Review finding 2: a fixed byte offset can land inside a character.
@(test)
test_first_word_end_is_a_grapheme_boundary :: proc(t: ^testing.T) {
	testing.expect_value(t, first_word_end("Sales grew 20%"), 5)
	testing.expect_value(t, first_word_end("日本"), 6)
	testing.expect_value(t, first_word_end("日本 x"), 6)
	testing.expect_value(t, first_word_end("ét\nx"), 4)
	d: Doc
	doc_init(&d, "日本")
	defer doc_destroy(&d)
	testing.expect(t, toggle_flag(&d, 0, 5, .Italic)) // mid-character end snaps back
	expect_doc(t, &d, "[L] _日_本")
	testing.expect(t, toggle_flag(&d, 0, first_word_end(d.text), .Italic))
	expect_doc(t, &d, "[L] _日本_")
}

// Review finding 3: a combining mark merges into the cluster before it.
// Policy: the whole cluster takes its base character's style.
@(test)
test_merged_cluster_takes_base_style :: proc(t: ^testing.T) {
	d: Doc
	fixture(&d)
	defer doc_destroy(&d)
	testing.expect(t, !toggle_flag(&d, 1, 1, .Bold)) // Bold on at a plain caret
	replace(&d, 1, 1, "́")                       // joins the S
	testing.expect_value(t, d.text, "Śales grew 20%")
	expect_doc(t, &d, "[L] Śales grew *20%*")
	testing.expect_value(t, range_state(&d, 3, 3, .Bold), Flag_State.Off)
	at := 0
	for r in d.runs {
		testing.expect_value(t, clamp_offset(&d, at), at)
		at += r.length
	}
	// Bold after a bold base: the mark joins and stays bold.
	replace(&d, 16, 16, "́")
	expect_doc(t, &d, "[L] Śales grew *20%́*")
	testing.expect(t, undo(&d))
	testing.expect(t, undo(&d))
	expect_doc(t, &d, "[L] Sales grew *20%*")
	testing.expect(t, redo(&d))
	expect_doc(t, &d, "[L] Śales grew *20%*")
	testing.expect(t, redo(&d))
	expect_doc(t, &d, "[L] Śales grew *20%́*")
}

// Review finding 4: leaving the caret's offset clears the typing style.
@(test)
test_typing_style_cleared_by_moving_kept_while_stationary :: proc(t: ^testing.T) {
	d: Doc
	fixture(&d)
	defer doc_destroy(&d)
	_ = toggle_flag(&d, 1, 1, .Bold)
	clear_typing_if_moved(&d, true, 1, 1) // repaint or composition start
	testing.expect(t, d.has_typing)
	clear_typing_if_moved(&d, true, 0, 0) // Left
	clear_typing_if_moved(&d, true, 1, 1) // Right, back again
	testing.expect(t, !d.has_typing)
	replace(&d, 1, 1, "X")
	expect_doc(t, &d, "[L] SXales grew *20%*")

	_ = toggle_flag(&d, 2, 2, .Bold)
	clear_typing_if_moved(&d, true, 2, 2) // composing at the caret
	replace(&d, 2, 2, "日本")             // the IME commit keeps the style
	expect_doc(t, &d, "[L] SX*日本*ales grew *20%*")
	_ = toggle_flag(&d, 0, 0, .Bold)
	clear_typing_if_moved(&d, true, 0, 3) // a selection drops it
	testing.expect(t, !d.has_typing)
	_ = toggle_flag(&d, 0, 0, .Bold)
	clear_typing_if_moved(&d, false, 0, 0) // focus left the field
	testing.expect(t, !d.has_typing)
}

// The snap pass is one forward walk: clusters take their first byte's run,
// equal neighbours coalesce, and the run array stays sized to runs, not bytes.
@(test)
test_snap_runs_single_pass :: proc(t: ^testing.T) {
	d: Doc
	doc_init(&d, "aé̂b日本c")
	defer doc_destroy(&d)
	clear(&d.runs)
	// a | e (bold) | U+0301 (italic) | U+0302 b (bold) | 日 (plain) | 本c (bold)
	append(&d.runs, Run{1, {}}, Run{1, {.Bold}}, Run{2, {.Italic}}, Run{3, {.Bold}}, Run{3, {}}, Run{4, {.Bold}})
	snap_runs_to_graphemes(&d)
	want := [?]Run{{1, {}}, {6, {.Bold}}, {3, {}}, {4, {.Bold}}}
	testing.expect_value(t, len(d.runs), len(want))
	for w, i in want {
		if i < len(d.runs) { testing.expect_value(t, d.runs[i], w) }
	}
	testing.expect(t, cap(d.runs) <= 6)

	big: Doc
	doc_init(&big, "")
	defer doc_destroy(&big)
	for i in 0 ..< 300 {
		replace(&big, len(big.text), len(big.text), "é ")
		if i % 2 == 0 { _ = toggle_flag(&big, len(big.text) - 4, len(big.text), .Bold) }
	}
	testing.expect_value(t, len(big.text), 1200)
	testing.expect(t, cap(big.runs) < 4 * 301)
	total := 0
	for r in big.runs { total += r.length }
	testing.expect_value(t, total, len(big.text))
}
