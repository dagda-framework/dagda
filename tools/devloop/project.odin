// Package devloop implements `dagda new` and `dagda dev` (#152).
//
// project.odin is the build model shared with the CLI (#148) and the stale
// build check (#167): the project manifest, the Dagda checkout and its
// pinned compiler, the source fingerprint, and the build command.
package devloop

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"

MANIFEST_NAME :: "dagda.json"
MANIFEST_FORMAT :: 1

// dagda.json at the project root:
//
//	{"format": 1, "name": "my-app", "package": "src", "dagda": "/path/to/dagda"}
//
// `package` is the Odin package directory, relative to the project root.
// `dagda` is the Dagda checkout to build against, absolute or relative to
// the project root; DAGDA_ROOT or --dagda overrides it.
Manifest :: struct {
	format:  int `json:"format"`,
	name:    string `json:"name"`,
	pkg:     string `json:"package"`,
	dagda:   string `json:"dagda"`,
}

Project :: struct {
	dir:      string, // absolute project root (holds dagda.json)
	manifest: Manifest,
	pkg_dir:  string, // absolute Odin package directory
}

Toolchain :: struct {
	dagda_root: string, // absolute Dagda checkout
	compiler:   string, // absolute path of the pinned odin executable
	version:    string, // pinned version from dagda.lock
}

// Finds dagda.json in start or the nearest directory above it.
find_project :: proc(start: string, allocator := context.allocator) -> (p: Project, err: string) {
	context.allocator = allocator
	dir, aerr := os.get_absolute_path(start, allocator)
	if aerr != nil {
		return {}, fmt.aprintf("cannot resolve %s", start)
	}
	for {
		path, _ := os.join_path({dir, MANIFEST_NAME}, context.temp_allocator)
		if os.exists(path) {
			data, rerr := os.read_entire_file(path, context.temp_allocator)
			if rerr != nil {
				return {}, fmt.aprintf("cannot read %s", path)
			}
			m: Manifest
			if json.unmarshal(data, &m) != nil || m.format != MANIFEST_FORMAT || len(m.name) == 0 || len(m.pkg) == 0 {
				return {}, fmt.aprintf("%s is not a format %d Dagda manifest with name and package", path, MANIFEST_FORMAT)
			}
			p.dir = dir
			p.manifest = m
			p.pkg_dir, _ = os.join_path({dir, m.pkg}, allocator)
			if !os.is_dir(p.pkg_dir) {
				return {}, fmt.aprintf("package directory %s does not exist", p.pkg_dir)
			}
			return p, ""
		}
		parent := parent_dir(dir)
		if parent == dir {
			return {}, fmt.aprintf("no %s in %s or any directory above it; run `dagda new NAME` first", MANIFEST_NAME, start)
		}
		dir = parent
	}
}

@(private)
parent_dir :: proc(dir: string) -> string {
	d := strings.trim_right(dir, "/\\")
	i := strings.last_index_any(d, "/\\")
	if i < 0 {
		return dir
	}
	if i == 0 {
		return dir[:1]
	}
	when ODIN_OS == .Windows {
		if i == 2 && len(d) >= 2 && d[1] == ':' {
			return dir[:3]
		}
	}
	return d[:i]
}

// Platform key used by dagda.lock.
lock_platform :: proc() -> string {
	when ODIN_OS == .Windows {
		return "windows-amd64"
	} else when ODIN_OS == .Darwin {
		return "macos-arm64"
	} else {
		return "linux-amd64"
	}
}

// True when dir is a Dagda checkout (has dagda.lock and dagda/sdlhost).
is_dagda_root :: proc(dir: string) -> bool {
	lock, _ := os.join_path({dir, "dagda.lock"}, context.temp_allocator)
	host, _ := os.join_path({dir, "dagda", "sdlhost"}, context.temp_allocator)
	return os.exists(lock) && os.is_dir(host)
}

