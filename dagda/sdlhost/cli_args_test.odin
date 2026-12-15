#+test
package sdlhost

import "core:mem"
import "core:testing"

@(private = "file")
sample_value_for_host_flag :: proc(name: string) -> string {
	switch name {
	case "--size":
		return "800x600"
	case "--virtual-time":
		return "125.5"
	case "--window":
		return "2"
	case "--clock":
		return "driven"
	case:
		return "sample-value"
	}
}

@(private = "file")
expect_string_slice :: proc(t: ^testing.T, got, want: []string, loc := #caller_location) {
	testing.expect_value(t, len(got), len(want), loc = loc)
	if len(got) != len(want) {
		return
	}
	for i in 0 ..< len(want) {
		testing.expect_value(t, got[i], want[i], loc = loc)
	}
}

@(test)
test_cli_args_single_source_of_truth :: proc(t: ^testing.T) {
	for id in Host_Flag_Id {
		spec := HOST_CLI_FLAGS[id]
		testing.expect(t, len(spec.name) > 0)

		got_spec, found := host_flag_spec(spec.name)
		testing.expect(t, found)
		testing.expect_value(t, got_spec, spec)

		is_host, takes_val := is_host_flag(spec.name)
		testing.expect(t, is_host)
		testing.expect_value(t, takes_val, spec.kind == .Value)

		if spec.kind == .Bool {
			opts_strict, ok_strict := parse_cli_args({spec.name})
			testing.expect(t, ok_strict)
			testing.expect(t, opts_strict != Run_Options{})

			rem, ok_app := app_args({spec.name, "deck.vdeck"}, context.allocator)
			defer delete(rem)
			testing.expect(t, ok_app)
			expect_string_slice(t, rem, {"deck.vdeck"})

			opts_split, rem_split, ok_split := parse_cli_args_split({spec.name, "deck.vdeck"}, context.allocator)
			defer delete(rem_split)
			testing.expect(t, ok_split)
			testing.expect_value(t, opts_split, opts_strict)
			expect_string_slice(t, rem_split, {"deck.vdeck"})
		} else {
			val := sample_value_for_host_flag(spec.name)
			opts_strict, ok_strict := parse_cli_args({spec.name, val})
			testing.expect(t, ok_strict)
			testing.expect(t, opts_strict != Run_Options{})

			rem, ok_app := app_args({spec.name, val, "deck.vdeck"}, context.allocator)
			defer delete(rem)
			testing.expect(t, ok_app)
			expect_string_slice(t, rem, {"deck.vdeck"})

			opts_split, rem_split, ok_split := parse_cli_args_split({spec.name, val, "deck.vdeck"}, context.allocator)
			defer delete(rem_split)
			testing.expect(t, ok_split)
			testing.expect_value(t, opts_split, opts_strict)
			expect_string_slice(t, rem_split, {"deck.vdeck"})

			// Missing value at end of args must fail in all three entry points.
			_, ok_strict_missing := parse_cli_args({spec.name})
			testing.expect(t, !ok_strict_missing)

			rem_missing, ok_app_missing := app_args({spec.name}, context.allocator)
			testing.expect(t, !ok_app_missing)
			testing.expect(t, rem_missing == nil)

			_, rem_split_missing, ok_split_missing := parse_cli_args_split({spec.name}, context.allocator)
			testing.expect(t, !ok_split_missing)
			testing.expect(t, rem_split_missing == nil)
		}
	}
}

@(test)
test_cli_args_interleaved_deck_and_verify_flags :: proc(t: ^testing.T) {
	// Typical dagda verify invocation with positional deck path interleaved
	// before, between, and after host flags.
	cases := [][][]string{
		{
			{"--size", "1280x720", "--final-frame", "/tmp/verify/final", "deck.vdeck"},
			{"deck.vdeck"},
		},
		{
			{"deck.vdeck", "--size", "1280x720", "--final-frame", "/tmp/verify/final"},
			{"deck.vdeck"},
		},
		{
			{"--size", "1280x720", "deck.vdeck", "--reduced-motion", "--final-frame", "/tmp/verify/final", "--virtual-time", "250"},
			{"deck.vdeck"},
		},
		{
			{"--final-frame", "/tmp/verify/final", "deck.vdeck", "--script", "tests/smoke.dtest", "--trace", "/tmp/t.trace", "slide-2"},
			{"deck.vdeck", "slide-2"},
		},
	}

	for tc in cases {
		input := tc[0]
		want := tc[1]

		rem, ok_app := app_args(input, context.allocator)
		defer delete(rem)
		testing.expect(t, ok_app)
		expect_string_slice(t, rem, want)

		opts, rem_split, ok_split := parse_cli_args_split(input, context.allocator)
		defer delete(rem_split)
		testing.expect(t, ok_split)
		expect_string_slice(t, rem_split, want)
		testing.expect_value(t, opts.final_frame_dir, "/tmp/verify/final")
	}

	// Verify live-session flags interleaved with app args too.
	live_input := []string{
		"deck.vdeck",
		"--socket", "/tmp/app.sock",
		"--control-stdin",
		"--driven-clock",
		"--auth-token-file", "/tmp/tok",
		"--size", "640x480",
		"extra.vdeck",
	}
	opts, rem, ok := parse_cli_args_split(live_input, context.allocator)
	defer delete(rem)
	testing.expect(t, ok)
	expect_string_slice(t, rem, {"deck.vdeck", "extra.vdeck"})
	testing.expect_value(t, opts.socket_path, "/tmp/app.sock")
	testing.expect(t, opts.control_stdin)
	testing.expect(t, opts.driven_clock)
	testing.expect_value(t, opts.auth_token_file, "/tmp/tok")
	testing.expect_value(t, opts.width, i32(640))
	testing.expect_value(t, opts.height, i32(480))
}

