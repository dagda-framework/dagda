#+test
package sdlhost

import "base:runtime"
import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:image"
import "core:image/png"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// Issue #146: capture reads back the pixels the host paints, and tree's
// geometry names the pixels an element occupies.

@(private = "file")
CT_App :: struct {
	elements: [3]dagda.Canvas_Element,
}

// A 400x300 canvas pillarboxed into a 480x300 window (offset 40, scale 1), with a boxed label, a
// button, and a label hanging off the canvas's left edge.
@(private = "file")
ct_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	a := (^CT_App)(user_data)
	a.elements = {
		{info = {id = 1, role = "value"}, kind = .Label, text = "42", bounds = {20, 20, 160, 40}},
		{info = {id = 2, role = "add"}, kind = .Button, text = "Add", bounds = {20, 80, 160, 40}},
		{info = {id = 3, role = "edge"}, kind = .Label, text = "edge", bounds = {-30, 140, 80, 30}},
	}
	return {size = {width = 400, height = 300}, elements = a.elements[:]}
}

@(private = "file")
ct_decode :: proc(t: ^testing.T, data: []u8) -> ^image.Image {
	img, err := png.load_from_bytes(data, {.alpha_add_if_missing})
	if !testing.expectf(t, err == nil, "PNG decode: %v", err) {
		return nil
	}
	return img
}

@(private = "file")
ct_px :: proc(img: ^image.Image, x, y: int) -> [4]u8 {
	i := (y * img.width + x) * 4
	p := img.pixels[i:]
	return {p[0], p[1], p[2], p[3]}
}