// Finds the Dagda checkout: explicit (--dagda), then DAGDA_ROOT, then the
// manifest's `dagda` (relative to project_dir), then the checkout the running
// CLI was built in (its executable sits in <root>/build).
find_dagda_root :: proc(explicit: string, project_dir: string, manifest_dagda: string, allocator := context.allocator) -> (root: string, err: string) {
	candidates: [dynamic]string
	candidates.allocator = context.temp_allocator
	if len(explicit) > 0 {
		append(&candidates, explicit)
	} else {
		if env, ok := os.lookup_env("DAGDA_ROOT", context.temp_allocator); ok && len(env) > 0 {
			append(&candidates, env)
		} else if len(manifest_dagda) > 0 {
			if os.is_absolute_path(manifest_dagda) || len(project_dir) == 0 {
				append(&candidates, manifest_dagda)
			} else {
				p, _ := os.join_path({project_dir, manifest_dagda}, context.temp_allocator)
				append(&candidates, p)
			}
		} else if exe_dir, eerr := os.get_executable_directory(context.temp_allocator); eerr == nil {
			append(&candidates, parent_dir(exe_dir))
		}
	}
	for c in candidates {
		abs, aerr := os.get_absolute_path(c, context.temp_allocator)
		if aerr == nil && is_dagda_root(abs) {
			return strings.clone(abs, allocator), ""
		}
	}
	if len(candidates) == 0 {
		return "", strings.clone("cannot find a Dagda checkout; pass --dagda PATH or set DAGDA_ROOT", allocator)
	}
	return "", fmt.aprintf("%s is not a Dagda checkout (no dagda.lock and dagda/sdlhost); pass --dagda PATH or set DAGDA_ROOT", candidates[0], allocator = allocator)
}

// Resolves the pinned compiler of a Dagda checkout from dagda.lock. It does
// not download anything: a missing compiler is reported with the setup command.
find_toolchain :: proc(dagda_root: string, allocator := context.allocator) -> (tc: Toolchain, err: string) {
	Lock_Entry :: struct {
		version: string `json:"version"`,
	}
	Lock :: struct {
		odin:      Lock_Entry `json:"odin"`,
		platforms: map[string]Lock_Entry `json:"platforms"`,
	}
	lock_path, _ := os.join_path({dagda_root, "dagda.lock"}, context.temp_allocator)
	data, rerr := os.read_entire_file(lock_path, context.temp_allocator)
	if rerr != nil {
		return {}, fmt.aprintf("cannot read %s", lock_path, allocator = allocator)
	}
	lock: Lock
	if json.unmarshal(data, &lock, allocator = context.temp_allocator) != nil {
		return {}, fmt.aprintf("%s is not valid JSON", lock_path, allocator = allocator)
	}
	version := lock.odin.version
	if e, ok := lock.platforms[lock_platform()]; ok && len(e.version) > 0 {
		version = e.version
	}
	if len(version) == 0 {
		return {}, fmt.aprintf("%s pins no Odin version", lock_path, allocator = allocator)
	}
	exe_name := ODIN_OS == .Windows ? "odin.exe" : "odin"
	compiler, _ := os.join_path({dagda_root, ".tools", strings.concatenate({"odin-", version}, context.temp_allocator), exe_name}, allocator)
	if !os.exists(compiler) {
		setup := ODIN_OS == .Windows ? "scripts\\setup-odin.ps1" : "bash scripts/setup-odin.sh"
		return {}, fmt.aprintf("Dagda's pinned Odin %s is not installed at %s. Run in %s: %s", version, compiler, dagda_root, setup, allocator = allocator)
	}
	return {dagda_root = strings.clone(dagda_root, allocator), compiler = compiler, version = strings.clone(version, allocator)}, ""
}

// The app's sources, shared by source_fingerprint (#167) and the dev
// watcher so they always agree: every .odin file under the package
// directory, recursively, so app-owned packages nested in it (src/model,
// imported by src/main.odin) count. Skipped: directories whose name starts
// with '.' (.git, .dagda, editor and tool caches) or is "build", so a build's
// own output can never look like a change. Nothing outside the package
// directory is read: not the Dagda checkout, not the compiler's libraries.
Source_File :: struct {
	rel:      string, // path relative to the package directory, '/' separated
	fullpath: string,
	size:     i64,
	mtime:    time.Time,
}

SOURCE_MAX_DEPTH :: 16

