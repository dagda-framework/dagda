package devloop

import "core:encoding/json"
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
		testing.expect_value(t, command_line({"odin", `C:\a b\x`, `say "hi"`, `end\`, "-out:C:\\x"}, context.temp_allocator),
			`odin "C:\a b\x" "say \"hi\"" "end\\" -out:C:\x`)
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
