package verify

// `dagda verify [DIR]` (#165, docs/verify.md): one command that checks an app
// the way a reviewer would, instead of stopping at the first green test.
//
//   1. builds the app with Dagda's pinned compiler, and stops on a build error;
//   2. runs the app's first frame and every authored test script (.dtest and
//      tests/scripts/*.json) in light and dark appearance, at several window
//      widths and at normal and the largest supported text scale;
//   3. for the frame each run ends on (the host's --final-frame), checks that
//      every interactive element has a platform accessibility role and name,
//      and that no text is clipped or overflows the box it is painted in;
//   4. writes report.json and summary.txt, with the captures they link to.
//
// An app that registers skins (#314, controls.register_skin) lists them in
// its audit.json; each configuration then runs once per skin, with
// DAGDA_SKIN naming it, and each skin's role contrast is checked.
//
// Exit 0 when everything passed, 1 when anything failed, 2 for bad arguments.

import "core:encoding/json"
import "core:fmt"
import "core:image"
import "core:image/png"
import vmem "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"
import "dagda:dagda"
import "dagda:dagda/driver"
import "dagda:tools/devloop"

VERIFY_USAGE :: `usage: dagda verify [DIR] [options]

DIR is the app's package directory, or a project with dagda.json (default .).

  --out DIR              parent of the report directory (default build/verify/NAME);
                         each verify writes a new DIR/run-<time>-<pid>, never
                         touching anything already there
  --define NAME=VALUE    passed to the compiler as -define:NAME=VALUE (repeatable)
  --script FILE          run only these test scripts (repeatable; default: every
                         .dtest under DIR/tests and DIR/tests/scripts/*.json)
  --widths LIST          window widths, comma-separated; "app" is the app's own
                         width (default 360,app,1280)
  --schemes LIST         light,dark (default both)
  --text-scales LIST     text scales (default 1,4: normal and the largest supported)
  --skins LIST           skins to run, comma-separated (default: every skin the
                         app registers; apps without skins run once)
  --no-source-locations  build without -define:DAGDA_SOURCE_LOCATIONS=true
                         (verify's private build records where annotated
                         elements are declared, #168, unless this is given or
                         --define DAGDA_SOURCE_LOCATIONS=... says otherwise)
  --allow-clipped ROLE   text in elements with this role may be clipped on purpose
                         (repeatable; reported as allowed, not as a failure)
  --timeout SECONDS      per run (default 60)
  --dagda PATH           the Dagda checkout (default DAGDA_ROOT, dagda.json, or
                         the checkout this dagda was built in)
  --json                 print one JSON result on stdout
`

// Overflow smaller than this (logical points) is rounding, not clipping.
OVERFLOW_TOLERANCE :: 0.5

Options :: struct {
	dir:           string,
	out:           string,
	dagda:         string,
	defines:       [dynamic]string,
	scripts:       [dynamic]string,
	widths:        string,
	schemes:       string,
	text_scales:   string,
	skins:         string, // "" is every registered skin
	allow_clipped: [dynamic]string,
	timeout:       time.Duration,
	json:          bool,
	no_sources:    bool, // --no-source-locations
}

// SOURCE_DEFINE is #168's opt-in: annotated elements report where they were
// declared. verify turns it on in its own build (never in the app's).
SOURCE_DEFINE :: "DAGDA_SOURCE_LOCATIONS"

Test :: struct {
	name: string, // shown in the report: the script relative to DIR, or "launch"
	path: string, // absolute script path; "" for the launch frame
}

Config :: struct {
	scheme:     string,
	width:      int,
	height:     int,
	text_scale: f32,
	skin:       string, // "" when the app registers no skins (#314)
}

Run :: struct {
	test:            int,
	config:          Config,
	dir:             string, // relative to the report
	exit_code:       int,
	timed_out:       bool,
	ok:              bool,
	message:         string, // the app's own failure lines, when it failed
	has_final:       bool,
	failure_capture: string,
	text_px_sum:     f64, // sum of measured font sizes, to see whether text scale changed anything
}

Check :: enum {
	Test_Failed,
	Run_Error,
	Accessibility_Name,
	Accessibility_Role,
	Text_Overflow,
	Text_Clipped,
	Text_Unverified,
	Text_Contrast,
	Skin_Contrast,
}

CHECK_NAMES := [Check]string {
	.Test_Failed        = "test_failed",
	.Run_Error          = "run_error",
	.Accessibility_Name = "accessibility_name",
	.Accessibility_Role = "accessibility_role",
	.Text_Overflow      = "text_overflow",
	.Text_Clipped       = "text_clipped",
	.Text_Unverified    = "text_unverified",
	.Text_Contrast      = "text_contrast",
	.Skin_Contrast      = "skin_contrast",
}

Seen :: struct {
	run:      int,
	overflow: [4]f64, // left, right, top, bottom
	clipped_by: string,
	contrast: f64, // text_contrast: the worst ratio found in this run
	required: f64, // text_contrast: the ratio WCAG AA asks for there
	range:    [2]int, // text_contrast: the committed bytes of that piece
	text, base: string, // skin_contrast: the two colours measured
}

Finding :: struct {
	check:   Check,
	test:    int,
	key:     string, // element identity: "id:role", or "menu:i:j"
	id:      u64,
	has_id:  bool,
	role:    string,
	kind:    string,
	text:    string,
	a11y_role: string,
	source:  string, // raw JSON from the tree (#168), or ""
	declared_at: string, // "file:line:column" from source, or ""
	message: string,
	seen:    [dynamic]Seen,
	skin:    [3]string, // skin_contrast: skin name, role, text token
}

Exempt :: struct {
	key:    string,
	role:   string,
	intent: string, // scrolls, elides, unmeasured, allowed
	reason: string,
	runs:   int,
	clipped_runs: int, // runs where the text did not fit (it would have failed without the exemption)
}

State :: struct {
	opts:     Options,
	pkg_dir:  string,
	root:     string, // the project root (holds dagda.json), or pkg_dir
	name:     string,
	out:      string,
	exe:      string,
	tests:    [dynamic]Test,
	configs:  [dynamic]Config,
	runs:     [dynamic]Run,
	findings: [dynamic]Finding,
	exempt:   [dynamic]Exempt,
	notes:    [dynamic]string,
	build_cmd:    []string,
	build_output: string,
	build_seconds: f64,
	write_errors: [dynamic]string, // required files that could not be written
}

cmd_verify :: proc(argv: []string) -> int {
	arena: vmem.Arena
	if vmem.arena_init_growing(&arena) != nil {
		fmt.eprintln("dagda verify: out of memory")
		return 1
	}
	defer vmem.arena_destroy(&arena)
	context.allocator = vmem.arena_allocator(&arena)

	args, as_json := devloop.strip_json(argv)
	r := devloop.Cli_Result{json = as_json, command = "verify"}
	s: State
	s.opts.json = as_json
	if msg, ok := parse_args(&s.opts, args); !ok {
		if len(msg) > 0 {
			return devloop.emit_error(r, {code = "Bad_Arguments", phase = "arguments", message = msg, hint = "dagda verify --help"})
		}
		fmt.print(VERIFY_USAGE)
		return 0
	}
	if code, ok := setup(&s, r); !ok {
		return code
	}
	if !build_app(&s) {
		write_report(&s, false)
		return finish(&s, r, false, "Build_Failed", "the app did not build")
	}
	if !discover_tests(&s) {
		return devloop.emit_error(r, {code = "Io_Error", phase = "verify", message = "cannot read the app's tests directory"})
	}
	if msg := plan_configs(&s); len(msg) > 0 {
		write_report(&s, true)
		return finish(&s, r, false, "Run_Failed", msg)
	}
	for ti in 0 ..< len(s.tests) {
		for c in s.configs {
			run_one(&s, ti, c)
		}
	}
	add_text_scale_note(&s)
	write_report(&s, true)
	return finish(&s, r, true, "", "")
}

