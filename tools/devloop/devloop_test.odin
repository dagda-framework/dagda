package devloop

import "core:encoding/json"
import "core:log"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

@(private = "file")
temp_dir :: proc(t: ^testing.T) -> string {
	dir, err := os.make_directory_temp("", "dagda-devloop-*", context.temp_allocator)
	testing.expect(t, err == nil)
	return dir
}

@(private = "file")
write :: proc(dir, rel, text: string) {
	p, _ := os.join_path({dir, rel}, context.temp_allocator)
	_ = os.make_directory_all(p[:strings.last_index_any(p, "/\\")])
	_ = os.write_entire_file(p, transmute([]u8)text)
}

@(test)
test_app_names :: proc(t: ^testing.T) {
	for ok in ([]string{"a", "my-app", "app2", "x-1-y"}) {
		testing.expectf(t, valid_app_name(ok), "%q should be valid", ok)
	}
	for bad in ([]string{"", "My-App", "1app", "-app", "app-", "my_app", "my app", "app.", "é"}) {
		testing.expectf(t, !valid_app_name(bad), "%q should be invalid", bad)
	}
	testing.expect_value(t, app_title("my-cool-app", context.temp_allocator), "My Cool App")
	testing.expect_value(t, app_ident("my-cool-app", context.temp_allocator), "my_cool_app")
}

@(test)
test_templates_render_every_placeholder :: proc(t: ^testing.T) {
	v := Template_Values{name = "my-app", ident = "my_app", title = "My App", dagda_ref = "0123456789abcdef0123456789abcdef01234567"}
	for tmpl in ([]string{TEMPLATE_MAIN, TEMPLATE_TEST, TEMPLATE_CI, TEMPLATE_README}) {
		out := render_template(tmpl, v, context.temp_allocator)
		for ph in ([]string{"{{NAME}}", "{{IDENT}}", "{{TITLE}}", "{{DAGDA_REF}}"}) {
			testing.expectf(t, !strings.contains(out, ph), "%s left in a template", ph)
		}
	}
	main_src := render_template(TEMPLATE_MAIN, v, context.temp_allocator)
	testing.expect(t, strings.contains(main_src, `role = "my_app.greeting"`))
	testing.expect(t, strings.contains(main_src, "on_save_dev_state"))
	ci := render_template(TEMPLATE_CI, v, context.temp_allocator)
	testing.expect(t, strings.contains(ci, "DAGDA_REF: 0123456789abcdef0123456789abcdef01234567"))
	// GitHub expressions must survive the template engine.
	testing.expect(t, strings.contains(ci, "${{ matrix.os }}"))
}

