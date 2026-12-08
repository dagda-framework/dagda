#+test
package sdlhost

import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

@(private = "file")
Palette_App :: struct {
	elements: [6]dagda.Canvas_Element,
}

@(private = "file")
palette_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	app := (^Palette_App)(user_data)
	app.elements = {
		{info = {id = 1, role = "plain"}, kind = .Button, text = "", bounds = {10, 10, 100, 40}},
		{info = {id = 2, role = "shape"}, kind = .Rectangle, bounds = {130, 10, 100, 40}},
		{info = {id = 3, role = "clear"}, kind = .Button, text = "", bounds = {130, 10, 100, 40}},
		{info = {id = 4, role = "styled"}, kind = .Button, text = "", bounds = {250, 10, 100, 40}},
		{info = {id = 5, role = "label"}, kind = .Label, text = "", bounds = {10, 70, 100, 40}},
		{info = {id = 6, role = "note"}, kind = .Label, text = "", bounds = {130, 70, 100, 40}},
	}
	return {size = {400, 200}, elements = app.elements[:]}
}

// App.button_styles resolves like label_styles: buttons in the frame only,
// entries with no explicit field ignored, first entry per ID wins.
@(test)
test_button_styles_resolve_per_rebuild :: proc(t: ^testing.T) {
	app: Palette_App
	styles := [?]dagda.Button_Style_Entry{
		{id = 99, style = {fill = dagda.Color{1, 1, 1, 255}}},  // not in the frame
		{id = 3, style = {}},                                    // nothing set: ignored
		{id = 3, style = {fill = dagda.Color{0, 0, 0, 0}}},      // first set entry wins
		{id = 3, style = {fill = dagda.Color{9, 9, 9, 255}}},
		{id = 5, style = {fill = dagda.Color{1, 2, 3, 255}}},   // a label: ignored
	}
	h: Host
	h.app = App{user_data = &app, canvas = palette_canvas, button_styles = styles[:]}
	h.viewport = {400, 200}
	h.menu.highlighted = -1
	defer {
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.frame)
		dagda.frame_destroy(&h.driver_frame)
		delete(h.button_styles)
	}
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, len(h.frame.button_styles), 1)
	s, ok := dagda.button_style_of(h.frame, 3)
	testing.expect(t, ok)
	fill, _ := s.fill.?
	testing.expect_value(t, fill, dagda.Color{0, 0, 0, 0})
	_, has5 := dagda.button_style_of(h.frame, 5)
	testing.expect(t, !has5)
}

// The default button colour a test should expect: the platform row's
// dark-scheme fill (#171), since headless tests run the dark scheme.
@(private = "file")
palette_default_button :: proc() -> [4]u8 {
	c := platform_defaults(host_platform_kind(), false).button_fill
	return {c.r, c.g, c.b, c.a}
}

@(private = "file")
palette_pixel :: proc(r: ^sdl.Renderer, x, y: i32) -> [4]u8 {
	rect := sdl.Rect{x = x, y = y, w = 1, h = 1}
	surf := sdl.RenderReadPixels(r, &rect)
	if surf == nil {
		return {}
	}
	defer sdl.DestroySurface(surf)
	out: [4]u8
	_ = sdl.ReadSurfacePixel(surf, 0, 0, &out[0], &out[1], &out[2], &out[3])
	return out
}

