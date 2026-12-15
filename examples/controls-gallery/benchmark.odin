package main

import "core:fmt"
import "dagda:dagda/sdlhost"
import sdl "vendor:sdl3"

// Exercise the real gallery builders and host menu over the bevelled skin's
// gradient sheet. The field keeps its editing session while File is open.
Gallery_Benchmark :: struct {
	active: bool,
	frame: int,
	start: u64,
	handle: sdlhost.Rebuild_Handle,
	items: [2]sdlhost.Menu_Item,
	menus: [1]sdlhost.Menu,
}

gallery_bench_attach :: proc(m: ^Model, app: ^sdlhost.App) {
	b := &m.bench
	b.items = {
		{info = {701, "bench.save"}, text = "Save report", enabled = true},
		{info = {702, "bench.export"}, text = "Export…", enabled = true},
	}
	b.menus = {{text = "File", items = b.items[:]}}
	app.menus = b.menus[:]
	app.rebuild_handle = &b.handle
	app.on_present = gallery_bench_present
}

gallery_bench_begin :: proc(m: ^Model) {
	m.bench.start = sdl.GetTicksNS()
	if m.bench.frame == 1 { _ = sdlhost.request_text_focus(cid(m.entry,1)) }
}

gallery_bench_present :: proc(data: rawptr) {
	m := (^Model)(data)
	b := &m.bench
	if b.frame >= 5 { fmt.printf("frame_us %d\n", (sdl.GetTicksNS()-b.start)/1000) }
	b.frame += 1
	if b.frame == 3 {
		key: sdl.Event
		key.type = .KEY_DOWN
		key.key.key, key.key.down = sdl.K_F10, true
		_ = sdl.PushEvent(&key)
	}
	if b.frame == 35 { _ = sdlhost.request_close(b.handle) }
	else { _ = sdlhost.request_rebuild(b.handle) }
}
