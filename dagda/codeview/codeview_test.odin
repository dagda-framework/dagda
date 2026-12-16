#+test
package codeview

import "core:fmt"
import "core:strings"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/highlight"
import "dagda:dagda/sdlhost"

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

@(test)
test_multiple_views_collision_free_ids_and_overlap_check :: proc(t: ^testing.T) {
	cv1, cv2: Code_View
	init(&cv1, 1000, default_options(dark = true))
	init(&cv2, 1001, default_options(dark = true))
	defer destroy(&cv1)
	defer destroy(&cv2)

	set_code(&cv1, "odin", "a := 1\nb := 2\nc := 3\n")
	set_code(&cv2, "odin", "x := 10\ny := 20\nz := 30\n")

	target: Target
	testing.expect(t, target_init(&target))
	defer target_destroy(&target)

	// Two views with adjacent root IDs (1000 and 1001) must NEVER collide.
	target_begin(&target)
	emit(&cv1, &target, {0, 0, 400, 300})
	emit(&cv2, &target, {410, 0, 400, 300})
	canvas := target_end(&target, {820, 300})
	testing.expect(t, !target.id_collision)
	testing.expect(t, !target.overflow)

	frame, ok := dagda.resolve_canvas(canvas, {820, 300})
	testing.expect(t, ok)
	defer dagda.frame_destroy(&frame)

	// Every internal element of cv1/cv2 lies inside its own disjoint Id_Range.
	testing.expect(t, !id_ranges_overlap(cv1.id_range, cv2.id_range))
	testing.expect(t, id_range_contains(cv1.id_range, line_id(&cv1, 0)))
	testing.expect(t, id_range_contains(cv2.id_range, line_id(&cv2, 0)))
	testing.expect(t, !id_range_contains(cv1.id_range, line_id(&cv2, 0)))

	// Explicit overlapping ranges MUST be flagged as a collision.
	o1 := default_options(dark = true)
	o1.id_range = Id_Range{base = 500_000, count = MIN_ID_RANGE_SIZE}
	o2 := default_options(dark = true)
	o2.id_range = Id_Range{base = 500_000 + 100, count = MIN_ID_RANGE_SIZE}
	testing.expect(t, id_ranges_overlap(o1.id_range, o2.id_range))

	cv3, cv4: Code_View
	init(&cv3, 2000, o1)
	init(&cv4, 2001, o2)
	defer destroy(&cv3)
	defer destroy(&cv4)
	set_code(&cv3, "odin", "p := 1\n")
	set_code(&cv4, "odin", "q := 2\n")

	target_begin(&target)
	emit(&cv3, &target, {0, 0, 300, 200})
	emit(&cv4, &target, {310, 0, 300, 200})
	_ = target_end(&target, {620, 200})
	testing.expect(t, target.id_collision)
}

