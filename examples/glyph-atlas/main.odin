package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:unicode/utf8"
import "dagda:dagda"
import "dagda:dagda/sdlhost"
import sdl "vendor:sdl3"

// All rows remain in the resolved frame, including the ones below the clip.
ROW_COUNT :: #config(DAGDA_ATLAS_ROWS, 2000)

Demo :: struct {
	rows: [ROW_COUNT]dagda.Canvas_Element,
	text: [ROW_COUNT][48]u8,
	ids: [ROW_COUNT]dagda.Object_Id,
	scroll: [1]dagda.Scroll_Container,
	emoji: bool,
	labels: [1]dagda.Label_Style_Entry,
	size: dagda.Size,
	measure: bool,
	handle: sdlhost.Rebuild_Handle,
	start_ns: u64,
	samples: int,
	cjk: bool,
	cjk_rows: [20]dagda.Canvas_Element,
	cjk_text: [20][32*3]u8,
	cjk_styles: [20]dagda.Label_Style_Entry,
}

canvas :: proc(data: rawptr) -> dagda.Canvas {
	d := (^Demo)(data)
	if d.measure { d.start_ns = sdl.GetTicksNS() }
	if d.cjk { return {size = d.size, elements = d.cjk_rows[:]} }
	return {size = d.size, elements = d.rows[:d.emoji ? 1 : len(d.rows)]}
}

present :: proc(data: rawptr) {
	d := (^Demo)(data)
	if !d.measure { return }
	// Include resolution, all visible drawing and presentation. Exclude
	// startup and the event loop's wait for the next rebuild.
	if d.samples >= 5 {
		fmt.printf("frame_us %d\n", (sdl.GetTicksNS() - d.start_ns) / 1000)
	}
	d.samples += 1
	if d.samples == 35 {
		_ = sdlhost.request_close(d.handle)
	} else {
		_ = sdlhost.request_rebuild(d.handle)
	}
}

main :: proc() {
	opts, args, ok := sdlhost.parse_cli_args_split(os.args[1:], context.allocator)
	if !ok { os.exit(2) }
	defer delete(args)
	d := new(Demo)
	defer free(d)
	d.size = {640, 400}
	for arg in args {
		switch arg {
		case "--cjk": d.cjk = true
		case "--emoji": d.emoji = true
		case "--bench": d.measure = true
		case: os.exit(2)
		}
	}
	app := sdlhost.App{title = "Glyph atlas", user_data = d, canvas = canvas,
		on_present = present, rebuild_handle = &d.handle}
	if d.cjk {
		d.size = {800,640}
		ch := rune(0x4e00)
		for &row,i in d.cjk_rows {
			for col in 0..<32 {
				bytes, n := utf8.encode_rune(ch)
				copy(d.cjk_text[i][3*col:], bytes[:n])
				ch += 1
			}
			id := dagda.Object_Id(ch-32) // permanent first codepoint of this row
			row = {info = {id = id, role = "atlas.cjk"}, kind = .Label,
				text = string(d.cjk_text[i][:]), bounds = {0,f32(i*32),800,32}}
			d.cjk_styles[i] = {id = id, style = {font_size = 24, align = .Left, box = .None}}
		}
		app.label_styles = d.cjk_styles[:]
		app.width, app.height = i32(d.size.width), i32(d.size.height)
		if code := sdlhost.run(app,opts); code != 0 { os.exit(code) }
		return
	}
	if d.emoji {
		d.size = {3600, 64}
		line := strings.repeat("😀", 200)
		defer delete(line)
		d.rows[0] = {info = {id = 1, role = "atlas.emoji"}, kind = .Label, text = line, bounds = {0,0,3600,64}}
		d.labels[0] = {id = 1, style = {font_size = 14, align = .Left, box = .None}}
		app.label_styles = d.labels[:]
		app.width, app.height = i32(d.size.width), i32(d.size.height)
		if code := sdlhost.run(app, opts); code != 0 { os.exit(code) }
		return
	}
	// Assign each record its permanent ID when the dataset is created.
	next_id := dagda.Object_Id(1)
	for &row, i in d.rows {
		row = {info = {id = next_id, role = "atlas.row"}, kind = .Label,
			text = fmt.bprintf(d.text[i][:], "Inventory record %04d", next_id),
			bounds = {0, f32(i*32), d.size.width, 32}}
		d.ids[i] = next_id
		next_id += 1
	}
	d.scroll[0] = {id = next_id, role = "atlas.list", viewport = {0,0,d.size.width,d.size.height},
		content_size = {d.size.width, f32(len(d.rows)*32)}, child_ids = d.ids[:]}
	app.scroll_containers = d.scroll[:]
	app.width, app.height = i32(d.size.width), i32(d.size.height)
	if code := sdlhost.run(app, opts); code != 0 { os.exit(code) }
}
