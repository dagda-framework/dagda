package sdlhost

import "core:math"
import "core:strconv"
import "core:strings"

// Host CLI flag specification and filtering helpers (issue #242).
//
// HOST_CLI_FLAGS (indexed by Host_Flag_Id) is the single source of truth shared
// by parse_cli_args, parse_cli_args_split, app_args, is_host_flag, and
// host_flag_spec. Because apply_host_flag switches exhaustively over
// Host_Flag_Id, adding a new host flag requires both a table entry and real
// option handling so a flag cannot be stripped while silently ignored.
//
// Conventions:
//   - argv[0]: Pass os.args[1:] (without argv[0]), matching parse_cli_args.
//     Passing os.args directly would treat argv[0] as a positional app argument.
//   - Separator (`--`): In app_args and parse_cli_args_split, `--` terminates
//     host-flag scanning; the `--` itself is consumed and every subsequent
//     argument is forwarded verbatim into remaining (even if it matches a host
//     flag name or another `--`). Strict parse_cli_args rejects `--` as unknown.
//   - Unknown flags: Preserved in order in remaining by app_args and
//     parse_cli_args_split; rejected by strict parse_cli_args.
//   - Missing value: If a host flag that takes a value appears as the final
//     element of args, app_args, parse_cli_args_split, and parse_cli_args all
//     return ok = false (with remaining = nil and zero leaked allocations).
//   - Allocation: app_args and parse_cli_args_split default to
//     context.temp_allocator. Returned string elements are borrowed from args
//     (not cloned). When no app arguments remain, remaining is nil with zero
//     allocations. On error or allocation failure, partial storage is freed and
//     ok = false is returned.
//   - Environment vs CLI: Appearance scheme and text scale overrides
//     (DAGDA_APPEARANCE_SCHEME, DAGDA_APPEARANCE_TEXT_SCALE) are environment
//     variables, not host CLI flags.

Host_Flag_Kind :: enum u8 {
	Bool,  // standalone boolean flag; consumes 0 following arguments
	Value, // flag followed by 1 value argument
}

Host_Flag_Spec :: struct {
	name: string,
	kind: Host_Flag_Kind,
}

@(private = "package")
Host_Flag_Id :: enum u8 {
	Socket,
	Size,
	Control_Stdin,
	Driver,
	Auth_Token_File,
	Snap,
	Tree,
	Script,
	Trace,
	Virtual_Time,
	Reduced_Motion,
	Final_Frame,
	Driven_Clock,
	Window,
	Clock,
	Timing,
}

@(private = "package", rodata)
HOST_CLI_FLAGS := [Host_Flag_Id]Host_Flag_Spec{
	.Socket          = {"--socket",          .Value},
	.Size            = {"--size",            .Value},
	.Control_Stdin   = {"--control-stdin",   .Bool},
	.Driver          = {"--driver",          .Bool},
	.Auth_Token_File = {"--auth-token-file", .Value},
	.Snap            = {"--snap",            .Value},
	.Tree            = {"--tree",            .Value},
	.Script          = {"--script",          .Value},
	.Trace           = {"--trace",           .Value},
	.Virtual_Time    = {"--virtual-time",    .Value},
	.Reduced_Motion  = {"--reduced-motion",  .Bool},
	.Final_Frame     = {"--final-frame",     .Value},
	.Driven_Clock    = {"--driven-clock",    .Bool},
	.Window          = {"--window",          .Value},
	.Clock           = {"--clock",           .Value},
	.Timing          = {"--timing",          .Bool},
}

@(private = "file")
host_flag_lookup :: proc(arg: string) -> (id: Host_Flag_Id, spec: Host_Flag_Spec, found: bool) {
	for flag_id in Host_Flag_Id {
		s := HOST_CLI_FLAGS[flag_id]
		if s.name == arg {
			return flag_id, s, true
		}
	}
	return {}, {}, false
}

// host_flag_spec looks up arg in the canonical HOST_CLI_FLAGS table.
host_flag_spec :: proc(arg: string) -> (spec: Host_Flag_Spec, is_host: bool) {
	_, s, found := host_flag_lookup(arg)
	return s, found
}

// is_host_flag reports whether arg is a Dagda host-owned CLI flag and whether
// it consumes a following value argument.
is_host_flag :: proc(arg: string) -> (is_host: bool, takes_value: bool) {
	_, spec, found := host_flag_lookup(arg)
	if !found {
		return false, false
	}
	return true, spec.kind == .Value
}

