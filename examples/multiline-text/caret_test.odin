package main

import "core:math"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/sdlhost"
import sdl "vendor:sdl3"

@(test)
test_multiline_field_caret_pixels :: proc(t: ^testing.T) {
	if !testing.expect(t, sdl.Init({.VIDEO})) { return }
	defer sdl.Quit()
	window := sdl.CreateWindow("caret test", 960, 540, {})
	if !testing.expect(t, window != nil) { return }
	defer sdl.DestroyWindow(window)
	for scale in ([2]i32{1, 2}) {
		surface := sdl.CreateSurface(960*scale, 540*scale, .ABGR8888)
		if !testing.expect(t, surface != nil) { return }
		defer sdl.DestroySurface(surface)
		r := sdl.CreateSoftwareRenderer(surface)
		if !testing.expect(t, r != nil) { return }
		defer sdl.DestroyRenderer(r)
		state: Note_App
		note_init(&state, "Line one\nLine two", 0)
		defer note_destroy(&state)
		h := sdlhost.Host{renderer = r, window = window}
		h.app = {canvas = note_canvas, user_data = &state, text_edit = {enabled = true},
		         editable_text_targets = state.editable_ids[:], multiline_text_targets = state.body_ids[:]}
		if !testing.expect(t, sdlhost.font_init(&h.font)) { return }
		defer sdlhost.font_destroy(&h.font)
		if !testing.expect(t, sdlhost.host_rebuild_frame(&h)) { return }
		defer dagda.frame_destroy(&h.frame)
		defer sdlhost.text_edit_destroy(&h.text_edit)
		_ = sdlhost.text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, BODY_ID,
		                               h.app.editable_text_targets, h.app.multiline_text_targets)
		el, _ := dagda.find(h.frame, BODY_ID)
		read :: proc(s: ^sdl.Surface, x, y: i32) -> (color: sdl.Color) {
			_ = sdl.ReadSurfacePixel(s, x, y, &color.r, &color.g, &color.b, &color.a)
			return
		}
		for custom in ([2]bool{false, true}) {
			want := sdl.Color{240, 244, 250, 255}
			if custom {
				want = {15, 221, 89, 255}
				h.app.editing_colors = {caret = want, selection = sdl.Color{210, 51, 66, 255},
					preedit_background = sdl.Color{71, 42, 185, 255}, focus_border = sdl.Color{47, 211, 210, 255}}
			}
			h.text_edit.session.anchor, h.text_edit.session.caret = 0, 4
			sdlhost.host_draw(&h)
			_ = sdl.FlushRenderer(r)
			x, y, _ := sdlhost.text_edit_caret_pos(&h.text_edit, &h.font, h.frame, el.bounds, el.text, true)
			cx, cy := i32(math.ceil(x*f32(scale) - 0.5)), i32(math.ceil((y-2)*f32(scale) - 0.5))
			testing.expect(t, read(surface, cx-1, cy) != want)
			for i in 0..<scale { testing.expect_value(t, read(surface, cx+i, cy), want) }
			testing.expect(t, read(surface, cx+scale, cy) != want)
			if custom {
				testing.expect_value(t, read(surface, cx-2*scale, cy), sdl.Color{210, 51, 66, 255})
				testing.expect_value(t, read(surface, 85*scale, 40*scale), sdl.Color{47, 211, 210, 255})
				edit: sdl.Event
				edit.type, edit.edit.text = .TEXT_EDITING, "abc"
				_ = sdlhost.host_dispatch_text_event(&h, &edit)
				sdlhost.host_draw(&h)
				_ = sdl.FlushRenderer(r)
				tx, _, _, _, _, _ := sdlhost.text_edit_multiline_layout(h.frame, el.bounds)
				testing.expect_value(t, read(surface, i32(tx+4)*scale, cy), sdl.Color{71, 42, 185, 255})
			}
		}
	}
}
