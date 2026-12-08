#+test
package sdlhost

import "core:image"
import "core:image/png"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Off-screen render_png (#288): same pixels as a live capture, caller
// owned bytes, leak-free repeats, no Host internals touched by callers.

@(private = "file")
RP_App :: struct {
	elements: [4]dagda.Canvas_Element,
	spans:    [1]dagda.Text_Style_Span,
	styled:   [1]dagda.Styled_Text_Entry,
	graphics: [2]Graphic,
	images:   [1]Image_Source,
	pixels:   [16]u8, // 2x2 RGBA: red, green / blue, white
}

@(private = "file")
rp_init :: proc(a: ^RP_App) {
	a.pixels = {255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 255, 255, 255, 255}
	a.spans = {{start = 0, end = 5, style = {bold = true, color = dagda.Color{250, 210, 90, 255}}}}
	a.styled = {{id = 1, spans = a.spans[:]}}
	a.graphics = {
		{id = 2, fill = {30, 90, 160, 255}, stroke = {255, 255, 255, 255}, stroke_width = 3, dash_length = 8, dash_gap = 4},
		{id = 3, image_id = 77, image_fit = .Stretch},
	}
	a.images = {{id = 77, format = .RGBA, width = 2, height = 2, bytes = a.pixels[:]}}
}

@(private = "file")
rp_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	a := (^RP_App)(user_data)
	a.elements = {
		{info = {id = 1, role = "title"}, kind = .Label, text = "Export Q3", bounds = {20, 16, 300, 40}},
		{info = {id = 2, role = "chart"}, kind = .Rectangle, bounds = {20, 76, 200, 120}},
		{info = {id = 3, role = "photo"}, kind = .Image, text = "77", bounds = {260, 76, 80, 80}},
		{info = {id = 4, role = "body"}, kind = .Label, text = "Slide body", bounds = {20, 220, 300, 40}},
	}
	return {size = {480, 300}, elements = a.elements[:]}
}

@(private = "file")
rp_tables :: proc(a: ^RP_App) -> Render_Png_Tables {
	return {
		graphics = a.graphics[:],
		images = a.images[:],
		styled_texts = a.styled[:],
	}
}

@(test)
test_render_png_matches_live_capture_and_repeats :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		return
	}
	a: RP_App
	rp_init(&a)

	// The live-window reference capture of the same canvas and tables.
	surface := sdl.CreateSurface(480, 300, .RGBA32)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	live_renderer := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, live_renderer != nil) { return }
	// (the renderer is destroyed by host_destroy_window_resources)
	live: Host
	live.app = App{title = "Live", width = 480, height = 300, user_data = &a, canvas = rp_canvas,
		graphics = a.graphics[:], images = a.images[:], styled_texts = a.styled[:]}
	live.viewport = {480, 300}
	live.renderer = live_renderer
	live.menu.highlighted = -1
	if !testing.expect(t, font_init(&live.font)) { return }
	defer {
		host_destroy_window_resources(&live)
		font_destroy(&live.font)
	}
	if !testing.expect(t, host_rebuild_frame(&live)) { return }
	live_png, captured := host_capture_png(&live, {width = 480, height = 300})
	if !testing.expect(t, captured) { return }
	defer delete(live_png)

	// Three exports of the same canvas: identical bytes to the live
	// capture (same size, software renderer, text/image/shape).
	for _ in 0 ..< 3 {
		off, ok := render_png(rp_canvas, &a, {480, 300}, rp_tables(&a))
		if !testing.expect(t, ok) { return }
		defer delete(off)
		testing.expect_value(t, len(off), len(live_png))
		testing.expect(t, string(off) == string(live_png), "off-screen PNG differs from the live capture")
	}

	// Caller-owned bytes at 2x: 960x600 PNG.
	big, ok2 := render_png(rp_canvas, &a, {480, 300}, rp_tables(&a), scale = 2)
	if !testing.expect(t, ok2) { return }
	defer delete(big)
	img, err := png.load_from_bytes(big, {.alpha_add_if_missing})
	if !testing.expect(t, err == nil) { return }
	defer png.destroy(img)
	testing.expect_value(t, img.width, 960)
	testing.expect_value(t, img.height, 600)
	// The 2x2 app image is drawn somewhere in its (scaled) bounds:
	// pure red at its top-left quadrant.
	{
		// The app-supplied 2x2 image (red top-left quadrant) appears,
		// strongly red, inside its scaled bounds.
		n := 0
		for y in 0 ..< img.height {
			for x in 0 ..< img.width {
				i := (y * img.width + x) * 4
				p := img.pixels[i:]
				if p[0] > 200 && p[1] < 80 && p[2] < 80 &&
					x >= 260 * 2 && x < 260 * 2 + 80 && y >= 76 * 2 && y < 76 * 2 + 80 {
					n += 1
				}
			}
		}
		testing.expectf(t, n > 100, "strongly red image pixels in scaled bounds: %d", n)
	}
}

@(test)
test_render_png_invalid_inputs :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		return
	}
	a: RP_App
	rp_init(&a)
	for bad in ([?]struct {
		size:  dagda.Size,
		scale: f32,
	}{{size = {0, 300}}, {size = {-4, 300}}, {size = {480, 300}, scale = -1}}) {
		png_bytes, ok := render_png(rp_canvas, &a, bad.size, rp_tables(&a), scale = bad.scale)
		testing.expect(t, !ok)
		testing.expect(t, png_bytes == nil)
	}
	png_bytes, ok := render_png(nil, &a, {480, 300}, rp_tables(&a))
	testing.expect(t, !ok && png_bytes == nil)
}

@(test)
test_render_png_preserves_hints_without_subsystems :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	// Drop every subsystem, then prove the export works and leaves a
	// caller-owned hint (set with priority before the call) and the
	// uninitialized state untouched.
	sdl.Quit()
	testing.expect_value(t, sdl.WasInit({.VIDEO}), sdl.InitFlags{})
	testing.expect(t, sdl.SetHintWithPriority(sdl.HINT_RENDER_DRIVER, "software", .OVERRIDE))
	a: RP_App
	rp_init(&a)
	png_bytes, ok := render_png(rp_canvas, &a, {480, 300}, rp_tables(&a))
	testing.expect(t, ok && len(png_bytes) > 0)
	delete(png_bytes)
	testing.expect_value(t, string(sdl.GetHint(sdl.HINT_RENDER_DRIVER)), "software")
	testing.expect_value(t, sdl.WasInit({.VIDEO}), sdl.InitFlags{})
	// Restore the shared test process baseline for later tests.
	sdl.ResetHint(sdl.HINT_RENDER_DRIVER)
	testing.expect(t, sdl.Init({.VIDEO}))
}