parse_size_arg :: proc(s: string) -> (w: i32, h: i32, ok: bool) {
	x := strings.index_byte(s, 'x')
	if x <= 0 || x + 1 >= len(s) {
		return 0, 0, false
	}
	wv, ok_w := strconv.parse_int(s[:x])
	hv, ok_h := strconv.parse_int(s[x + 1:])
	if !ok_w || !ok_h || wv <= 0 || hv <= 0 {
		return 0, 0, false
	}
	return i32(wv), i32(hv), true
}

@(private = "file")
apply_host_flag :: proc(opts: ^Run_Options, id: Host_Flag_Id, val: string) -> bool {
	when !DRIVER_ENABLED {
		if driver_flag_is_disabled(id) {
			driver_report_disabled_flag(HOST_CLI_FLAGS[id].name)
			return false
		}
	}
	switch id {
	case .Socket:
		opts.socket_path = val
	case .Size:
		w, h, ok_size := parse_size_arg(val)
		if !ok_size {
			return false
		}
		opts.width = w
		opts.height = h
	case .Control_Stdin:
		opts.control_stdin = true
	case .Driver:
		opts.driver_auto = true
	case .Auth_Token_File:
		opts.auth_token_file = val
	case .Snap:
		if len(val) == 0 {
			return false
		}
		opts.snap_path = val
	case .Tree:
		if len(val) == 0 {
			return false
		}
		opts.tree_path = val
	case .Script:
		if len(val) == 0 {
			return false
		}
		opts.script_path = val
	case .Trace:
		if len(val) == 0 {
			return false
		}
		opts.trace_path = val
	case .Virtual_Time:
		vt, ok_vt := strconv.parse_f32(val)
		if !ok_vt || math.is_nan(vt) || math.is_inf(vt) || vt < 0 {
			return false
		}
		opts.virtual_time_ms = vt
	case .Reduced_Motion:
		opts.reduced_motion = true
	case .Final_Frame:
		if len(val) == 0 {
			return false
		}
		opts.final_frame_dir = val
	case .Driven_Clock:
		opts.driven_clock = true
	case .Window:
		id, ok_id := strconv.parse_u64(val)
		if !ok_id || id == 0 {
			return false
		}
		opts.window_id = id
	case .Clock:
		switch val {
		case "driven":
			opts.driven_clock = true
		case "real", "wall":
			opts.driven_clock = false
		case:
			return false
		}
	case .Timing:
		opts.timing = true
	}
	return true
}

@(private = "file")
validate_run_options :: proc(opts: Run_Options) -> bool {
	// A headless run exits after its first frame: nothing could drive it.
	if run_is_headless(opts) && (opts.control_stdin || opts.driven_clock || len(opts.socket_path) > 0 || opts.driver_auto || len(opts.auth_token_file) > 0 || len(opts.script_path) > 0 || len(opts.trace_path) > 0) {
		return false
	}
	if opts.driver_auto && len(opts.socket_path) > 0 {
		return false
	}
	// --final-frame ends a headless run or a script; a live session has no end
	// to write, and --snap/--tree already name their own files.
	if len(opts.final_frame_dir) > 0 && (opts.control_stdin || len(opts.socket_path) > 0 || opts.driver_auto || len(opts.snap_path) > 0 || len(opts.tree_path) > 0) {
		return false
	}
	return true
}

@(private = "file")
Cli_Arg_Token_Kind :: enum u8 {
	Host_Flag,
	App_Arg,
	Missing_Value,
}

@(private = "file")
Cli_Arg_Token :: struct {
	kind:  Cli_Arg_Token_Kind,
	id:    Host_Flag_Id,
	value: string, // value for Host_Flag (.Value) or the raw argument for App_Arg
}

@(private = "file")
Cli_Arg_Iter :: struct {
	args:      []string,
	index:     int,
	allow_sep: bool,
	after_sep: bool,
}

