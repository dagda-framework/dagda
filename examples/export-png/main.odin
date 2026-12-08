package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

// Export PNG (#288): a slide editor whose Export button renders only
// the slide canvas to a PNG at 960x600 (480x300 at 2x) with
// sdlhost.render_png, while the editor window keeps running. No Host
// internals are touched; the PNG bytes are written by the app and
// freed with the same allocator. --export-only does the same render
// with no window at all (it also works with an unusable video driver).

SLIDE_W :: f32(480)
SLIDE_H :: f32(300)

State :: struct {
	notes:      string,
	notes_buf:  [128]u8,
	status:     string,
	status_buf: [64]u8,
	elements:   [7]dagda.Canvas_Element,
	spans:      [1]dagda.Text_Style_Span,
	styled:     [1]dagda.Styled_Text_Entry,
	graphics:   [2]sdlhost.Graphic,
	images:     [1]sdlhost.Image_Source,
	pixels:     [16]u8,
	editable:   [1]dagda.Object_Id,
	palette:    dagda.Palette,
	families:   [1]dagda.Text_Family_Entry,
}

set_text :: proc(buf: []u8, value: string) -> string {
	copy(buf, value)
	return string(buf[:len(value)])
}

app_init :: proc(s: ^State) {
	s.notes = set_text(s.notes_buf[:], "Speaker notes")
	s.status = set_text(s.status_buf[:], "Ready")
	s.pixels = {255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 255, 255, 255, 255}
	s.spans = {{start = 0, end = 5, style = {bold = true, color = dagda.Color{250, 210, 90, 255}}}}
	s.styled = {{id = 1, spans = s.spans[:]}}
	s.graphics = {
		{id = 2, fill = {30, 90, 160, 255}, stroke = {255, 255, 255, 255}, stroke_width = 3, dash_length = 8, dash_gap = 4},
		{id = 3, image_id = 77, image_fit = .Stretch},
	}
	s.images = {{id = 77, format = .RGBA, width = 2, height = 2, bytes = s.pixels[:]}}
	s.editable = {30}
	s.palette = {sheet = dagda.Color{14, 44, 62, 255}, label_text = dagda.Color{255, 222, 130, 255}}
	s.families = {{id = 4, family = "serif"}}
}

slide_canvas :: proc(data: rawptr) -> dagda.Canvas {
	s := (^State)(data)
	els := [4]dagda.Canvas_Element{
		{info = {id = 1, role = "slide.title"}, kind = .Label, text = "Export Q3", bounds = {20, 16, 300, 40}},
		{info = {id = 2, role = "slide.chart"}, kind = .Rectangle, bounds = {20, 76, 200, 120}},
		{info = {id = 3, role = "slide.photo"}, kind = .Image, text = "77", bounds = {260, 76, 80, 80}},
		{info = {id = 4, role = "slide.body"}, kind = .Label, text = "Slide body \ud55c\uae00", bounds = {20, 220, 300, 40}},
	}
	copy(s.elements[:4], els[:])
	return {size = {SLIDE_W, SLIDE_H}, elements = s.elements[:4]}
}

canvas :: proc(data: rawptr) -> dagda.Canvas {
	slide := slide_canvas(data)
	s := (^State)(data)
	s.elements[4] = {info = {id = 30, role = "notes"}, kind = .Label, text = s.notes, bounds = {20, 330, 440, 36}}
	s.elements[5] = {info = {id = 50, role = "export"}, kind = .Button, text = "Export PNG", bounds = {20, 376, 140, 36}}
	s.elements[6] = {info = {id = 60, role = "status"}, kind = .Label, text = s.status, bounds = {180, 376, 320, 36}}
	out := slide
	out.size = {480, 430}
	out.elements = s.elements[:]
	return out
}

export_scale :: proc() -> f32 {
	if v, ok := os.lookup_env_alloc("EXPORT_SCALE", context.allocator); ok {
		defer delete(v)
		if f, parsed := strconv.parse_f32(v); parsed {
			return f
		}
	}
	return 2
}

do_export :: proc(s: ^State) -> bool {
	tables := sdlhost.Render_Png_Tables{
		graphics = s.graphics[:],
		images = s.images[:],
		styled_texts = s.styled[:],
		palette = &s.palette,
		text_families = s.families[:],
	}
	png, ok := sdlhost.render_png(slide_canvas, s, {SLIDE_W, SLIDE_H}, tables, scale = export_scale())
	if !ok {
		s.status = set_text(s.status_buf[:], "Export failed")
		return true
	}
	defer delete(png)
	path := "export.png"
	owned_path := ""
	if v, ok := os.lookup_env_alloc("EXPORT_PNG_PATH", context.allocator); ok && len(v) > 0 {
		owned_path = v
		path = v
	}
	defer delete(owned_path)
	if err := os.write_entire_file(path, png); err != nil {
		s.status = set_text(s.status_buf[:], "Export failed")
		return true
	}
	s.status = set_text(s.status_buf[:], fmt.tprintf("Exported %dx%d", int(SLIDE_W * export_scale()), int(SLIDE_H * export_scale())))
	return true
}

handle :: proc(data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	s := (^State)(data)
	if id == 50 && action == .Activate {
		return do_export(s)
	}
	return false
}

pointer_shape :: proc(_: rawptr, ev: sdlhost.Hover_Event) -> sdlhost.Pointer_Shape {
	// .Move marks the slide (a tool shape this branch already has);
	// it also proves the live cursor survives an export unchanged.
	if ev.has_target && (ev.target_id == 1 || ev.target_id == 2 || ev.target_id == 4) {
		return .Move
	}
	return .Auto
}

commit :: proc(data: rawptr, id: dagda.Object_Id, value: string) -> bool {
	s := (^State)(data)
	if id != 30 || len(value) > len(s.notes_buf) {
		return false
	}
	s.notes = set_text(s.notes_buf[:], value)
	return true
}

main :: proc() {
	s: State
	app_init(&s)
	export_only := false
	if v, ok := os.lookup_env_alloc("DAGDA_EXPORT_ONLY", context.allocator); ok {
		export_only = v == "1"
		delete(v)
	}
	if export_only {
		// Windowless: no sdlhost.run, no window. render_png needs no
		// video subsystem, so this also works with a bogus driver.
		os.exit(do_export(&s) && strings.contains(s.status, "Exported") ? 0 : 1)
	}
	opts, ok2 := sdlhost.parse_cli_args(os.args[1:])
	if !ok2 { os.exit(2) }
	os.exit(sdlhost.run({
		title = "Export PNG", width = 480, height = 430, user_data = &s,
		canvas = canvas, handle = handle, pointer_shape = pointer_shape,
		editable_text_targets = s.editable[:], multiline_text_targets = s.editable[:],
		graphics = s.graphics[:], images = s.images[:], styled_texts = s.styled[:],
		palette = &s.palette, text_families = s.families[:],
		text_edit = {enabled = true, on_commit = commit},
	}, opts))
}
