package main

import "core:fmt"
import "core:log"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

// Development source capture (#168); release storage is zero-sized.
DEV_SOURCES :: #config(DAGDA_SOURCE_LOCATIONS, false)
when DEV_SOURCES {
	Sources_Table :: [2]dagda.Source_Location_Entry
} else {
	Sources_Table :: struct {}
}

Counter :: struct {
	count:     int,
	label_buf: [32]u8,
	elements:  [2]dagda.Canvas_Element,
	sources: Sources_Table,
}

counter_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	c := (^Counter)(user_data)
	text := fmt.bprintf(c.label_buf[:], "%d", c.count)
	vp, ok := sdlhost.current_viewport()
	size := ok ? vp : dagda.Size{360, 180}
	// Each element is declared on its own line through
	// dagda.annotate_canvas_element, which also captures that line as the
	// element's source entry (#168) in development builds made with
	// -define:DAGDA_SOURCE_LOCATIONS=true; element literals are unchanged.
	el0, src0 := dagda.annotate_canvas_element({info = {id = 1, role = "counter.value"}, kind = .Label, text = text, bounds = {}})
	c.elements[0] = el0
	when DEV_SOURCES { c.sources[0] = src0 }
	el1, src1 := dagda.annotate_canvas_element({info = {id = 2, role = "counter.increment"}, kind = .Button, text = "Increment", bounds = {}})
	c.elements[1] = el1
	when DEV_SOURCES { c.sources[1] = src1 }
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
		log.infof("counter incremented to %d", c.count)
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
		title            = "Dagda — Counter",
		width            = 360,
		height           = 180,
		user_data        = &counter,
		canvas           = counter_canvas,
		handle           = counter_handle,
	}
	when DEV_SOURCES {
		app.source_locations = counter.sources[:]
	}
	if code := sdlhost.run(app, opts); code != 0 {
		os.exit(code)
	}
}