// The palette reaches the sheet, unstyled buttons and label boxes; a styled
// button with a transparent fill shows what is under it; a nil palette
// paints the built-in colours exactly as before.
@(test)
test_palette_and_button_style_pixels :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		testing.expect(t, false, "SDL_Init failed")
		return
	}
	defer sdl.Quit()
	win := sdl.CreateWindow("palette-test", 400, 200, {.HIDDEN})
	if win == nil {
		testing.expect(t, false, "CreateWindow failed")
		return
	}
	defer sdl.DestroyWindow(win)
	ren := sdl.CreateRenderer(win, nil)
	if ren == nil {
		testing.expect(t, false, "CreateRenderer failed")
		return
	}
	defer sdl.DestroyRenderer(ren)

	app: Palette_App
	graphics := [1]Graphic{{id = 2, fill = {220, 30, 30, 255}}}
	styles := [2]dagda.Button_Style_Entry{
		{id = 3, style = {fill = dagda.Color{}, border = dagda.Color{}}},
		{id = 4, style = {fill = dagda.Color{10, 200, 90, 255}, border = dagda.Color{10, 200, 90, 255}, corner_radius = 8}},
	}
	pal := dagda.Palette{
		sheet       = dagda.Color{240, 241, 243, 255},
		button_fill = dagda.Color{250, 250, 250, 255},
		label_fill  = dagda.Color{200, 210, 220, 255},
	}
	h: Host
	h.window = win
	h.renderer = ren
	h.viewport = {400, 200}
	h.menu.highlighted = -1
	h.app = App{user_data = &app, canvas = palette_canvas, graphics = graphics[:], button_styles = styles[:], palette = &pal}
	if !font_init(&h.font) {
		testing.expect(t, false, "font_init failed")
		return
	}
	defer {
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.frame)
		dagda.frame_destroy(&h.driver_frame)
		delete(h.button_styles)
		delete(h.label_styles)
		font_destroy(&h.font)
	}
	testing.expect(t, host_rebuild_frame(&h))
	host_draw(&h)
	_ = sdl.RenderPresent(ren)

	sheet := palette_pixel(ren, 380, 180)
	testing.expect_value(t, sheet, [4]u8{240, 241, 243, 255})
	plain := palette_pixel(ren, 60, 30)
	testing.expect_value(t, plain, [4]u8{250, 250, 250, 255})
	under := palette_pixel(ren, 180, 30)
	testing.expect_value(t, under, [4]u8{220, 30, 30, 255})
	styled := palette_pixel(ren, 300, 30)
	testing.expect_value(t, styled, [4]u8{10, 200, 90, 255})
	box := palette_pixel(ren, 60, 90)
	testing.expect_value(t, box, [4]u8{200, 210, 220, 255})
	// Rounded corner: the very corner pixel is the sheet, not the fill.
	corner := palette_pixel(ren, 250, 10)
	testing.expect_value(t, corner, [4]u8{240, 241, 243, 255})

	// No palette: the built-in sheet and button colours.
	h.app.palette = nil
	host_draw(&h)
	_ = sdl.RenderPresent(ren)
	testing.expect_value(t, palette_pixel(ren, 380, 180), [4]u8{26, 31, 42, 255})
	testing.expect_value(t, palette_pixel(ren, 60, 30), palette_default_button())
}

// A live theme change: the app rewrites its palette (or drops it) between
// frames and the next draw follows, with no rebuild of its tables. Colours
// the app's palette leaves unset come from the base layer.
@(test)
test_palette_live_change_and_layering :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		testing.expect(t, false, "SDL_Init failed")
		return
	}
	defer sdl.Quit()
	win := sdl.CreateWindow("palette-live", 400, 200, {.HIDDEN})
	if win == nil {
		testing.expect(t, false, "CreateWindow failed")
		return
	}
	defer sdl.DestroyWindow(win)
	ren := sdl.CreateRenderer(win, nil)
	if ren == nil {
		testing.expect(t, false, "CreateRenderer failed")
		return
	}
	defer sdl.DestroyRenderer(ren)

	app: Palette_App
	pal := dagda.Palette{sheet = dagda.Color{240, 241, 243, 255}}
	h: Host
	h.window = win
	h.renderer = ren
	h.viewport = {400, 200}
	h.menu.highlighted = -1
	h.app = App{user_data = &app, canvas = palette_canvas, palette = &pal}
	if !font_init(&h.font) {
		testing.expect(t, false, "font_init failed")
		return
	}
	defer {
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.frame)
		dagda.frame_destroy(&h.driver_frame)
		delete(h.label_styles)
		delete(h.button_styles)
		font_destroy(&h.font)
	}
	testing.expect(t, host_rebuild_frame(&h))
	draw :: proc(h: ^Host) {
		host_draw(h)
		_ = sdl.RenderPresent(h.renderer)
	}

	// A partial palette: the sheet is the app's, the button the base's.
	draw(&h)
	testing.expect_value(t, palette_pixel(ren, 380, 180), [4]u8{240, 241, 243, 255})
	testing.expect_value(t, palette_pixel(ren, 60, 30), palette_default_button())

	// Rewritten in place (a theme switch): the next frame follows.
	pal = {sheet = dagda.Color{20, 21, 22, 255}, button_fill = dagda.Color{1, 120, 60, 255}}
	draw(&h)
	testing.expect_value(t, palette_pixel(ren, 380, 180), [4]u8{20, 21, 22, 255})
	testing.expect_value(t, palette_pixel(ren, 60, 30), [4]u8{1, 120, 60, 255})

	// Dropped: back to the base layer exactly.
	h.app.palette = nil
	draw(&h)
	testing.expect_value(t, palette_pixel(ren, 380, 180), [4]u8{26, 31, 42, 255})
	testing.expect_value(t, palette_pixel(ren, 60, 30), palette_default_button())
}

