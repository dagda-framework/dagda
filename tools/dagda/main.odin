// dagda: find, inspect and drive running Dagda apps (#148). See docs/cli.md.
//
//   ./scripts/odin.sh build tools/dagda -collection:dagda=. -out:build/dagda
package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "dagda:dagda/driver"
import "dagda:tools/devloop"
import "dagda:tools/verify"

// The release version; snapshots override it with -define:DAGDA_VERSION=...
DAGDA_VERSION :: #config(DAGDA_VERSION, "0.6.0")

// Exit codes (stable).
EXIT_OK        :: 0
EXIT_FAILED    :: 1
EXIT_BAD_ARGS  :: 2
EXIT_CANCELLED :: 3

// One failure, as reported in {"ok":false,...,"error":{...}}.
Cli_Error :: struct {
	code:             string, // Bad_Arguments, No_App, ... (docs/cli.md)
	phase:            string, // arguments, discover, connect, auth, resolve, request, reply, app, output
	message:          string,
	may_have_applied: bool,   // a state-changing request was sent and its outcome is unknown
	hint:             string,
	app_error:        string, // the driver's error name, for App_Error and friends
	candidates:       string, // raw JSON array, for Ambiguous_* and No_App
	rebuild:          string,   // Stale_Build: the command that rebuilds the app (stale.odin)
	rebuild_argv:     []string,
}

Options :: struct {
	command:      string,
	json:         bool,
	// Target.
	socket:       string,
	pid:          int,
	has_pid:      bool,
	app:          string,
	window:       string,
	latest:       bool,
	allow_stale:  bool, // drive a dev build whose sources changed since (stale.odin)
	wait_s:       f64,
	timeout_s:    f64,
	token_file:   string,
	// Element selector.
	sel_id:       u64,
	has_id:       bool,
	sel_role:     string,
	sel_text:     string,
	has_text:     bool,
	// Command arguments.
	positional:   [dynamic]string,
	out:          string,
	tree:         bool,
	action:       string,
	edit:         string,
	set_text:     string,
	has_set_text: bool,
	rect:         [4]f64,
	has_rect:     bool,
	none:         bool,
	preview:      bool,
	revision:     i64,
	has_revision: bool,
	x, y:          f64,
	has_x, has_y:  bool,
	dx, dy:        f64,    // input wheel (#283)
	has_dx, has_dy: bool,
	flipped:       bool,   // input wheel --flipped (#283)
	modifiers:     string, // input click/double-click/wheel (#259, #283)
	has_modifiers: bool,
	text_is:            string,
	has_text_is:        bool,
	// Diagnostics & preferences (#169).
	cursor:             u64,
	has_cursor:         bool,
	limit:              u64,
	has_limit:          bool,
	level:              string,
	pref_appearance:    string,
	pref_text_scale:    f64,
	has_pref_scale:     bool,
	pref_reduced:       bool,
	has_pref_reduced:   bool,
	pref_contrast:      bool,
	has_pref_contrast:  bool,
	pref_locale:        string,
	has_pref_locale:    bool,
	pref_reset:         bool,
}

has_selector :: proc(o: ^Options) -> bool {
	return o.has_id || len(o.sel_role) > 0 || o.has_text
}

usage :: proc() {
	fmt.eprint(`usage: dagda <command> [options]

  list                                         running apps (pid, app, windows, socket)
  inspect [SELECTOR] [--tree]                  elements, or the ones SELECTOR matches
  capture [SELECTOR] --out FILE.png            PNG of the window or one element
  invoke  SELECTOR [--action NAME]             run an element's action (default activate)
  edit    SELECTOR [--edit NAME] (--set-text TEXT | --rect X Y W H | --none) [--preview] [--revision N]
  input   click|double-click|right-click|move (SELECTOR | --x X --y Y)
          [--modifiers MODS]                   click or double-click with e.g. shift, ctrl+shift, primary
  input   wheel (SELECTOR | --x X --y Y) [--dx DX] [--dy DY] [--modifiers MODS] [--flipped]
  input   key NAME                             e.g. enter, ctrl+a, primary+z, shift+left
  input   text STRING
  wait    [SELECTOR] [--text-is TEXT]          until the app (and element, and text) exist
  doctor                                       check toolchain, SDL, fonts, display
  version
  new NAME [--dagda PATH]                      start a project (see docs/dev-loop.md)
  dev [DIR] [-- APP_ARGS...]                   rebuild and restart on change
  verify [DIR] [options]                       build, run every test in light and dark, at
                                               several widths and text scales; check names,
                                               roles and clipped text (see docs/verify.md)

target:   --socket PATH | --pid N | --app NAME | --window TEXT  [--latest] [--wait SECONDS]
selector: --id N | --role ROLE | --text TEXT   (combine to narrow)
other:    --json  --timeout SECONDS (default 10)  --token-file PATH (or DAGDA_TOKEN_FILE)
          --allow-stale  drive a dev build even if its sources changed after it was built
exit:     0 ok, 1 failed, 2 bad arguments, 3 cancelled
`)
}

