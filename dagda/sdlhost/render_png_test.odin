#+test
package sdlhost

import "core:c"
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
	palette:  dagda.Palette,
	families: [1]dagda.Text_Family_Entry,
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
	a.palette = {sheet = dagda.Color{14, 44, 62, 255}, label_text = dagda.Color{255, 222, 130, 255}}
	a.families = {{id = 4, family = "serif"}}
}

@(private = "file")
rp_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	a := (^RP_App)(user_data)
	a.elements = {
		{info = {id = 1, role = "title"}, kind = .Label, text = "Export Q3", bounds = {20, 16, 300, 40}},
		{info = {id = 2, role = "chart"}, kind = .Rectangle, bounds = {20, 76, 200, 120}},
		{info = {id = 3, role = "photo"}, kind = .Image, text = "77", bounds = {260, 76, 80, 80}},
		{info = {id = 4, role = "body"}, kind = .Label, text = "Slide body \ud55c\uae00", bounds = {20, 220, 300, 40}},
	}
	return {size = {480, 300}, elements = a.elements[:]}
}

@(private = "file")
rp_tables :: proc(a: ^RP_App) -> Render_Png_Tables {
	return {
		graphics = a.graphics[:],
		images = a.images[:],
		styled_texts = a.styled[:],
		palette = &a.palette,
		text_families = a.families[:],
	}
}

@(test)
test_render_png_matches_live_capture_and_repeats :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		return
	}
	defer sdl.Quit()
	a: RP_App
	rp_init(&a)

	// The live-window reference captures of the same canvas and
	// tables, from an actual window (software renderer for exact
	// parity) at both scales, with the distinctive palette, the serif
	// selection and Hangul fallback text. Exact pixel equality holds
	// when rebuilding with only the window pointer detached, which
	// keeps the live host's logical 480x300 viewport intact; renderer
	// and window stay alive.
	live_proof :: proc(t: ^testing.T, a: ^RP_App, scale: int) -> bool {
		live: Host
		live_w, live_h := c.int(480 * scale), c.int(300 * scale)
		if !testing.expect(t, sdl.CreateWindowAndRenderer("Live", live_w, live_h, {}, &live.window, &live.renderer)) {
			return false
		}
		// on exit (including init failures and early returns) run host
		// teardown then font teardown, exactly in run order.
		font_ok := false
		defer {
			host_destroy_window_resources(&live)
			if font_ok {
				font_destroy(&live.font)
			}
		}
		// (the renderer and window are destroyed by that teardown)
		live.app = App{title = "Live", width = 480, height = 300, user_data = a, canvas = rp_canvas,
			graphics = a.graphics[:], images = a.images[:], styled_texts = a.styled[:],
			palette = &a.palette, text_families = a.families[:]}
		live.viewport = {480, 300}
		live.menu.highlighted = -1
		deterministic := appearance_is_headless_driver(string(sdl.GetCurrentVideoDriver()))
		if !testing.expect(t, font_init_ex(&live.font, appearance_use_system_fonts(deterministic))) {
			return false
		}
		font_ok = true
		appearance_init(&live, deterministic)
		// Temporarily detach ONLY the window pointer during rebuild,
		// keep 480x300 logical, restore the pointer before capture.
		live_window := live.window
		live.window = nil
		rebuilt := host_rebuild_frame(&live)
		live.window = live_window
		if !testing.expect(t, rebuilt) {
			return false
		}
		// Simulate a live LCD output independently of the video driver.
		live.font.lcd_order = .RGB
		host_draw(&live)
		live_png, captured := host_capture_png(&live, {width = int(live_w), height = int(live_h)})
		if !testing.expect(t, captured) {
			return false
		}
		defer delete(live_png)
		testing.expect_value(t, live.font.lcd_order, LCD_Order.RGB)

		off, ok := render_png(rp_canvas, a, {480, 300}, rp_tables(a), scale = f32(scale))
		if !testing.expect(t, ok) {
			return false
		}
		defer delete(off)
		win_img, werr := png.load_from_bytes(live_png, {.alpha_add_if_missing})
		off_img, oerr := png.load_from_bytes(off, {.alpha_add_if_missing})
		if !testing.expect(t, werr == nil && oerr == nil) {
			return false
		}
		defer png.destroy(win_img)
		defer png.destroy(off_img)
		diff_n := 0
		if len(off_img.pixels) == len(win_img.pixels) && off_img.width == win_img.width && off_img.height == win_img.height {
			for px in 0 ..< off_img.width * off_img.height {
				i := px * 4
				if off_img.pixels[i] != win_img.pixels[i] || off_img.pixels[i + 1] != win_img.pixels[i + 1] ||
					off_img.pixels[i + 2] != win_img.pixels[i + 2] || off_img.pixels[i + 3] != win_img.pixels[i + 3] {
					diff_n += 1
				}
			}
		} else {
			diff_n = -1
		}
		testing.expectf(t, diff_n == 0, "off-screen pixels differ from window capture (%d differing pixels at scale %d)", diff_n, scale)
		i := (5 * off_img.width + 5) * 4
		p := off_img.pixels[i:]
		testing.expect_value(t, [4]u8{p[0], p[1], p[2], p[3]}, [4]u8{14, 44, 62, 255})
		return diff_n == 0
	}

	testing.expect(t, live_proof(t, &a, 1))
	testing.expect(t, live_proof(t, &a, 2))

	// Repeat: exports stay byte-stable across calls.
	{
		first, ok1 := render_png(rp_canvas, &a, {480, 300}, rp_tables(&a))
		if !testing.expect(t, ok1) { return }
		defer delete(first)
		for _ in 0 ..< 2 {
			off, ok := render_png(rp_canvas, &a, {480, 300}, rp_tables(&a))
			if !testing.expect(t, ok) { return }
			defer delete(off)
			testing.expect(t, string(off) == string(first), "repeated export differs")
		}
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
	defer sdl.Quit()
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
	// Leave SDL uninitialized, the baseline every test starts from (#333).
	sdl.ResetHint(sdl.HINT_RENDER_DRIVER)
}

