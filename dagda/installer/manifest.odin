package installer

import "core:encoding/json"
import "core:strconv"
import "core:strings"

// Install_Manifest is parsed from install.json (entry 0 of the archive, and
// also stored in the installed folder as .dagda-install.json for uninstall).
MANIFEST_FORMAT :: 1
OWNED_FILES_LIST :: ".dagda-installed-files"
INSTALLED_MANIFEST_FILE :: ".dagda-install.json"

Document_Type :: struct {
	name:           string,
	mime:           string,
	extensions:     []string,
	// true: register the app under "Open with" for these extensions without
	// making it their default. Absent (older install.json) means false.
	open_with_only: bool,
}

URL_Scheme :: struct {
	scheme: string,
	name:   string,
}

Install_Manifest :: struct {
	format:            int,
	id:                string,
	name:              string,
	version:           string,
	publisher:         string,
	executable:        string, // e.g. "counter.exe"
	icon:              string, // e.g. "counter.ico"
	app_id:            string, // Windows GUID in braces, e.g. "{...}"
	opens_files:       bool,
	estimated_size_kb: u32,
	document_types:    []Document_Type,
	url_schemes:       []URL_Scheme,
	owned_files:       []string, // relative Windows paths ('\' separated)
}

Manifest_Error :: enum {
	None,
	Invalid_JSON,
	Unsupported_Format,
	Missing_Field,
	Unsafe_Path,
}

install_manifest_destroy :: proc(m: ^Install_Manifest, allocator := context.allocator) {
	delete(m.id, allocator)
	delete(m.name, allocator)
	delete(m.version, allocator)
	delete(m.publisher, allocator)
	delete(m.executable, allocator)
	delete(m.icon, allocator)
	delete(m.app_id, allocator)
	for d in m.document_types {
		delete(d.name, allocator)
		delete(d.mime, allocator)
		for ext in d.extensions {
			delete(ext, allocator)
		}
		delete(d.extensions, allocator)
	}
	delete(m.document_types, allocator)
	for u in m.url_schemes {
		delete(u.scheme, allocator)
		delete(u.name, allocator)
	}
	delete(m.url_schemes, allocator)
	for f in m.owned_files {
		delete(f, allocator)
	}
	delete(m.owned_files, allocator)
	m^ = {}
}

parse_install_manifest :: proc(data: []u8, allocator := context.allocator) -> (m: Install_Manifest, err: Manifest_Error) {
	if jerr := json.unmarshal(data, &m, allocator = allocator); jerr != nil {
		return {}, .Invalid_JSON
	}
	if m.format != MANIFEST_FORMAT {
		install_manifest_destroy(&m, allocator)
		return {}, .Unsupported_Format
	}
	if len(m.id) == 0 || len(m.name) == 0 || len(m.version) == 0 ||
	   len(m.executable) == 0 || len(m.app_id) == 0 {
		install_manifest_destroy(&m, allocator)
		return {}, .Missing_Field
	}
	if !safe_relative_path(m.executable) || (len(m.icon) > 0 && !safe_relative_path(m.icon)) {
		install_manifest_destroy(&m, allocator)
		return {}, .Unsafe_Path
	}
	for f in m.owned_files {
		if !safe_relative_path(f) {
			install_manifest_destroy(&m, allocator)
			return {}, .Unsafe_Path
		}
	}
	return m, .None
}

// safe_relative_path checks whether a Windows relative path from
// .dagda-installed-files is safe to join onto the install directory.
// The same rules the Inno Setup installers of v0.29.0 and earlier applied,
// so the list in an Inno install being taken over (#428) reads the same:
//   - non-empty
//   - no ".." anywhere
//   - no ":" (drive letters or alternate data streams)
//   - no "/" (forward slashes)
//   - does not start with "\" (rooted or UNC path)
//   - no NUL byte
safe_relative_path :: proc(p: string) -> bool {
	if len(p) == 0 {
		return false
	}
	if p[0] == '\\' {
		return false
	}
	if strings.contains(p, "..") {
		return false
	}
	for i in 0 ..< len(p) {
		switch p[i] {
		case ':', '/', 0:
			return false
		}
	}
	return true
}