@(test)
test_manifest_json_round_trips :: proc(t: ^testing.T) {
	text := manifest_json("my-app", `C:\dagda "x"`, context.temp_allocator)
	m: Manifest
	testing.expect(t, json.unmarshal(transmute([]u8)text, &m, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, m.format, MANIFEST_FORMAT)
	testing.expect_value(t, m.name, "my-app")
	testing.expect_value(t, m.pkg, "src")
	testing.expect_value(t, m.dagda, `C:\dagda "x"`)
}

@(test)
test_source_fingerprint :: proc(t: ^testing.T) {
	dir := temp_dir(t)
	defer os.remove_all(dir)
	write(dir, "b.odin", "package x\n")
	write(dir, "a.odin", "package x\nY :: 1\n")
	fp := source_fingerprint(dir, context.temp_allocator)
	testing.expect(t, strings.has_prefix(fp, "fnv1a64:") && len(fp) == len("fnv1a64:") + 16)
	// Same content again (a touch): same fingerprint.
	write(dir, "a.odin", "package x\nY :: 1\n")
	testing.expect_value(t, source_fingerprint(dir, context.temp_allocator), fp)
	// Other files, hidden directories (.git, .dagda) and build output do not count.
	write(dir, "notes.txt", "hello")
	write(dir, ".dagda/dev/x.odin", "package y\n")
	write(dir, ".git/x.odin", "package y\n")
	write(dir, "build/gen.odin", "package y\n")
	write(dir, "model/build/gen.odin", "package y\n")
	testing.expect_value(t, source_fingerprint(dir, context.temp_allocator), fp)
	// An app-owned package nested in the package directory does count.
	write(dir, "model/model.odin", "package model\nG :: \"Hello\"\n")
	nested := source_fingerprint(dir, context.temp_allocator)
	testing.expect(t, nested != fp)
	write(dir, "model/model.odin", "package model\nG :: \"Howdy\"\n")
	testing.expect(t, source_fingerprint(dir, context.temp_allocator) != nested)
	files := source_files(dir, context.temp_allocator)
	testing.expect_value(t, len(files), 3)
	testing.expect_value(t, files[2].rel, "model/model.odin")
	_ = os.remove_all(strings.concatenate({dir, "/model"}, context.temp_allocator))
	// A content change, a new file, or a rename does.
	write(dir, "a.odin", "package x\nY :: 2\n")
	changed := source_fingerprint(dir, context.temp_allocator)
	testing.expect(t, changed != fp)
	write(dir, "c.odin", "package x\n")
	testing.expect(t, source_fingerprint(dir, context.temp_allocator) != changed)
	// Moving bytes between name and content changes it too.
	d2 := temp_dir(t)
	defer os.remove_all(d2)
	write(d2, "ab.odin", "")
	d3 := temp_dir(t)
	defer os.remove_all(d3)
	write(d3, "a.odin", "")
	testing.expect(t, source_fingerprint(d2, context.temp_allocator) != source_fingerprint(d3, context.temp_allocator))
	// An unreadable directory gives "".
	testing.expect_value(t, source_fingerprint("/nonexistent/dagda-devloop", context.temp_allocator), "")
}

@(test)
test_find_project_walks_up :: proc(t: ^testing.T) {
	dir := temp_dir(t)
	defer os.remove_all(dir)
	write(dir, "dagda.json", `{"format":1,"name":"demo","package":"src","dagda":"../dagda"}`)
	write(dir, "src/main.odin", "package main\n")
	deep, _ := os.join_path({dir, "src"}, context.temp_allocator)
	p, err := find_project(deep, context.temp_allocator)
	testing.expect_value(t, err, "")
	testing.expect_value(t, p.manifest.name, "demo")
	testing.expect(t, strings.has_suffix(p.pkg_dir, "src"))

	empty := temp_dir(t)
	defer os.remove_all(empty)
	_, err = find_project(empty, context.temp_allocator)
	testing.expect(t, strings.contains(err, "dagda new"))

	bad := temp_dir(t)
	defer os.remove_all(bad)
	write(bad, "dagda.json", `{"format":1,"name":"demo","package":"missing"}`)
	_, err = find_project(bad, context.temp_allocator)
	testing.expect(t, strings.contains(err, "does not exist"))
}

@(test)
test_dagda_root_and_toolchain_errors :: proc(t: ^testing.T) {
	dir := temp_dir(t)
	defer os.remove_all(dir)
	_, err := find_dagda_root(dir, "", "", context.temp_allocator)
	testing.expect(t, strings.contains(err, "not a Dagda checkout"))
	// A checkout without its compiler names the setup command.
	write(dir, "dagda.lock", `{"format":1,"odin":{"version":"dev-test"},"platforms":{}}`)
	write(dir, "dagda/sdlhost/x.odin", "package sdlhost\n")
	root, rerr := find_dagda_root(dir, "", "", context.temp_allocator)
	testing.expect_value(t, rerr, "")
	_, terr := find_toolchain(root, context.temp_allocator)
	testing.expect(t, strings.contains(terr, "odin-dev-test") && strings.contains(terr, "setup-odin"))
}

@(test)
test_build_command_carries_the_fingerprint :: proc(t: ^testing.T) {
	tc := Toolchain{dagda_root = "/d", compiler = "/d/.tools/odin-v/odin", version = "v"}
	cmd := build_command(tc, "/p/src", "/p/out", "fnv1a64:0011223344556677", context.temp_allocator)
	testing.expect_value(t, len(cmd), 8)
	testing.expect_value(t, cmd[3], "-collection:dagda=/d")
	testing.expect_value(t, cmd[5], "-define:DAGDA_SOURCE_FINGERPRINT=fnv1a64:0011223344556677")
	testing.expect_value(t, cmd[6], "-define:DAGDA_SOURCE_DIR=/p/src")
	testing.expect_value(t, cmd[7], "-define:DAGDA_BUILD_ROOT=/d")
	plain := build_command(tc, "/p/src", "/p/out", "", context.temp_allocator)
	testing.expect_value(t, len(plain), 5)
	when ODIN_OS == .Windows {
		// A trailing backslash is literal unless a quote follows it, so a
		// bare `end\` stays bare; inside quotes it is doubled.
		testing.expect_value(t, command_line({"odin", `C:\a b\x`, `say "hi"`, `end\`, `C:\a b\`, "-out:C:\\x"}, context.temp_allocator),
			`odin "C:\a b\x" "say \"hi\"" end\ "C:\a b\\" -out:C:\x`)
	} else {
		testing.expect_value(t, command_line({"odin", "build", "my dir", "it's", "$HOME`x`", "-out:/a/b"}, context.temp_allocator),
			`odin build 'my dir' 'it'\''s' '$HOME` + "`x`" + `' -out:/a/b`)
		testing.expect_value(t, command_line({""}, context.temp_allocator), `''`)
	}
}

@(test)
test_dev_arguments :: proc(t: ^testing.T) {
	o, ok := parse_dev_args({"app", "--fresh", "--poll", "50", "--", "--socket", "x"})
	testing.expect(t, ok)
	testing.expect_value(t, o.dir, "app")
	testing.expect(t, o.fresh)
	testing.expect_value(t, o.poll, 50 * time.Millisecond)
	testing.expect_value(t, len(o.app_args), 2)
	_, ok = parse_dev_args({"--poll", "5"})
	testing.expect(t, !ok)
	_, ok = parse_dev_args({"a", "b"})
	testing.expect(t, !ok)
	_, ok = parse_dev_args({"--nope"})
	testing.expect(t, !ok)
	testing.expect_value(t, cmd_dev({"--json", "--bogus"}), int(Exit_Code.Bad_Arguments))
	testing.expect_value(t, cmd_new({"--json"}), int(Exit_Code.Bad_Arguments))
	testing.expect_value(t, cmd_new({}), int(Exit_Code.Bad_Arguments))
	// --json is dev's own only before `--`; after it, it is the app's.
	rest, json := strip_json({"--json", "app", "--", "--json", "x"}, context.temp_allocator)
	testing.expect(t, json)
	testing.expect_value(t, len(rest), 4)
	testing.expect_value(t, rest[2], "--json")
	_, json = strip_json({"--", "--json"}, context.temp_allocator)
	testing.expect(t, !json)
}

@(test)
test_snapshots_see_changes :: proc(t: ^testing.T) {
	dir := temp_dir(t)
	defer os.remove_all(dir)
	write(dir, "a.odin", "package x\n")
	a := take_snapshot(dir)
	defer snapshot_destroy(&a)
	b := take_snapshot(dir)
	defer snapshot_destroy(&b)
	testing.expect(t, snapshot_equal(a, b))
	write(dir, "a.odin", "package x\n// more\n")
	c := take_snapshot(dir)
	defer snapshot_destroy(&c)
	testing.expect(t, !snapshot_equal(a, c))
}

// An incomplete scan is never a fingerprint: an unreadable app directory or
// app directories nested past the limit give "" (and no file list).
@(test)
test_source_scan_fails_closed :: proc(t: ^testing.T) {
	dir := temp_dir(t)
	defer os.remove_all(dir)
	write(dir, "main.odin", "package main\n")
	// Nesting to exactly the limit is fine; one more level is not.
	deep := strings.builder_make(context.temp_allocator)
	for _ in 0 ..< SOURCE_MAX_DEPTH {
		strings.write_string(&deep, "d/")
	}
	write(dir, strings.concatenate({strings.to_string(deep), "x.odin"}, context.temp_allocator), "package x\n")
	testing.expect(t, source_fingerprint(dir, context.temp_allocator) != "")
	write(dir, strings.concatenate({strings.to_string(deep), "d/y.odin"}, context.temp_allocator), "package y\n")
	testing.expect_value(t, source_fingerprint(dir, context.temp_allocator), "")
	testing.expect(t, source_files(dir, context.temp_allocator) == nil)
	_ = os.remove_all(strings.concatenate({dir, "/d"}, context.temp_allocator))
	testing.expect(t, source_fingerprint(dir, context.temp_allocator) != "")

	when ODIN_OS != .Windows {
		write(dir, "model/model.odin", "package model\n")
		model := strings.concatenate({dir, "/model"}, context.temp_allocator)
		_ = os.chmod(model, {})
		defer _ = os.chmod(model, os.Permissions_Default_Directory)
		if _, err := os.read_all_directory_by_path(model, context.temp_allocator); err != nil {
			testing.expect_value(t, source_fingerprint(dir, context.temp_allocator), "")
		} // else running as root, which reads it anyway
	}
}

// --json results and errors, through the real entry points, own all their
// memory on every path (run with -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true).
@(test)
test_json_entry_points :: proc(t: ^testing.T) {
	dir := temp_dir(t)
	defer os.remove_all(dir)
	root := strings.concatenate({dir, "/root"}, context.temp_allocator)
	write(root, "dagda.lock", `{"format":1,"odin":{"version":"v"},"platforms":{}}`)
	write(root, "dagda/sdlhost/x.odin", "package sdlhost\n")
	proj := strings.concatenate({dir, "/json-app"}, context.temp_allocator)
	testing.expect_value(t, cmd_new({"--json", proj, "--dagda", root}), int(Exit_Code.Ok))
	testing.expect(t, os.exists(strings.concatenate({proj, "/src/main.odin"}, context.temp_allocator)))
	testing.expect_value(t, cmd_new({proj, "--json", "--dagda", root}), int(Exit_Code.Failed)) // Project_Exists
	testing.expect_value(t, cmd_new({"--json", strings.concatenate({dir, "/Bad"}, context.temp_allocator)}), int(Exit_Code.Bad_Arguments))
	testing.expect_value(t, cmd_dev({"--json", strings.concatenate({dir, "/root"}, context.temp_allocator)}), int(Exit_Code.Failed)) // No_Project
	testing.expect_value(t, cmd_dev({"--json", proj, "--dagda", root}), int(Exit_Code.Failed)) // No_Compiler
}

// The quoted line, run by the real shell, gives back the same argv: cmd.exe
// (from a batch file) on Windows, /bin/sh elsewhere. Uses python as the argv
// echo; skipped when it is not installed.
@(test)
test_command_line_round_trips_through_the_shell :: proc(t: ^testing.T) {
	dir := temp_dir(t)
	defer os.remove_all(dir)
	out := strings.concatenate({dir, "/argv.json"}, context.temp_allocator)
	script := "import sys,json;f=open(sys.argv[1],chr(119));f.write(json.dumps(sys.argv[2:]))"
	want: []string
	when ODIN_OS == .Windows {
		want = {`C:\a b\x`, `say "hi"`, `end\`, `C:\a b\`, `-out:C:\x`, `it's`, "a&b|c"}
		python := "python"
	} else {
		want = {"/a b/x", `say "hi"`, `end\`, "it's", "$HOME`x`", "a;b|c&d", "", "-out:/x"}
		python := "python3"
	}
	if st, _, _, err := os.process_exec({command = {python, "-c", "pass"}}, context.temp_allocator); err != nil || st.exit_code != 0 {
		log.infof("skipped: %s is not available", python)
		return
	}
	argv := make([dynamic]string, context.temp_allocator)
	append(&argv, python, "-c", script, out)
	append(&argv, ..want)
	line := command_line(argv[:], context.temp_allocator)
	when ODIN_OS == .Windows {
		bat := strings.concatenate({dir, "/run.cmd"}, context.temp_allocator)
		_ = os.write_entire_file(bat, transmute([]u8)strings.concatenate({"@", line, "\r\n"}, context.temp_allocator))
		st, so, se, err := os.process_exec({command = {"cmd.exe", "/d", "/c", bat}}, context.temp_allocator)
	} else {
		st, so, se, err := os.process_exec({command = {"/bin/sh", "-c", line}}, context.temp_allocator)
	}
	if !testing.expectf(t, err == nil && st.exit_code == 0, "shell failed: %v %v %s %s (line: %s)", err, st, so, se, line) {
		return
	}
	data, rerr := os.read_entire_file(out, context.temp_allocator)
	if !testing.expect(t, rerr == nil) { return }
	got: []string
	if !testing.expect(t, json.unmarshal(data, &got, allocator = context.temp_allocator) == nil) { return }
	testing.expect_value(t, len(got), len(want))
	for w, i in want {
		if i < len(got) {
			testing.expectf(t, got[i] == w, "arg %d: got %q, want %q (line: %s)", i, got[i], w, line)
		}
	}
}

@(test)
test_dev_build_command_and_opt_flag :: proc(t: ^testing.T) {
	tc := Toolchain{dagda_root = "/d", compiler = "/d/.tools/odin-v/odin", version = "v"}
	cmd := dev_build_command(tc, "/p/src", "/p/out", "fnv1a64:0011223344556677", {opt = "none", linker = "lld"}, context.temp_allocator)
	testing.expect_value(t, len(cmd), 10)
	testing.expect_value(t, cmd[5], "-define:DAGDA_SOURCE_FINGERPRINT=fnv1a64:0011223344556677")
	testing.expect_value(t, cmd[8], "-o:none")
	testing.expect_value(t, cmd[9], "-linker:lld")

	o_def, ok_def := parse_dev_args({})
	testing.expect(t, ok_def)
	testing.expect_value(t, o_def.opt, "minimal")

	o_none, ok_none := parse_dev_args({"--opt", "none"})
	testing.expect(t, ok_none)
	testing.expect_value(t, o_none.opt, "none")

	_, ok_bad := parse_dev_args({"--opt", "bogus"})
	testing.expect(t, !ok_bad)
}

@(test)
test_source_watcher_wakes_on_atomic_save :: proc(t: ^testing.T) {
	dir := temp_dir(t)
	defer os.remove_all(dir)
	write(dir, "main.odin", "package main\nX :: 1\n")

	w := watcher_open(dir)
	defer watcher_close(&w)
	when ODIN_OS == .Linux {
		testing.expect(t, w.active, "inotify watcher should be active on Linux")
		tmp, _ := os.join_path({dir, "main.odin.tmp"}, context.temp_allocator)
		dst, _ := os.join_path({dir, "main.odin"}, context.temp_allocator)
		_ = os.write_entire_file(tmp, transmute([]u8)string("package main\nX :: 2\n"))
		_ = os.rename(tmp, dst)
		start := time.now()
		got := watcher_wait(&w, 500 * time.Millisecond)
		elapsed := time.since(start)
		testing.expect(t, got, "watcher_wait must report the atomic rename event")
		testing.expectf(t, elapsed < 150 * time.Millisecond, "expected fast wakeup, took %v", elapsed)
	}
}
