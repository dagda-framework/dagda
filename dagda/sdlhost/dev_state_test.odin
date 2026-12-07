#+test
package sdlhost

import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

@(test)
test_dev_window_to_save :: proc(t: ^testing.T) {
	cur := Dev_Window_State{x = 10, y = 20, width = 700, height = 420, position = true}
	// Windowed: what the window reports.
	testing.expect_value(t, dev_window_to_save(cur, false, {}, false, 640, 360), cur)
	// Maximized on the first save ever: the size it opened at, maximized,
	// never a zero size, no position.
	first := dev_window_to_save({}, true, {}, false, 640, 360)
	testing.expect_value(t, first, Dev_Window_State{width = 640, height = 360, maximized = true})
	// Maximized later: the previous windowed geometry, maximized.
	prev := Dev_State_File{format = DEV_STATE_FORMAT, has_window = true, window = cur}
	later := dev_window_to_save({}, true, prev, true, 640, 360)
	testing.expect_value(t, later, Dev_Window_State{x = 10, y = 20, width = 700, height = 420, position = true, maximized = true})
	// A previous file with no usable size falls back to the opening size.
	bad := Dev_State_File{format = DEV_STATE_FORMAT, has_window = true, window = {maximized = true}}
	testing.expect_value(t, dev_window_to_save({}, true, bad, true, 640, 360), first)
}

@(test)
test_dev_state_file_round_trip :: proc(t: ^testing.T) {
	dir, _ := os.make_directory_temp("", "dagda-dev-state-*", context.temp_allocator)
	defer os.remove_all(dir)
	path, _ := os.join_path({dir, "state.json"}, context.temp_allocator)
	_, missing := dev_state_read(path, context.temp_allocator)
	testing.expect(t, !missing)
	st := Dev_State_File{format = DEV_STATE_FORMAT, has_window = true,
		window = {x = -5, y = 7, width = 800, height = 600, position = true, maximized = true},
		app_state = "MApBZGE="}
	testing.expect(t, dev_state_write(path, st))
	got, ok := dev_state_read(path, context.temp_allocator)
	testing.expect(t, ok)
	testing.expect_value(t, got.window, st.window)
	testing.expect_value(t, got.has_window, true)
	testing.expect_value(t, got.app_state, st.app_state)
	testing.expect(t, !os.exists(strings.concatenate({path, ".tmp"}, context.temp_allocator)))
	// Another format is not read.
	_ = os.write_entire_file(path, transmute([]u8)string(`{"format":2,"has_window":true}`))
	_, ok = dev_state_read(path, context.temp_allocator)
	testing.expect(t, !ok)
}

Dev_Test_App :: struct {
	saved:    string,
	restored: string,
}

// A run that never reached its first frame keeps the previous file; one that
// did writes the window and the app's bytes; a saved maximized state with no
// size maximizes without resizing.
@(test)
test_dev_session_saves_only_after_the_first_frame :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		return
	}
	defer sdl.Quit()
	dir, _ := os.make_directory_temp("", "dagda-dev-session-*", context.temp_allocator)
	defer os.remove_all(dir)
	path, _ := os.join_path({dir, "state.json"}, context.temp_allocator)

	data := Dev_Test_App{saved = "kept"}
	app := App{user_data = &data,
		on_save_dev_state = proc(ud: rawptr, out: ^[dynamic]u8) {
			append(out, ..transmute([]u8)(^Dev_Test_App)(ud).saved)
		},
		on_restore_dev_state = proc(ud: rawptr, b: []u8) {
			(^Dev_Test_App)(ud).restored = string(b)
		},
	}
	good := Dev_State_File{format = DEV_STATE_FORMAT, has_window = true, window = {width = 0, height = 0, maximized = true}, app_state = "b2xk"} // "old"
	testing.expect(t, dev_state_write(path, good))

	window := sdl.CreateWindow("dev state", 320, 200, {.RESIZABLE})
	if !testing.expect(t, window != nil) { return }
	defer sdl.DestroyWindow(window)

	// Restore: maximized with no size keeps the opening size and restores the bytes.
	// Paths passed in, not through the environment, which every test thread shares.
	s := dev_session_begin_at(window, app, strings.clone(path), "")
	w, h: i32
	_ = sdl.GetWindowSize(window, &w, &h)
	testing.expect(t, w > 0 && h > 0)
	testing.expect_value(t, data.restored, "old")

	// Startup failed before the first frame: the file is unchanged.
	data.saved = "never"
	dev_session_end(&s, window, app)
	after, _ := dev_state_read(path, context.temp_allocator)
	testing.expect_value(t, after.app_state, "b2xk")

	// A run that reached its first frame saves.
	s = dev_session_begin_at(window, app, strings.clone(path), "")
	dev_session_watch(&s, {})
	data.saved = "new"
	dev_session_end(&s, window, app)
	after, _ = dev_state_read(path, context.temp_allocator)
	testing.expect_value(t, after.app_state, "bmV3") // "new"
	testing.expect(t, after.has_window)
	testing.expect(t, after.window.width > 0 && after.window.height > 0)

	// Headless runs neither read nor write.
	s = dev_session_begin(window, app, true)
	testing.expect_value(t, s.state_path, "")
	dev_session_end(&s, window, app)
}