// --- arguments -----------------------------------------------------------

parse_args :: proc(o: ^Options, args: []string) -> (msg: string, ok: bool) {
	o.timeout = 60 * time.Second
	o.widths = "360,app,1280"
	o.schemes = "light,dark"
	o.text_scales = fmt.aprintf("1,%v", dagda.APPEARANCE_MAX_TEXT_SCALE)
	value :: proc(args: []string, i: ^int, flag: string) -> (string, bool) {
		if i^ + 1 >= len(args) || len(args[i^ + 1]) == 0 {
			return "", false
		}
		i^ += 1
		return args[i^], true
	}
	for i := 0; i < len(args); i += 1 {
		a := args[i]
		v: string
		has: bool
		switch a {
		case "-h", "--help", "help":
			return "", false
		case "--no-source-locations":
			o.no_sources = true
			continue
		case "--out", "--dagda", "--define", "--script", "--widths", "--schemes", "--text-scales", "--skins", "--allow-clipped", "--timeout":
			v, has = value(args, &i, a)
			if !has {
				return fmt.aprintf("%s needs a value", a), false
			}
		case:
			if strings.has_prefix(a, "-") {
				return fmt.aprintf("unknown option %s", a), false
			}
			if len(o.dir) > 0 {
				return fmt.aprintf("one DIR only (got %s and %s)", o.dir, a), false
			}
			o.dir = a
			continue
		}
		switch a {
		case "--out":           o.out = v
		case "--dagda":         o.dagda = v
		case "--script":        append(&o.scripts, v)
		case "--widths":        o.widths = v
		case "--schemes":       o.schemes = v
		case "--text-scales":   o.text_scales = v
		case "--skins":         o.skins = v
		case "--allow-clipped": append(&o.allow_clipped, v)
		case "--define":
			eq := strings.index_byte(v, '=')
			if eq <= 0 {
				return fmt.aprintf("--define %s: expected NAME=VALUE", v), false
			}
			append(&o.defines, v)
		case "--timeout":
			secs, ok_s := strconv.parse_f64(v)
			if !ok_s || !(secs > 0) || secs > 3600 {
				return fmt.aprintf("--timeout %s: expected seconds, more than 0 and at most 3600", v), false
			}
			o.timeout = time.Duration(secs * f64(time.Second))
		}
	}
	if len(o.dir) == 0 {
		o.dir = "."
	}
	return "", true
}

// --- setup and build -----------------------------------------------------

setup :: proc(s: ^State, r: devloop.Cli_Result) -> (code: int, ok: bool) {
	dir, err := os.get_absolute_path(s.opts.dir, context.allocator)
	if err != nil || !os.is_dir(dir) {
		return devloop.emit_error(r, {code = "No_Project", phase = "project", message = fmt.aprintf("%s is not a directory", s.opts.dir)}), false
	}
	manifest_dagda := ""
	s.pkg_dir = dir
	s.root = dir
	s.name = os.base(dir)
	if proj, perr := devloop.find_project(dir); len(perr) == 0 {
		s.pkg_dir = proj.pkg_dir
		s.name = proj.manifest.name
		manifest_dagda = proj.manifest.dagda
		dir = proj.dir
		s.root = proj.dir
	}
	root, rerr := devloop.find_dagda_root(s.opts.dagda, dir, manifest_dagda)
	if len(rerr) > 0 {
		return devloop.emit_error(r, {code = "No_Dagda", phase = "toolchain", message = rerr}), false
	}
	tc, terr := devloop.find_toolchain(root)
	if len(terr) > 0 {
		return devloop.emit_error(r, {code = "No_Compiler", phase = "toolchain", message = terr}), false
	}
	out := s.opts.out
	if len(out) == 0 {
		out, _ = os.join_path({"build", "verify", s.name}, context.allocator)
	}
	// verify never deletes or overwrites: it writes into a directory it has
	// just created itself, which cannot already hold the caller's data.
	if mk := os.make_directory_all(out); mk != nil && !os.is_dir(out) {
		return devloop.emit_error(r, {code = "Write_Failed", phase = "output", message = fmt.aprintf("cannot create %s: %v", out, mk)}), false
	}
	parent, perr := os.get_absolute_path(out, context.allocator)
	if perr != nil {
		return devloop.emit_error(r, {code = "Write_Failed", phase = "output", message = fmt.aprintf("cannot use %s: %v", out, perr)}), false
	}
	owned, oerr := make_owned_dir(parent)
	if len(oerr) > 0 {
		return devloop.emit_error(r, {code = "Write_Failed", phase = "output", message = oerr}), false
	}
	s.out = owned
	s.exe, _ = os.join_path({s.out, exe_name(s.name)}, context.allocator)
	cmd := devloop.build_command(tc, s.pkg_dir, s.exe, "")
	full := make([dynamic]string)
	append(&full, ..cmd)
	explicit_sources := false
	for d in s.opts.defines {
		append(&full, fmt.aprintf("-define:%s", d))
		explicit_sources ||= strings.has_prefix(d, SOURCE_DEFINE + "=")
	}
	if !explicit_sources && !s.opts.no_sources {
		append(&full, "-define:" + SOURCE_DEFINE + "=true")
	}
	s.build_cmd = full[:]
	return 0, true
}

// make_owned_dir creates parent/run-<UTC time>-<pid>[-n] with a single
// mkdir that fails when the path exists (as a directory, file or symlink), so
// the directory verify writes into is always one it created.
make_owned_dir :: proc(parent: string) -> (dir: string, err: string) {
	now := time.now()
	y, mon, d := time.date(now)
	hh, mm, ss := time.clock(now)
	base := fmt.aprintf("run-%04d%02d%02d-%02d%02d%02d-%d", y, int(mon), d, hh, mm, ss, os.get_pid())
	last: os.Error
	for n in 0 ..< 100 {
		name := n == 0 ? base : fmt.aprintf("%s-%d", base, n)
		p, _ := os.join_path({parent, name}, context.allocator)
		e := os.make_directory(p)
		if e == nil {
			return p, ""
		}
		last = e
	}
	return "", fmt.aprintf("cannot create a new report directory in %s: %v", parent, last)
}

// write_new writes a file that must not exist yet. A failure is recorded and
// makes the whole verify fail (Write_Failed): a report that is not on disk
// is not a report.
write_new :: proc(s: ^State, path: string, data: []u8) -> bool {
	f, err := os.open(path, {.Write, .Create, .Excl}, os.Permissions_Default_File)
	if err == nil {
		n, werr := os.write(f, data)
		cerr := os.close(f)
		if werr == nil && cerr == nil && n == len(data) {
			return true
		}
		err = werr != nil ? werr : cerr
	}
	append(&s.write_errors, fmt.aprintf("%s: %v", path, err))
	return false
}