// One colour path (#151 with #170): explicit App.palette, then the system
// appearance, then the legacy colours. A live system theme change moves
// what the app's palette leaves unset and nothing it sets.
@(test)
test_palette_over_system_appearance_live :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		testing.expect(t, false, "SDL_Init failed")
		return
	}
	defer sdl.Quit()
	win := sdl.CreateWindow("palette-appearance", 400, 200, {.HIDDEN})
	if win == nil {
		testing.expect(t, false, "CreateWindow failed")
		return
	}
	defer sdl.DestroyWindow(win)
	ren := sdl.CreateRenderer(win, nil)
	if ren == nil {
		testing.expect(t, false, "CreateRenderer failed")
		return
	}
	defer sdl.DestroyRenderer(ren)

	app: Palette_App
	h: Host
	h.window = win
	h.renderer = ren
	h.viewport = {400, 200}
	h.menu.highlighted = -1
	h.appearance = {initialized = true, headless = true, current = dagda.appearance_default()}
	h.app = App{user_data = &app, canvas = palette_canvas}
	if !font_init(&h.font) {
		testing.expect(t, false, "font_init failed")
		return
	}
	defer {
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.frame)
		dagda.frame_destroy(&h.driver_frame)
		delete(h.label_styles)
		delete(h.button_styles)
		font_destroy(&h.font)
	}
	testing.expect(t, host_rebuild_frame(&h))
	draw :: proc(h: ^Host) {
		host_draw(h)
		_ = sdl.RenderPresent(h.renderer)
	}
	scheme :: proc(t: ^testing.T, h: ^Host, line: string) {
		_, ok := appearance_apply_control_line(h, line)
		testing.expect(t, ok, line)
	}
	SHEET :: [2]i32{380, 180}
	sheet :: proc(ren: ^sdl.Renderer) -> [4]u8 { return palette_pixel(ren, SHEET.x, SHEET.y) }

	// No app palette: the sheet follows the system scheme live.
	scheme(t, &h, "scheme=dark")
	draw(&h)
	testing.expect_value(t, sheet(ren), [4]u8{26, 31, 42, 255})
	scheme(t, &h, "scheme=light")
	draw(&h)
	testing.expect_value(t, sheet(ren), [4]u8{246, 248, 251, 255})
	scheme(t, &h, "scheme=dark")
	draw(&h)
	testing.expect_value(t, sheet(ren), [4]u8{26, 31, 42, 255})

	// An app palette that sets the sheet wins in either system scheme; the
	// letterbox it leaves unset still follows the system.
	pal := dagda.Palette{sheet = dagda.Color{240, 241, 243, 255}}
	h.app.palette = &pal
	scheme(t, &h, "scheme=dark")
	draw(&h)
	testing.expect_value(t, sheet(ren), [4]u8{240, 241, 243, 255})
	testing.expect_value(t, host_palette(&h).letterbox, Maybe(dagda.Color)(dagda.Color{14, 16, 22, 255}))
	scheme(t, &h, "scheme=light")
	draw(&h)
	testing.expect_value(t, sheet(ren), [4]u8{240, 241, 243, 255})
	testing.expect_value(t, host_palette(&h).letterbox, Maybe(dagda.Color)(dagda.Color{228, 232, 238, 255}))

	// The app switches its own theme live, then drops its palette: the
	// system scheme (still light) takes the sheet back.
	pal.sheet = dagda.Color{20, 21, 22, 255}
	draw(&h)
	testing.expect_value(t, sheet(ren), [4]u8{20, 21, 22, 255})
	h.app.palette = nil
	draw(&h)
	testing.expect_value(t, sheet(ren), [4]u8{246, 248, 251, 255})
}