main :: proc() {
	os.exit(run(os.args[1:]))
}

run :: proc(args: []string) -> int {
	if len(args) == 0 {
		usage()
		return EXIT_BAD_ARGS
	}
	// new and dev own their argv (the dev loop is long-running and has its
	// own argument rules, including passing arguments through to the app
	// after --). A --json given before the command word is forwarded to them
	// as their first argument; nothing after the command word is touched.
	lead := 0
	for lead < len(args) && args[lead] == "--json" {
		lead += 1
	}
	if lead < len(args) && (args[lead] == "new" || args[lead] == "dev" || args[lead] == "verify") {
		rest := args[lead + 1:]
		if lead > 0 {
			forwarded := make([dynamic]string, 0, len(rest) + 1)
			append(&forwarded, "--json")
			append(&forwarded, ..rest)
			rest = forwarded[:]
		}
		switch args[lead] {
		case "new":    return devloop.cmd_new(rest)
		case "verify": return verify.cmd_verify(rest)
		}
		return devloop.cmd_dev(rest)
	}
	switch args[0] {
	case "help", "-h", "--help":
		usage()
		return EXIT_OK
	}

	install_signals()
	o := Options{timeout_s = 10}
	// Errors while parsing must already honour --json, wherever it is.
	for a in args {
		if a == "--json" {
			o.json = true
		}
	}
	if err, bad := parse_options(&o, args); bad {
		return emit_error(&o, nil, err)
	}
	if len(o.token_file) == 0 {
		if v, found := os.lookup_env_alloc("DAGDA_TOKEN_FILE", context.allocator); found && len(v) > 0 {
			o.token_file = v
		}
	}
	switch o.command {
	case "version":
		return emit_ok(&o, nil, fmt.tprintf(`{{"version":"%s"}}`, DAGDA_VERSION), fmt.tprintf("dagda %s", DAGDA_VERSION))
	case "list":
		return cmd_list(&o)
	case "doctor":
		return cmd_doctor(&o)
	case "inspect", "capture", "invoke", "edit", "input", "wait", "clock", "logs", "perf", "prefer":
		return cmd_with_app(&o)
	}
	return emit_error(&o, nil, bad_args(fmt.tprintf("unknown command %q (dagda --help lists them)", o.command)))
}

bad_args :: proc(message: string) -> Cli_Error {
	return {code = "Bad_Arguments", phase = "arguments", message = message, hint = "dagda --help lists commands and options"}
}