exe_name :: proc(name: string) -> string {
	return ODIN_OS == .Windows ? fmt.aprintf("%s.exe", name) : name
}

build_app :: proc(s: ^State) -> bool {
	start := time.now()
	state, stdout, stderr, err := os.process_exec({command = s.build_cmd, working_dir = s.pkg_dir}, context.allocator)
	s.build_seconds = time.duration_seconds(time.since(start))
	s.build_output = strings.concatenate({string(stdout), string(stderr)})
	log, _ := os.join_path({s.out, "build.log"}, context.allocator)
	_ = write_new(s, log, transmute([]u8)s.build_output)
	if err != nil {
		s.build_output = fmt.aprintf("could not run the compiler %s: %v", s.build_cmd[0], err)
		return false
	}
	return state.exited && state.exit_code == 0
}

// --- tests and configurations ---------------------------------------------

discover_tests :: proc(s: ^State) -> bool {
	append(&s.tests, Test{name = "launch"})
	if len(s.opts.scripts) > 0 {
		for p in s.opts.scripts {
			abs, _ := os.get_absolute_path(p, context.allocator)
			append(&s.tests, Test{name = relative(s.root, abs), path = abs})
		}
		return true
	}
	// A project (dagda.json) keeps tests at its root, a package next to its
	// sources; look in both, once each.
	found := make([dynamic]string)
	searched := make([dynamic]string)
	for base in ([]string{s.root, s.pkg_dir}) {
		tests_dir, _ := os.join_path({base, "tests"}, context.allocator)
		if !os.is_dir(tests_dir) || slice.contains(searched[:], tests_dir) {
			continue
		}
		append(&searched, tests_dir)
		if !collect_scripts(tests_dir, &found, 0) {
			return false
		}
	}
	slice.sort(found[:])
	for p, i in found {
		if i > 0 && found[i - 1] == p {
			continue
		}
		append(&s.tests, Test{name = relative(s.root, p), path = p})
	}
	return true
}

// Every .dtest under tests/, and every .json directly in a directory named
// "scripts" (the JSON script convention, docs/scripts.md).
collect_scripts :: proc(dir: string, out: ^[dynamic]string, depth: int) -> bool {
	if depth > 16 {
		return false
	}
	entries, err := os.read_all_directory_by_path(dir, context.allocator)
	if err != nil {
		return false
	}
	for e in entries {
		if strings.has_prefix(e.name, ".") || e.name == "build" {
			continue
		}
		if e.type == .Directory {
			if !collect_scripts(e.fullpath, out, depth + 1) {
				return false
			}
		} else if strings.has_suffix(e.name, ".dtest") || (strings.has_suffix(e.name, ".json") && os.base(dir) == "scripts") {
			append(out, e.fullpath)
		}
	}
	return true
}

relative :: proc(base, path: string) -> string {
	if strings.has_prefix(path, base) && len(path) > len(base) && (path[len(base)] == '/' || path[len(base)] == '\\') {
		rel, _ := strings.replace_all(path[len(base) + 1:], "\\", "/")
		return rel
	}
	return path
}

// plan_configs reads the app's own window size from its launch frame (at
// the default size, dark), then lays out every combination to run.
plan_configs :: proc(s: ^State) -> string {
	probe_dir, _ := os.join_path({s.out, "runs", "probe"}, context.allocator)
	final, _ := os.join_path({probe_dir, "final"}, context.allocator)
	if mk := os.make_directory_all(probe_dir); mk != nil {
		return fmt.aprintf("cannot create %s: %v", probe_dir, mk)
	}
	code, timed_out := run_app(s, probe_dir, []string{s.exe, "--final-frame", final}, nil)
	audit, ok := read_json(final, "audit.json")
	if code != 0 || timed_out || !ok {
		log, _ := os.join_path({probe_dir, "run.log"}, context.allocator)
		return fmt.aprintf("the app's first frame could not be written (exit %d%s); see %s", code, timed_out ? ", timed out" : "", log)
	}
	window := obj(obj(audit)["window"])
	app_w := int(num(window["width"]))
	app_h := int(num(window["height"]))
	widths := make([dynamic]int)
	for part in strings.split(s.opts.widths, ",") {
		p := strings.trim_space(part)
		w := 0
		if p == "app" {
			w = app_w
		} else {
			v, ok_w := strconv.parse_int(p)
			if !ok_w || v < 100 || v > 8192 {
				return fmt.aprintf("--widths: %q is not a width from 100 to 8192, or app", p)
			}
			w = v
		}
		if !slice.contains(widths[:], w) {
			append(&widths, w)
		}
	}
	slice.sort(widths[:])
	schemes := make([dynamic]string)
	for part in strings.split(s.opts.schemes, ",") {
		p := strings.trim_space(part)
		if p != "light" && p != "dark" {
			return fmt.aprintf("--schemes: %q is not light or dark", p)
		}
		append(&schemes, p)
	}
	scales := make([dynamic]f32)
	for part in strings.split(s.opts.text_scales, ",") {
		p := strings.trim_space(part)
		v, ok_v := strconv.parse_f32(p)
		if !ok_v || v < dagda.APPEARANCE_MIN_TEXT_SCALE || v > dagda.APPEARANCE_MAX_TEXT_SCALE {
			return fmt.aprintf("--text-scales: %q is not from %v to %v", p, dagda.APPEARANCE_MIN_TEXT_SCALE, dagda.APPEARANCE_MAX_TEXT_SCALE)
		}
		append(&scales, v)
	}
	// Skins (#314): every one the app registers, or those --skins names.
	skins := make([dynamic]string)
	registered := arr(obj(obj(audit)["skin"])["registered"])
	if len(s.opts.skins) > 0 {
		for part in strings.split(s.opts.skins, ",") {
			p := strings.trim_space(part)
			found := false
			for r in registered {
				found ||= str(r) == p
			}
			if !found {
				return fmt.aprintf("--skins: the app registers no skin %q", p)
			}
			append(&skins, p)
		}
	} else {
		for r in registered {
			append(&skins, str(r))
		}
	}
	if len(skins) == 0 {
		append(&skins, "")
	}
	for skin in skins {
		for scale in scales {
			for scheme in schemes {
				for w in widths {
					append(&s.configs, Config{scheme = scheme, width = w, height = app_h, text_scale = scale, skin = skin})
				}
			}
		}
	}
	return ""
}

// --- running the app -------------------------------------------------------

