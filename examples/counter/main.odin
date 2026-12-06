package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

Counter :: struct {
	count:     int,
	label_buf: [32]u8,
	elements:  [2]dagda.Canvas_Element,
}

counter_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	c := (^Counter)(user_data)
	text := fmt.bprintf(c.label_buf[:], "%d", c.count)
	vp, ok := sdlhost.current_viewport()
	size := ok ? vp : dagda.Size{360, 180}
	c.elements = {
		{info = {id = 1, role = "counter.value"}, kind = .Label, text = text},
		{info = {id = 2, role = "counter.increment"}, kind = .Button, text = "Increment"},
	}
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

main :: proc() {
	counter: Counter
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: counter [--socket <socket-path>]")
		os.exit(2)
	}
	app := sdlhost.App{
		title     = "Dagda — Counter",
		width     = 360,
		height    = 180,
		user_data = &counter,
		canvas    = counter_canvas,
		handle    = counter_handle,
	}
	if code := sdlhost.run(app, opts); code != 0 {
		os.exit(code)
	}
}
