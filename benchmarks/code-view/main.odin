package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"
import "dagda:dagda"
import "dagda:dagda/codeview"
import "dagda:dagda/highlight"
import "dagda:dagda/sdlhost"
import sdl "vendor:sdl3"

// 100,000-line syntax-highlighted code view benchmark (#409).
//
// Measures four real workloads against the 16.67 ms (60 Hz) frame budget:
//   1. cold_jump: jumping to the end of a freshly loaded (unlexed) 100,000-line
//      file, proving bounded per-frame lexing keeps cold jumps well within budget.
//   2. scroll: steady-state scrolling across fractional row offsets with full
//      syntax highlighting enabled on every visible row.
//   3. edit_1l: single-line edit in the middle of the 100,000-line file,
//      asserting relexed_lines == 1.
//   4. edit_unclosed: opening an unclosed "/*" block comment near the top of a
//      fully lexed 100,000-line file, asserting bounded re-lexing and lazy tail
//      invalidation (relexed_lines <= DEFAULT_EDIT_RELEX_BUDGET).

CANVAS_W :: f32(800)
CANVAS_H :: f32(500)
VIEW_ID  :: dagda.Object_Id(1000)

Bench_State :: struct {
	cv:              codeview.Code_View,
	target:          codeview.Target,
	source:          string,
	target_scroll_y: f32,
}

on_bench_key :: proc(user_data: rawptr, key: sdlhost.Key, mods: sdlhost.Key_Mods, repeat: bool) -> bool {
	_ = mods
	_ = repeat
	if key != .PageDown {
		return false
	}
	s := (^Bench_State)(user_data)
	return sdlhost.scroll_set_offset(VIEW_ID, {0, s.target_scroll_y})
}

build_large_source :: proc(rows: int) -> string {
	b: strings.Builder
	strings.builder_init_len_cap(&b, 0, rows * 60)
	for i in 0 ..< rows {
		switch i % 4 {
		case 0:
			fmt.sbprintf(&b, "item_%06d :: proc(x: int) -> int {{ return x + %d }} // line %d\n", i, i, i + 1)
		case 1:
			fmt.sbprintf(&b, "\tmsg_%06d := \"payload-%d\" // synthetic benchmark row\n", i, i)
		case 2:
			fmt.sbprintf(&b, "\tif x > %d {{ return %d }}\n", i, i * 2)
		case 3:
			fmt.sbprintf(&b, "\tval_%06d: f64 = %d.25\n", i, i)
		}
	}
	return strings.to_string(b)
}

build_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	s := (^Bench_State)(user_data)
	codeview.target_begin(&s.target)
	codeview.emit(&s.cv, &s.target, {0, 0, CANVAS_W, CANVAS_H})
	return codeview.target_end(&s.target, {CANVAS_W, CANVAS_H})
}

dispatch_jump :: proc(h: ^sdlhost.Host, s: ^Bench_State, y: f32) {
	s.target_scroll_y = y
	ev: sdl.Event
	ev.type = .KEY_DOWN
	ev.key.key = sdl.K_PAGEDOWN
	_, _, _ = sdlhost.host_dispatch_key_event(h, &ev)
}

