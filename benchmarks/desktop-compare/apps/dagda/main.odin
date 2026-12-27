// The counter in BENCH_WINDOWS windows (default 1), one counter each, for
// the multi-window memory sweep, or with BENCH_SCENE=list the long list in
// list.odin. Windows are placed on the same grid as
// the web counter apps: 4 per row, 380 by 240 points apart.
package main

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "dagda:dagda"
import "dagda:dagda/sdlhost"
import sdl "vendor:sdl3"

MAX_WINDOWS :: 32

Counter :: struct {
	count:     int,
	label_buf: [32]u8,
	elements:  [2]dagda.Canvas_Element,
}

Bench :: struct {
	windows:  int,
	counters: [MAX_WINDOWS]Counter,
}

counter_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	c := (^Counter)(user_data)
	text := fmt.bprintf(c.label_buf[:], "%d", c.count)
	vp, ok := sdlhost.current_viewport()
	size := ok ? vp : dagda.Size{360, 180}
	c.elements[0] = {info = {id = 1, role = "counter.value"}, kind = .Label, text = text}
	c.elements[1] = {info = {id = 2, role = "counter.increment"}, kind = .Button, text = "Increment"}
	canvas := dagda.Canvas{size = size, elements = c.elements[:]}
	items := [?]dagda.Layout_Node{
		dagda.layout_element(0, width = dagda.layout_percent(100), max_width = 328),
		dagda.layout_element(1, width = dagda.layout_percent(100), max_width = 328),
	}
	root := dagda.layout_column(items[:], gap = 8, padding = dagda.layout_padding_all(16), align = .Center, justify = .Center)
	_ = sdlhost.layout_canvas(&canvas, root)
	return canvas
}

counter_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	c := (^Counter)(user_data)
	if id == 2 && action == .Activate {
		c.count += 1
		return true
	}
	return false
}

on_start :: proc(user_data: rawptr, session: ^sdlhost.Window_Session) -> bool {
	b := (^Bench)(user_data)
	for i in 0 ..< b.windows {
		app := sdlhost.App{
			title     = "Dagda — Counter",
			width     = 360,
			height    = 180,
			user_data = &b.counters[i],
			canvas    = counter_canvas,
			handle    = counter_handle,
		}
		if _, _, ok := sdlhost.open_window(session, app); !ok {
			return false
		}
	}
	// sdlhost has no window placement, so the benchmark places its own
	// windows, in the order they opened.
	count: i32
	if list := sdl.GetWindows(&count); list != nil {
		defer sdl.free(list)
		windows := list[:count]
		slice.sort_by(windows, proc(a, b: ^sdl.Window) -> bool { return sdl.GetWindowID(a) < sdl.GetWindowID(b) })
		for w, i in windows {
			_ = sdl.SetWindowPosition(w, i32(40 + (i % 4) * 380), i32(60 + (i / 4) * 240))
		}
	}
	return true
}

main :: proc() {
	b := new(Bench)
	b.windows = 1
	if n, ok := strconv.parse_int(os.get_env("BENCH_WINDOWS", context.temp_allocator)); ok && n >= 1 {
		b.windows = min(n, MAX_WINDOWS)
	}
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		os.exit(2)
	}
	if os.get_env("BENCH_SCENE", context.temp_allocator) == "list" {
		os.exit(run_list(opts))
	}
	if code := sdlhost.run_multi({user_data = b, on_start = on_start}, opts); code != 0 {
		os.exit(code)
	}
}