@(test)
test_capture_reads_painted_pixels_at_fractional_and_integer_scales :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	dir, err := os.make_directory_temp("", "dagda-density-*", context.temp_allocator)
	if !testing.expect(t, err == nil) { return }
	defer _ = os.remove_all(dir)
	snap := fmt.tprintf("%s/snap.png",dir)
	tree := fmt.tprintf("%s/tree.json",dir)
	viewport := dagda.Size{width = 480, height = 300}
	for scale in ([?]f32{1, 1.25, 1.5, 1.75, 2}) {
		surface := sdl.CreateSurface(c.int(480 * scale), c.int(300 * scale), .RGBA32)
		if !testing.expect(t, surface != nil) { return }
		defer sdl.DestroySurface(surface)
		renderer := sdl.CreateSoftwareRenderer(surface)
		if !testing.expect(t, renderer != nil) { return }
		defer sdl.DestroyRenderer(renderer)

		a: CT_App
		h: Host
		h.app = App{title = "Capture", width = 480, height = 300, user_data = &a, canvas = ct_canvas}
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

		info, ok := host_view_info(&h)
		testing.expect(t, ok)
		testing.expect_value(t, info.window, viewport)
		testing.expect_value(t, info.pixel_width, int(480 * scale))
		testing.expect_value(t, info.pixel_height, int(300 * scale))
		testing.expect_value(t, info.frame_serial, h.frame_serial)
		serial := h.frame_serial
		testing.expect(t, host_rebuild_frame(&h))
		testing.expect_value(t, h.frame_serial, serial + 1)
		info, _ = host_view_info(&h)

		// Pointer and driver hit tests use window points at every density.
		event: sdl.Event
		event.type = .MOUSE_BUTTON_DOWN
		event.button.button, event.button.x, event.button.y = sdl.BUTTON_LEFT, 80, 100
		press: Pointer_Event
		_ = pointer_handle_event(&h.pointer,h.frame,&event,proc(data: rawptr, ev: Pointer_Event) -> bool {
			(^Pointer_Event)(data)^ = ev
			return false
		}, &press)
		testing.expect(t, press.has_target && press.target_id == 2)
		testing.expect_value(t, press.point, dagda.Point{40,100})
		id, hit := dagda.hit_test(h.frame, {80, 100})
		testing.expect(t, hit && id == 2)
		sx_actual, sy_actual := host_render_scale(&h)
		testing.expect_value(t, sx_actual, scale)
		testing.expect_value(t, sy_actual, scale)

		// The whole-window PNG holds exactly the pixels host_draw paints.
		full_png, captured := host_capture_png(&h, {width = info.pixel_width, height = info.pixel_height})
		if !testing.expect(t, captured) { return }
		defer delete(full_png)
		// Exercise the same writers as --snap and --tree with a software
		// output surface whose density is independent of the logical viewport.
		testing.expect_value(t, host_headless(&h, {snap_path=snap, tree_path=tree}), 0)
		data, err := os.read_entire_file(snap, context.temp_allocator)
		testing.expect(t, err == nil && string(data) == string(full_png))
		tree_data, tree_err := os.read_entire_file(tree, context.temp_allocator)
		doc: struct {window, pixels: dagda.Size, scale: dagda.Point}
		testing.expect(t, tree_err == nil && json.unmarshal(tree_data,&doc) == nil)
		testing.expect_value(t,doc.window,viewport)
		testing.expect_value(t,doc.pixels,dagda.Size{480*scale,300*scale})
		testing.expect_value(t,doc.scale,dagda.Point{scale,scale})

		full := ct_decode(t, full_png)
		if full == nil { return }
		defer png.destroy(full)
		testing.expect_value(t, full.width, int(480 * scale))
		testing.expect_value(t, full.height, int(300 * scale))
		host_draw(&h)
		direct := sdl.RenderReadPixels(renderer, nil)
		if !testing.expect(t, direct != nil) { return }
		defer sdl.DestroySurface(direct)
		rgba := sdl.ConvertSurface(direct, .RGBA32)
		defer sdl.DestroySurface(rgba)
		mismatches := 0
		for y in 0 ..< full.height {
			row := ([^]u8)(rgba.pixels)[int(rgba.pitch) * y:]
			for x in 0 ..< full.width {
				if ct_px(full, x, y) != ([4]u8{row[x * 4], row[x * 4 + 1], row[x * 4 + 2], row[x * 4 + 3]}) {
					mismatches += 1
				}
			}
		}
		testing.expect_value(t, mismatches, 0)

		// The label's drawn_pixels frame its painted box: the box border is
		// the crop's outermost column, the pixel just outside is background.
		label, _ := dagda.find(h.frame, 1)
		v := driver.element_view(h.frame, info, label)
		testing.expect(t, v.visible)
		crop_png, cropped := host_capture_png(&h, v.drawn_pixels)
		if !testing.expect(t, cropped) { return }
		defer delete(crop_png)
		crop := ct_decode(t, crop_png)
		if crop == nil { return }
		defer png.destroy(crop)
		testing.expect_value(t, crop.width, v.drawn_pixels.width)
		testing.expect_value(t, crop.height, v.drawn_pixels.height)
		mid := crop.height / 2
		testing.expect_value(t, ct_px(crop, 0, mid), ct_px(full, v.drawn_pixels.x, v.drawn_pixels.y + mid))
		testing.expect(t, ct_px(crop, 0, mid) != ct_px(full, v.drawn_pixels.x - 1, v.drawn_pixels.y + mid), "the box border is the crop's first column")
		testing.expect(t, ct_px(crop, crop.width - 1, mid) != ct_px(full, v.drawn_pixels.x + v.drawn_pixels.width, v.drawn_pixels.y + mid), "the box border is the crop's last column")

		// An element off the canvas edge is clipped exactly where the host
		// clips the canvas.
		edge, _ := dagda.find(h.frame, 3)
		ev := driver.element_view(h.frame, info, edge)
		tr := h.frame.transform
		sx := f32(scale)
		fitted_px := sdl.FRect{tr.offset.x * sx, tr.offset.y * sx, tr.canvas.width * tr.scale * sx, tr.canvas.height * tr.scale * sx}
		clip := canvas_clip_rect(fitted_px)
		testing.expect_value(t, ev.drawn_pixels.x, int(clip.x))
		testing.expect_value(t, ev.drawn.x, tr.offset.x)
	}
}

