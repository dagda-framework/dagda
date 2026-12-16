#+test
#+build windows
package update

import "core:fmt"
import "core:os"
import win "core:sys/windows"
import "core:testing"
import "core:thread"
import "core:time"

when ODIN_OS == .Windows {
	@(test)
	test_external_reader_during_state_save :: proc(t: ^testing.T) {
		dir, derr := os.make_directory_temp("", "dagda-update-rename-*", context.allocator)
		testing.expect(t, derr == nil)
		defer {
			os.remove_all(dir)
			delete(dir)
		}
		path := fmt.tprintf("%s/%s", dir, KEY_STATE_FILE)
		pattern := fmt.tprintf("%s.tmp.*", path)
		wpath := win.utf8_to_wstring(path, context.temp_allocator)
		open_reader :: proc(path: win.LPCWSTR) -> win.HANDLE {
			return win.CreateFileW(path, win.GENERIC_READ, win.FILE_SHARE_READ | win.FILE_SHARE_WRITE,
			                       nil, win.OPEN_EXISTING, win.FILE_ATTRIBUTE_NORMAL, nil)
		}
		k1, _ := parse_public_key(KEY1_PUBLIC)
		k2, _ := parse_public_key(KEY2_PUBLIC)
		state := make_initial_state(k1, context.temp_allocator)
		initial, _, _ := save_key_state(path, state)
		testing.expect(t, initial)
		append(&state.retired_keys, k2)

		Save :: struct {
			path: string,
			state: Key_State,
			ok: bool,
			err: Error,
		}
		save :: proc(arg: ^Save) {
			defer free_all(context.temp_allocator)
			arg.ok, arg.err, _ = save_key_state(arg.path, arg.state)
		}
		reader := open_reader(wpath)
		testing.expect(t, reader != win.INVALID_HANDLE_VALUE)
		arg := Save{path = path, state = state}
		writer := thread.create_and_start_with_poly_data(&arg, save)
		// Wait for the replacement file before starting the short hold, so a
		// slow writer cannot simply start the save after the handle closes.
		start := time.tick_now()
		saw_tmp := false
		for time.tick_since(start) < 5 * time.Second {
			files, _ := os.glob(pattern, context.temp_allocator)
			if len(files) > 0 {
				saw_tmp = true
				break
			}
			time.sleep(5 * time.Millisecond)
		}
		time.sleep(75 * time.Millisecond)
		win.CloseHandle(reader)
		thread.join(writer)
		thread.destroy(writer)
		testing.expect(t, saw_tmp && arg.ok && arg.err == .None)
		stored, err, _ := load_key_state(path, k1, "dev.x.App", context.temp_allocator)
		testing.expect(t, err == .None && is_retired_key(stored, k2))

		before, berr := os.read_entire_file(path, context.temp_allocator)
		reader = open_reader(wpath)
		testing.expect(t, reader != win.INVALID_HANDLE_VALUE)
		clear(&state.retired_keys)
		ok, save_err, _ := save_key_state(path, state)
		win.CloseHandle(reader)
		testing.expect(t, !ok && save_err == .State_Error)
		after, aerr := os.read_entire_file(path, context.temp_allocator)
		testing.expect(t, berr == nil && aerr == nil && string(after) == string(before))
		leftovers, glob_err := os.glob(pattern, context.temp_allocator)
		testing.expect(t, glob_err == nil && len(leftovers) == 0)
	}
}