@(test)
test_render_png_scopes_callback_host :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		return
	}
	defer sdl.Quit()

	Probe :: struct {
		no_focus:    bool,
		seen_id:     dagda.Object_Id,
		requested:   bool,
		answer:      bool,
		targets:     [1]dagda.Object_Id,
		elements:    [2]dagda.Canvas_Element,
	}
	OUTER_FIELD :: dagda.Object_Id(42)
	// The builder reports what saved_text_focus actually returned and
	// tries to request focus on the outer host's field (42). Pre-fix
	// (callback_host still pointing at the live host), it would see 42's
	// live session and its request would queue a real focus change on
	// the outer host; with correct scoping it sees nothing and queues
	// nothing.
	probe_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
		p := (^Probe)(user_data)
		if focus, seen := saved_text_focus(); !seen {
			p.no_focus = true
		} else {
			p.seen_id = focus.id
		}
		p.requested = true
		p.answer = request_text_focus(OUTER_FIELD)
		return {size = {480, 300}, elements = {}}
	}
	bad_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
		p := (^Probe)(user_data)
		_ = probe_canvas(user_data)
		// Duplicate element IDs: resolve_canvas rejects them, so this
		// build genuinely fails inside host_rebuild_frame.
		p.elements = {
			{info = {id = 7, role = "dup"}, kind = .Label, text = "A"},
			{info = {id = 7, role = "dup"}, kind = .Label, text = "B"},
		}
		return {size = {480, 300}, elements = p.elements[:]}
	}

	outer: Host
	outer.app.text_edit = {enabled = true}
	probe: Probe
	probe.targets = {OUTER_FIELD}
	outer.app.editable_text_targets = probe.targets[:]
	outer.text_edit.focused = true
	outer.text_edit.active_id = OUTER_FIELD
	outer.has_focus_request = true
	outer.focus_request_id = dagda.Object_Id(777)
	outer.focus_restore_scope = true

	prev := callback_host
	callback_host = &outer
	defer callback_host = prev

	check_untouched :: proc(t: ^testing.T, p: ^Probe, outer: ^Host, probe_target: dagda.Object_Id) {
		testing.expect(t, p.no_focus)
		testing.expect_value(t, p.seen_id, dagda.Object_Id(0))
		testing.expect(t, p.requested && !p.answer)
		testing.expect_value(t, callback_host, outer)
		testing.expect_value(t, outer.focus_request_id, dagda.Object_Id(777))
		testing.expect_value(t, outer.text_edit.active_id, probe_target)
		testing.expect(t, outer.has_focus_request && outer.focus_restore_scope)
		testing.expect(t, !outer.has_focus_restore)
	}

	png_bytes, ok := render_png(probe_canvas, &probe, {480, 300}, {})
	if !testing.expect(t, ok) { return }
	delete(png_bytes)
	check_untouched(t, &probe, &outer, OUTER_FIELD)

	probe.no_focus = false
	probe.seen_id = 0
	probe.requested = false
	probe.answer = false
	_, ok2 := render_png(bad_canvas, &probe, {480, 300}, {})
	testing.expect(t, !ok2)
	check_untouched(t, &probe, &outer, OUTER_FIELD)
}