source_dir_skipped :: proc(name: string) -> bool {
	return strings.has_prefix(name, ".") || name == "build"
}

// The sources under pkg_dir, sorted by rel in byte order. Fails closed: nil
// if any directory in the tree cannot be read, or if app directories nest
// deeper than SOURCE_MAX_DEPTH, so nothing is ever reported for an
// incomplete set (the fingerprint is then "", which never matches a build).
source_files :: proc(pkg_dir: string, allocator := context.allocator) -> []Source_File {
	out := make([dynamic]Source_File, allocator)
	if !collect_sources(pkg_dir, "", 0, &out, allocator) {
		for f in out {
			delete(f.rel, allocator)
			delete(f.fullpath, allocator)
		}
		delete(out)
		return nil
	}
	slice.sort_by(out[:], proc(a, b: Source_File) -> bool { return a.rel < b.rel })
	return out[:]
}

@(private)
collect_sources :: proc(dir: string, rel_dir: string, depth: int, out: ^[dynamic]Source_File, allocator: runtime.Allocator) -> bool {
	all, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil {
		return false
	}
	for f in all {
		rel := len(rel_dir) == 0 ? f.name : strings.concatenate({rel_dir, "/", f.name}, context.temp_allocator)
		#partial switch f.type {
		case .Regular:
			if strings.has_suffix(f.name, ".odin") {
				append(out, Source_File{strings.clone(rel, allocator), strings.clone(f.fullpath, allocator), f.size, f.modification_time})
			}
		case .Directory:
			if source_dir_skipped(f.name) {
				continue
			}
			if depth + 1 > SOURCE_MAX_DEPTH || !collect_sources(f.fullpath, rel, depth + 1, out, allocator) {
				return false
			}
		}
	}
	return true
}

// source_fingerprint hashes the app's sources (source_files): for each file
// in order, its '/'-separated path relative to pkg_dir, NUL, its contents,
// NUL. Content only: touching a file without changing it keeps the
// fingerprint. Pure: it reads the files and nothing else. Returns "fnv1a64:"
// and 16 lowercase hex digits, or "" when pkg_dir cannot be read.
source_fingerprint :: proc(pkg_dir: string, allocator := context.allocator) -> string {
	files := source_files(pkg_dir, context.temp_allocator)
	if files == nil {
		return ""
	}
	h: u64 = 0xcbf29ce484222325
	for f in files {
		data, err := os.read_entire_file(f.fullpath, context.temp_allocator)
		if err != nil {
			return ""
		}
		h = fnv1a64_update(h, transmute([]u8)f.rel)
		h = fnv1a64_update(h, {0})
		h = fnv1a64_update(h, data)
		h = fnv1a64_update(h, {0})
	}
	return fmt.aprintf("fnv1a64:%016x", h, allocator = allocator)
}

@(private)
fnv1a64_update :: proc(h: u64, data: []u8) -> u64 {
	h := h
	for b in data {
		h ~= u64(b)
		h *= 0x100000001b3
	}
	return h
}

// Build command for a package. Given a fingerprint, the build also gets it,
// the package directory and the Dagda checkout as defines
// (DAGDA_SOURCE_FINGERPRINT, DAGDA_SOURCE_DIR, DAGDA_BUILD_ROOT), so the
// stale-build check (#167) can compare and print the exact rebuild command.
build_command :: proc(tc: Toolchain, pkg_dir: string, out: string, fingerprint: string, allocator := context.allocator) -> []string {
	cmd := make([dynamic]string, allocator)
	append(&cmd, tc.compiler, "build", pkg_dir,
		fmt.aprintf("-collection:dagda=%s", tc.dagda_root, allocator = allocator),
		fmt.aprintf("-out:%s", out, allocator = allocator))
	if len(fingerprint) > 0 {
		append(&cmd,
			fmt.aprintf("-define:DAGDA_SOURCE_FINGERPRINT=%s", fingerprint, allocator = allocator),
			fmt.aprintf("-define:DAGDA_SOURCE_DIR=%s", pkg_dir, allocator = allocator),
			fmt.aprintf("-define:DAGDA_BUILD_ROOT=%s", tc.dagda_root, allocator = allocator))
	}
	return cmd[:]
}