// run_app starts the app in dir with a deterministic headless environment
// (dummy video, software renderer) plus extra, and waits at most the
// timeout, killing it after that. Its output goes to dir/run.log.
run_app :: proc(s: ^State, dir: string, cmd: []string, extra: []string) -> (code: int, timed_out: bool) {
	env_base, _ := os.environ(context.allocator)
	env := make([dynamic]string)
	drop := []string{"SDL_VIDEODRIVER=", "SDL_VIDEO_DRIVER=", "SDL_RENDER_DRIVER=", "DAGDA_APPEARANCE_", "DAGDA_REDUCED_MOTION=", "DAGDA_FONT_SYSTEM=", "DAGDA_UI_FONT=", "DAGDA_DEV_STATE=", "DAGDA_DEV_STOP=", "DAGDA_SKIN="}
	outer: for e in env_base {
		for d in drop {
			if strings.has_prefix(e, d) {
				continue outer
			}
		}
		append(&env, e)
	}
	append(&env, "SDL_VIDEODRIVER=dummy", "SDL_RENDER_DRIVER=software")
	append(&env, ..extra)
	log_path, _ := os.join_path({dir, "run.log"}, context.allocator)
	log, lerr := os.open(log_path, {.Write, .Create, .Excl}, os.Permissions_Default_File)
	if lerr != nil {
		append(&s.write_errors, fmt.aprintf("%s: %v", log_path, lerr))
		return -1, false
	}
	defer os.close(log)
	p, err := os.process_start({command = cmd, env = env[:], working_dir = dir, stdout = log, stderr = log})
	if err != nil {
		fmt.fprintf(log, "dagda verify: could not start %s: %v\n", cmd[0], err)
		return -1, false
	}
	state, werr := os.process_wait(p, s.opts.timeout)
	if werr == nil && state.exited {
		return state.exit_code, false
	}
	_ = os.process_kill(p)
	_, _ = os.process_wait(p)
	fmt.fprintf(log, "dagda verify: killed after %v\n", s.opts.timeout)
	return -1, true
}

config_slug :: proc(c: Config) -> string {
	if len(c.skin) > 0 {
		return fmt.aprintf("%s-%s-w%d-t%v", test_slug(c.skin), c.scheme, c.width, c.text_scale)
	}
	return fmt.aprintf("%s-w%d-t%v", c.scheme, c.width, c.text_scale)
}

test_slug :: proc(name: string) -> string {
	b := strings.builder_make()
	for ch in name {
		ok := (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '-' || ch == '_' || ch == '.'
		strings.write_rune(&b, ok ? ch : '_')
	}
	return strings.to_string(b)
}

run_one :: proc(s: ^State, ti: int, c: Config) {
	t := s.tests[ti]
	// The test's index makes the directory unique even when two names map to
	// the same slug ("send now.dtest" and "send_now.dtest").
	rel, _ := os.join_path({"runs", fmt.aprintf("%02d-%s", ti, test_slug(t.name)), config_slug(c)}, context.allocator)
	dir, _ := os.join_path({s.out, rel}, context.allocator)
	if mk := os.make_directory_all(dir); mk != nil {
		append(&s.write_errors, fmt.aprintf("%s: %v", dir, mk))
	}
	final, _ := os.join_path({dir, "final"}, context.allocator)
	cmd := make([dynamic]string)
	append(&cmd, s.exe, "--size", fmt.aprintf("%dx%d", c.width, c.height), "--final-frame", final)
	if len(t.path) > 0 {
		append(&cmd, "--script", t.path)
	}
	extra := make([dynamic]string)
	append(&extra, fmt.aprintf("DAGDA_APPEARANCE_SCHEME=%s", c.scheme), fmt.aprintf("DAGDA_APPEARANCE_TEXT_SCALE=%v", c.text_scale))
	if len(c.skin) > 0 {
		append(&extra, fmt.aprintf("DAGDA_SKIN=%s", c.skin))
	}
	slashed, _ := strings.replace_all(rel, "\\", "/")
	run := Run{test = ti, config = c, dir = slashed}
	run.exit_code, run.timed_out = run_app(s, dir, cmd[:], extra[:])
	audit, has_audit := read_json(final, "audit.json")
	tree, has_tree := read_json(final, "tree.json")
	frame_png, _ := os.join_path({final, "frame.png"}, context.allocator)
	bad_capture := ""
	if has_audit && has_tree {
		bad_capture = capture_check(frame_png, tree)
	}
	run.has_final = has_audit && has_tree && len(bad_capture) == 0
	// A run passes only when the app exited 0 AND left a complete final
	// frame AND (for a script) reports every step run and passed: an app that
	// exits 0 in the middle of its script is not a pass.
	incomplete := ""
	if run.exit_code == 0 && !run.timed_out {
		if len(bad_capture) > 0 {
			incomplete = bad_capture
		} else if !run.has_final {
			incomplete = "exited 0 without writing its final frame (frame.png, tree.json, audit.json): it quit before the run ended"
		} else if active := str(obj(obj(audit)["skin"])["active"]); len(c.skin) > 0 && active != c.skin {
			incomplete = fmt.aprintf("DAGDA_SKIN=%s was not applied: the frame was painted in skin %q", c.skin, active)
		} else if len(t.path) > 0 {
			sc, has_sc := obj(audit)["script"].(json.Object)
			if !has_sc || !boolean(sc["passed"]) || int(num(sc["completed"])) != int(num(sc["steps"])) || num(sc["steps"]) <= 0 {
				incomplete = fmt.aprintf("the script did not complete: %v of %v steps", num(sc["completed"]), num(sc["steps"]))
			}
		}
	}
	run.ok = run.exit_code == 0 && !run.timed_out && len(incomplete) == 0
	if !run.ok {
		if len(incomplete) > 0 {
			run.message = incomplete
		}
		if len(run.message) == 0 {
			run.message = failure_lines(dir)
		}
		failure_png := fmt.aprintf("%s.failure.png", os.stem(t.path))
		if p, _ := os.join_path({dir, failure_png}, context.allocator); len(t.path) > 0 && os.exists(p) {
			run.failure_capture = fmt.aprintf("%s/%s", run.dir, failure_png)
		}
	}
	idx := len(s.runs)
	append(&s.runs, run)
	if !run.ok {
		check := run.timed_out || run.exit_code < 0 || run.exit_code > 1 || len(t.path) == 0 || len(incomplete) > 0 ? Check.Run_Error : Check.Test_Failed
		f := finding(s, check, ti, "run", nil, nil)
		if len(f.message) == 0 {
			switch {
			case run.timed_out:      f.message = fmt.aprintf("did not finish within %v", s.opts.timeout)
			case run.exit_code == 2: f.message = "the script was refused (it does not load or compile)"
			case len(run.message) > 0: f.message = run.message
			case:                    f.message = fmt.aprintf("exited %d", run.exit_code)
			}
		}
		append(&f.seen, Seen{run = idx})
	}
	if run.has_final {
		check_audit(s, idx, audit, tree)
		check_skin(s, idx, audit)
	}
}

// check_skin (#314): the text colours of the skin this run painted in,
// on each surface role, must meet WCAG AA. The host measures them with
// surface_text_contrast (#313): the worst pixel of the role's surface (its
// flat colour when it has none) under a typical text box.
check_skin :: proc(s: ^State, ri: int, audit: json.Value) {
	run := s.runs[ri]
	if len(run.config.skin) == 0 {
		return
	}
	for v in arr(obj(obj(audit)["skin"])["contrast"]) {
		c := obj(v)
		if num(c["contrast"]) >= num(c["required"]) {
			continue
		}
		role, token := str(c["role"]), str(c["text_token"])
		key := fmt.aprintf("skin:%s:%s:%s", run.config.skin, role, token)
		f := finding(s, .Skin_Contrast, run.test, key, nil, nil)
		if len(f.message) == 0 {
			f.skin = {run.config.skin, role, token}
			f.role = role
			f.message = fmt.aprintf("skin %q: %s on the %s role is below WCAG AA contrast on the role's surface", run.config.skin, token, role)
		}
		append(&f.seen, Seen{run = ri, contrast = num(c["contrast"]), required = num(c["required"]), text = str(c["text"]), base = str(c["base"])})
	}
}

// failure_lines returns what the app printed about its failure: the lines
// starting with "test " or "script " and their indented details.
failure_lines :: proc(dir: string) -> string {
	log_path, _ := os.join_path({dir, "run.log"}, context.allocator)
	data, err := os.read_entire_file(log_path, context.allocator)
	if err != nil {
		return ""
	}
	b := strings.builder_make()
	taking := false
	for line in strings.split_lines(string(data)) {
		if strings.has_prefix(line, "test ") || strings.has_prefix(line, "script ") {
			taking = !strings.has_suffix(line, "passed")
		} else if !strings.has_prefix(line, "  ") {
			taking = false
		}
		if taking {
			if strings.builder_len(b) > 0 {
				strings.write_byte(&b, '\n')
			}
			strings.write_string(&b, line)
		}
	}
	return strings.to_string(b)
}

// capture_check decodes the whole PNG (every chunk, the image data and the
// end marker) and requires the size the tree says the window's pixels are.
// A file that only starts like a PNG is not a capture.
capture_check :: proc(path: string, tree: json.Value) -> string {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		return fmt.aprintf("cannot read %s: %v", path, err)
	}
	img, derr := png.load_from_bytes(data, {.do_not_expand_grayscale, .do_not_expand_indexed})
	if derr != nil {
		return fmt.aprintf("frame.png (%d bytes) does not decode as a PNG: %v", len(data), derr)
	}
	defer image.destroy(img)
	pixels := obj(obj(tree)["pixels"])
	want_w, want_h := int(num(pixels["width"])), int(num(pixels["height"]))
	if want_w <= 0 || want_h <= 0 || img.width != want_w || img.height != want_h {
		return fmt.aprintf("frame.png is %dx%d, but the tree says the window is %dx%d pixels", img.width, img.height, want_w, want_h)
	}
	return ""
}