// The driver's clip rule is the host's, for odd and fractional edges.
@(test)
test_capture_clip_rule_matches_host :: proc(t: ^testing.T) {
	rects := [?]dagda.Rect{{0, 0, 10, 10}, {50.5, 25.25, 300.3, 249.7}, {0.49, 0.5, 0.02, 1}, {13.75, 7.125, 99.5, 0.5}}
	for r in rects {
		for s in ([?]f32{1, 1.25, 1.5, 1.75, 2, 3}) {
			want := canvas_clip_rect({r.x * s, r.y * s, r.width * s, r.height * s})
			got := driver.pixel_centers(r, s, s)
			testing.expect_value(t, got, driver.Pixel_Rect{int(want.x), int(want.y), int(want.w), int(want.h)})
		}
	}
}

@(test)
test_headless_cli_args :: proc(t: ^testing.T) {
	opts, ok := parse_cli_args({"--snap", "a.png", "--tree", "a.json", "--size", "320x200"})
	testing.expect(t, ok)
	testing.expect_value(t, opts.snap_path, "a.png")
	testing.expect_value(t, opts.tree_path, "a.json")
	testing.expect(t, run_is_headless(opts))
	opts, ok = parse_cli_args({"--tree", "t.json"})
	testing.expect(t, ok && run_is_headless(opts) && opts.snap_path == "")
	opts, ok = parse_cli_args({"--socket", "s"})
	testing.expect(t, ok && !run_is_headless(opts))
	// A headless run cannot also be driven, and needs a path.
	for args in ([?][]string{{"--snap", "a.png", "--socket", "s"}, {"--control-stdin", "--tree", "t"}, {"--snap"}, {"--snap", ""}}) {
		_, ok = parse_cli_args(args)
		testing.expect(t, !ok)
	}
}

@(private = "file")
CT_Edit_App :: struct {
	elements:   [2]dagda.Element,
	editable:   [1]dagda.Object_Id,
	callbacks:  int,
}

@(private = "file")
ct_edit_view :: proc(user_data: rawptr) -> dagda.View {
	a := (^CT_Edit_App)(user_data)
	a.elements = {
		{info = {id = 1, role = "title"}, kind = .Label, text = "Quarterly"},
		{info = {id = 2, role = "save"}, kind = .Button, text = "Save"},
	}
	return {elements = a.elements[:]}
}

@(private = "file")
ct_count_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	(^CT_Edit_App)(user_data).callbacks += 1
	return true
}

@(private = "file")
ct_count_commit :: proc(user_data: rawptr, id: dagda.Object_Id, text: string) -> bool {
	(^CT_Edit_App)(user_data).callbacks += 1
	return true
}

@(private = "file")
ct_count_selection :: proc(user_data: rawptr, selection: Text_Selection) -> bool {
	(^CT_Edit_App)(user_data).callbacks += 1
	return true
}