@(test)
test_target_composes_app_tables_grows_spans_and_reports_fixed_overflow :: proc(t: ^testing.T) {
	// 1. Composing with pre-existing App tables & dynamic span growth while attached.
	app_graphics := [1]sdlhost.Graphic{{id = 50, fill = {255, 0, 0, 255}}}
	app_labels := [1]dagda.Label_Style_Entry{{id = 51, style = {font_size = 16}}}
	app_buttons := [1]dagda.Button_Style_Entry{{id = 52, style = {font_size = 14}}}
	app_fams := [1]dagda.Text_Family_Entry{{id = 51, family = "AppSans"}}
	app_sel := [1]dagda.Object_Id{51}
	app_scrolls := [1]dagda.Scroll_Container{{id = 53, viewport = {0, 0, 100, 100}, content_size = {100, 400}}}
	app_fonts := [1]sdlhost.Font_Family{{name = "AppSans", regular = "/nonexistent/app.ttf"}}

	app := sdlhost.App{
		graphics                = app_graphics[:],
		label_styles            = app_labels[:],
		button_styles           = app_buttons[:],
		text_families           = app_fams[:],
		selectable_text_targets = app_sel[:],
		scroll_containers       = app_scrolls[:],
		font_families           = app_fonts[:],
	}

	// Start with intentionally tiny growable buffers (elements=2, spans=2,
	// child_ids=2, text_bytes=16) to prove spans/elements/text grow cleanly
	// even after target_attach without dropping highlighting!
	cap := DEFAULT_TARGET_CAPACITY
	cap.elements = 2
	cap.spans = 2
	cap.child_ids = 2
	cap.text_bytes = 16

	target: Target
	testing.expect(t, target_init(&target, cap))
	defer target_destroy(&target)
	target_attach(&target, &app)

	cv: Code_View
	init(&cv, 1000, default_options(dark = true))
	defer destroy(&cv)
	set_code(&cv, "odin", "package main\nmain :: proc(x: int) -> int { return x + 42 }\n// done\n")

	target_begin(&target)
	emit(&cv, &target, {0, 0, 720, 320})
	_ = target_end(&target, {720, 320})

	testing.expect(t, !target.overflow)
	testing.expect(t, target.n_spans > 2)
	testing.expect(t, target.n_elements > 2)

	// Both the app's own table entries and the code view's entries must be present.
	found_app_g, found_app_lbl, found_app_btn, found_app_sel, found_app_sc, found_app_font := false, false, false, false, false, false
	for g in app.graphics { if g.id == 50 { found_app_g = true } }
	for l in app.label_styles { if l.id == 51 { found_app_lbl = true } }
	for b in app.button_styles { if b.id == 52 { found_app_btn = true } }
	for s in app.selectable_text_targets { if s == 51 { found_app_sel = true } }
	for sc in app.scroll_containers { if sc.id == 53 { found_app_sc = true } }
	for ff in app.font_families { if ff.name == "AppSans" { found_app_font = true } }
	testing.expect(t, found_app_g)
	testing.expect(t, found_app_lbl)
	testing.expect(t, found_app_btn)
	testing.expect(t, found_app_sel)
	testing.expect(t, found_app_sc)
	testing.expect(t, found_app_font)

	// 2. Side-by-side diff at 160 visible rows fits in DEFAULT_TARGET_CAPACITY without overflow.
	old_b, new_b: strings.Builder
	strings.builder_init(&old_b)
	strings.builder_init(&new_b)
	defer strings.builder_destroy(&old_b)
	defer strings.builder_destroy(&new_b)
	for i in 0 ..< 165 {
		fmt.sbprintf(&old_b, "val_%d := %d\n", i, i)
		fmt.sbprintf(&new_b, "val_%d := %d\n", i, i + 1)
	}
	sbs_cv: Code_View
	sbs_opts := default_options(dark = true)
	sbs_opts.diff_layout = .Side_By_Side
	init(&sbs_cv, 3000, sbs_opts)
	defer destroy(&sbs_cv)
	set_diff_texts(&sbs_cv, "odin", strings.to_string(old_b), strings.to_string(new_b), 3)

	sbs_target: Target
	testing.expect(t, target_init(&sbs_target))
	defer target_destroy(&sbs_target)
	sbs_app: sdlhost.App
	target_attach(&sbs_target, &sbs_app)
	target_begin(&sbs_target)
	// Tall viewport so all 160 MAX_VISIBLE_ROWS materialize in Side-by-Side mode.
	emit(&sbs_cv, &sbs_target, {0, 0, 1200, 4000})
	_ = target_end(&sbs_target, {1200, 4000})
	testing.expect_value(t, sbs_cv.last_visible_rows, MAX_VISIBLE_ROWS)
	testing.expect(t, !sbs_target.overflow)

	// 3. Overflow path: exhausting a fixed attached table sets overflow + logs once.
	tiny := DEFAULT_TARGET_CAPACITY
	tiny.label_styles = 2
	ov_target: Target
	testing.expect(t, target_init(&ov_target, tiny))
	defer target_destroy(&ov_target)
	ov_app: sdlhost.App
	target_attach(&ov_target, &ov_app)
	target_begin(&ov_target)
	emit(&cv, &ov_target, {0, 0, 720, 320})
	_ = target_end(&ov_target, {720, 320})
	testing.expect(t, ov_target.overflow)
	testing.expect(t, ov_target.overflow_logged)
	testing.expect_value(t, ov_target.overflow_table, "label_styles")
	testing.expect(t, ov_target.overflow_count > 0)
}

@(test)
test_gutter_driver_invoke_and_wrapped_row_pointer_geometry :: proc(t: ^testing.T) {
	cv: Code_View
	init(&cv, 4000, default_options(dark = true))
	defer destroy(&cv)
	set_code(&cv, "odin", "line 0\nline 1\nline 2\nline 3\nline 4\n")

	target: Target
	testing.expect(t, target_init(&target))
	defer target_destroy(&target)

	target_begin(&target)
	emit(&cv, &target, {0, 0, 600, 300})
	canvas := target_end(&target, {600, 300})

	frame, ok := dagda.resolve_canvas(canvas, {600, 300})
	testing.expect(t, ok)
	defer dagda.frame_destroy(&frame)

	// Activating a code.gutter.line element through dagda.invoke (the driver
	// path) reaches codeview.handle and sets cv.opts.current_line!
	invoke_handler :: proc(ud: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
		return handle((^Code_View)(ud), id, action)
	}
	gid3 := gutter_line_id(&cv, 3)
	res := dagda.invoke(frame, gid3, .Activate, invoke_handler, &cv)
	testing.expect_value(t, res, dagda.Invoke_Result.Applied)
	testing.expect_value(t, cv.opts.current_line, 3)

	// Verify gutter pointer hit-testing uses real variable wrapped row geometry
	// instead of fixed single_row_height.
	clear(&cv.visible_rows)
	append(&cv.visible_rows, Visible_Row_Geom{row_idx = 0, y = 0, height = 66})   // wrapped 3-line row
	append(&cv.visible_rows, Visible_Row_Geom{row_idx = 1, y = 66, height = 22})  // normal row
	append(&cv.visible_rows, Visible_Row_Geom{row_idx = 2, y = 88, height = 44})  // wrapped 2-line row

	// Click at y = 50: still inside wrapped row 0 (fixed row_h=22 would wrongly pick row 2!).
	ev := sdlhost.Pointer_Event{phase = .Press, point = {10, 50}}
	testing.expect(t, handle_pointer(&cv, ev))
	testing.expect_value(t, cv.opts.current_line, 0)

	// Click at y = 75: inside row 1 (fixed row_h=22 would wrongly pick row 3!).
	ev.point = {10, 75}
	testing.expect(t, handle_pointer(&cv, ev))
	testing.expect_value(t, cv.opts.current_line, 1)

	// Click at y = 115: inside wrapped row 2.
	ev.point = {10, 115}
	testing.expect(t, handle_pointer(&cv, ev))
	testing.expect_value(t, cv.opts.current_line, 2)
}