read_json :: proc(dir, name: string) -> (json.Value, bool) {
	p, _ := os.join_path({dir, name}, context.allocator)
	data, err := os.read_entire_file(p, context.allocator)
	if err != nil {
		return nil, false
	}
	v, perr := json.parse(data, parse_integers = true)
	_, is_obj := v.(json.Object)
	return v, perr == nil && is_obj
}

obj :: proc(v: json.Value) -> json.Object {
	o, _ := v.(json.Object)
	return o
}

arr :: proc(v: json.Value) -> json.Array {
	a, _ := v.(json.Array)
	return a
}

str :: proc(v: json.Value) -> string {
	s, _ := v.(json.String)
	return string(s)
}

num :: proc(v: json.Value) -> f64 {
	#partial switch x in v {
	case json.Integer: return f64(x)
	case json.Float:   return f64(x)
	}
	return 0
}

// id_of reads an object ID exactly over the whole u64 range: the parser
// keeps integers as i64, wrapping values above 2^63-1, which the cast undoes.
id_of :: proc(v: json.Value) -> (u64, bool) {
	i, ok := v.(json.Integer)
	return u64(i), ok
}

boolean :: proc(v: json.Value) -> bool {
	b, _ := v.(json.Boolean)
	return bool(b)
}

// --- checks ------------------------------------------------------------------

finding :: proc(s: ^State, check: Check, test: int, key: string, el: json.Object, tree_el: json.Object) -> ^Finding {
	for &f in s.findings {
		if f.check == check && f.test == test && f.key == key {
			return &f
		}
	}
	f := Finding{check = check, test = test, key = key}
	if el != nil {
		f.id, f.has_id = id_of(el["id"])
		f.role = str(el["role"])
		f.kind = str(el["kind"])
		f.text = str(el["text"])
		f.a11y_role = str(obj(el["a11y"])["role"])
	}
	// Source locations (#168), when the app's build reports them.
	if tree_el != nil {
		for k in ([]string{"source", "location", "declared_at"}) {
			if v, has := tree_el[k]; has && v != nil {
				b := strings.builder_make()
				write_json_value(&b, v)
				f.source = strings.to_string(b)
				if so, is_obj := v.(json.Object); is_obj && len(str(so["file"])) > 0 {
					f.declared_at = fmt.aprintf("%s:%d:%d", str(so["file"]), i64(num(so["line"])), i64(num(so["column"])))
				}
				break
			}
		}
	}
	append(&s.findings, f)
	return &s.findings[len(s.findings) - 1]
}

allowed_clipped :: proc(s: ^State, role: string) -> bool {
	return len(role) > 0 && slice.contains(s.opts.allow_clipped[:], role)
}

note_exempt :: proc(s: ^State, key, role, intent, reason: string, clipped: bool) {
	for &e in s.exempt {
		if e.key == key && e.intent == intent {
			e.runs += 1
			if clipped {
				e.clipped_runs += 1
			}
			return
		}
	}
	append(&s.exempt, Exempt{key = key, role = role, intent = intent, reason = reason, runs = 1, clipped_runs = clipped ? 1 : 0})
}

intent_reason :: proc(intent: string) -> string {
	switch intent {
	case "scrolls":    return "editable field or scroll viewport: text past its edges scrolls into view"
	case "elides":     return "the host shortens it with an ellipsis"
	}
	return intent
}

