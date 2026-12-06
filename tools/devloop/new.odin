package devloop

// `dagda new PATH [--dagda DIR]`: a buildable starter app (#152).

import "core:fmt"
import vmem "core:mem/virtual"
import "core:os"
import "core:strings"

TEMPLATE_MAIN :: #load("templates/main.odin.tmpl", string)
TEMPLATE_TEST :: #load("templates/app_test.odin.tmpl", string)
TEMPLATE_CI :: #load("templates/ci.yml.tmpl", string)
TEMPLATE_README :: #load("templates/readme.md.tmpl", string)

NEW_USAGE :: "usage: dagda new PATH [--dagda DAGDA_CHECKOUT]"

Exit_Code :: enum int {
	Ok             = 0,
	Failed         = 1,
	Bad_Arguments  = 2,
	Cancelled      = 3,
}

// App names: a lowercase letter, then lowercase letters, digits and '-'.
// They name the executable, the manifest and the role prefix.
valid_app_name :: proc(name: string) -> bool {
	if len(name) == 0 || len(name) > 64 || name[0] < 'a' || name[0] > 'z' {
		return false
	}
	for ch in name {
		if !(ch >= 'a' && ch <= 'z' || ch >= '0' && ch <= '9' || ch == '-') {
			return false
		}
	}
	return !strings.has_suffix(name, "-")
}

// "my-app" -> "my_app" (role prefix) and "My App" (window title).
app_ident :: proc(name: string, allocator := context.allocator) -> string {
	s, _ := strings.replace_all(name, "-", "_", allocator)
	return s
}

app_title :: proc(name: string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	up := true
	for ch in name {
		if ch == '-' {
			strings.write_byte(&b, ' ')
			up = true
			continue
		}
		if up && ch >= 'a' && ch <= 'z' {
			strings.write_rune(&b, ch - 32)
		} else {
			strings.write_rune(&b, ch)
		}
		up = false
	}
	return strings.to_string(b)
}

Template_Values :: struct {
	name, ident, title, dagda_ref: string,
}

render_template :: proc(tmpl: string, v: Template_Values, allocator := context.allocator) -> string {
	s := tmpl
	pairs := [?][2]string{{"{{NAME}}", v.name}, {"{{IDENT}}", v.ident}, {"{{TITLE}}", v.title}, {"{{DAGDA_REF}}", v.dagda_ref}}
	for p in pairs {
		s, _ = strings.replace_all(s, p[0], p[1], context.temp_allocator)
	}
	return strings.clone(s, allocator)
}

// The commit the checkout is at, for the generated CI to pin; "main" when
// git or the repository is not available.
@(private)
dagda_ref :: proc(root: string) -> string {
	state, out, _, err := os.process_exec({command = {"git", "-C", root, "rev-parse", "HEAD"}}, context.temp_allocator)
	if err != nil || !state.exited || state.exit_code != 0 {
		return "main"
	}
	ref := strings.trim_space(string(out))
	if len(ref) != 40 {
		return "main"
	}
	return ref
}

@(private)
manifest_json :: proc(name: string, dagda_root: string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	fmt.sbprintf(&b, "{{\n  \"format\": %d,\n  \"name\": %q,\n  \"package\": \"src\",\n  \"dagda\": ", MANIFEST_FORMAT, name)
	json_quote(&b, dagda_root)
	strings.write_string(&b, "\n}\n")
	return strings.to_string(b)
}

@(private)
json_quote :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for ch in s {
		switch ch {
		case '"':  strings.write_string(b, `\"`)
		case '\\': strings.write_string(b, `\\`)
		case '\n': strings.write_string(b, `\n`)
		case:
			if ch < 0x20 {
				fmt.sbprintf(b, `\u%04x`, ch)
			} else {
				strings.write_rune(b, ch)
			}
		}
	}
	strings.write_byte(b, '"')
}

GITIGNORE :: "build/\n.dagda/\n"