// parse_options reads the command word and every option. Options may come in
// any order after the command; --name=value is accepted as well as
// --name value.
parse_options :: proc(o: ^Options, args: []string) -> (err: Cli_Error, bad: bool) {
	o.positional = make([dynamic]string)
	i := 0
	next :: proc(args: []string, i: ^int, name: string, inline: string, has_inline: bool) -> (string, bool) {
		if has_inline {
			return inline, true
		}
		if i^ + 1 >= len(args) {
			return "", false
		}
		i^ += 1
		return args[i^], true
	}
	for ; i < len(args); i += 1 {
		arg := args[i]
		if !strings.has_prefix(arg, "--") || arg == "--" {
			if len(o.command) == 0 {
				o.command = arg
			} else {
				append(&o.positional, arg)
			}
			continue
		}
		name, inline := arg, ""
		has_inline := false
		if eq := strings.index_byte(arg, '='); eq >= 0 {
			name, inline, has_inline = arg[:eq], arg[eq + 1:], true
		}
		missing := fmt.tprintf("%s needs a value", name)
		switch name {
		case "--json":
			o.json = true
		case "--allow-stale":
			o.allow_stale = true
		case "--latest":
			o.latest = true
		case "--tree":
			o.tree = true
		case "--none":
			o.none = true
		case "--preview":
			o.preview = true
		case "--reset":
			o.pref_reset = true
		case "--flipped":
			o.flipped = true
		case "--socket", "--app", "--window", "--token-file", "--role", "--text", "--out", "--action", "--edit", "--set-text", "--text-is", "--level", "--appearance", "--scheme", "--locale", "--modifiers":
			v, ok := next(args, &i, name, inline, has_inline)
			if !ok {
				return bad_args(missing), true
			}
			switch name {
			case "--socket":     o.socket = v
			case "--app":        o.app = v
			case "--window":     o.window = v
			case "--token-file": o.token_file = v
			case "--role":       o.sel_role = v
			case "--text":       o.sel_text, o.has_text = v, true
			case "--out":        o.out = v
			case "--action":     o.action = v
			case "--edit":       o.edit = v
			case "--set-text":   o.set_text, o.has_set_text = v, true
			case "--text-is":    o.text_is, o.has_text_is = v, true
			case "--level":      o.level = v
			case "--appearance", "--scheme": o.pref_appearance = v
			case "--locale":     o.pref_locale, o.has_pref_locale = v, true
			case "--modifiers":  o.modifiers, o.has_modifiers = v, true
			}
		case "--cursor", "--limit":
			v, ok := next(args, &i, name, inline, has_inline)
			if !ok {
				return bad_args(missing), true
			}
			uv, ok_u := strconv.parse_u64(v)
			if !ok_u {
				return bad_args(fmt.tprintf("%s needs a non-negative integer", name)), true
			}
			if name == "--cursor" {
				o.cursor, o.has_cursor = uv, true
			} else {
				o.limit, o.has_limit = uv, true
			}
		case "--text-scale", "--text-size":
			v, ok := next(args, &i, name, inline, has_inline)
			if !ok {
				return bad_args(missing), true
			}
			fv, ok_f := strconv.parse_f64(v)
			if !ok_f || fv != fv || fv <= 0 {
				return bad_args(fmt.tprintf("%s needs a positive number", name)), true
			}
			o.pref_text_scale, o.has_pref_scale = fv, true
		case "--reduced-motion", "--high-contrast":
			v, ok := next(args, &i, name, inline, has_inline)
			if !ok {
				return bad_args(missing), true
			}
			lv := strings.to_lower(v, context.temp_allocator)
			bv := false
			if lv == "on" || lv == "true" || lv == "1" {
				bv = true
			} else if lv == "off" || lv == "false" || lv == "0" {
				bv = false
			} else {
				return bad_args(fmt.tprintf("%s needs on/off or true/false", name)), true
			}
			if name == "--reduced-motion" {
				o.pref_reduced, o.has_pref_reduced = bv, true
			} else {
				o.pref_contrast, o.has_pref_contrast = bv, true
			}
		case "--id":
			v, ok := next(args, &i, name, inline, has_inline)
			if !ok {
				return bad_args(missing), true
			}
			n, nok := strconv.parse_u64(v, 10)
			if !nok {
				return bad_args(fmt.tprintf("--id needs an object ID (0 to %d), not %q", max(u64), v)), true
			}
			o.sel_id, o.has_id = n, true
		case "--pid", "--revision":
			v, ok := next(args, &i, name, inline, has_inline)
			if !ok {
				return bad_args(missing), true
			}
			n, nok := strconv.parse_i64(v)
			if !nok || n < 0 {
				return bad_args(fmt.tprintf("%s needs a whole number, not %q", name, v)), true
			}
			switch name {
			case "--pid":      o.pid, o.has_pid = int(n), true
			case "--revision": o.revision, o.has_revision = n, true
			}
		case "--wait", "--timeout", "--x", "--y", "--dx", "--dy":
			v, ok := next(args, &i, name, inline, has_inline)
			if !ok {
				return bad_args(missing), true
			}
			f, fok := strconv.parse_f64(v)
			if !fok || f != f || ((name == "--wait" || name == "--timeout") && f < 0) {
				return bad_args(fmt.tprintf("%s needs a number, not %q", name, v)), true
			}
			switch name {
			case "--wait":    o.wait_s = f
			case "--timeout": o.timeout_s = f
			case "--x":       o.x, o.has_x = f, true
			case "--y":       o.y, o.has_y = f, true
			case "--dx":      o.dx, o.has_dx = f, true
			case "--dy":      o.dy, o.has_dy = f, true
			}
		case "--rect":
			for k in 0 ..< 4 {
				if i + 1 >= len(args) {
					return bad_args("--rect needs X Y WIDTH HEIGHT"), true
				}
				i += 1
				f, fok := strconv.parse_f64(args[i])
				if !fok {
					return bad_args(fmt.tprintf("--rect needs numbers, not %q", args[i])), true
				}
				o.rect[k] = f
			}
			o.has_rect = true
		case:
			return bad_args(fmt.tprintf("unknown option %s", name)), true
		}
	}
	if len(o.command) == 0 {
		return bad_args("no command"), true
	}
	if o.timeout_s <= 0 {
		return bad_args("--timeout must be more than 0"), true
	}
	targets := 0
	if len(o.socket) > 0 { targets += 1 }
	if o.has_pid || len(o.app) > 0 || len(o.window) > 0 { targets += 1 }
	if targets > 1 {
		return bad_args("--socket cannot be combined with --pid, --app or --window"), true
	}
	return {}, false
}

