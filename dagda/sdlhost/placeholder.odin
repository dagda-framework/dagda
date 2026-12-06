package sdlhost

import "core:strings"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Text_Placeholder attaches visual placeholder text to an editable field
// identified by its stable dagda.Object_Id. Borrowed for the run like
// field_editing_colors and decoration_colors: keep backing arrays and
// placeholder strings valid until sdlhost.run returns, and refresh entries
// only from the host-thread builder.
//
// Drawn only while the field's committed text is empty and no IME preedit is
// active. Never enters el.text, driver inspect output, undo history, or
// on_commit. When color is nil, the host blends the field's resolved
// background and text colors so the placeholder follows App.editing_colors
// and App.field_editing_colors automatically.
Text_Placeholder :: struct {
	id:    dagda.Object_Id,
	text:  string,
	color: Maybe(sdl.Color),
}

@(private = "package")
text_placeholder_of :: proc(entries: []Text_Placeholder, id: dagda.Object_Id) -> (Text_Placeholder, bool) {
	for entry in entries {
		if entry.id == id && len(entry.text) > 0 {
			return entry, true
		}
	}
	return {}, false
}

@(private = "package")
text_placeholder_color :: proc(entry: Text_Placeholder, palette: Editing_Draw_Palette) -> sdl.Color {
	if c, ok := entry.color.?; ok {
		return c
	}
	ch :: proc(bg, fg: u8) -> u8 {
		return u8((u32(bg) + u32(fg) + 1) / 2)
	}
	return {
		ch(palette.background.r, palette.text.r),
		ch(palette.background.g, palette.text.g),
		ch(palette.background.b, palette.text.b),
		255,
	}
}

@(private = "package")
text_placeholder_draw_multiline :: proc(
	h: ^Host,
	text: string,
	draw_x: f32,
	first_line_y: f32,
	px: f32,
	line_h: f32,
	vis: dagda.Rect,
	color: sdl.Color,
	scale_x: f32,
	scale_y: f32,
) {
	caret_h := px + 6
	line_idx := 0
	line_start := 0
	for {
		rel_nl := strings.index_byte(text[line_start:], '\n')
		line_end := rel_nl >= 0 ? line_start + rel_nl : len(text)
		line_y := first_line_y + f32(line_idx) * line_h
		if line_y + caret_h >= vis.y && line_y - 3 <= vis.y + vis.height {
			line_text := text[line_start:line_end]
			if len(line_text) > 0 {
				font_draw_text(&h.font, h.renderer, line_text, draw_x, line_y, px, color, scale_x, scale_y)
			}
		}
		if rel_nl < 0 {
			break
		}
		line_start = line_end + 1
		line_idx += 1
	}
}
