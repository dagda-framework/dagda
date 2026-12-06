package driver

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"

// App registry (#148). An app that opens a driver socket writes one record,
// <pid>.json, into a per-user runtime directory, so the dagda CLI can list
// running apps and pick one by pid, app name or window title without being
// told the socket path. The record is removed when the server stops; records
// whose process is gone are ignored (and removed) by readers.
//
// Directory, first that applies:
//   $DAGDA_RUNTIME_DIR                      (as given; tests use a private one)
//   $XDG_RUNTIME_DIR/dagda                  (Linux and other XDG systems)
//   <temp>/dagda-<uid>                      (other POSIX, e.g. macOS's per-user TMPDIR)
//   <temp>\dagda                            (Windows, the per-user %TEMP%)
// On POSIX the directory is created 0700 and must be a real directory owned
// by the user with no group or other access; otherwise the registry is
// unavailable and the app runs unlisted. Records never contain a token: an
// app with authentication is listed with "auth":true and a client must be
// given its token file.

REGISTRY_FORMAT :: "dagda-app/1"

Registry_Record :: struct {
	pid:        int,
	app:        string, // executable base name without extension
	title:      string, // main window title
	exe:        string, // absolute executable path, when known
	socket:     string, // absolute socket path
	started_ms: i64,    // Unix time in milliseconds
	auth:       bool,   // the server requires a token
}

registry_record_destroy :: proc(r: ^Registry_Record, allocator := context.allocator) {
	delete(r.app, allocator)
	delete(r.title, allocator)
	delete(r.exe, allocator)
	delete(r.socket, allocator)
	r^ = {}
}

// registry_dir returns the registry directory path (allocated), creating and
// checking it when create is set. ok is false when no safe directory exists.
registry_dir :: proc(create: bool, allocator := context.allocator) -> (dir: string, ok: bool) {
	if v, found := os.lookup_env_alloc("DAGDA_RUNTIME_DIR", allocator); found && len(v) > 0 {
		dir = v
	} else {
		if found {
			delete(v, allocator)
		}
		dir, ok = registry_default_dir(allocator)
		if !ok {
			return "", false
		}
	}
	if !registry_dir_safe(dir, create) {
		delete(dir, allocator)
		return "", false
	}
	return dir, true
}

// registry_socket_path is the socket path an app started with --driver uses:
// <registry dir>/<pid>.sock.
registry_socket_path :: proc(pid: int, allocator := context.allocator) -> (path: string, ok: bool) {
	dir, has := registry_dir(true, context.temp_allocator)
	if !has {
		return "", false
	}
	p, err := filepath.join({dir, fmt.tprintf("%d.sock", pid)}, allocator)
	return p, err == nil
}

@(private = "file")
registry_record_path :: proc(dir: string, pid: int, suffix: string) -> string {
	p, _ := filepath.join({dir, fmt.tprintf("%d%s", pid, suffix)}, context.temp_allocator)
	return p
}

registry_write_json :: proc(b: ^strings.Builder, r: Registry_Record) {
	strings.write_string(b, `{"format":`)
	write_json_string(b, REGISTRY_FORMAT)
	fmt.sbprintf(b, `,"pid":%d,"app":`, r.pid)
	write_json_string(b, r.app)
	strings.write_string(b, `,"title":`)
	write_json_string(b, r.title)
	strings.write_string(b, `,"exe":`)
	write_json_string(b, r.exe)
	strings.write_string(b, `,"socket":`)
	write_json_string(b, r.socket)
	fmt.sbprintf(b, `,"started_ms":%d,"auth":%v}`, r.started_ms, r.auth)
}

// registry_register writes r's record atomically (a private temp file renamed
// into place). It returns false, and writes nothing, when the registry is
// unavailable.
registry_register :: proc(r: Registry_Record) -> bool {
	dir, ok := registry_dir(true, context.temp_allocator)
	if !ok {
		return false
	}
	b: strings.Builder
	strings.builder_init(&b, context.temp_allocator)
	registry_write_json(&b, r)
	strings.write_byte(&b, '\n')
	final := registry_record_path(dir, r.pid, ".json")
	tmp := registry_record_path(dir, r.pid, ".json.tmp")
	_ = os.remove(tmp)
	if !registry_write_private(tmp, b.buf[:]) {
		_ = os.remove(tmp)
		return false
	}
	if os.rename(tmp, final) != nil {
		_ = os.remove(tmp)
		return false
	}
	return true
}