check_audit :: proc(s: ^State, ri: int, audit: json.Value, tree: json.Value) {
	run := s.runs[ri]
	tree_els := make(map[u64]json.Object)
	for v in arr(obj(tree)["elements"]) {
		if id, is_int := id_of(obj(v)["id"]); is_int {
			tree_els[id] = obj(v)
		}
	}
	for v in arr(obj(audit)["elements"]) {
		el := obj(v)
		id, _ := id_of(el["id"])
		role := str(el["role"])
		key := fmt.aprintf("%d:%s", id, role)
		a := obj(el["a11y"])
		if boolean(a["interactive"]) {
			if len(strings.trim_space(str(a["name"]))) == 0 {
				f := finding(s, .Accessibility_Name, run.test, key, el, tree_els[id])
				f.message = fmt.aprintf("interactive %s has no accessible name: a screen reader announces it without saying what it is", str(a["role"]))
				append(&f.seen, Seen{run = ri})
			}
			if r := str(a["role"]); r == "label" || r == "auto" || r == "" {
				f := finding(s, .Accessibility_Role, run.test, key, el, tree_els[id])
				f.message = fmt.aprintf("interactive element is exposed with the non-interactive role %q", r)
				append(&f.seen, Seen{run = ri})
			}
		}
		// Highlighted text (#291): the text colour on its highlight, as the
		// host painted them, must meet WCAG AA. The worst piece is reported.
		worst := -1
		hls := arr(el["highlights"])
		for hv, k in hls {
			hl := obj(hv)
			if num(hl["contrast"]) < num(hl["required"]) && (worst < 0 || num(hl["contrast"]) < num(obj(hls[worst])["contrast"])) {
				worst = k
			}
		}
		if worst >= 0 {
			hl := obj(hls[worst])
			f := finding(s, .Text_Contrast, run.test, key, el, tree_els[id])
			if len(f.message) == 0 {
				f.message = "highlighted text is hard to read: its colour on the highlight background is below WCAG AA contrast"
			}
			append(&f.seen, Seen{run = ri, contrast = num(hl["contrast"]), required = num(hl["required"]), range = {int(num(hl["start"])), int(num(hl["end"]))}})
		}
		fit, has_fit := el["text_fit"].(json.Object)
		if !has_fit {
			continue
		}
		s.runs[ri].text_px_sum += num(fit["px"])
		ov := obj(fit["overflow"])
		over := [4]f64{num(ov["left"]), num(ov["right"]), num(ov["top"]), num(ov["bottom"])}
		clipped := false
		for d in over {
			clipped ||= d > OVERFLOW_TOLERANCE
		}
		intent := str(fit["intent"])
		if allowed_clipped(s, role) {
			note_exempt(s, key, role, "allowed", "--allow-clipped: the app clips it on purpose", clipped)
			continue
		}
		if intent == "unmeasured" {
			// Not measured is not checked: never an all-clear.
			f := finding(s, .Text_Unverified, run.test, key, el, tree_els[id])
			f.message = "the host cannot measure this text (it is rotated), so whether it fits is unknown; check the capture and pass --allow-clipped ROLE once it is right"
			append(&f.seen, Seen{run = ri})
			continue
		}
		if intent != "fit" {
			note_exempt(s, key, role, intent, intent_reason(intent), clipped)
			continue
		}
		if !clipped {
			continue
		}
		clipped_by := str(fit["clipped_by"])
		check := len(clipped_by) > 0 ? Check.Text_Clipped : Check.Text_Overflow
		f := finding(s, check, run.test, key, el, tree_els[id])
		if len(f.message) == 0 {
			if check == .Text_Clipped {
				f.message = fmt.aprintf("text is cut off where the %s clips the element", clipped_by)
			} else {
				f.message = "text does not fit its box: it is cut off or paints past the edge"
			}
		}
		append(&f.seen, Seen{run = ri, overflow = over, clipped_by = clipped_by})
	}
	for v in arr(obj(audit)["menus"]) {
		m := obj(v)
		a := obj(m["a11y"])
		if !boolean(a["interactive"]) && str(a["role"]) != "menu" {
			continue
		}
		if len(strings.trim_space(str(a["name"]))) == 0 {
			key := fmt.aprintf("menu:%v:%v", num(m["menu"]), m["item"] == nil ? -1 : num(m["item"]))
			f := finding(s, .Accessibility_Name, run.test, key, m, nil)
			f.message = fmt.aprintf("%s has no accessible name", str(a["role"]))
			append(&f.seen, Seen{run = ri})
		}
	}
	// Text on a chrome surface (#313): the host measured the text colour
	// against every surface pixel under it (surface_text_contrast).
	for v in arr(obj(audit)["chrome_text"]) {
		c := obj(v)
		if num(c["contrast"]) >= num(c["required"]) {
			continue
		}
		key := fmt.aprintf("chrome:%s:%s:%s", str(c["surface"]), str(c["role"]), str(c["text"]))
		f := finding(s, .Text_Contrast, run.test, key, c, nil)
		if len(f.message) == 0 {
			f.message = fmt.aprintf("text on the chrome %s surface is hard to read: its colour is below WCAG AA contrast on part of the surface", str(c["surface"]))
		}
		append(&f.seen, Seen{run = ri, contrast = num(c["contrast"]), required = num(c["required"])})
	}
}

// add_text_scale_note says when the largest text scale changed nothing: the
// host does not size the text it paints from the system text scale yet, so
// that pass then only checks text the app sizes itself.
add_text_scale_note :: proc(s: ^State) {
	if len(s.runs) == 0 {
		return
	}
	min_scale, max_scale := f32(1e9), f32(0)
	for c in s.configs {
		min_scale = min(min_scale, c.text_scale)
		max_scale = max(max_scale, c.text_scale)
	}
	if max_scale <= min_scale {
		return
	}
	same := true
	compared := 0
	for a in s.runs {
		if a.config.text_scale != min_scale || !a.has_final {
			continue
		}
		for b in s.runs {
			if b.test == a.test && b.has_final && b.config.text_scale == max_scale && b.config.scheme == a.config.scheme && b.config.width == a.config.width && b.config.skin == a.config.skin {
				compared += 1
				if b.text_px_sum != a.text_px_sum {
					same = false
				}
			}
		}
	}
	if compared > 0 && same {
		append(&s.notes, fmt.aprintf("text scale %v painted every measured text at the same size as %v: host-painted text does not follow the system text scale yet (apps read it from sdlhost.system_appearance()), so the large-text runs check only text the app sizes itself", max_scale, min_scale))
	}
}

// --- report ------------------------------------------------------------------

write_json_value :: proc(b: ^strings.Builder, v: json.Value) {
	data, err := json.marshal(v, allocator = context.allocator)
	if err != nil {
		strings.write_string(b, "null")
		return
	}
	strings.write_string(b, string(data))
}

// The report is JSON written only through strings.write_* and
// driver.write_json_string (never fmt's printf family, which reads `{` as
// the start of an argument index), so every name, path and message is
// escaped and the file always parses.

w :: strings.write_string

w_bool :: proc(b: ^strings.Builder, v: bool) {
	w(b, v ? "true" : "false")
}

w_str :: proc(b: ^strings.Builder, v: string) {
	driver.write_json_string(b, v)
}

w_str_or_null :: proc(b: ^strings.Builder, v: string) {
	if len(v) > 0 {
		driver.write_json_string(b, v)
	} else {
		w(b, "null")
	}
}

w_f32 :: proc(b: ^strings.Builder, v: f32) {
	driver.write_f32_exact(b, v)
}

write_config :: proc(b: ^strings.Builder, c: Config) {
	w(b, `{"scheme":`)
	w_str(b, c.scheme)
	w(b, `,"width":`)
	strings.write_int(b, c.width)
	w(b, `,"height":`)
	strings.write_int(b, c.height)
	w(b, `,"pixel_density":1,"text_scale":`)
	w_f32(b, c.text_scale)
	if len(c.skin) > 0 {
		w(b, `,"skin":`)
		w_str(b, c.skin)
	}
	w(b, "}")
}

failed_count :: proc(s: ^State) -> (failed_runs: int) {
	for r in s.runs {
		if !r.ok {
			failed_runs += 1
		}
	}
	return
}

verify_ok :: proc(s: ^State, built: bool) -> bool {
	return built && len(s.findings) == 0 && len(s.runs) > 0 && failed_count(s) == 0 && len(s.write_errors) == 0
}

run_capture :: proc(r: Run) -> string {
	switch {
	case len(r.failure_capture) > 0: return r.failure_capture
	case r.has_final:                return strings.concatenate({r.dir, "/final/frame.png"})
	}
	return ""
}