cmd_new :: proc(argv: []string) -> int {
	// Everything new allocates lives in one arena freed on every return.
	scratch: vmem.Arena
	if vmem.arena_init_growing(&scratch) != nil {
		return emit_error({command = "new"}, {"Io_Error", "io", "out of memory", ""})
	}
	defer vmem.arena_destroy(&scratch)
	context.allocator = vmem.arena_allocator(&scratch)
	args, json := strip_json(argv)
	r := Cli_Result{json = json, command = "new"}
	path, dagda_flag: string
	for i := 0; i < len(args); i += 1 {
		a := args[i]
		switch {
		case a == "--dagda" && i + 1 < len(args):
			i += 1
			dagda_flag = args[i]
		case a == "-h" || a == "--help":
			fmt.println(NEW_USAGE)
			return int(Exit_Code.Ok)
		case strings.has_prefix(a, "-"):
			return emit_error(r, {"Bad_Arguments", "arguments", fmt.tprintf("unknown option %s", a), NEW_USAGE})
		case len(path) == 0:
			path = a
		case:
			return emit_error(r, {"Bad_Arguments", "arguments", "one PATH only", NEW_USAGE})
		}
	}
	if len(path) == 0 {
		return emit_error(r, {"Bad_Arguments", "arguments", "PATH is missing", NEW_USAGE})
	}
	// The directory may not exist yet, so join rather than resolve.
	abs := path
	if !os.is_absolute_path(path) {
		cwd, cerr := os.get_working_directory(context.temp_allocator)
		if cerr != nil {
			return emit_error(r, {"Io_Error", "io", "cannot read the working directory", ""})
		}
		abs, _ = os.join_path({cwd, path}, context.temp_allocator)
	}
	abs, _ = os.clean_path(abs, context.temp_allocator)
	abs = strings.trim_right(abs, "/\\")
	name := abs[strings.last_index_any(abs, "/\\") + 1:]
	if !valid_app_name(name) {
		return emit_error(r, {"Bad_Arguments", "arguments", fmt.tprintf("%q is not a valid app name", name), "use a lowercase letter, then lowercase letters, digits and '-'"})
	}
	if os.exists(abs) {
		entries, _ := os.read_all_directory_by_path(abs, context.temp_allocator)
		if !os.is_dir(abs) || len(entries) > 0 {
			return emit_error(r, {"Project_Exists", "project", fmt.tprintf("%s already exists and is not an empty directory; nothing was written", abs), "choose a new directory"})
		}
	}
	root, rerr := find_dagda_root(dagda_flag, "", "", context.temp_allocator)
	if len(rerr) > 0 {
		return emit_error(r, {"No_Dagda", "toolchain", rerr, "pass --dagda PATH or set DAGDA_ROOT"})
	}
	v := Template_Values{
		name = name,
		ident = app_ident(name, context.temp_allocator),
		title = app_title(name, context.temp_allocator),
		dagda_ref = dagda_ref(root),
	}
	Out_File :: struct { rel: string, text: string }
	files := [?]Out_File{
		{MANIFEST_NAME, manifest_json(name, root, context.temp_allocator)},
		{"src/main.odin", render_template(TEMPLATE_MAIN, v, context.temp_allocator)},
		{"src/app_test.odin", render_template(TEMPLATE_TEST, v, context.temp_allocator)},
		{".github/workflows/ci.yml", render_template(TEMPLATE_CI, v, context.temp_allocator)},
		{"README.md", render_template(TEMPLATE_README, v, context.temp_allocator)},
		{".gitignore", GITIGNORE},
	}
	human := strings.builder_make(context.temp_allocator)
	written := strings.builder_make(context.temp_allocator)
	for f in files {
		p, _ := os.join_path({abs, f.rel}, context.temp_allocator)
		dir := p[:strings.last_index_any(p, "/\\")]
		_ = os.make_directory_all(dir) // an existing directory is fine
		if !os.is_dir(dir) || os.write_entire_file(p, transmute([]u8)f.text) != nil {
			return emit_error(r, {"Io_Error", "io", fmt.tprintf("cannot write %s", p), ""})
		}
		fmt.sbprintf(&human, "created %s\n", p)
		if strings.builder_len(written) > 0 { strings.write_byte(&written, ',') }
		strings.write_string(&written, json_string(f.rel))
	}
	fmt.sbprintf(&human, "\n%s is ready, built against Dagda at %s (%s).\n", name, root, v.dagda_ref)
	fmt.sbprintf(&human, "  cd %s\n  dagda dev\n", path)
	result := fmt.tprintf(`{{"project":%s,"name":%s,"dagda":%s,"dagda_ref":%s,"files":[%s]}}`,
		json_string(abs), json_string(name), json_string(root), json_string(v.dagda_ref), strings.to_string(written))
	return emit_ok(r, result, strings.to_string(human))
}