// Review: a capture repaints and reads back, nothing else. Focus, the text
// selection and an IME composition, keyboard focus, pointer and menu state are
// as they were, no app callback runs, and no event is queued.
@(test)
test_capture_leaves_focus_and_input_untouched :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	surface := sdl.CreateSurface(480, 300, .RGBA32)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	renderer := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, renderer != nil) { return }
	defer sdl.DestroyRenderer(renderer)

	a: CT_Edit_App
	a.editable = {1}
	h: Host
	h.app = App{
		title = "Capture", width = 480, height = 300, user_data = &a, view = ct_edit_view,
		handle = ct_count_handle, on_text_selection = ct_count_selection,
		text_edit = {enabled = true, on_commit = ct_count_commit},
		editable_text_targets = a.editable[:],
	}
	h.viewport = {width = 480, height = 300}
	h.renderer = renderer
	h.menu.highlighted = -1
	h.tooltip = tooltip_init()
	if !testing.expect(t, font_init(&h.font)) { return }
	defer {
		font_destroy_textures(&h.font)
		font_destroy(&h.font)
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
		delete(h.tooltips)
	}
	if !testing.expect(t, host_rebuild_frame(&h)) { return }
	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, 1, h.app.editable_text_targets))
	pre: sdl.Event
	pre.type = .TEXT_EDITING
	pre.edit.text = "か"
	pre.edit.start = 1
	testing.expect(t, host_dispatch_text_event(&h, &pre))
	testing.expect(t, host_sync_text_selection(&h))
	h.focus = {has_focus = true, focused_id = 2}
	sdl.FlushEvents(.FIRST, .LAST)

	selection := host_text_selection(&h)
	testing.expect(t, selection.active && selection.composing)
	focus, pointer, reported := h.focus, h.pointer, h.reported_selection
	composition, serial, callbacks := h.reported_composition, h.frame_serial, a.callbacks
	menu_kind, highlighted, popup := h.menu.kind, h.menu.highlighted, h.popup.kind

	info, _ := host_view_info(&h)
	for rect in ([?]driver.Pixel_Rect{{0, 0, info.pixel_width, info.pixel_height}, {10, 10, 50, 20}}) {
		png_bytes, ok := host_capture_png(&h, rect)
		testing.expect(t, ok)
		delete(png_bytes)
	}

	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == 1)
	testing.expect(t, dagda.is_composing(&h.text_edit.session))
	testing.expect_value(t, host_text_selection(&h), selection)
	testing.expect_value(t, h.reported_selection, reported)
	testing.expect_value(t, h.reported_composition, composition)
	testing.expect_value(t, h.focus, focus)
	testing.expect_value(t, h.pointer, pointer)
	testing.expect_value(t, h.menu.kind, menu_kind)
	testing.expect_value(t, h.menu.highlighted, highlighted)
	testing.expect_value(t, h.popup.kind, popup)
	testing.expect_value(t, h.frame_serial, serial) // no rebuild
	testing.expect_value(t, a.callbacks, callbacks)
	testing.expect(t, !sdl.HasEvents(.FIRST, .LAST), "capture queued no events")
	testing.expect(t, !h.needs_redraw)
}

@(private = "file")
ct_hint :: proc(name: cstring) -> (value: string, set: bool) {
	v := sdl.GetHint(name)
	if v == nil {
		return "", false
	}
	return strings.clone(string(v), context.temp_allocator), true
}