// registry_unregister removes pid's record if it still names socket (a later
// process that reused the pid keeps its own record).
registry_unregister :: proc(pid: int, socket: string) {
	// Runs during shutdown, after the host's temp allocator may be gone:
	// everything here uses the general allocator and frees it.
	dir, ok := registry_dir(false, context.allocator)
	if !ok {
		return
	}
	defer delete(dir)
	name := fmt.aprintf("%d.json", pid)
	defer delete(name)
	path, err := filepath.join({dir, name}, context.allocator)
	if err != nil {
		return
	}
	defer delete(path)
	rec, has := registry_read_record(path, context.allocator, context.allocator)
	defer if has { registry_record_destroy(&rec) }
	if !has || rec.pid != pid || rec.socket != socket {
		return
	}
	_ = os.remove(path)
}

// registry_read_record parses one record file. ok is false for anything that
// is not a well-formed record of this format.
registry_read_record :: proc(path: string, allocator := context.allocator, scratch := context.temp_allocator) -> (r: Registry_Record, ok: bool) {
	data, err := os.read_entire_file_from_path(path, scratch)
	if err != nil {
		return {}, false
	}
	defer delete(data, scratch)
	if len(data) > 64 * 1024 {
		return {}, false
	}
	value, jerr := json.parse(data, parse_integers = true, allocator = scratch)
	defer json.destroy_value(value, scratch)
	if jerr != nil {
		return {}, false
	}
	obj, is_obj := value.(json.Object)
	if !is_obj {
		return {}, false
	}
	format, _ := obj["format"].(json.String)
	if string(format) != REGISTRY_FORMAT {
		return {}, false
	}
	pid, has_pid := obj["pid"].(json.Integer)
	socket, has_socket := obj["socket"].(json.String)
	if !has_pid || pid <= 0 || !has_socket || len(socket) == 0 {
		return {}, false
	}
	app, _ := obj["app"].(json.String)
	title, _ := obj["title"].(json.String)
	exe, _ := obj["exe"].(json.String)
	started, _ := obj["started_ms"].(json.Integer)
	auth, _ := obj["auth"].(json.Boolean)
	r = Registry_Record{
		pid        = int(pid),
		app        = strings.clone(string(app), allocator),
		title      = strings.clone(string(title), allocator),
		exe        = strings.clone(string(exe), allocator),
		socket     = strings.clone(string(socket), allocator),
		started_ms = i64(started),
		auth       = bool(auth),
	}
	return r, true
}

// registry_list returns the records of live processes, oldest first. A
// <pid>.json or <pid>.json.tmp whose process is gone is removed, whatever it
// holds. ok is false when there is no registry
// directory (then nothing is registered).
registry_list :: proc(allocator := context.allocator) -> (records: [dynamic]Registry_Record, ok: bool) {
	records = make([dynamic]Registry_Record, 0, 4, allocator)
	dir, has := registry_dir(false, context.temp_allocator)
	if !has {
		return records, false
	}
	infos, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil {
		return records, false
	}
	for fi in infos {
		// Only <pid>.json (and a <pid>.json.tmp left by a crash during
		// registration) belong to the registry; anything else is left alone.
		stem := fi.name
		is_tmp := false
		if strings.has_suffix(stem, ".json.tmp") {
			stem, is_tmp = stem[:len(stem) - len(".json.tmp")], true
		} else if strings.has_suffix(stem, ".json") {
			stem = stem[:len(stem) - len(".json")]
		} else {
			continue
		}
		pid, pid_ok := strconv.parse_int(stem, 10)
		if !pid_ok || pid <= 0 || fmt.tprintf("%d", pid) != stem {
			continue
		}
		path, _ := filepath.join({dir, fi.name}, context.temp_allocator)
		if !process_alive(pid) {
			// The app is gone (crashed or killed): drop what it left,
			// whatever its content.
			_ = os.remove(path)
			continue
		}
		if is_tmp {
			continue
		}
		rec, good := registry_read_record(path, allocator)
		if !good {
			continue
		}
		if rec.pid != pid {
			registry_record_destroy(&rec, allocator)
			continue
		}
		append(&records, rec)
	}
	// Oldest first (insertion sort; a handful of apps).
	for i in 1 ..< len(records) {
		for j := i; j > 0 && records[j - 1].started_ms > records[j].started_ms; j -= 1 {
			records[j - 1], records[j] = records[j], records[j - 1]
		}
	}
	return records, true
}

// process_alive reports whether a process with pid exists.
process_alive :: proc(pid: int) -> bool {
	if pid <= 0 {
		return false
	}
	return process_exists(pid)
}

// app_name_of_exe is an executable path's base name without its extension.
app_name_of_exe :: proc(exe: string) -> string {
	base := filepath.base(exe)
	if strings.has_suffix(strings.to_lower(base, context.temp_allocator), ".exe") {
		base = base[:len(base) - 4]
	}
	return base
}
