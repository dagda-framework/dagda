#+test
package sdlhost

import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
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