// Review: a headless run fills only unset video/render hints, through the
// same guard as SDL_QUIT_ON_LAST_WINDOW_CLOSE (#83). Values the caller
// programmed survive SDL_Quit at their own priority, a failed startup rolls
// everything back, and a snapshot that cannot be taken fails the run with SDL
// unchanged.
@(test)
test_headless_hints_are_restored :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	defer free_all(context.temp_allocator)
	dir, derr := os.make_directory_temp("", "dagda-hints-*", context.temp_allocator)
	if !testing.expect(t, derr == nil) { return }
	defer _ = os.remove_all(dir)
	snap := fmt.tprintf("%s/a.png", dir)
	a: CT_App
	app := App{title = "Hints", width = 120, height = 80, user_data = &a, canvas = ct_canvas}
	video0, had_video0 := ct_hint(sdl.HINT_VIDEO_DRIVER)
	render0, had_render0 := ct_hint(sdl.HINT_RENDER_DRIVER)
	same_as_before :: proc(t: ^testing.T, name: cstring, v0: string, had0: bool, loc := #caller_location) {
		v, had := ct_hint(name)
		testing.expect_value(t, had, had0, loc = loc)
		testing.expect_value(t, v, v0, loc = loc)
	}

	// Failed startup: the caller's OVERRIDE video driver does not exist.
	if !sdl_test_expect_quit(t) { return }
	testing.expect(t, sdl.SetHintWithPriority(sdl.HINT_VIDEO_DRIVER, "dagda-no-such-driver", .OVERRIDE))
	testing.expect_value(t, run(app, {snap_path = snap}), 1)
	testing.expect_value(t, string(sdl.GetHint(sdl.HINT_VIDEO_DRIVER)), "dagda-no-such-driver")
	testing.expect(t, !sdl.SetHint(sdl.HINT_VIDEO_DRIVER, "dummy"), "the caller's OVERRIDE is kept after a failed run")
	same_as_before(t, sdl.HINT_RENDER_DRIVER, render0, had_render0)
	_ = sdl.ResetHint(sdl.HINT_VIDEO_DRIVER)
	same_as_before(t, sdl.HINT_VIDEO_DRIVER, video0, had_video0)

	// Successful runs: an OVERRIDE render hint and a NORMAL video hint
	// survive SDL_Quit, each at its own priority.
	testing.expect(t, sdl.SetHintWithPriority(sdl.HINT_RENDER_DRIVER, "software", .OVERRIDE))
	if !had_video0 {
		testing.expect(t, sdl.SetHint(sdl.HINT_VIDEO_DRIVER, "dummy"))
	}
	testing.expect_value(t, run(app, {snap_path = snap}), 0)
	testing.expect(t, os.exists(snap))
	testing.expect_value(t, string(sdl.GetHint(sdl.HINT_RENDER_DRIVER)), "software")
	testing.expect(t, !sdl.SetHint(sdl.HINT_RENDER_DRIVER, "opengl"), "OVERRIDE retained after the run")
	if !had_video0 {
		testing.expect_value(t, string(sdl.GetHint(sdl.HINT_VIDEO_DRIVER)), "dummy")
		testing.expect(t, sdl.SetHint(sdl.HINT_VIDEO_DRIVER, "dummy"), "NORMAL stays NORMAL")
	}
	_ = sdl.ResetHint(sdl.HINT_RENDER_DRIVER)
	_ = sdl.ResetHint(sdl.HINT_VIDEO_DRIVER)
	same_as_before(t, sdl.HINT_RENDER_DRIVER, render0, had_render0)
	same_as_before(t, sdl.HINT_VIDEO_DRIVER, video0, had_video0)

	// A snapshot that cannot copy the caller's value fails with SDL unchanged.
	testing.expect(t, sdl.SetHintWithPriority(sdl.HINT_RENDER_DRIVER, "software", .OVERRIDE))
	g, ok := hint_guard_set(sdl.HINT_RENDER_DRIVER, HEADLESS_RENDER_DRIVER, true, runtime.nil_allocator())
	testing.expect(t, !ok && !g.active)
	testing.expect_value(t, string(sdl.GetHint(sdl.HINT_RENDER_DRIVER)), "software")
	testing.expect(t, !sdl.SetHint(sdl.HINT_RENDER_DRIVER, "opengl"))
	_ = sdl.ResetHint(sdl.HINT_RENDER_DRIVER)

	// fill_only: a caller's value is kept for the run; an unset hint is
	// filled for the run and unset again afterwards.
	// (SDL_RENDER_DRIVER in the environment refuses NORMAL writes.)
	if !had_render0 {
		testing.expect(t, sdl.SetHint(sdl.HINT_RENDER_DRIVER, "opengl"))
		g, ok = hint_guard_set(sdl.HINT_RENDER_DRIVER, HEADLESS_RENDER_DRIVER, true)
		testing.expect(t, ok)
		testing.expect_value(t, string(sdl.GetHint(sdl.HINT_RENDER_DRIVER)), "opengl")
		hint_guard_restore(&g)
		testing.expect_value(t, string(sdl.GetHint(sdl.HINT_RENDER_DRIVER)), "opengl")
		_ = sdl.ResetHint(sdl.HINT_RENDER_DRIVER)

		g, ok = hint_guard_set(sdl.HINT_RENDER_DRIVER, HEADLESS_RENDER_DRIVER, true)
		testing.expect(t, ok)
		testing.expect_value(t, string(sdl.GetHint(sdl.HINT_RENDER_DRIVER)), "software")
		hint_guard_restore(&g)
		testing.expect(t, sdl.GetHint(sdl.HINT_RENDER_DRIVER) == nil)
	}
	same_as_before(t, sdl.HINT_RENDER_DRIVER, render0, had_render0)
}
