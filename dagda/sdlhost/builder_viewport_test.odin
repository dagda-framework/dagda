#+test
package sdlhost

import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// Issue #188: a canvas builder reads the logical viewport it is resolved
// against (first frame, after a resize) and lays out a width-dependent number
// of columns; pointer hits and driver bounds follow the new layout.

@(private = "file")
BV_SLIDES :: 8
@(private = "file")
BV_MIN_TILE :: f32(240)
@(private = "file")
BV_GAP :: f32(16)

@(private = "file")
BV_App :: struct {
	elems:     [BV_SLIDES]dagda.Canvas_Element,
	builds:    int,
	seen:      [8]dagda.Size,
	seen_ok:   [8]bool,
	cols:      int,
	activated: [dynamic]dagda.Object_Id,
	handler_viewport_ok: bool,
}

@(private = "file")
bv_columns :: proc(width: f32) -> int {
	return clamp(int((width - BV_GAP) / (BV_MIN_TILE + BV_GAP)), 1, 6)
}

@(private = "file")
bv_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	a := (^BV_App)(user_data)
	vp, ok := current_viewport()
	if a.builds < len(a.seen) {
		a.seen[a.builds], a.seen_ok[a.builds] = vp, ok
	}
	a.builds += 1
	if !ok || vp.width <= 0 || vp.height <= 0 {
		vp = {width = 1180, height = 720}
	}
	a.cols = bv_columns(vp.width)
	tile_w := (vp.width - BV_GAP * f32(a.cols + 1)) / f32(a.cols)
	tile_h := tile_w * 9 / 16
	for i in 0 ..< BV_SLIDES {
		col, row := i % a.cols, i / a.cols
		a.elems[i] = {
			info   = {id = dagda.Object_Id(i), role = "sorter.slide"},
			kind   = .Button,
			text   = "Slide",
			bounds = {x = BV_GAP + f32(col) * (tile_w + BV_GAP), y = BV_GAP + f32(row) * (tile_h + BV_GAP), width = tile_w, height = tile_h},
		}
	}
	rows := (BV_SLIDES + a.cols - 1) / a.cols
	height := max(vp.height, BV_GAP + f32(rows) * (tile_h + BV_GAP))
	return {size = {width = vp.width, height = height}, elements = a.elems[:]}
}

@(private = "file")
bv_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	a := (^BV_App)(user_data)
	// dispatch_host is set during an action handler but the builder is not
	// running, so the query must not answer here.
	_, a.handler_viewport_ok = current_viewport()
	append(&a.activated, id)
	return true
}

@(private = "file")
bv_click :: proc(t: ^testing.T, h: ^Host, x, y: f32) {
	for type in ([?]sdl.EventType{.MOUSE_BUTTON_DOWN, .MOUSE_BUTTON_UP}) {
		ev: sdl.Event
		ev.type = type
		ev.button.button = sdl.BUTTON_LEFT
		ev.button.x = x
		ev.button.y = y
		testing.expect(t, host_dispatch_mouse_event(h, &ev))
	}
}

@(test)
test_current_viewport_outside_builder :: proc(t: ^testing.T) {
	_, ok := current_viewport()
	testing.expect(t, !ok, "current_viewport reports no size outside a builder")
}

@(test)
test_builder_viewport_first_frame_resize_pointer_and_driver :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO})) {
		return
	}
	defer sdl.Quit()
	win := sdl.CreateWindow("viewport-test", 560, 720, {.HIDDEN, .RESIZABLE})
	if !testing.expect(t, win != nil) {
		return
	}
	defer sdl.DestroyWindow(win)

	a: BV_App
	defer delete(a.activated)
	h := Host{
		app = App{title = "Viewport", width = 560, height = 720, user_data = &a, canvas = bv_canvas, handle = bv_handle},
		window = win,
	}
	h.menu.highlighted = -1
	if !testing.expect(t, font_init(&h.font)) {
		return
	}
	defer {
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
		font_destroy(&h.font)
		delete(h.driver_menu_checks)
		delete(h.driver_menu_tree)
		delete(h.menu_walk_levels)
		delete(h.rotations)
		delete(h.tooltips)
		delete(h.toggle_buttons)
		delete(h.label_styles)
		delete(h.styled_texts)
		delete(h.styled_text_spans)
		delete(h.styled_text_aligns)
		delete(h.dropdown_entries)
		delete(h.dropdown_options)
		delete(h.color_entries)
		delete(h.color_swatches)
	}

	// First frame: the builder already sees the window's size (no
	// placeholder), so the narrow window gets two columns at scale 1.
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, a.builds, 1)
	testing.expect(t, a.seen_ok[0])
	testing.expect_value(t, a.seen[0], dagda.Size{width = 560, height = 720})
	testing.expect_value(t, a.cols, 2)
	s1, _ := dagda.find(h.frame, 1)
	testing.expect_value(t, s1.bounds, dagda.Rect{x = 16 + 256 + 16, y = 16, width = 256, height = 144})
	_, ok := current_viewport()
	testing.expect(t, !ok, "the query ends with the builder")

	// Pointer: slide 3 is row 1, column 1 in the narrow layout.
	bv_click(t, &h, 16 + 256 + 16 + 100, 16 + 144 + 16 + 50)
	testing.expect_value(t, len(a.activated), 1)
	if len(a.activated) == 1 {
		testing.expect_value(t, a.activated[0], dagda.Object_Id(3))
	}
	testing.expect(t, !a.handler_viewport_ok, "no viewport inside an action handler")

	// Resize to a wide window: the resize event rebuilds and the builder
	// sees the new size, so it lays out four columns.
	testing.expect(t, sdl.SetWindowSize(win, 1180, 600))
	_ = sdl.SyncWindow(win)
	w, ht: i32
	_ = sdl.GetWindowSize(win, &w, &ht)
	testing.expect_value(t, w, i32(1180))
	ev: sdl.Event
	ev.type = .WINDOW_RESIZED
	ev.window.windowID = sdl.GetWindowID(win)
	testing.expect(t, host_handle_window_event(&h, &ev))
	testing.expect_value(t, a.seen[a.builds - 1], dagda.Size{width = 1180, height = 600})
	testing.expect_value(t, a.cols, 4)
	tile := (f32(1180) - 16 * 5) / 4 // 275
	s3, _ := dagda.find(h.frame, 3)
	testing.expect_value(t, s3.bounds, dagda.Rect{x = 16 + 3 * (tile + 16), y = 16, width = tile, height = tile * 9 / 16})

	// The same point now hits slide 5 (row 1, column 1 of four).
	clear(&a.activated)
	bv_click(t, &h, 16 + tile + 16 + 100, 16 + tile * 9 / 16 + 16 + 50)
	testing.expect_value(t, len(a.activated), 1)
	if len(a.activated) == 1 {
		testing.expect_value(t, a.activated[0], dagda.Object_Id(5))
	}

	// Driver: inspect reports the four-column bounds and hit-test agrees.
	out, _ := driver.dispatch(host_driver_frame(&h)^, nil, nil, `{"op":"hit-test","x":1000,"y":40}`)
	defer delete(out)
	testing.expect_value(t, out, `{"ok":true,"id":3}`)
	ins, _ := driver.dispatch(host_driver_frame(&h)^, nil, nil, `{"op":"inspect","role":"sorter.slide"}`)
	defer delete(ins)
	testing.expect(t, strings.contains(ins, `"bounds":{"x":889,"y":16,"width":275,"height":154.6875}`), ins)
}