@(private = "file")
cli_arg_next :: proc(it: ^Cli_Arg_Iter) -> (tok: Cli_Arg_Token, more: bool) {
	for it.index < len(it.args) {
		arg := it.args[it.index]
		it.index += 1
		if it.after_sep {
			return {kind = .App_Arg, value = arg}, true
		}
		if it.allow_sep && arg == "--" {
			it.after_sep = true
			continue
		}
		if id, spec, found := host_flag_lookup(arg); found {
			val := ""
			if spec.kind == .Value {
				if it.index >= len(it.args) {
					return {kind = .Missing_Value, id = id}, true
				}
				val = it.args[it.index]
				it.index += 1
			}
			return {kind = .Host_Flag, id = id, value = val}, true
		}
		return {kind = .App_Arg, value = arg}, true
	}
	return {}, false
}

@(private = "file")
split_cli_args :: proc(args: []string, parse_host: bool, allocator := context.temp_allocator) -> (opts: Run_Options, remaining: []string, ok: bool) {
	count := 0
	it := Cli_Arg_Iter{args = args, allow_sep = true}
	for tok in cli_arg_next(&it) {
		switch tok.kind {
		case .Missing_Value:
			when !DRIVER_ENABLED {
				if driver_flag_is_disabled(tok.id) {
					driver_report_disabled_flag(HOST_CLI_FLAGS[tok.id].name)
				}
			}
			return {}, nil, false
		case .Host_Flag:
			when !DRIVER_ENABLED {
				if driver_flag_is_disabled(tok.id) {
					driver_report_disabled_flag(HOST_CLI_FLAGS[tok.id].name)
					return {}, nil, false
				}
			}
			if parse_host && !apply_host_flag(&opts, tok.id, tok.value) {
				return {}, nil, false
			}
		case .App_Arg:
			count += 1
		}
	}
	if parse_host && !validate_run_options(opts) {
		return {}, nil, false
	}
	if count == 0 {
		return opts, nil, true
	}
	out, aerr := make([]string, count, allocator)
	if aerr != nil || len(out) != count {
		return {}, nil, false
	}
	dst := 0
	it = Cli_Arg_Iter{args = args, allow_sep = true}
	for tok in cli_arg_next(&it) {
		if tok.kind == .App_Arg {
			out[dst] = tok.value
			dst += 1
		}
	}
	return opts, out, true
}

// parse_cli_args parses strictly Dagda host-owned CLI flags from args
// (pass os.args[1:], without argv[0]). Any unknown flag, positional argument,
// missing value, or invalid option combination returns ({}, false).
parse_cli_args :: proc(args: []string) -> (opts: Run_Options, ok: bool) {
	it := Cli_Arg_Iter{args = args, allow_sep = false}
	for tok in cli_arg_next(&it) {
		if tok.kind != .Host_Flag {
			when !DRIVER_ENABLED {
				if tok.kind == .Missing_Value && driver_flag_is_disabled(tok.id) {
					driver_report_disabled_flag(HOST_CLI_FLAGS[tok.id].name)
				}
			}
			return {}, false
		}
		if !apply_host_flag(&opts, tok.id, tok.value) {
			return {}, false
		}
	}
	if !validate_run_options(opts) {
		return {}, false
	}
	return opts, true
}

// app_args strips all Dagda host-owned flags (boolean flags and flag+value
// pairs) from args (pass os.args[1:], without argv[0]) and returns only the
// remaining application arguments in order.
//
// Everything after `--` is forwarded verbatim without host-flag scanning.
// Returns (nil, false) if a value-taking host flag is missing its value or if
// allocation fails. When no app arguments remain, returns (nil, true) with
// zero allocations. Returned strings are borrowed from args.
app_args :: proc(args: []string, allocator := context.temp_allocator) -> (remaining: []string, ok: bool) {
	_, rem, split_ok := split_cli_args(args, parse_host = false, allocator = allocator)
	return rem, split_ok
}

// parse_cli_args_split parses and validates all Dagda host-owned flags from
// args (pass os.args[1:], without argv[0]) into opts while collecting all
// remaining application arguments into remaining in one call.
//
// Uses the same canonical HOST_CLI_FLAGS table, flag decoder, and Run_Options
// validation as parse_cli_args. Everything after `--` is forwarded verbatim
// into remaining. On any invalid host flag, missing value, conflicting option
// combination, or allocation failure, returns ({}, nil, false) with zero leaked
// allocations.
parse_cli_args_split :: proc(args: []string, allocator := context.temp_allocator) -> (opts: Run_Options, remaining: []string, ok: bool) {
	return split_cli_args(args, parse_host = true, allocator = allocator)
}