// safe_archive_path checks an archive entry path (which uses '/' separators).
safe_archive_path :: proc(p: string) -> bool {
	if len(p) == 0 || p[0] == '/' || p[0] == '\\' || p[len(p) - 1] == '/' {
		return false
	}
	if strings.contains(p, "..") {
		return false
	}
	for i in 0 ..< len(p) {
		switch p[i] {
		case ':', '\\', 0:
			return false
		}
	}
	return true
}

// Semver comparison (MAJOR.MINOR.PATCH[-PRERELEASE]), matching dagda/update.
Semver :: struct {
	major:      u64,
	minor:      u64,
	patch:      u64,
	prerelease: string,
}

parse_semver :: proc(s: string) -> (v: Semver, ok: bool) {
	core := s
	if dash := strings.index_byte(s, '-'); dash >= 0 {
		core = s[:dash]
		v.prerelease = s[dash + 1:]
		if len(v.prerelease) == 0 {
			return {}, false
		}
	}
	d1 := strings.index_byte(core, '.')
	if d1 <= 0 {
		return {}, false
	}
	rest := core[d1 + 1:]
	d2 := strings.index_byte(rest, '.')
	if d2 <= 0 || d2 + 1 >= len(rest) {
		return {}, false
	}
	maj, ok1 := strconv.parse_u64_of_base(core[:d1], 10)
	min_v, ok2 := strconv.parse_u64_of_base(rest[:d2], 10)
	pat, ok3 := strconv.parse_u64_of_base(rest[d2 + 1:], 10)
	if !ok1 || !ok2 || !ok3 {
		return {}, false
	}
	v.major = maj
	v.minor = min_v
	v.patch = pat
	return v, true
}

// compare_versions returns -1 if a < b, 0 if a == b, +1 if a > b.
compare_versions :: proc(a_str, b_str: string) -> (cmp: int, ok: bool) {
	a, ok_a := parse_semver(a_str)
	b, ok_b := parse_semver(b_str)
	if !ok_a || !ok_b {
		return 0, false
	}
	if a.major != b.major {
		return a.major < b.major ? -1 : 1, true
	}
	if a.minor != b.minor {
		return a.minor < b.minor ? -1 : 1, true
	}
	if a.patch != b.patch {
		return a.patch < b.patch ? -1 : 1, true
	}
	// Release > prerelease.
	if len(a.prerelease) == 0 && len(b.prerelease) == 0 {
		return 0, true
	}
	if len(a.prerelease) == 0 {
		return 1, true
	}
	if len(b.prerelease) == 0 {
		return -1, true
	}
	// Compare dot-separated prerelease identifiers.
	ar := a.prerelease
	br := b.prerelease
	for len(ar) > 0 && len(br) > 0 {
		ai, bi: string
		if idx := strings.index_byte(ar, '.'); idx >= 0 {
			ai = ar[:idx]
			ar = ar[idx + 1:]
		} else {
			ai = ar
			ar = ""
		}
		if idx := strings.index_byte(br, '.'); idx >= 0 {
			bi = br[:idx]
			br = br[idx + 1:]
		} else {
			bi = br
			br = ""
		}
		if ai == bi {
			continue
		}
		an, a_num := strconv.parse_u64_of_base(ai, 10)
		bn, b_num := strconv.parse_u64_of_base(bi, 10)
		if a_num && b_num {
			return an < bn ? -1 : 1, true
		}
		if a_num != b_num {
			return a_num ? -1 : 1, true
		}
		return ai < bi ? -1 : 1, true
	}
	if len(ar) == 0 && len(br) == 0 {
		return 0, true
	}
	return len(ar) < len(br) ? -1 : 1, true
}