main :: proc() {
	rows := 100_000
	samples := 101
	if len(os.args) >= 2 {
		if v, ok := strconv.parse_int(os.args[1]); ok && v > 0 {
			rows = v
		} else {
			fmt.eprintln("usage: code-view-bench [ROWS] [SAMPLES]")
			os.exit(2)
		}
	}
	if len(os.args) >= 3 {
		if v, ok := strconv.parse_int(os.args[2]); ok && v > 0 {
			samples = v
		} else {
			fmt.eprintln("usage: code-view-bench [ROWS] [SAMPLES]")
			os.exit(2)
		}
	}

	if !sdl.Init({.VIDEO}) {
		panic(string(sdl.GetError()))
	}
	defer sdl.Quit()

	tracker: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracker, context.allocator)
	defer mem.tracking_allocator_destroy(&tracker)
	context.allocator = mem.tracking_allocator(&tracker)

	s: Bench_State
	s.source = build_large_source(rows)
	defer delete(s.source)
	if !codeview.target_init(&s.target) {
		panic("target_init failed")
	}
	defer codeview.target_destroy(&s.target)

	codeview.init(&s.cv, VIEW_ID, codeview.default_options(dark = true))
	defer codeview.destroy(&s.cv)
	codeview.set_code(&s.cv, "odin", s.source)
	// Do NOT pre-lex before cold_jump!

	app := sdlhost.App{
		title     = "Code View Benchmark",
		width     = i32(CANVAS_W),
		height    = i32(CANVAS_H),
		user_data = &s,
		canvas    = build_canvas,
		on_key    = on_bench_key,
	}
	codeview.target_attach(&s.target, &app)

	h := sdlhost.Host{app = app}
	if !sdl.CreateWindowAndRenderer("Code View Bench", i32(CANVAS_W), i32(CANVAS_H), {.HIDDEN}, &h.window, &h.renderer) {
		panic(string(sdl.GetError()))
	}
	defer sdl.DestroyWindow(h.window)
	defer sdl.DestroyRenderer(h.renderer)
	if !sdlhost.font_init(&h.font) {
		panic("font unavailable")
	}
	defer sdlhost.font_destroy(&h.font)
	defer dagda.frame_destroy(&h.frame)
	defer dagda.frame_destroy(&h.driver_frame)

	h.viewport = {width = CANVAS_W, height = CANVAS_H}
	if !sdlhost.host_rebuild_frame(&h) || !sdlhost.host_render(&h) {
		panic("initial frame failed")
	}

	row_h := codeview.single_row_height(s.cv.opts.font_size)
	max_y := max(f32(rows) * row_h - CANVAS_H, 0)

	fmt.println("operation,rows,sample,frame_ns,lex_ns,relexed_lines,elements_submitted,visible_rows,allocs,alloc_bytes,live_bytes")

	// 1. Cold jump to the end of a freshly unlexed 100,000-line file.
	for i in -5 ..< samples {
		// Reset scroll to 0 and frontier to 0 before each cold jump.
		dispatch_jump(&h, &s, 0)
		s.cv.doc.lexed_to = 0
		lex_before := s.cv.doc.total_relexed_lines
		allocs, allocated := tracker.total_allocation_count, tracker.total_memory_allocated

		target_row := max(rows - 30 - ((i + 5) % 17), 0)
		jump_y := min(f32(target_row) * row_h, max_y)

		start := time.tick_now()
		dispatch_jump(&h, &s, jump_y)
		if !sdlhost.host_rebuild_frame(&h) || !sdlhost.host_render(&h) {
			panic("cold_jump frame failed")
		}
		elapsed := time.tick_since(start)
		relexed := s.cv.doc.total_relexed_lines - lex_before
		if relexed > codeview.LEX_LINES_PER_FRAME {
			fmt.eprintf("FAIL: cold_jump lexed %d lines (cap %d)\n", relexed, codeview.LEX_LINES_PER_FRAME)
			os.exit(1)
		}

		if i >= 0 {
			fmt.printf(
				"cold_jump,%d,%d,%d,0,%d,%d,%d,%d,%d,%d\n",
				rows, i, i64(elapsed), relexed,
				len(h.frame.elements), s.cv.last_visible_rows,
				tracker.total_allocation_count - allocs,
				tracker.total_memory_allocated - allocated,
				tracker.current_memory_allocated,
			)
		}
	}

	// Catch up the lazy frontier via bounded chunks before steady-state scroll.
	for s.cv.doc.lexed_to < rows {
		_, _ = highlight.doc_lex_chunk(&s.cv.doc, rows - 1, codeview.LEX_LINES_PER_FRAME)
	}

	// 2. Steady-state scroll across the 100,000-line file (5 warmup + samples).
	for i in -5 ..< samples {
		allocs, allocated := tracker.total_allocation_count, tracker.total_memory_allocated
		target_row := ((i + 5) * 971) % max(rows - 30, 1)
		scroll_y := min(f32(target_row) * row_h + row_h * 0.5, max_y)

		start := time.tick_now()
		dispatch_jump(&h, &s, scroll_y)
		if !sdlhost.host_rebuild_frame(&h) || !sdlhost.host_render(&h) {
			panic("scroll frame failed")
		}
		elapsed := time.tick_since(start)

		if i >= 0 {
			fmt.printf(
				"scroll,%d,%d,%d,0,0,%d,%d,%d,%d,%d\n",
				rows, i, i64(elapsed),
				len(h.frame.elements), s.cv.last_visible_rows,
				tracker.total_allocation_count - allocs,
				tracker.total_memory_allocated - allocated,
				tracker.current_memory_allocated,
			)
		}
	}

	// 3. Single-line incremental edit benchmark (must re-lex ONLY 1 line).
	edit_row := min(rows / 2, rows - 1)
	if len(h.frame.scroll_containers) > 0 {
		edit_row = clamp(h.frame.scroll_containers[0].visible_rows.first + 5, 0, rows - 1)
	}

	edit_buf: [128]u8
	for i in -5 ..< samples {
		allocs, allocated := tracker.total_allocation_count, tracker.total_memory_allocated
		new_line := fmt.bprintf(edit_buf[:], "item_%06d :: proc(x: int) -> int {{ return x + %d }} // edit %d", edit_row, i + 1000, i + 5)

		start := time.tick_now()
		relexed := codeview.edit_line(&s.cv, edit_row, new_line)
		lex_elapsed := time.tick_since(start)
		if relexed != 1 {
			fmt.eprintf("FAIL: expected 1 relexed line, got %d\n", relexed)
			os.exit(1)
		}
		if !sdlhost.host_rebuild_frame(&h) || !sdlhost.host_render(&h) {
			panic("edit frame failed")
		}
		frame_elapsed := time.tick_since(start)

		if i >= 0 {
			fmt.printf(
				"edit_1l,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d\n",
				rows, i, i64(frame_elapsed), i64(lex_elapsed), relexed,
				len(h.frame.elements), s.cv.last_visible_rows,
				tracker.total_allocation_count - allocs,
				tracker.total_memory_allocated - allocated,
				tracker.current_memory_allocated,
			)
		}
	}

	// 4. Unclosed block-comment edit near the top of a fully lexed 100k file:
	//    must stay bounded (<= DEFAULT_EDIT_RELEX_BUDGET) and pull lexed_to back.
	top_edit_row := min(10, max(rows - 1, 0))
	dispatch_jump(&h, &s, 0)
	_ = sdlhost.host_rebuild_frame(&h)

	for i in -5 ..< samples {
		// Restore clean line and full frontier before each measured unclosed edit.
		_ = codeview.edit_line(&s.cv, top_edit_row, "item_000010 :: proc(x: int) -> int { return x + 10 }")
		_ = highlight.doc_ensure_states_to(&s.cv.doc, rows - 1)
		allocs, allocated := tracker.total_allocation_count, tracker.total_memory_allocated
		comment_line := fmt.bprintf(edit_buf[:], "/* unclosed block comment #%d", i + 5)

		start := time.tick_now()
		relexed := codeview.edit_line(&s.cv, top_edit_row, comment_line)
		lex_elapsed := time.tick_since(start)
		if relexed <= 0 || relexed > highlight.DEFAULT_EDIT_RELEX_BUDGET {
			fmt.eprintf("FAIL: unclosed comment edit relexed %d lines (budget %d)\n", relexed, highlight.DEFAULT_EDIT_RELEX_BUDGET)
			os.exit(1)
		}
		if s.cv.doc.lexed_to != top_edit_row + relexed {
			fmt.eprintf("FAIL: expected lexed_to=%d after unclosed edit, got %d\n", top_edit_row + relexed, s.cv.doc.lexed_to)
			os.exit(1)
		}
		if !sdlhost.host_rebuild_frame(&h) || !sdlhost.host_render(&h) {
			panic("edit_unclosed frame failed")
		}
		frame_elapsed := time.tick_since(start)

		if i >= 0 {
			fmt.printf(
				"edit_unclosed,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d\n",
				rows, i, i64(frame_elapsed), i64(lex_elapsed), relexed,
				len(h.frame.elements), s.cv.last_visible_rows,
				tracker.total_allocation_count - allocs,
				tracker.total_memory_allocated - allocated,
				tracker.current_memory_allocated,
			)
		}
	}
}
