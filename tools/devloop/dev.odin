package devloop

// `dagda dev [DIR] [--dagda PATH] [--fresh] [-- APP_ARGS...]` (#152).
//
// Builds the project's package with Dagda's pinned compiler, runs the app,
// and on every saved change to its .odin files rebuilds and restarts it.
// The running app keeps going until the new build succeeds; a failed build
// prints the compiler's errors and waits for the next change. A restart asks
// the app to close (DAGDA_DEV_STOP), waits for it to save its window and
// state (DAGDA_DEV_STATE), and starts the new build, which restores them.

import "base:runtime"
import "core:fmt"
import vmem "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:time"

DEV_USAGE :: "usage: dagda dev [DIR] [--dagda DAGDA_CHECKOUT] [--fresh] [--poll MS] [--opt none|minimal|size|speed] [-- APP_ARGS...]"

// How long a closing app may take to save and exit before it is killed.
STOP_GRACE :: 10 * time.Second
// A change must stay unchanged this long before it is built (editors often
// write a file in several steps).
SETTLE :: 10 * time.Millisecond

Dev_Options :: struct {
	dir:                  string,
	dagda:                string,
	fresh:                bool,
	poll:                 time.Duration,
	opt:                  string,
	app_args:             []string,
	app_stdout_to_stderr: bool, // under --json, stdout carries only the result
}

parse_dev_args :: proc(args: []string) -> (o: Dev_Options, ok: bool) {
	o.dir = "."
	o.poll = 200 * time.Millisecond
	o.opt = "minimal"
	dir_set := false
	for i := 0; i < len(args); i += 1 {
		a := args[i]
		switch {
		case a == "--":
			o.app_args = args[i + 1:]
			return o, true
		case a == "--dagda" && i + 1 < len(args):
			i += 1
			o.dagda = args[i]
		case a == "--fresh":
			o.fresh = true
		case a == "--opt" && i + 1 < len(args):
			i += 1
			switch args[i] {
			case "none", "minimal", "size", "speed":
				o.opt = args[i]
			case:
				return {}, false
			}
		case a == "--poll" && i + 1 < len(args):
			i += 1
			ms := 0
			for ch in args[i] {
				if ch < '0' || ch > '9' { return {}, false }
				ms = ms * 10 + int(ch - '0')
			}
			if ms < 20 || ms > 10_000 { return {}, false }
			o.poll = time.Duration(ms) * time.Millisecond
		case strings.has_prefix(a, "-"):
			return {}, false
		case !dir_set:
			o.dir = a
			dir_set = true
		case:
			return {}, false
		}
	}
	return o, true
}

// What changes in the app's sources (source_files, the same set the
// fingerprint hashes) between two polls: paths, sizes and times.
// Cheap to take every poll; the content fingerprint decides whether to build.
Snapshot :: struct {
	entries: [dynamic]Snapshot_Entry,
}
Snapshot_Entry :: struct {
	name:  string,
	size:  i64,
	mtime: i64,
}

take_snapshot :: proc(pkg_dir: string, allocator := context.allocator) -> Snapshot {
	s := Snapshot{entries = make([dynamic]Snapshot_Entry, allocator)}
	for f in source_files(pkg_dir, context.temp_allocator) {
		append(&s.entries, Snapshot_Entry{strings.clone(f.rel, allocator), f.size, time.to_unix_nanoseconds(f.mtime)})
	}
	return s
}

snapshot_equal :: proc(a, b: Snapshot) -> bool {
	if len(a.entries) != len(b.entries) {
		return false
	}
	for e, i in a.entries {
		if e != b.entries[i] {
			return false
		}
	}
	return true
}

snapshot_destroy :: proc(s: ^Snapshot) {
	for e in s.entries {
		delete(e.name, s.entries.allocator)
	}
	delete(s.entries)
}

// The running app, if any.
Child :: struct {
	running: bool,
	process: os.Process,
	exe:     string,
	started: time.Time,
}