@(test)
test_cli_args_argv0_convention :: proc(t: ^testing.T) {
	// Callers pass os.args[1:], matching parse_cli_args.
	argv := []string{"./deck-viewer", "--final-frame", "/tmp/out", "deck.vdeck"}

	rem_without_argv0, ok1 := app_args(argv[1:], context.allocator)
	defer delete(rem_without_argv0)
	testing.expect(t, ok1)
	expect_string_slice(t, rem_without_argv0, {"deck.vdeck"})

	// Passing argv including argv[0] treats argv[0] as a positional argument.
	rem_with_argv0, ok2 := app_args(argv, context.allocator)
	defer delete(rem_with_argv0)
	testing.expect(t, ok2)
	expect_string_slice(t, rem_with_argv0, {"./deck-viewer", "deck.vdeck"})
}

@(test)
test_cli_args_separator_double_dash :: proc(t: ^testing.T) {
	// `--` terminates host-flag scanning; `--` is consumed and everything after
	// is forwarded verbatim, even if it looks like host flags.
	opts, rem, ok := parse_cli_args_split(
		{"--size", "800x600", "--", "--final-frame", "--socket", "deck.vdeck"},
		context.allocator,
	)
	defer delete(rem)
	testing.expect(t, ok)
	testing.expect_value(t, opts.width, i32(800))
	testing.expect_value(t, opts.height, i32(600))
	testing.expect_value(t, opts.final_frame_dir, "")
	testing.expect_value(t, opts.socket_path, "")
	expect_string_slice(t, rem, {"--final-frame", "--socket", "deck.vdeck"})

	// A value-taking host flag after `--` does NOT fail for missing value.
	rem2, ok2 := app_args({"--", "--final-frame"}, context.allocator)
	defer delete(rem2)
	testing.expect(t, ok2)
	expect_string_slice(t, rem2, {"--final-frame"})

	// Only the first `--` is consumed; subsequent `--` are forwarded verbatim.
	rem3, ok3 := app_args({"--", "--", "deck.vdeck"}, context.allocator)
	defer delete(rem3)
	testing.expect(t, ok3)
	expect_string_slice(t, rem3, {"--", "deck.vdeck"})

	// `--` as the value of a `.Value` host flag is consumed as its value, not as
	// the end-of-options separator.
	opts4, rem4, ok4 := parse_cli_args_split({"--final-frame", "--", "--size", "320x240", "deck.vdeck"}, context.allocator)
	defer delete(rem4)
	testing.expect(t, ok4)
	testing.expect_value(t, opts4.final_frame_dir, "--")
	testing.expect_value(t, opts4.width, i32(320))
	testing.expect_value(t, opts4.height, i32(240))
	expect_string_slice(t, rem4, {"deck.vdeck"})

	// Bare `--` produces empty remaining with zero allocations.
	rem5, ok5 := app_args({"--"}, mem.nil_allocator())
	testing.expect(t, ok5)
	testing.expect(t, rem5 == nil)

	// Strict parse_cli_args continues to reject `--`.
	_, ok_strict := parse_cli_args({"--"})
	testing.expect(t, !ok_strict)
}

