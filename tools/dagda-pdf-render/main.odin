// dagda-pdf-render: out-of-process PDFium rendering helper (#521).
//
// Speaks the framed little-endian binary protocol in `dagda/pdf/proto` over
// stdin/stdout. Never writes logs or diagnostics to stdout.
package main

import "core:fmt"
import "core:io"
import "core:os"
import "core:strconv"
import "core:strings"
import proto "dagda:dagda/pdf/proto"

@(private = "file")
parse_positive_u64 :: proc(raw: string) -> (u64, bool) {
	if len(raw) == 0 {
		return 0, false
	}
	for b in transmute([]u8)raw {
		if b < '0' || b > '9' {
			return 0, false
		}
	}
	v, ok := strconv.parse_u64_of_base(raw, 10)
	if !ok || v == 0 {
		return 0, false
	}
	return v, true
}

@(private = "file")
parse_positive_u32 :: proc(raw: string) -> (u32, bool) {
	v, ok := parse_positive_u64(raw)
	if !ok || v > u64(max(u32)) {
		return 0, false
	}
	return u32(v), true
}

// parse_limits_args parses optional CLI limit overrides (used mainly by tests).
// Supports both `--flag VALUE` and `--flag=VALUE`.
parse_limits_args :: proc(args: []string) -> (limits: proto.Limits, ok: bool, err_msg: string) {
	limits = proto.DEFAULT_LIMITS
	i := 0
	for i < len(args) {
		arg := args[i]
		name := arg
		val := ""
		has_eq := false
		if eq := strings.index_byte(arg, '='); eq >= 0 {
			name = arg[:eq]
			val = arg[eq + 1:]
			has_eq = true
		}

		next_val :: proc(args: []string, i: ^int, has_eq: bool, val: string) -> (string, bool) {
			if has_eq {
				return val, len(val) > 0
			}
			if i^ + 1 >= len(args) {
				return "", false
			}
			i^ += 1
			return args[i^], true
		}

		switch name {
		case "--max-file-bytes":
			raw, rok := next_val(args, &i, has_eq, val)
			if !rok {
				return {}, false, "missing value for --max-file-bytes"
			}
			v, vok := parse_positive_u64(raw)
			if !vok {
				return {}, false, "invalid --max-file-bytes value"
			}
			limits.max_file_bytes = v

		case "--max-pages":
			raw, rok := next_val(args, &i, has_eq, val)
			if !rok {
				return {}, false, "missing value for --max-pages"
			}
			v, vok := parse_positive_u32(raw)
			if !vok {
				return {}, false, "invalid --max-pages value"
			}
			limits.max_pages = v

		case "--max-pixels":
			raw, rok := next_val(args, &i, has_eq, val)
			if !rok {
				return {}, false, "missing value for --max-pixels"
			}
			v, vok := parse_positive_u64(raw)
			if !vok {
				return {}, false, "invalid --max-pixels value"
			}
			limits.max_pixels = v

		case "--max-axis-px":
			raw, rok := next_val(args, &i, has_eq, val)
			if !rok {
				return {}, false, "missing value for --max-axis-px"
			}
			v, vok := parse_positive_u32(raw)
			if !vok {
				return {}, false, "invalid --max-axis-px value"
			}
			limits.max_axis_px = v

		case:
			return {}, false, "unknown argument"
		}
		i += 1
	}
	return proto.effective_limits(limits), true, ""
}

// run_loop processes framed requests from r and writes replies to w until
// Req_Quit or clean EOF (returns exit_code = 0), or exits non-zero on
// malformed/truncated/oversized frames or write failures.
run_loop :: proc(s: ^Server, r: io.Reader, w: io.Writer) -> int {
	for {
		free_all(context.temp_allocator)
		req, st := proto.read_request(r, s.limits)
		if st == .Eof {
			return 0
		}
		if st != .Ok {
			return 1
		}

		wst := proto.Decode_Status.Ok
		quit := false
		switch rv in req {
		case proto.Req_Open:
			wst = server_handle_open(s, w, rv)
		case proto.Req_Page_Info:
			wst = server_handle_page_info(s, w, rv)
		case proto.Req_Render:
			wst = server_handle_render(s, w, rv)
		case proto.Req_Close:
			server_close_doc(s, rv.doc)
		case proto.Req_Quit:
			quit = true
		}
		proto.request_destroy(&req)

		if quit {
			return 0
		}
		if wst != .Ok {
			return 1
		}
	}
}

run_helper :: proc() -> int {
	set_stdio_binary_mode()

	cli_args: []string
	if len(os.args) > 1 {
		cli_args = os.args[1:]
	}
	limits, args_ok, args_err := parse_limits_args(cli_args)
	if !args_ok {
		fmt.eprintln("dagda-pdf-render:", args_err)
		return 2
	}

	api, lib_path, load_err, loaded := pdfium_load_from_exe_dir()
	defer delete(lib_path)
	if !loaded {
		fmt.eprintfln("dagda-pdf-render: failed to load %s: %s", lib_path, load_err)
		return 2
	}
	defer pdfium_unload(&api)

	cfg := FPDF_LIBRARY_CONFIG{version = 2}
	api.FPDF_InitLibraryWithConfig(&cfg)
	defer api.FPDF_DestroyLibrary()

	srv: Server
	server_init(&srv, &api, limits)
	defer server_destroy(&srv)

	return run_loop(&srv, os.to_reader(os.stdin), os.to_writer(os.stdout))
}

main :: proc() {
	code := run_helper()
	if code != 0 {
		os.exit(code)
	}
}
