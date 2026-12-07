#+test
package sdlhost

import "core:math"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

@(private = "file")
Label_Test_App :: struct {
	elements: [3]dagda.Canvas_Element,
	body:     string,
	overflow: string,
	single:   string,
}

@(private = "file")
label_test_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	app := (^Label_Test_App)(user_data)
	app.elements = {
		{info = {id = 20, role = "slide.body"}, kind = .Label, text = app.body, bounds = {x = 20, y = 20, width = 280, height = 150}},
		{info = {id = 21, role = "slide.overflow"}, kind = .Label, text = app.overflow, bounds = {x = 320, y = 20, width = 140, height = 70}},
		{info = {id = 22, role = "slide.single"}, kind = .Label, text = app.single, bounds = {x = 20, y = 200, width = 440, height = 56}},
	}
	return {size = {width = 480, height = 300}, elements = app.elements[:]}
}

// label_test_bright reports whether the window-point rectangle holds a pixel
// close to the label text color (240, 244, 250).
@(private = "file")
label_test_bright :: proc(surface: ^sdl.Surface, x0, y0, x1, y1: f32, scale: i32) -> bool {
	for y in i32(math.floor(y0 * f32(scale))) ..< i32(math.ceil(y1 * f32(scale))) {
		for x in i32(math.floor(x0 * f32(scale))) ..< i32(math.ceil(x1 * f32(scale))) {
			r, g, b, a: u8
			_ = sdl.ReadSurfacePixel(surface, x, y, &r, &g, &b, &a)
			if int(r) + int(g) + int(b) > 600 {
				return true
			}
		}
	}
	return false
}

@(test)
test_multiline_label_two_scales :: proc(t: ^testing.T) {
	sync.mutex_lock(&sdl_test_mu)
	defer sync.mutex_unlock(&sdl_test_mu)

	testing.expect(t, label_is_multiline("a\nb"))
	testing.expect(t, label_is_multiline("a\r\nb"))
	testing.expect(t, label_is_multiline("a\rb"))
	testing.expect(t, !label_is_multiline("Quarterly results"))

	viewport := dagda.Size{width = 480, height = 300}
	scales := [?]i32{1, 2}

	for scale in scales {
		surface := sdl.CreateSurface(i32(viewport.width) * scale, i32(viewport.height) * scale, .RGBA8888)
		if !testing.expect(t, surface != nil) { return }
		defer sdl.DestroySurface(surface)
		renderer := sdl.CreateSoftwareRenderer(surface)
		if !testing.expect(t, renderer != nil) { return }
		defer sdl.DestroyRenderer(renderer)

		state := Label_Test_App{
			body     = "Revenue\r\nMargin\n\nOutlook",
			overflow = "one\ntwo\nthree\nfour\nfive\nsix",
			single   = "Hi",
		}
		h: Host
		h.app = App{title = "Label Test", width = 480, height = 300, user_data = &state, canvas = label_test_canvas}
		h.viewport = viewport
		h.renderer = renderer
		h.menu.highlighted = -1
		if !testing.expect(t, font_init(&h.font)) { return }
		defer {
			font_destroy_textures(&h.font)
			font_destroy(&h.font)
			text_edit_destroy(&h.text_edit)
			dagda.frame_destroy(&h.driver_frame)
			dagda.frame_destroy(&h.frame)
		}
		if !testing.expect(t, host_rebuild_frame(&h)) { return }
		host_draw(&h)
		testing.expect(t, sdl.FlushRenderer(renderer))

		// Body: lines 0, 1 and 3 hold text at the multiline-field geometry,
		// left-aligned; line 2 is empty. CRLF counts as one break.
		body, _ := dagda.find(h.frame, 20)
		tx, first_y, px, line_h, _, _ := text_edit_multiline_layout(h.frame, body.bounds)
		for line in ([?]int{0, 1, 3}) {
			y := first_y + f32(line) * line_h
			testing.expectf(t, label_test_bright(surface, tx, y, tx + 24, y + px, scale), "body line %d must be painted at its own row, left-aligned (scale %d)", line, scale)
		}
		empty_y := first_y + 2 * line_h
		testing.expect(t, !label_test_bright(surface, tx, empty_y + 2, body.bounds.x + body.bounds.width - 2, empty_y + px - 2, scale), "the empty line must paint nothing")
		testing.expect(t, !label_test_bright(surface, tx, first_y + 4 * line_h, body.bounds.x + body.bounds.width - 2, body.bounds.y + body.bounds.height - 2, scale), "nothing below the last line")

		// Overflow: more lines than fit are clipped to the box.
		over, _ := dagda.find(h.frame, 21)
		below := over.bounds.y + over.bounds.height
		testing.expect(t, label_test_bright(surface, over.bounds.x, over.bounds.y, over.bounds.x + over.bounds.width, below, scale), "the overflow label must paint its first lines")
		testing.expect(t, !label_test_bright(surface, over.bounds.x, below + 1, over.bounds.x + over.bounds.width, below + 60, scale), "lines past the box must be clipped")

		// Single-line labels keep the centred painting: nothing at the left inset.
		single, _ := dagda.find(h.frame, 22)
		mid_y := single.bounds.y + single.bounds.height * 0.5
		testing.expect(t, !label_test_bright(surface, single.bounds.x + 4, mid_y - 8, single.bounds.x + 60, mid_y + 8, scale), "single-line label must stay centred")
		testing.expect(t, label_test_bright(surface, single.bounds.x + single.bounds.width * 0.5 - 30, mid_y - 12, single.bounds.x + single.bounds.width * 0.5 + 30, mid_y + 12, scale), "single-line label text must be near the centre")
	}
}

