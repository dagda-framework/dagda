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
// Measures:
//   1. Scrolling through a 100,000-line Odin file (builder + host resolve +
//      render + software present), keeping frame time flat and well under the
//      16.67 ms frame budget.
//   2. Single-line incremental edit on the 100,000-line file, verifying that
//      highlighting touches ONLY that 1 line (relexed_lines == 1).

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
	// Pre-populate state frontier across all rows so random scroll jumps and
	// single-line edits measure steady-state virtualised scrolling and O(1)
	// incremental re-lexing cleanly.
	_ = highlight.doc_ensure_states_to(&s.cv.doc, rows - 1)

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

	// 1. Scroll benchmark across the 100,000-line file (5 warmup + samples),
	// jumping across fractional row offsets through the public scroll API.
	for i in -5 ..< samples {
		allocs, allocated := tracker.total_allocation_count, tracker.total_memory_allocated
		target_row := ((i + 5) * 971) % max(rows - 30, 1)
		s.target_scroll_y = min(f32(target_row) * row_h + row_h * 0.5, max_y)
		ev: sdl.Event
		ev.type = .KEY_DOWN
		ev.key.key = sdl.K_PAGEDOWN

		start := time.tick_now()
		_, _, _ = sdlhost.host_dispatch_key_event(&h, &ev)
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

	// 2. Single-line incremental edit benchmark (must re-lex ONLY 1 line).
	// Pick a visible line near the current scroll position so the edit also
	// triggers a real visible repaint.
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
}