Dev_Paths :: struct {
	state: string, // DAGDA_DEV_STATE
	stop:  string, // DAGDA_DEV_STOP
	out:   [2]string, // .dagda/dev/slot-N/<name>: alternate outputs, same basename
}

@(private)
dev_log :: proc(format: string, args: ..any) {
	fmt.eprint("dagda dev: ")
	fmt.eprintf(format, ..args)
	fmt.eprintln()
}

// Builds pkg into out. On failure the compiler's output is printed as is.
build :: proc(tc: Toolchain, project: Project, out: string, fingerprint: string, dev_opts: Dev_Build_Options = {}) -> (ok: bool, took: time.Duration) {
	cmd := dev_build_command(tc, project.pkg_dir, out, fingerprint, dev_opts, context.temp_allocator)
	// Let the compiler use the available cores. Capturing through process_exec
	// polls both output pipes continuously on the pinned Odin runtime.
	log, open_err := os.create_temp_file(parent_dir(out), "compiler-*.log", {.Inheritable})
	if open_err != nil {
		dev_log("could not open compiler log: %v", open_err)
		return false, 0
	}
	log_path := strings.clone(os.name(log), context.temp_allocator)
	defer os.remove(log_path)
	defer os.close(log)

	start := time.now()
	p, err := os.process_start({command = cmd, working_dir = project.dir, stdout = log, stderr = log})
	if err != nil {
		dev_log("could not run the compiler %s: %v", tc.compiler, err)
		return false, time.since(start)
	}
	state, wait_err := os.process_wait(p)
	took = time.since(start)
	if wait_err != nil {
		dev_log("could not wait for the compiler: %v", wait_err)
		return false, took
	}
	if !state.exited || state.exit_code != 0 {
		if output, read_err := os.read_entire_file(log_path, context.temp_allocator); read_err == nil {
			os.write(os.stderr, output)
		} else {
			dev_log("could not read compiler diagnostics: %v", read_err)
		}
		return false, took
	}
	return true, took
}

@(private)
dev_timing_enabled :: proc(opts: Dev_Options) -> bool {
	for a in opts.app_args {
		if a == "--timing" {
			return true
		}
	}
	if v, ok := os.lookup_env("DAGDA_TIMING", context.temp_allocator); ok {
		trimmed := strings.trim_space(v)
		if len(trimmed) > 0 && trimmed != "0" && !strings.equal_fold(trimmed, "false") &&
		   !strings.equal_fold(trimmed, "off") && !strings.equal_fold(trimmed, "no") {
			return true
		}
	}
	return false
}

@(private)
start_child :: proc(c: ^Child, exe: string, paths: Dev_Paths, opts: Dev_Options, project: Project) -> bool {
	env_base, _ := os.environ(context.temp_allocator)
	env := make([dynamic]string, context.temp_allocator)
	for e in env_base {
		if strings.has_prefix(e, "DAGDA_DEV_STATE=") || strings.has_prefix(e, "DAGDA_DEV_STOP=") || strings.has_prefix(e, "DAGDA_SPAWN_NS=") {
			continue
		}
		append(&env, e)
	}
	append(&env,
		fmt.tprintf("DAGDA_DEV_STATE=%s", paths.state),
		fmt.tprintf("DAGDA_DEV_STOP=%s", paths.stop))
	if dev_timing_enabled(opts) {
		append(&env, fmt.tprintf("DAGDA_SPAWN_NS=%d", time.to_unix_nanoseconds(time.now())))
	}
	cmd := make([dynamic]string, context.temp_allocator)
	append(&cmd, exe)
	append(&cmd, ..opts.app_args)
	_ = os.remove(paths.stop)
	p, err := os.process_start({
		command = cmd[:],
		env = env[:],
		working_dir = project.dir,
		stdin = os.stdin,
		stdout = opts.app_stdout_to_stderr ? os.stderr : os.stdout,
		stderr = os.stderr,
	})
	if err != nil {
		dev_log("could not start %s: %v", exe, err)
		return false
	}
	c^ = {running = true, process = p, exe = exe, started = time.now()}
	return true
}

