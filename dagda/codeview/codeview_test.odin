#+test
package codeview

import "core:fmt"
import "core:strings"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/highlight"

@(test)
test_code_view_roles_stable_ids_and_gutter_excluded_from_selection :: proc(t: ^testing.T) {
	cv: Code_View
	init(&cv, 1000, default_options(dark = true))
	defer destroy(&cv)

	set_code(&cv, "odin", "package main\n\nmain :: proc() {\n    return\n}\n")
	set_current_line(&cv, 2)

	target: Target
	testing.expect(t, target_init(&target))
	defer target_destroy(&target)

	target_begin(&target)
	emit(&cv, &target, {0, 0, 720, 320})
	canvas := target_end(&target, {720, 320})
	testing.expect(t, !target.overflow)

	// Verify Dagda core resolves the canvas with unique IDs.
	frame, ok := dagda.resolve_canvas(canvas, {720, 320})
	testing.expect(t, ok)
	defer dagda.frame_destroy(&frame)

	has_view := false
	code_lines := 0
	gutter_lines := 0
	for el in canvas.elements {
		if el.info.role == "code.view" {
			has_view = true
			testing.expect_value(t, el.info.id, dagda.Object_Id(1000))
		}
		if el.info.role == "code.line" {
			code_lines += 1
		}
		if el.info.role == "code.gutter.line" {
			gutter_lines += 1
			// Gutter line numbers must NEVER be in selectable_text_targets.
			for sid in target.selectable[:target.n_selectable] {
				testing.expect(t, sid != el.info.id)
			}
		}
	}
	testing.expect(t, has_view)
	testing.expect_value(t, code_lines, 5)
	testing.expect_value(t, gutter_lines, 5)
	testing.expect_value(t, target.n_selectable, 5)

	// Rebuilding produces the exact same stable line IDs.
	first_id := line_id(&cv, 0)
	third_id := line_id(&cv, 2)
	testing.expect_value(t, target.selectable[0], first_id)
	testing.expect_value(t, target.selectable[2], third_id)
}

@(test)
test_code_view_100k_lines_virtualizes_to_visible_rows_only :: proc(t: ^testing.T) {
	b: strings.Builder
	strings.builder_init(&b)
	defer strings.builder_destroy(&b)
	for i in 0 ..< 100_000 {
		fmt.sbprintf(&b, "row_%d :: proc() -> int {{ return %d }}\n", i, i)
	}

	cv: Code_View
	init(&cv, 2000, default_options(dark = true))
	defer destroy(&cv)
	set_code(&cv, "odin", strings.to_string(b))

	target: Target
	testing.expect(t, target_init(&target))
	defer target_destroy(&target)

	target_begin(&target)
	emit(&cv, &target, {0, 0, 800, 440})
	_ = target_end(&target, {800, 440})
	testing.expect(t, !target.overflow)
	testing.expect_value(t, line_count(&cv), 100_000)
	// Only visible + overscan rows should be emitted (~21 rows for 440pt / 22pt).
	testing.expect(t, cv.last_visible_rows > 0 && cv.last_visible_rows <= 32)
	testing.expect(t, target.n_selectable == cv.last_visible_rows)

	// Editing one line re-lexes only that 1 line.
	relexed := edit_line(&cv, 5, "row_5 :: proc() -> int { return 999 }")
	testing.expect_value(t, relexed, 1)
}

@(test)
test_diff_mode_collapsed_hunk_expands_via_handle :: proc(t: ^testing.T) {
	old_b, new_b: strings.Builder
	strings.builder_init(&old_b)
	strings.builder_init(&new_b)
	defer strings.builder_destroy(&old_b)
	defer strings.builder_destroy(&new_b)

	for i in 1 ..= 24 {
		if i == 2 {
			fmt.sbprintln(&old_b, `title := "alpha"`)
			fmt.sbprintln(&new_b, `title := "beta"`)
		} else if i == 22 {
			fmt.sbprintln(&old_b, "limit := 10")
			fmt.sbprintln(&new_b, "limit := 20")
		} else {
			fmt.sbprintf(&old_b, "val_%d := %d\n", i, i)
			fmt.sbprintf(&new_b, "val_%d := %d\n", i, i)
		}
	}

	cv: Code_View
	init(&cv, 3000, default_options(dark = true))
	defer destroy(&cv)
	set_diff_texts(&cv, "odin", strings.to_string(old_b), strings.to_string(new_b), 2)

	target: Target
	testing.expect(t, target_init(&target))
	defer target_destroy(&target)

	target_begin(&target)
	emit(&cv, &target, {0, 0, 800, 500})
	canvas := target_end(&target, {800, 500})

	// Find the expandable code.hunk button.
	hunk_btn_id: dagda.Object_Id
	found_hunk := false
	for el in canvas.elements {
		if el.info.role == "code.hunk" && el.kind == .Button {
			hunk_btn_id = el.info.id
			found_hunk = true
			break
		}
	}
	testing.expect(t, found_hunk)
	rows_before := line_count(&cv)

	// Activating the hunk expands it through the single handle proc.
	testing.expect(t, handle(&cv, hunk_btn_id, .Activate))
	testing.expect(t, line_count(&cv) > rows_before)

	// Side-by-side layout resolves with unique IDs too.
	set_diff_layout(&cv, .Side_By_Side)
	target_begin(&target)
	emit(&cv, &target, {0, 0, 800, 500})
	sbs_canvas := target_end(&target, {800, 500})
	frame, ok := dagda.resolve_canvas(sbs_canvas, {800, 500})
	testing.expect(t, ok)
	defer dagda.frame_destroy(&frame)
}

@(test)
test_emit_block_for_markdown_view :: proc(t: ^testing.T) {
	target: Target
	testing.expect(t, target_init(&target))
	defer target_destroy(&target)

	code := "fn main() {\n    println!(\"hi\");\n}\n"
	opts := default_block_options(dark = true)
	opts.show_line_numbers = true
	sz := measure_block("rust", code, 500, opts)
	testing.expect(t, sz.width == 500 && sz.height > 60)

	target_begin(&target)
	res := emit_block(&target, 9000, {16, 16, sz.width, sz.height}, "rust", code, opts)
	canvas := target_end(&target, {600, 300})
	testing.expect(t, res.recognized_language)
	testing.expect_value(t, res.line_count, 3)

	frame, ok := dagda.resolve_canvas(canvas, {600, 300})
	testing.expect(t, ok)
	defer dagda.frame_destroy(&frame)

	testing.expect_value(t, target.n_selectable, 3)
	testing.expect(t, target.n_styled_texts >= 2)
}