Dev_Build_Options :: struct {
	opt:    string, // e.g. "none", "minimal", "size", "speed"; empty keeps Odin default
	linker: string, // e.g. "lld"; empty keeps Odin default
}

// dev_build_command builds the Odin command used by `dagda dev`, preserving
// all source-fingerprint defines while applying the dev build profile.
dev_build_command :: proc(tc: Toolchain, pkg_dir: string, out: string, fingerprint: string, dev_opts: Dev_Build_Options, allocator := context.allocator) -> []string {
	base := build_command(tc, pkg_dir, out, fingerprint, context.temp_allocator)
	cmd := make([dynamic]string, 0, len(base) + 2, allocator)
	for a in base {
		append(&cmd, strings.clone(a, allocator))
	}
	if len(dev_opts.opt) > 0 {
		append(&cmd, fmt.aprintf("-o:%s", dev_opts.opt, allocator = allocator))
	}
	if len(dev_opts.linker) > 0 {
		append(&cmd, fmt.aprintf("-linker:%s", dev_opts.linker, allocator = allocator))
	}
	return cmd[:]
}

// detect_dev_linker checks whether a fast linker (ld.lld on Linux) is
// installed on PATH so `dagda dev` can use it automatically without requiring
// extra configuration, falling back to Odin's default linker when absent.
detect_dev_linker :: proc() -> string {
	when ODIN_OS == .Linux {
		path_env, ok := os.lookup_env("PATH", context.temp_allocator)
		if !ok || len(path_env) == 0 {
			return ""
		}
		for dir in strings.split_iterator(&path_env, ":") {
			if len(dir) == 0 {
				continue
			}
			cand, _ := os.join_path({dir, "ld.lld"}, context.temp_allocator)
			if info, err := os.stat(cand, context.temp_allocator); err == nil && info.type == .Regular {
				return "lld"
			}
		}
	}
	return ""
}

// Quotes a command for the local shell, so it can be pasted and run:
// POSIX sh single quotes (' written as '\''), or on Windows the
// CommandLineToArgvW rules (double quotes; backslashes doubled only before a
// quote; " written as \"). Arguments of only safe characters stay bare.
command_line :: proc(cmd: []string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	for arg, i in cmd {
		if i > 0 {
			strings.write_byte(&b, ' ')
		}
		when ODIN_OS == .Windows {
			quote_windows(&b, arg)
		} else {
			quote_posix(&b, arg)
		}
	}
	return strings.to_string(b)
}

@(private)
shell_safe :: proc(arg: string) -> bool {
	if len(arg) == 0 {
		return false
	}
	for ch in arg {
		switch ch {
		case 'A' ..= 'Z', 'a' ..= 'z', '0' ..= '9', '_', '.', '/', ':', '=', '@', '%', '+', ',', '-':
		case '\\':
			when ODIN_OS != .Windows { return false }
		case:
			return false
		}
	}
	return true
}

quote_posix :: proc(b: ^strings.Builder, arg: string) {
	if shell_safe(arg) {
		strings.write_string(b, arg)
		return
	}
	strings.write_byte(b, '\'')
	for ch in arg {
		if ch == '\'' {
			strings.write_string(b, `'\''`)
		} else {
			strings.write_rune(b, ch)
		}
	}
	strings.write_byte(b, '\'')
}

quote_windows :: proc(b: ^strings.Builder, arg: string) {
	if shell_safe(arg) {
		strings.write_string(b, arg)
		return
	}
	strings.write_byte(b, '"')
	slashes := 0
	for ch in arg {
		switch ch {
		case '\\':
			slashes += 1
		case '"':
			for _ in 0 ..< slashes * 2 + 1 { strings.write_byte(b, '\\') }
			strings.write_byte(b, '"')
			slashes = 0
		case:
			for _ in 0 ..< slashes { strings.write_byte(b, '\\') }
			slashes = 0
			strings.write_rune(b, ch)
		}
	}
	for _ in 0 ..< slashes * 2 { strings.write_byte(b, '\\') }
	strings.write_byte(b, '"')
}
