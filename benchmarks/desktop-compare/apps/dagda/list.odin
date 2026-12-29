// BENCH_SCENE=list: one 480 by 640 window holding BENCH_ROWS rows (default
// 10,000), 32 points tall, in a virtual list. With BENCH_SCROLL_AT_MS set,
// the list scrolls itself from that host time for BENCH_SCROLL_MS
// (default 5000) at BENCH_SCROLL_PX_S points per second (default 4000),
// the same schedule as apps/list.html, so the harness can measure the
// cost of a scroll without posting input.
package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

LIST_WIDTH  :: f32(480)
LIST_HEIGHT :: f32(640)
ROW_HEIGHT  :: f32(32)
MAX_ROWS    :: 1_000_000
MAX_BUILT   :: 64

ID_LIST  :: dagda.Object_Id(1)
ROW_BASE :: dagda.Object_Id(1000) // row r has the stable ID ROW_BASE + r

List_Bench :: struct {
	rows:       int,
	scroll_at:  u64,
	scroll_ms:  u64,
	speed:      f32,
	scrolling:  bool,
	started:    u64,
	interval:   sdlhost.Timer_Id,
	scheduled:  bool,
	labels:     [MAX_BUILT][64]u8,
	elements:   [MAX_BUILT]dagda.Canvas_Element,
	child_ids:  [MAX_BUILT]dagda.Object_Id,
	containers: [1]dagda.Scroll_Container,
}

env_int :: proc(key: string, fallback: int) -> int {
	if n, ok := strconv.parse_int(os.get_env(key, context.temp_allocator)); ok {
		return n
	}
	return fallback
}

list_row_index :: proc(data: rawptr, id: dagda.Object_Id) -> (int, bool) {
	b := (^List_Bench)(data)
	raw, base := u64(id), u64(ROW_BASE)
	if raw < base || raw - base >= u64(b.rows) {
		return 0, false
	}
	return int(raw - base), true
}

list_scroll_step :: proc(user_data: rawptr, id: sdlhost.Timer_Id) -> bool {
	b := (^List_Bench)(user_data)
	now := sdlhost.host_now_ms()
	if !b.scrolling {
		b.scrolling = true
		b.started = now
		b.interval = sdlhost.set_interval(16, list_scroll_step, b)
	}
	elapsed := min(now - b.started, b.scroll_ms)
	max_offset := max(f32(b.rows) * ROW_HEIGHT - LIST_HEIGHT, 0)
	_ = sdlhost.scroll_set_offset(ID_LIST, {0, min(b.speed * f32(elapsed) / 1000, max_offset)})
	if elapsed >= b.scroll_ms && b.interval != 0 {
		_ = sdlhost.cancel_timer(b.interval)
		b.interval = 0
	}
	return true
}

list_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	b := (^List_Bench)(user_data)
	vis := sdlhost.scroll_visible_rows(ID_LIST, LIST_HEIGHT, b.rows, ROW_HEIGHT, overscan = 1)
	count := min(vis.count, MAX_BUILT)
	for i in 0 ..< count {
		row := vis.first + i
		id := ROW_BASE + dagda.Object_Id(row)
		b.elements[i] = {
			info   = {id = id, role = "list.row"},
			kind   = .Label,
			text   = fmt.bprintf(b.labels[i][:], "Row %d — the quick brown fox", row + 1),
			bounds = {12, f32(row) * ROW_HEIGHT, LIST_WIDTH - 24, ROW_HEIGHT},
		}
		b.child_ids[i] = id
	}
	b.containers[0] = {
		id           = ID_LIST,
		role         = "list.body",
		viewport     = {0, 0, LIST_WIDTH, LIST_HEIGHT},
		content_size = {LIST_WIDTH, vis.total_height},
		child_ids    = b.child_ids[:count],
		virtual_list = {
			row_count       = b.rows,
			row_height      = ROW_HEIGHT,
			row_index_of    = list_row_index,
			row_lookup_data = b,
		},
	}
	return dagda.Canvas{size = {LIST_WIDTH, LIST_HEIGHT}, elements = b.elements[:count]}
}

list_ready :: proc(user_data: rawptr, handle: sdlhost.Rebuild_Handle) {
	b := (^List_Bench)(user_data)
	if b.scroll_at == 0 {
		return
	}
	now := sdlhost.host_now_ms()
	delay := b.scroll_at > now ? b.scroll_at - now : 1
	if sdlhost.set_timer(delay, list_scroll_step, b) == 0 {
		fmt.eprintln("list bench: could not schedule the scroll")
	}
}

run_list :: proc(opts: sdlhost.Run_Options) -> int {
	b := new(List_Bench)
	defer free(b)
	b.rows = clamp(env_int("BENCH_ROWS", 10_000), 1, MAX_ROWS)
	b.scroll_at = u64(max(env_int("BENCH_SCROLL_AT_MS", 0), 0))
	b.scroll_ms = u64(max(env_int("BENCH_SCROLL_MS", 5000), 0))
	b.speed = f32(max(env_int("BENCH_SCROLL_PX_S", 4000), 0))
	app := sdlhost.App{
		title             = "Dagda — List",
		width             = i32(LIST_WIDTH),
		height            = i32(LIST_HEIGHT),
		user_data         = b,
		canvas            = list_canvas,
		on_ready          = list_ready,
		scroll_containers = b.containers[:],
	}
	return sdlhost.run(app, opts)
}