// Reports whether the app has exited on its own; reaps it if so.
@(private)
child_exited :: proc(c: ^Child) -> (exited: bool, code: int) {
	if !c.running {
		return false, 0
	}
	state, err := os.process_wait(c.process, 0)
	if err == nil && state.exited {
		c.running = false
		return true, state.exit_code
	}
	return false, 0
}

// Asks the app to close through the stop file and waits for it to save and
// exit; kills it after STOP_GRACE.
stop_child :: proc(c: ^Child, paths: Dev_Paths) -> (graceful: bool, code: int) {
	if !c.running {
		return true, 0
	}
	_ = os.write_entire_file(paths.stop, transmute([]u8)string("stop\n"))
	defer _ = os.remove(paths.stop)
	state, err := os.process_wait(c.process, STOP_GRACE)
	if err == nil && state.exited {
		c.running = false
		return true, state.exit_code
	}
	dev_log("the app did not close within %v; killing it", STOP_GRACE)
	_ = os.process_kill(c.process)
	state, err = os.process_wait(c.process)
	c.running = false
	return false, state.exit_code
}

// With --json, dev's logs, the compiler's output and the app's own stdout
// go to stderr, and one result goes to stdout when dev ends: after Ctrl+C
// (ok, with counts of builds and restarts) or when it cannot start (an
// error). Arguments after `--` go to the app unchanged, --json included.
cmd_dev :: proc(argv: []string) -> int {
	// Everything the session sets up once (arguments, project, toolchain,
	// paths) lives in one arena that is freed on every return. The loop's
	// per-build and per-poll data use the heap and the temp allocator, which
	// it frees itself, so a long session does not grow.
	session: vmem.Arena
	if vmem.arena_init_growing(&session) != nil {
		return emit_error({command = "dev"}, {"Io_Error", "io", "out of memory", ""})
	}
	defer vmem.arena_destroy(&session)
	context.allocator = vmem.arena_allocator(&session)
	heap := runtime.heap_allocator()
	args, json := strip_json(argv) // not temp: the loop frees the temp allocator, and app_args point here
	r := Cli_Result{json = json, command = "dev"}
	for a in args {
		if a == "--" { break }
		if a == "-h" || a == "--help" {
			fmt.println(DEV_USAGE)
			return int(Exit_Code.Ok)
		}
	}
	opts, ok := parse_dev_args(args)
	if !ok {
		return emit_error(r, {"Bad_Arguments", "arguments", "bad arguments", DEV_USAGE})
	}
	opts.app_stdout_to_stderr = json
	project, perr := find_project(opts.dir)
	if len(perr) > 0 {
		return emit_error(r, {"No_Project", "project", perr, ""})
	}
	root, rerr := find_dagda_root(opts.dagda, project.dir, project.manifest.dagda)
	if len(rerr) > 0 {
		return emit_error(r, {"No_Dagda", "toolchain", rerr, "pass --dagda PATH or set DAGDA_ROOT"})
	}
	tc, terr := find_toolchain(root)
	if len(terr) > 0 {
		return emit_error(r, {"No_Compiler", "toolchain", terr, ""})
	}

	dev_dir, _ := os.join_path({project.dir, ".dagda", "dev"}, context.allocator)
	_ = os.make_directory_all(dev_dir)
	if !os.is_dir(dev_dir) {
		return emit_error(r, {"Io_Error", "io", fmt.tprintf("cannot create %s", dev_dir), ""})
	}
	exe_suffix := ODIN_OS == .Windows ? ".exe" : ""
	paths: Dev_Paths
	// Before anything in .dagda/dev is read or written: one dev per project.
	owner_path, _ := os.join_path({dev_dir, "owner.lock"}, context.temp_allocator)
	if owned, holder := acquire_owner(owner_path); !owned {
		msg := holder > 0 ? fmt.tprintf("another `dagda dev` (pid %d) is already running this project", holder) : fmt.tprintf("another `dagda dev` is already running this project (%s is locked)", owner_path)
		return emit_error(r, {"Already_Running", "project", msg, "stop it first, or run this one in another project"})
	}
	paths.state, _ = os.join_path({dev_dir, "state.json"}, context.allocator)
	paths.stop, _ = os.join_path({dev_dir, "stop"}, context.allocator)
	// Two build slots, so a new build never overwrites the running exe
	// (Windows cannot), each in its own directory so the executable keeps
	// the app's name: `dagda list` and `--app NAME` see the same app across
	// restarts.
	for i in 0 ..< 2 {
		slot_dir, _ := os.join_path({dev_dir, fmt.tprintf("slot-%d", i)}, context.temp_allocator)
		_ = os.make_directory_all(slot_dir)
		if !os.is_dir(slot_dir) {
			return emit_error(r, {"Io_Error", "io", fmt.tprintf("cannot create %s", slot_dir), ""})
		}
		paths.out[i], _ = os.join_path({slot_dir, strings.concatenate({project.manifest.name, exe_suffix}, context.temp_allocator)}, context.allocator)
	}
	if opts.fresh {
		_ = os.remove(paths.state)
	}
	interrupt_install()
	dev_build_opts := Dev_Build_Options{opt = opts.opt, linker = detect_dev_linker()}
	watcher := watcher_open(project.pkg_dir)
	defer watcher_close(&watcher)
	dev_log("%s: package %s, Dagda %s, Odin %s", project.manifest.name, project.pkg_dir, tc.dagda_root, tc.version)
	dev_log("state %s; Ctrl+C to stop", paths.state)

	child: Child
	slot := 0
	builds, failed_builds, starts := 0, 0, 0
	// The one result of a dev session, under --json, after Ctrl+C.
	finish :: proc(r: Cli_Result, project: Project, builds, failed_builds, starts: int, fp: string) -> int {
		return emit_ok(r, fmt.tprintf(`{{"project":%s,"name":%s,"stopped":"interrupt","builds":%d,"failed_builds":%d,"starts":%d,"fingerprint":%s}}`,
			json_string(project.dir), json_string(project.manifest.name), builds, failed_builds, starts, json_string(fp)), "")
	}
	// The fingerprint of the sources the last build was made from (owned).
	// Every decision compares the sources on disk with this, never with a
	// snapshot taken later, so a change saved while a build runs is built
	// next even if nothing is saved after it.
	built_fp := ""
	have_built := false
	defer delete(built_fp, heap)
	for {
		free_all(context.temp_allocator)
		fp := source_fingerprint(project.pkg_dir, context.temp_allocator)
		if len(fp) == 0 {
			dev_log("cannot read every source under %s (an unreadable directory, or directories nested more than %d deep); retrying", project.pkg_dir, SOURCE_MAX_DEPTH)
			time.sleep(time.Second)
			if interrupt_seen() {
				_, _ = stop_child(&child, paths)
				return finish(r, project, builds, failed_builds, starts, built_fp)
			}
			continue
		} else if !have_built || fp != built_fp {
			out := paths.out[slot]
			dev_log("building (%s)", fp)
			ok, took := build(tc, project, out, fp, dev_build_opts)
			builds += 1
			if !ok { failed_builds += 1 }
			delete(built_fp, heap)
			built_fp = strings.clone(fp, heap)
			have_built = true
			changed_since := source_fingerprint(project.pkg_dir, context.temp_allocator) != built_fp
			if !ok {
				switch {
				case changed_since:
					dev_log("build failed after %.1fs, but the sources changed while it ran; building again", time.duration_seconds(took))
				case child.running:
					dev_log("build failed after %.1fs; the running app is unchanged. Fix the errors above and save.", time.duration_seconds(took))
				case:
					dev_log("build failed after %.1fs; fix the errors above and save.", time.duration_seconds(took))
				}
			} else {
				restart_start := time.now()
				was_running := child.running
				stop_took: time.Duration
				if was_running {
					graceful, code := stop_child(&child, paths)
					stop_took = time.since(restart_start)
					if graceful {
						dev_log("previous app closed (exit %d)", code)
					}
				}
				spawn_start := time.now()
				if start_child(&child, out, paths, opts, project) {
					spawn_took := time.since(spawn_start)
					restart_took := time.since(restart_start)
					starts += 1
					slot = 1 - slot
					if was_running {
						dev_log("built in %.1fs; restarted in %.1fs", time.duration_seconds(took), time.duration_seconds(restart_took))
					} else {
						dev_log("built in %.1fs; started %s", time.duration_seconds(took), out)
					}
					if dev_timing_enabled(opts) {
						fmt.eprintf("DAGDA_DEV_TIMING restart=%v build_ms=%.3f stop_ms=%.3f spawn_ms=%.3f restart_ms=%.3f\n",
							was_running,
							time.duration_milliseconds(took),
							time.duration_milliseconds(stop_took),
							time.duration_milliseconds(spawn_took),
							time.duration_milliseconds(restart_took))
					}
				}
				if changed_since {
					dev_log("the sources changed while building; building again")
				}
			}
		}

		// Wait for a change, an exit, or Ctrl+C. Each poll's scratch memory is
		// released before the next, so an idle loop does not grow; `snap`
		// (owned) only decides when to look at the content again.
		if have_built && wait_for_change(&child, paths, opts, project, built_fp, &watcher) {
			dev_log("stopped")
			return finish(r, project, builds, failed_builds, starts, built_fp)
		}
	}
}

