#+test
package devloop

import "core:os"
import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"

@(test)
test_watcher_wakes_on_edit :: proc(t: ^testing.T) {
	when ODIN_OS != .Darwin && ODIN_OS != .Linux {
		return
	}
	dir, err := os.make_directory_temp("", "dagda-watch-test-", context.allocator)
	if !testing.expect(t, err == nil) {
		return
	}
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	file_path, _ := os.join_path({dir, "main.odin"}, context.allocator)
	defer delete(file_path)
	testing.expect(t, os.write_entire_file(file_path, transmute([]u8)string("package main\n")) == nil)

	w := watcher_open(dir)
	defer watcher_close(&w)
	testing.expect(t, w.active)

	Writer_Args :: struct {
		path: string,
	}
	wa := Writer_Args{path = file_path}
	th := thread.create_and_start_with_data(&wa, proc(data: rawptr) {
		a := (^Writer_Args)(data)
		time.sleep(15 * time.Millisecond)
		_ = os.write_entire_file(a.path, transmute([]u8)string("package main\n// edited\n"))
	})
	defer {
		thread.join(th)
		thread.destroy(th)
	}

	start := time.tick_now()
	got := watcher_wait(&w, 500 * time.Millisecond)
	elapsed_ms := time.duration_milliseconds(time.tick_diff(start, time.tick_now()))
	testing.expect(t, got)
	testing.expectf(t, elapsed_ms < 250, "watcher took %.1fms (expected immediate wake)", elapsed_ms)

	// Refresh after edit should keep watching cleanly without leaks.
	watcher_refresh(&w, dir)
	testing.expect(t, w.active)
}

@(test)
test_dev_timing_enabled_parsing :: proc(t: ^testing.T) {
	testing.expect(t, dev_timing_enabled({app_args = {"--timing"}}))
	testing.expect(t, dev_timing_enabled({app_args = {"--socket", "/tmp/a", "--timing"}}))
	// Without DAGDA_TIMING set in test env, unrelated args return false.
	if v, ok := os.lookup_env("DAGDA_TIMING", context.temp_allocator); !ok || len(strings.trim_space(v)) == 0 || strings.trim_space(v) == "0" {
		testing.expect(t, !dev_timing_enabled({app_args = {"--control-stdin"}}))
	}
}
