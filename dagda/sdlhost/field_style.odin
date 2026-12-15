package sdlhost

import "core:c"
import "core:fmt"
import "core:math"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// Per-field text styles for plain editable fields (#355): resolution into
// Frame.field_styles, font-size lookup shared by text_edit_layout /
// text_edit_multiline_layout, and the read-only driver op {"op":"ime-area"}.

// host_resolve_field_styles rebuilds h.frame.field_styles from
// App.field_styles: the first valid entry for each editable .Label element in
// this frame. Fast-paths with zero work when App.field_styles is empty.
@(private = "package")
host_resolve_field_styles :: proc(h: ^Host) {
	clear(&h.field_styles)
	h.frame.field_styles = nil
	if len(h.app.field_styles) == 0 {
		return
	}
	outer: for entry in h.app.field_styles {
		san := dagda.field_style_sanitize(entry)
		if !dagda.field_style_is_set(san) {
			continue
		}
		for seen in h.field_styles {
			if seen.id == san.id {
				continue outer
			}
		}
		el, found := dagda.find(h.frame, san.id)
		if !found || el.kind != .Label || !text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, san.id) {
			continue
		}
		_, _ = append(&h.field_styles, san)
	}
	h.frame.field_styles = h.field_styles[:]
}

// text_edit_px returns the logical font size in window points for an editable
// field. When id is provided and has an explicit valid Field_Style.font_size
// in frame.field_styles, it scales by the fitted canvas scale (matching
// Label_Style.font_size and Text_Style.font_size); otherwise it keeps the
// legacy 24-point base scaled by the clamped text scale.
@(private = "package")
text_edit_px :: proc(frame: dagda.Frame, zoomed := false, id: Maybe(dagda.Object_Id) = nil) -> f32 {
	if fid, has_id := id.?; has_id {
		if size, ok := dagda.field_font_size_of(frame, fid); ok && size > 0 && !math.is_inf(size) {
			return max(size * frame_canvas_scale(frame, zoomed), 1)
		}
	}
	return max(24 * frame_text_scale(frame, zoomed), zoomed ? 6 : 12)
}

// host_ime_area_op answers the read-only driver op {"op":"ime-area"} (#355):
// the live SDL text-input candidate rectangle and cursor offset reported by
// SDL_GetTextInputArea, together with whether an editable field is focused.
@(private = "package")
host_ime_area_op :: proc(ctx: rawptr, frame: dagda.Frame, req: driver.Request) -> (reply: string, applied: bool) {
	_ = frame
	_ = req
	h := (^Host)(ctx)
	b: strings.Builder
	strings.builder_init(&b)
	area: sdl.Rect
	cursor: c.int
	win := h.ime_window != nil ? h.ime_window : h.window
	if win != nil {
		_ = sdl.GetTextInputArea(win, &area, &cursor)
	}
	if h.text_edit.focused {
		composing := dagda.is_composing(&h.text_edit.session)
		fmt.sbprintf(&b, `{{"ok":true,"active":true,"field_id":%d,"composing":%v,"x":%d,"y":%d,"width":%d,"height":%d,"cursor":%d}}`,
			u64(h.text_edit.active_id), composing, area.x, area.y, area.w, area.h, cursor)
	} else {
		fmt.sbprintf(&b, `{{"ok":true,"active":false,"x":%d,"y":%d,"width":%d,"height":%d,"cursor":%d}}`,
			area.x, area.y, area.w, area.h, cursor)
	}
	return strings.to_string(b), false
}