report_json :: proc(s: ^State, built: bool) -> string {
	b := strings.builder_make()
	w(&b, `{"format":1,"ok":`)
	w_bool(&b, verify_ok(s, built))
	w(&b, `,"app":{"name":`)
	w_str(&b, s.name)
	w(&b, `,"package":`)
	w_str(&b, s.pkg_dir)
	w(&b, `,"executable":`)
	w_str(&b, s.exe)
	w(&b, `},"report_dir":`)
	w_str(&b, s.out)
	w(&b, `,"build":{"ok":`)
	w_bool(&b, built)
	w(&b, `,"seconds":`)
	w_f32(&b, f32(s.build_seconds))
	w(&b, `,"command":[`)
	for a, i in s.build_cmd {
		if i > 0 { w(&b, ",") }
		w_str(&b, a)
	}
	w(&b, `],"log":"build.log","output":`)
	w_str(&b, built ? "" : s.build_output)
	w(&b, `},"tests":[`)
	for t, i in s.tests {
		if i > 0 { w(&b, ",") }
		w(&b, `{"index":`)
		strings.write_int(&b, i)
		w(&b, `,"name":`)
		w_str(&b, t.name)
		w(&b, `,"path":`)
		w_str_or_null(&b, t.path)
		w(&b, "}")
	}
	w(&b, `],"configs":[`)
	for c, i in s.configs {
		if i > 0 { w(&b, ",") }
		write_config(&b, c)
	}
	w(&b, `],"runs":[`)
	for r, i in s.runs {
		if i > 0 { w(&b, ",") }
		w(&b, `{"test":`)
		w_str(&b, s.tests[r.test].name)
		w(&b, `,"test_index":`)
		strings.write_int(&b, r.test)
		w(&b, `,"config":`)
		write_config(&b, r.config)
		w(&b, `,"ok":`)
		w_bool(&b, r.ok)
		w(&b, `,"exit_code":`)
		strings.write_int(&b, r.exit_code)
		w(&b, `,"timed_out":`)
		w_bool(&b, r.timed_out)
		w(&b, `,"log":`)
		w_str(&b, strings.concatenate({r.dir, "/run.log"}))
		if r.has_final {
			w(&b, `,"capture":`)
			w_str(&b, strings.concatenate({r.dir, "/final/frame.png"}))
			w(&b, `,"tree":`)
			w_str(&b, strings.concatenate({r.dir, "/final/tree.json"}))
			w(&b, `,"audit":`)
			w_str(&b, strings.concatenate({r.dir, "/final/audit.json"}))
		} else {
			w(&b, `,"capture":null,"tree":null,"audit":null`)
		}
		w(&b, `,"failure_capture":`)
		w_str_or_null(&b, r.failure_capture)
		w(&b, `,"message":`)
		w_str(&b, r.message)
		w(&b, "}")
	}
	w(&b, `],"findings":[`)
	for f, i in s.findings {
		if i > 0 { w(&b, ",") }
		w(&b, `{"check":`)
		w_str(&b, CHECK_NAMES[f.check])
		w(&b, `,"test":`)
		w_str(&b, s.tests[f.test].name)
		w(&b, `,"message":`)
		w_str(&b, f.message)
		if f.check == .Skin_Contrast {
			w(&b, `,"skin":{"name":`)
			w_str(&b, f.skin[0])
			w(&b, `,"role":`)
			w_str(&b, f.skin[1])
			w(&b, `,"text_token":`)
			w_str(&b, f.skin[2])
			w(&b, "}")
		}
		w(&b, `,"element":`)
		if f.key == "run" || f.check == .Skin_Contrast {
			w(&b, "null")
		} else {
			w(&b, `{"id":`)
			if f.has_id {
				strings.write_u64(&b, f.id)
			} else {
				w(&b, "null")
			}
			w(&b, `,"role":`)
			w_str(&b, f.role)
			w(&b, `,"kind":`)
			w_str(&b, f.kind)
			w(&b, `,"text":`)
			w_str(&b, f.text)
			w(&b, `,"a11y_role":`)
			w_str(&b, f.a11y_role)
			w(&b, "}")
		}
		w(&b, `,"source":`)
		w(&b, len(f.source) > 0 ? f.source : "null")
		w(&b, `,"declared_at":`)
		w_str_or_null(&b, f.declared_at)
		w(&b, `,"failing_configs":`)
		strings.write_int(&b, len(f.seen))
		w(&b, `,"of_configs":`)
		strings.write_int(&b, len(s.configs))
		w(&b, `,"seen":[`)
		for seen, j in f.seen {
			if j > 0 { w(&b, ",") }
			r := s.runs[seen.run]
			w(&b, `{"config":`)
			write_config(&b, r.config)
			w(&b, `,"capture":`)
			w_str_or_null(&b, run_capture(r))
			if f.check == .Text_Overflow || f.check == .Text_Clipped {
				w(&b, `,"clipped_by":`)
				w_str_or_null(&b, seen.clipped_by)
				w(&b, `,"overflow":{"left":`)
				w_f32(&b, f32(seen.overflow[0]))
				w(&b, `,"right":`)
				w_f32(&b, f32(seen.overflow[1]))
				w(&b, `,"top":`)
				w_f32(&b, f32(seen.overflow[2]))
				w(&b, `,"bottom":`)
				w_f32(&b, f32(seen.overflow[3]))
				w(&b, "}")
			}
			if f.check == .Text_Contrast {
				fmt.sbprintf(&b, `,"contrast":%.2f,"required":%.1f,"start":%d,"end":%d`, seen.contrast, seen.required, seen.range[0], seen.range[1])
			}
			if f.check == .Skin_Contrast {
				fmt.sbprintf(&b, `,"contrast":%.2f,"required":%.1f,"text":`, seen.contrast, seen.required)
				w_str(&b, seen.text)
				w(&b, `,"base":`)
				w_str(&b, seen.base)
			}
			w(&b, "}")
		}
		w(&b, "]}")
	}
	w(&b, `],"exempt":[`)
	for e, i in s.exempt {
		if i > 0 { w(&b, ",") }
		w(&b, `{"element":`)
		w_str(&b, e.key)
		w(&b, `,"role":`)
		w_str(&b, e.role)
		w(&b, `,"intent":`)
		w_str(&b, e.intent)
		w(&b, `,"reason":`)
		w_str(&b, e.reason)
		w(&b, `,"runs":`)
		strings.write_int(&b, e.runs)
		w(&b, `,"clipped_runs":`)
		strings.write_int(&b, e.clipped_runs)
		w(&b, "}")
	}
	w(&b, `],"notes":[`)
	for n, i in s.notes {
		if i > 0 { w(&b, ",") }
		w_str(&b, n)
	}
	w(&b, `],"write_errors":[`)
	for e, i in s.write_errors {
		if i > 0 { w(&b, ",") }
		w_str(&b, e)
	}
	w(&b, `],"counts":{"tests":`)
	strings.write_int(&b, len(s.tests))
	w(&b, `,"configs":`)
	strings.write_int(&b, len(s.configs))
	w(&b, `,"runs":`)
	strings.write_int(&b, len(s.runs))
	w(&b, `,"failed_runs":`)
	strings.write_int(&b, failed_count(s))
	w(&b, `,"findings":`)
	strings.write_int(&b, len(s.findings))
	w(&b, `,"exempt":`)
	strings.write_int(&b, len(s.exempt))
	w(&b, `},"summary":"summary.txt"}`)
	return strings.to_string(b)
}