// Returns when the sources' content differs from built_fp (false) or on
// Ctrl+C (true, after the app has closed). Returns at once when the sources
// already differ, for example after a save made during the build.
@(private)
wait_for_change :: proc(child: ^Child, paths: Dev_Paths, opts: Dev_Options, project: Project, built_fp: string, watcher: ^Source_Watcher) -> (interrupted: bool) {
	watcher_refresh(watcher, project.pkg_dir)
	snap := take_snapshot(project.pkg_dir, runtime.heap_allocator())
	defer snapshot_destroy(&snap)
	if !settled_and_changed(project, built_fp) {
		for {
			free_all(context.temp_allocator)
			if interrupt_seen() {
				if child.running {
					// The app got the same Ctrl+C; give it time to save.
					state, err := os.process_wait(child.process, STOP_GRACE)
					if err != nil || !state.exited {
						_, _ = stop_child(child, paths)
					}
				}
				return true
			}
			if exited, code := child_exited(child); exited {
				if time.since(child.started) < 3 * time.Second && code != 0 {
					dev_log("the app exited during startup (exit %d); the saved state is kept. Save a change to try again.", code)
				} else {
					dev_log("the app exited (exit %d); save a change to start it again, or Ctrl+C to stop", code)
				}
			}
			got_event := watcher_wait(watcher, opts.poll)
			if got_event {
				watcher_refresh(watcher, project.pkg_dir)
			}
			now := take_snapshot(project.pkg_dir, context.temp_allocator)
			if snapshot_equal(snap, now) {
				continue
			}
			if settled_and_changed(project, built_fp) {
				return false
			}
			// Touched but unchanged: watch from here.
			snapshot_destroy(&snap)
			snap = take_snapshot(project.pkg_dir, runtime.heap_allocator())
		}
	}
	return false
}

// Waits until the files stop changing for SETTLE (an editor may write in
// steps), then reports whether their content differs from built_fp.
@(private)
settled_and_changed :: proc(project: Project, built_fp: string) -> bool {
	if source_fingerprint(project.pkg_dir, context.temp_allocator) == built_fp {
		return false
	}
	prev := take_snapshot(project.pkg_dir, context.temp_allocator)
	for {
		time.sleep(SETTLE)
		again := take_snapshot(project.pkg_dir, context.temp_allocator)
		if snapshot_equal(prev, again) {
			break
		}
		prev = again
	}
	return source_fingerprint(project.pkg_dir, context.temp_allocator) != built_fp
}
