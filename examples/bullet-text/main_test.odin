package main

import "core:strings"
import "core:testing"
import "dagda:dagda/sdlhost"

@(test)
test_bullet_transform_return_continue_and_end :: proc(t: ^testing.T) {
	buf := strings.builder_make()
	defer strings.builder_destroy(&buf)

	// Step 1-3: Return at end of "- a" -> "- a\n- " with caret after "- " (6).
	d1 := bullet_transform({
		field_id       = BULLET_ID,
		source         = .Return,
		current_text   = "- a",
		range_start    = 3,
		range_end      = 3,
		anchor         = 3,
		caret          = 3,
		inserted_text  = "\n",
		proposed_text  = "- a\n",
		proposed_caret = 4,
	}, 0, &buf)
	testing.expect_value(t, d1.kind, sdlhost.Text_Edit_Decision_Kind.Replace)
	testing.expect_value(t, d1.text, "- a\n- ")
	testing.expect_value(t, d1.caret, 6)
	testing.expect(t, !d1.has_selection)

	// Step 4: Return on empty bullet line "- a\n- " -> "- a\n" with caret at 4.
	d2 := bullet_transform({
		field_id       = BULLET_ID,
		source         = .Return,
		current_text   = "- a\n- ",
		range_start    = 6,
		range_end      = 6,
		anchor         = 6,
		caret          = 6,
		inserted_text  = "\n",
		proposed_text  = "- a\n- \n",
		proposed_caret = 7,
	}, 0, &buf)
	testing.expect_value(t, d2.kind, sdlhost.Text_Edit_Decision_Kind.Replace)
	testing.expect_value(t, d2.text, "- a\n")
	testing.expect_value(t, d2.caret, 4)

	// Unicode "• " bullet at level 1 ("  • x") continues with "  • ".
	s := "  • x"
	d3 := bullet_transform({
		field_id       = BULLET_ID,
		source         = .Return,
		current_text   = s,
		range_start    = len(s),
		range_end      = len(s),
		anchor         = len(s),
		caret          = len(s),
		inserted_text  = "\n",
		proposed_text  = "  • x\n",
		proposed_caret = len(s) + 1,
	}, 0, &buf)
	testing.expect_value(t, d3.kind, sdlhost.Text_Edit_Decision_Kind.Replace)
	testing.expect_value(t, d3.text, "  • x\n  • ")
	testing.expect_value(t, d3.caret, len("  • x\n  • "))
}

@(test)
test_bullet_transform_tab_shift_tab_and_paste :: proc(t: ^testing.T) {
	buf := strings.builder_make()
	defer strings.builder_destroy(&buf)

	// Step 5: Tab on "- a" -> "  - a" with caret shifted +2 (5).
	d_tab := bullet_transform({
		field_id       = BULLET_ID,
		source         = .Tab,
		current_text   = "- a",
		range_start    = 3,
		range_end      = 3,
		anchor         = 3,
		caret          = 3,
		inserted_text  = "\t",
		proposed_text  = "- a\t",
		proposed_caret = 4,
	}, 0, &buf)
	testing.expect_value(t, d_tab.kind, sdlhost.Text_Edit_Decision_Kind.Replace)
	testing.expect_value(t, d_tab.text, "  - a")
	testing.expect_value(t, d_tab.caret, 5)
	testing.expect(t, !d_tab.has_selection)

	// Shift+Tab on "  - a" -> "- a" with caret shifted -2 (3).
	d_untab := bullet_transform({
		field_id       = BULLET_ID,
		source         = .Shift_Tab,
		current_text   = "  - a",
		range_start    = 5,
		range_end      = 5,
		anchor         = 5,
		caret          = 5,
		inserted_text  = "",
		proposed_text  = "  - a",
		proposed_caret = 5,
	}, 0, &buf)
	testing.expect_value(t, d_untab.kind, sdlhost.Text_Edit_Decision_Kind.Replace)
	testing.expect_value(t, d_untab.text, "- a")
	testing.expect_value(t, d_untab.caret, 3)

	// Shift+Tab at level 0 refuses (no commit).
	d_refuse := bullet_transform({
		field_id       = BULLET_ID,
		source         = .Shift_Tab,
		current_text   = "- a",
		range_start    = 3,
		range_end      = 3,
		anchor         = 3,
		caret          = 3,
		inserted_text  = "",
		proposed_text  = "- a",
		proposed_caret = 3,
	}, 0, &buf)
	testing.expect_value(t, d_refuse.kind, sdlhost.Text_Edit_Decision_Kind.Refuse)

	// Multi-line backward selection Tab preserves directional anchor > caret.
	d_sel := bullet_transform({
		field_id       = BULLET_ID,
		source         = .Tab,
		current_text   = "- a\n- b",
		range_start    = 2,
		range_end      = 7,
		anchor         = 7,
		caret          = 2,
		inserted_text  = "\t",
		proposed_text  = "- \t",
		proposed_caret = 3,
	}, 0, &buf)
	testing.expect_value(t, d_sel.kind, sdlhost.Text_Edit_Decision_Kind.Replace)
	testing.expect_value(t, d_sel.text, "  - a\n  - b")
	testing.expect(t, d_sel.has_selection)
	testing.expect_value(t, d_sel.anchor, 11)
	testing.expect_value(t, d_sel.caret, 4)

	// Pasted newline is .Paste, not .Return -> accepted as raw newline without adding "- ".
	d_paste := bullet_transform({
		field_id       = BULLET_ID,
		source         = .Paste,
		current_text   = "- a",
		range_start    = 3,
		range_end      = 3,
		anchor         = 3,
		caret          = 3,
		inserted_text  = "\n",
		proposed_text  = "- a\n",
		proposed_caret = 4,
	}, 0, &buf)
	testing.expect_value(t, d_paste.kind, sdlhost.Text_Edit_Decision_Kind.Accept)
}
