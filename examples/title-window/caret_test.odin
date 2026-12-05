package main

import "core:math"
import "core:testing"
import title_model "../title-model"
import sdl "vendor:sdl3"

@(test)
test_title_field_caret_pixels :: proc(t: ^testing.T) {
	if !testing.expect(t, sdl.Init({.VIDEO})) { return }
	defer sdl.Quit()
	window := sdl.CreateWindow("caret test", WINDOW_WIDTH, WINDOW_HEIGHT, {})
	if !testing.expect(t, window != nil) { return }
	defer sdl.DestroyWindow(window)
	model: title_model.Model
	if !testing.expect(t, title_model.init(&model, {id=1, role="slide.title"}, "Title") == .None) { return }
	defer title_model.destroy(&model)
	for scale in ([2]i32{1, 2}) {
		surface := sdl.CreateSurface(WINDOW_WIDTH*scale, WINDOW_HEIGHT*scale, .ABGR8888)
		if !testing.expect(t, surface != nil) { return }
		defer sdl.DestroySurface(surface)
		r := sdl.CreateSoftwareRenderer(surface)
		if !testing.expect(t, r != nil) { return }
		defer sdl.DestroyRenderer(r)
		win := Title_Window{window = window, renderer = r}
		if !testing.expect(t, font_init(&win.font)) { return }
		defer font_destroy(&win.font)
		editor_init(&win.editor, title_model_adapter(&model))
		defer editor_destroy(&win.editor)
		window_draw(&win)
		_ = sdl.FlushRenderer(r)
		layout := compute_title_layout(&win.font, &win.editor, win.title_box, TITLE_PX)
		x := i32(math.floor(layout.caret_x * f32(scale)))
		y := i32(win.title_box.y + 16) * scale
		for offset in -1..=scale {
			c: sdl.Color
			testing.expect(t, sdl.ReadSurfacePixel(surface, x+offset, y, &c.r, &c.g, &c.b, &c.a))
			if offset >= 0 && offset < scale {
				testing.expect_value(t, c, sdl.Color{240, 244, 250, 255})
			} else {
				testing.expect_value(t, c, sdl.Color{20, 23, 30, 255})
			}
		}
	}
}