// Output. With --json, exactly one JSON object goes to stdout. Without, a
// human summary goes to stdout and errors to stderr.

write_target :: proc(b: ^strings.Builder, t: ^Target) {
	if t == nil {
		strings.write_string(b, "null")
		return
	}
	fmt.sbprintf(b, `{{"pid":%d,"app":`, t.pid)
	driver.write_json_string(b, t.app)
	strings.write_string(b, `,"title":`)
	driver.write_json_string(b, t.title)
	strings.write_string(b, `,"socket":`)
	driver.write_json_string(b, t.socket)
	fmt.sbprintf(b, `,"auth":%v`, t.auth)
	write_build(b, t)
	strings.write_byte(b, '}')
}

emit_ok :: proc(o: ^Options, t: ^Target, result: string, human: string) -> int {
	if o.json {
		b: strings.Builder
		strings.builder_init(&b)
		strings.write_string(&b, `{"ok":true,"command":`)
		driver.write_json_string(&b, o.command)
		strings.write_string(&b, `,"app":`)
		write_target(&b, t)
		strings.write_string(&b, `,"result":`)
		strings.write_string(&b, result)
		write_stale(&b, t)
		strings.write_string(&b, "}\n")
		write_stdout(strings.to_string(b))
	} else if len(human) > 0 {
		write_stdout(human)
		if !strings.has_suffix(human, "\n") {
			write_stdout("\n")
		}
	}
	return EXIT_OK
}

exit_code_for :: proc(code: string) -> int {
	switch code {
	case "Bad_Arguments": return EXIT_BAD_ARGS
	case "Cancelled":     return EXIT_CANCELLED
	}
	return EXIT_FAILED
}

emit_error :: proc(o: ^Options, t: ^Target, e: Cli_Error, result := "") -> int {
	if o.json {
		b: strings.Builder
		strings.builder_init(&b)
		strings.write_string(&b, `{"ok":false,"command":`)
		driver.write_json_string(&b, o.command)
		strings.write_string(&b, `,"app":`)
		write_target(&b, t)
		strings.write_string(&b, `,"error":{"code":`)
		driver.write_json_string(&b, e.code)
		strings.write_string(&b, `,"phase":`)
		driver.write_json_string(&b, e.phase)
		strings.write_string(&b, `,"message":`)
		driver.write_json_string(&b, e.message)
		fmt.sbprintf(&b, `,"may_have_applied":%v`, e.may_have_applied)
		if len(e.app_error) > 0 {
			strings.write_string(&b, `,"app_error":`)
			driver.write_json_string(&b, e.app_error)
		}
		if len(e.hint) > 0 {
			strings.write_string(&b, `,"hint":`)
			driver.write_json_string(&b, e.hint)
		}
		if len(e.candidates) > 0 {
			strings.write_string(&b, `,"candidates":`)
			strings.write_string(&b, e.candidates)
		}
		write_stale_error(&b, t, e)
		strings.write_byte(&b, '}')
		if len(result) > 0 {
			strings.write_string(&b, `,"result":`)
			strings.write_string(&b, result)
		}
		strings.write_string(&b, "}\n")
		write_stdout(strings.to_string(b))
	} else {
		prefix := len(o.command) > 0 ? fmt.tprintf("dagda %s", o.command) : "dagda"
		fmt.eprintf("%s: %s (%s): %s\n", prefix, e.code, e.phase, e.message)
		if e.may_have_applied {
			fmt.eprintln("  the request was sent and may have taken effect: inspect before retrying")
		}
		if len(e.candidates) > 0 {
			fmt.eprintf("  candidates: %s\n", e.candidates)
		}
		if len(e.rebuild) > 0 {
			fmt.eprintf("  rebuild with:\n%s\n", e.rebuild)
		}
		if len(e.hint) > 0 {
			fmt.eprintf("  hint: %s\n", e.hint)
		}
	}
	return exit_code_for(e.code)
}

write_stdout :: proc(s: string) {
	_, _ = os.write_string(os.stdout, s)
}