@(test)
test_cli_args_unknown_flags_and_equals_form :: proc(t: ^testing.T) {
	is_theme, _ := is_host_flag("--theme")
	testing.expect(t, !is_theme)

	is_eq, _ := is_host_flag("--size=800x600")
	testing.expect(t, !is_eq)

	input := []string{"--theme", "dark", "-v", "--size=800x600", "--final-frame", "out", "deck.vdeck"}
	want := []string{"--theme", "dark", "-v", "--size=800x600", "deck.vdeck"}

	rem, ok_app := app_args(input, context.allocator)
	defer delete(rem)
	testing.expect(t, ok_app)
	expect_string_slice(t, rem, want)

	opts, rem_split, ok_split := parse_cli_args_split(input, context.allocator)
	defer delete(rem_split)
	testing.expect(t, ok_split)
	testing.expect_value(t, opts.final_frame_dir, "out")
	testing.expect_value(t, opts.width, i32(0))
	expect_string_slice(t, rem_split, want)

	// Strict parse_cli_args rejects unknown and `--flag=value` forms.
	_, ok_strict1 := parse_cli_args({"--theme", "dark"})
	testing.expect(t, !ok_strict1)
	_, ok_strict2 := parse_cli_args({"--size=800x600"})
	testing.expect(t, !ok_strict2)
}

@(test)
test_cli_args_validation_and_missing_values :: proc(t: ^testing.T) {
	// Missing value at end after valid app args.
	rem_miss, ok_miss := app_args({"deck.vdeck", "--final-frame"}, context.allocator)
	testing.expect(t, !ok_miss)
	testing.expect(t, rem_miss == nil)

	_, rem_split_miss, ok_split_miss := parse_cli_args_split({"deck.vdeck", "--final-frame"}, context.allocator)
	testing.expect(t, !ok_split_miss)
	testing.expect(t, rem_split_miss == nil)

	// Invalid host option value fails parse_cli_args_split and parse_cli_args.
	_, rem_bad_size, ok_bad_size := parse_cli_args_split({"deck.vdeck", "--size", "not-a-size"}, context.allocator)
	testing.expect(t, !ok_bad_size)
	testing.expect(t, rem_bad_size == nil)

	// Conflicting host options fail parse_cli_args_split (matching parse_cli_args).
	_, rem_conflict, ok_conflict := parse_cli_args_split(
		{"deck.vdeck", "--final-frame", "out", "--socket", "app.sock"},
		context.allocator,
	)
	testing.expect(t, !ok_conflict)
	testing.expect(t, rem_conflict == nil)

	_, rem_conflict2, ok_conflict2 := parse_cli_args_split(
		{"deck.vdeck", "--driver", "--socket", "app.sock"},
		context.allocator,
	)
	testing.expect(t, !ok_conflict2)
	testing.expect(t, rem_conflict2 == nil)

	// Empty path value fails parse_cli_args_split.
	_, rem_empty_val, ok_empty_val := parse_cli_args_split({"deck.vdeck", "--final-frame", ""}, context.allocator)
	testing.expect(t, !ok_empty_val)
	testing.expect(t, rem_empty_val == nil)
}

@(test)
test_cli_args_allocation_and_oom :: proc(t: ^testing.T) {
	// Empty remaining performs zero allocations (succeeds even under nil_allocator).
	rem_empty, ok_empty := app_args({"--final-frame", "out", "--reduced-motion"}, mem.nil_allocator())
	testing.expect(t, ok_empty)
	testing.expect(t, rem_empty == nil)

	opts_empty, rem_split_empty, ok_split_empty := parse_cli_args_split(
		{"--final-frame", "out", "--reduced-motion"},
		mem.nil_allocator(),
	)
	testing.expect(t, ok_split_empty)
	testing.expect(t, rem_split_empty == nil)
	testing.expect_value(t, opts_empty.final_frame_dir, "out")
	testing.expect(t, opts_empty.reduced_motion)

	// Non-empty remaining under nil_allocator fails cleanly with zero leaks.
	rem_oom, ok_oom := app_args({"--final-frame", "out", "deck.vdeck"}, mem.nil_allocator())
	testing.expect(t, !ok_oom)
	testing.expect(t, rem_oom == nil)

	opts_oom, rem_split_oom, ok_split_oom := parse_cli_args_split(
		{"--final-frame", "out", "deck.vdeck"},
		mem.nil_allocator(),
	)
	testing.expect(t, !ok_split_oom)
	testing.expect(t, rem_split_oom == nil)
	testing.expect_value(t, opts_oom.final_frame_dir, "")

	// Returned strings are borrowed directly from input args (not cloned).
	deck := "deck.vdeck"
	input := []string{"--final-frame", "out", deck}
	rem_borrowed, ok_borrowed := app_args(input, context.allocator)
	defer delete(rem_borrowed)
	testing.expect(t, ok_borrowed)
	testing.expect_value(t, len(rem_borrowed), 1)
	testing.expect(t, raw_data(rem_borrowed[0]) == raw_data(deck))

	// Default temp_allocator works without explicit delete.
	defer free_all(context.temp_allocator)
	rem_temp, ok_temp := app_args(input)
	testing.expect(t, ok_temp)
	expect_string_slice(t, rem_temp, {"deck.vdeck"})
}