summary_text :: proc(s: ^State, built: bool) -> string {
	b := strings.builder_make()
	if !built {
		fmt.sbprintf(&b, "dagda verify %s: FAILED: the app did not build\n\n%s\n", s.name, s.build_output)
		fmt.sbprintf(&b, "report %s\n", s.out)
		return strings.to_string(b)
	}
	ok := verify_ok(s, built)
	fmt.sbprintf(&b, "dagda verify %s: %s\n", s.name, ok ? "passed" : "FAILED")
	fmt.sbprintf(&b, "  %d tests x %d configurations = %d runs, %d failed; %d problems\n", len(s.tests), len(s.configs), len(s.runs), failed_count(s), len(s.findings))
	widths := make([dynamic]int)
	for c in s.configs {
		if !slice.contains(widths[:], c.width) {
			append(&widths, c.width)
		}
	}
	fmt.sbprintf(&b, "  schemes %s; widths %v; text scales %s; capture density 1x\n", s.opts.schemes, widths[:], s.opts.text_scales)
	skins := make([dynamic]string)
	for c in s.configs {
		if len(c.skin) > 0 && !slice.contains(skins[:], c.skin) {
			append(&skins, c.skin)
		}
	}
	if len(skins) > 0 {
		fmt.sbprintf(&b, "  skins %s\n", strings.join(skins[:], ","))
	}
	for f in s.findings {
		fmt.sbprintf(&b, "\nFAIL %s  [%s]", CHECK_NAMES[f.check], s.tests[f.test].name)
		if f.check == .Skin_Contrast {
			fmt.sbprintf(&b, "  skin %s: %s on %s", f.skin[0], f.skin[2], f.skin[1])
		} else if f.key != "run" {
			fmt.sbprintf(&b, "  %s", f.role)
			if f.has_id {
				fmt.sbprintf(&b, " #%d", f.id)
			}
			if len(f.text) > 0 {
				t := f.text
				if len(t) > 60 {
					cut := 57
					for cut > 0 && (t[cut] & 0xC0) == 0x80 {
						cut -= 1
					}
					t = strings.concatenate({t[:cut], "..."})
				}
				fmt.sbprintf(&b, " %q", t)
			}
		}
		fmt.sbprintf(&b, "\n  %s\n", f.message)
		if len(f.declared_at) > 0 {
			fmt.sbprintf(&b, "  declared at %s\n", f.declared_at)
		} else if len(f.source) > 0 {
			fmt.sbprintf(&b, "  declared at %s\n", f.source)
		}
		fmt.sbprintf(&b, "  in %d of %d configurations:", len(f.seen), len(s.configs))
		for seen, j in f.seen {
			if j >= 4 {
				strings.write_string(&b, " ...")
				break
			}
			fmt.sbprintf(&b, " %s", config_slug(s.runs[seen.run].config))
		}
		strings.write_byte(&b, '\n')
		if len(f.seen) > 0 {
			r := s.runs[f.seen[0].run]
			if cap := run_capture(r); len(cap) > 0 {
				fmt.sbprintf(&b, "  capture %s/%s\n", s.out, cap)
			}
			if f.check == .Text_Overflow || f.check == .Text_Clipped {
				o := f.seen[0].overflow
				fmt.sbprintf(&b, "  past the box by left %.1f, right %.1f, top %.1f, bottom %.1f points\n", o[0], o[1], o[2], o[3])
			}
			if f.check == .Text_Contrast {
				sn := f.seen[0]
				if strings.has_prefix(f.key, "chrome:") {
					fmt.sbprintf(&b, "  contrast %.2f:1 where %.1f:1 is required\n", sn.contrast, sn.required)
				} else {
					fmt.sbprintf(&b, "  contrast %.2f:1 where %.1f:1 is required, bytes %d..%d\n", sn.contrast, sn.required, sn.range[0], sn.range[1])
				}
			}
			if f.check == .Skin_Contrast {
				sn := f.seen[0]
				fmt.sbprintf(&b, "  contrast %.2f:1 where %.1f:1 is required: text %s on base %s\n", sn.contrast, sn.required, sn.text, sn.base)
			}
		}
	}
	if len(s.exempt) > 0 {
		strings.write_string(&b, "\nNot checked for clipping, by design:\n")
		for e in s.exempt {
			fmt.sbprintf(&b, "  %s (%s): %s", e.role, e.intent, e.reason)
			if e.clipped_runs > 0 {
				fmt.sbprintf(&b, "; did not fit in %d of %d runs", e.clipped_runs, e.runs)
			}
			strings.write_byte(&b, '\n')
		}
	}
	for n in s.notes {
		fmt.sbprintf(&b, "\nNote: %s\n", n)
	}
	for e in s.write_errors {
		fmt.sbprintf(&b, "\nCOULD NOT WRITE %s\n", e)
	}
	fmt.sbprintf(&b, "\nreport %s/report.json\n", s.out)
	return strings.to_string(b)
}

write_report :: proc(s: ^State, built: bool) {
	p, _ := os.join_path({s.out, "report.json"}, context.allocator)
	t, _ := os.join_path({s.out, "summary.txt"}, context.allocator)
	// The summary first, so a failure to write it is in report.json too.
	summary_ok := write_new(s, t, transmute([]u8)summary_text(s, built))
	_ = summary_ok
	report := report_json(s, built)
	_ = write_new(s, p, transmute([]u8)strings.concatenate({report, "\n"}))
}

finish :: proc(s: ^State, r: devloop.Cli_Result, built: bool, code: string, message: string) -> int {
	ok := verify_ok(s, built) && len(code) == 0
	c, m := code, message
	if !ok && len(c) == 0 {
		if len(s.write_errors) > 0 {
			c = "Write_Failed"
			m = strings.concatenate({"could not write ", s.write_errors[0]})
		} else {
			c = "Verify_Failed"
			m = fmt.aprintf("%d problems in %d runs (%d failed)", len(s.findings), len(s.runs), failed_count(s))
		}
	} else if !ok && len(s.write_errors) > 0 && c != "Build_Failed" {
		m = strings.concatenate({m, "; could not write ", s.write_errors[0]})
	}
	if r.json {
		b := strings.builder_make()
		w(&b, `{"ok":`)
		w_bool(&b, ok)
		w(&b, `,"command":"verify","app":null`)
		if !ok {
			w(&b, `,"error":{"code":`)
			w_str(&b, c)
			w(&b, `,"phase":`)
			w_str(&b, c == "Write_Failed" ? "output" : "verify")
			w(&b, `,"message":`)
			w_str(&b, m)
			w(&b, `,"may_have_applied":false}`)
		}
		w(&b, `,"result":`)
		w(&b, report_json(s, built))
		w(&b, "}\n")
		_, _ = os.write_string(os.stdout, strings.to_string(b))
	} else {
		if len(c) > 0 && c != "Build_Failed" && c != "Verify_Failed" {
			fmt.eprintf("dagda verify: %s\n", m)
		}
		_, _ = os.write_string(os.stdout, summary_text(s, built))
	}
	return ok ? 0 : 1
}