@(private = "file")
Parity_Test_App :: struct {
	elements: [1]dagda.Canvas_Element,
	ids:      [1]dagda.Object_Id,
	text:     string,
}

@(private = "file")
parity_test_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	app := (^Parity_Test_App)(user_data)
	app.elements = {
		{info = {id = 30, role = "slide.body"}, kind = .Label, text = app.text, bounds = {x = 40, y = 40, width = 200, height = 90}},
	}
	return {size = {width = 480, height = 300}, elements = app.elements[:]}
}

// Renders the same LF-delimited text, which overflows the box to the right
// and at the bottom, once as an unfocused multiline editable field (Edit) and
// once as a read-only label (Present), and requires identical pixels across
// the box and a margin around it.
@(test)
test_multiline_label_matches_unfocused_field_two_scales :: proc(t: ^testing.T) {
	sync.mutex_lock(&sdl_test_mu)
	defer sync.mutex_unlock(&sdl_test_mu)

	text := "A long first line that runs well past the right edge\nsecond\nthird\nfourth\nfifth"
	box := dagda.Rect{x = 40, y = 40, width = 200, height = 90}
	viewport := dagda.Size{width = 480, height = 300}
	scales := [?]i32{1, 2}

	for scale in scales {
		surfaces: [2]^sdl.Surface
		defer for s in surfaces { if s != nil { sdl.DestroySurface(s) } }

		for mode in 0 ..< 2 {
			editable := mode == 0
			surface := sdl.CreateSurface(i32(viewport.width) * scale, i32(viewport.height) * scale, .RGBA8888)
			if !testing.expect(t, surface != nil) { return }
			surfaces[mode] = surface
			renderer := sdl.CreateSoftwareRenderer(surface)
			if !testing.expect(t, renderer != nil) { return }
			defer sdl.DestroyRenderer(renderer)

			state := Parity_Test_App{text = text, ids = {30}}
			h: Host
			h.app = App{title = "Parity", width = 480, height = 300, user_data = &state, canvas = parity_test_canvas}
			if editable {
				h.app.text_edit = {enabled = true}
				h.app.editable_text_targets = state.ids[:]
				h.app.multiline_text_targets = state.ids[:]
			}
			h.viewport = viewport
			h.renderer = renderer
			h.menu.highlighted = -1
			if !testing.expect(t, font_init(&h.font)) { return }
			defer {
				font_destroy_textures(&h.font)
				font_destroy(&h.font)
				text_edit_destroy(&h.text_edit)
				dagda.frame_destroy(&h.driver_frame)
				dagda.frame_destroy(&h.frame)
			}
			if !testing.expect(t, host_rebuild_frame(&h)) { return }
			testing.expect_value(t, text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, 30), editable)
			host_draw(&h)
			testing.expect(t, sdl.FlushRenderer(renderer))
		}

		x0 := i32((box.x - 6) * f32(scale))
		y0 := i32((box.y - 6) * f32(scale))
		x1 := i32((box.x + box.width + 6) * f32(scale))
		y1 := i32((box.y + box.height + 6) * f32(scale))
		mismatches := 0
		text_px := 0
		for y in y0 ..< y1 {
			for x in x0 ..< x1 {
				a: [4]u8
				b: [4]u8
				_ = sdl.ReadSurfacePixel(surfaces[0], x, y, &a[0], &a[1], &a[2], &a[3])
				_ = sdl.ReadSurfacePixel(surfaces[1], x, y, &b[0], &b[1], &b[2], &b[3])
				if a != b {
					mismatches += 1
				}
				if int(b[0]) + int(b[1]) + int(b[2]) > 600 {
					text_px += 1
				}
			}
		}
		testing.expectf(t, text_px > 0, "the label must paint text (scale %d)", scale)
		testing.expectf(t, mismatches == 0, "Edit and Present must paint identical pixels, got %d differing (scale %d)", mismatches, scale)
	}
}