@(test)
test_dev_state_ui_round_trip_and_older_files :: proc(t: ^testing.T) {
	dir, _ := os.make_directory_temp("", "dagda-dev-ui-*", context.temp_allocator)
	defer os.remove_all(dir)
	path, _ := os.join_path({dir, "state.json"}, context.temp_allocator)
	st := Dev_State_File{format = DEV_STATE_FORMAT, has_window = true,
		window = {width = 800, height = 600, position = true},
		ui = {focused_id = 3, has_focus = true, text_id = 3, anchor = 9, caret = 4, has_text = true,
			scroll = {{id = 100, x = 0, y = 240.5}, {id = 101, x = 12, y = 0}}},
		has_ui = true}
	testing.expect(t, dev_state_write(path, st))
	got, ok := dev_state_read(path, context.temp_allocator)
	testing.expect(t, ok)
	testing.expect_value(t, got.has_ui, true)
	testing.expect_value(t, got.ui.focused_id, dagda.Object_Id(3))
	testing.expect_value(t, got.ui.anchor, 9)
	testing.expect_value(t, got.ui.caret, 4)
	testing.expect_value(t, len(got.ui.scroll), 2)
	testing.expect_value(t, got.ui.scroll[0].y, f32(240.5))

	// A state file written by an older build (no ui keys) still loads.
	_ = os.write_entire_file(path, transmute([]u8)string(
		`{"format":1,"has_window":true,"window":{"x":1,"y":2,"width":800,"height":600,"position":true,"maximized":false},"app_state":"b2xk"}` + "\n"))
	old, ok2 := dev_state_read(path, context.temp_allocator)
	testing.expect(t, ok2)
	testing.expect_value(t, old.has_ui, false)
	testing.expect_value(t, old.app_state, "b2xk")
}

Dev_UI_Test_App :: struct {
	elements:   [3]dagda.Canvas_Element,
	containers: [1]dagda.Scroll_Container,
	editable:   [1]dagda.Object_Id,
}

@(test)
test_dev_ui_capture_apply_clamp_and_missing :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		return
	}
	data := Dev_UI_Test_App{editable = {2}}
	data.containers = {{id = 100, role = "pane", viewport = {20, 100, 280, 120}, content_size = {280, 640}}}
	h: Host
	h.viewport = {640, 400}
	h.app = App{
		title = "dev ui", width = 640, height = 400, user_data = &data,
		canvas = proc(d: rawptr) -> dagda.Canvas {
			a := (^Dev_UI_Test_App)(d)
			a.elements = {
				{info = {id = 1, role = "go"}, kind = .Button, text = "Go", bounds = {20, 20, 80, 30}},
				{info = {id = 2, role = "field"}, kind = .Label, text = "Write here", bounds = {120, 20, 240, 32}},
				{info = {id = 1000, role = "row"}, kind = .Button, text = "Row", bounds = {0, 0, 280, 30}},
			}
			return {size = {640, 400}, elements = a.elements[:3]}
		},
		text_edit = {enabled = true, on_commit = proc(_: rawptr, _: dagda.Object_Id, _: string) -> bool { return true }},
		editable_text_targets = data.editable[:],
		scroll_containers = data.containers[:],
	}
	callback_host = &h
	defer callback_host = nil
	if !testing.expect(t, font_init(&h.font)) { return }
	defer {
		text_edit_destroy(&h.text_edit)
		scroll_destroy(&h.scroll)
		delete(h.focus_scopes)
		delete(h.open_modals)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
		font_destroy(&h.font)
	}
	testing.expect(t, host_rebuild_frame(&h))

	// Apply: reversed selection clamps into the text, scroll clamps to content.
	dev_apply_ui(&h, {focused_id = 2, has_focus = true, text_id = 2, anchor = 99, caret = 4, has_text = true,
		scroll = {{id = 100, x = 0, y = 9999}}})
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == dagda.Object_Id(2))
	testing.expect_value(t, h.text_edit.session.anchor, len("Write here"))
	testing.expect_value(t, h.text_edit.session.caret, 4)
	off, has_off := scroll_get_raw_offset(&h.scroll, 100)
	testing.expect(t, has_off)
	testing.expect_value(t, off.y, f32(520))

	// Capture round-trips the live state.
	ui, meaningful := dev_capture_ui(&h)
	testing.expect(t, meaningful && ui.has_text)
	testing.expect_value(t, ui.caret, 4)

	// Missing IDs are skipped silently: no focus, no scroll entry created.
	h2: Host
	_ = h2
	dev_apply_ui(&h, {focused_id = 999, has_focus = true, text_id = 999, anchor = 1, caret = 1, has_text = true,
		scroll = {{id = 999, x = 0, y = 10}}})
	_, has_missing := scroll_get_raw_offset(&h.scroll, 999)
	testing.expect(t, !has_missing)
}
