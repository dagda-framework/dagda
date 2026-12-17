#+test
package sdlhost

import "core:strings"
import "core:testing"

@(test)
test_timing_env_parsing :: proc(t: ^testing.T) {
	testing.expect(t, !timing_env_value_enabled(""))
	testing.expect(t, !timing_env_value_enabled("   "))
	testing.expect(t, !timing_env_value_enabled("0"))
	testing.expect(t, !timing_env_value_enabled("false"))
	testing.expect(t, !timing_env_value_enabled("OFF"))
	testing.expect(t, !timing_env_value_enabled("no"))
	testing.expect(t, timing_env_value_enabled("1"))
	testing.expect(t, timing_env_value_enabled("true"))
	testing.expect(t, timing_env_value_enabled("yes"))
}

@(test)
test_startup_timing_parse_spawn_ms :: proc(t: ^testing.T) {
	now := i64(1_700_000_000_000_000_000)
	ms, ok := startup_timing_parse_spawn_ms("1699999999985000000", now)
	testing.expect(t, ok)
	testing.expect(t, ms >= 14.9 && ms <= 15.1)

	_, ok_future := startup_timing_parse_spawn_ms("1700000000000000001", now)
	testing.expect(t, !ok_future)

	_, ok_bad := startup_timing_parse_spawn_ms("not-a-number", now)
	testing.expect(t, !ok_bad)

	_, ok_zero := startup_timing_parse_spawn_ms("0", now)
	testing.expect(t, !ok_zero)
}

@(test)
test_startup_timing_format_and_cli :: proc(t: ^testing.T) {
	opts, ok := parse_cli_args({"--timing"})
	testing.expect(t, ok)
	testing.expect(t, opts.timing)

	// --timing is allowed alongside headless --snap.
	opts2, ok2 := parse_cli_args({"--snap", "out.png", "--timing"})
	testing.expect(t, ok2)
	testing.expect(t, opts2.timing)
	testing.expect_value(t, opts2.snap_path, "out.png")

	st := Startup_Timing{
		enabled             = true,
		has_spawn           = true,
		process_start_ms    = 4.25,
		sdl_init_ms         = 1.5,
		font_init_ms        = 6.75,
		window_init_ms      = 2.0,
		dev_restore_ms      = 0.5,
		appearance_ms       = 0.25,
		first_build_ms      = 1.0,
		services_ms         = 0.75,
		first_present_ms    = 3.0,
		total_ms            = 15.75,
		spawn_to_present_ms = 20.0,
	}
	line := startup_timing_format(&st, "dummy", "software", false, context.allocator)
	defer delete(line)
	testing.expect(t, strings.has_prefix(line, "DAGDA_TIMING video=dummy renderer=software headless=false "))
	testing.expect(t, strings.contains(line, "process_start_ms=4.250"))
	testing.expect(t, strings.contains(line, "sdl_init_ms=1.500"))
	testing.expect(t, strings.contains(line, "font_init_ms=6.750"))
	testing.expect(t, strings.contains(line, "first_build_ms=1.000"))
	testing.expect(t, strings.contains(line, "first_present_ms=3.000"))
	testing.expect(t, strings.contains(line, "spawn_to_present_ms=20.000"))
}
