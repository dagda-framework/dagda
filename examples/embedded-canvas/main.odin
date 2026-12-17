package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"
import sdl "vendor:sdl3"

Panel :: struct {
	elements: [2]dagda.Canvas_Element,
	graphics: [1]sdlhost.Graphic,
}

canvas :: proc(data: rawptr) -> dagda.Canvas {
	return {size={120,80}, elements=(^Panel)(data).elements[:]}
}

activate :: proc(data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	if id != 2 || action != .Activate { return false }
	(^Panel)(data).graphics[0].fill = {42,177,80,255}
	return true
}

main :: proc() {
	when ODIN_OS == .Darwin {
		pool := view_pool()
		defer pool->drain()
		view := detached_view()
		if view == nil { os.exit(1) }
		defer view->release()
	}
	panel := Panel{
		elements={
			{info={1,"panel.swatch"}, kind=.Rectangle, bounds={8,8,32,24}},
			{info={2,"panel.apply"}, kind=.Button, text="Apply", bounds={8,40,80,32}},
		},
		graphics={{id=1, fill={220,110,40,255}}},
	}
	surface := sdl.CreateSurface(240,160,.RGBA32)
	if surface == nil { os.exit(1) }
	defer sdl.DestroySurface(surface)
	e := sdlhost.embed_surface(surface, {120,80}, canvas, &panel, {graphics=panel.graphics[:]}, activate)
	if e == nil { os.exit(1) }
	defer sdlhost.embed_destroy(e)
	// These calls normally come from the native event loop.
	for i in 0..<2 {
		if !sdlhost.embed_step(e) { os.exit(1) }
		when ODIN_OS == .Darwin {
			verify_view(e, view, panel.graphics[0].fill)
		}
		r,g,b,a: u8
		if !sdl.ReadSurfacePixel(surface,32,32,&r,&g,&b,&a) { os.exit(1) }
		fmt.printf("step %d: %d %d %d %d\n", i, r,g,b,a)
		if i == 0 && sdlhost.embed_click(e, {40,56}) != .Applied { os.exit(1) }
	}
}
