package update

import "core:os"
import "core:path/filepath"
import "core:strings"
import "dagda:dagda/installer"

// Windows_Artifact is what a downloaded Windows update is (#428).
@(private)
Windows_Artifact :: enum {
	Not_PE,
	Dagda_Setup, // a Dagda setup.exe: PE + archive + DAGDASETUP footer
	Other_PE,    // any other installer, such as an Inno Setup setup.exe
}

// windows_artifact_kind tells a Dagda setup.exe from another installer by the
// payload footer, signed or not, with the installer engine's own reader.
@(private)
windows_artifact_kind :: proc(path: string) -> Windows_Artifact {
	f, err := os.open(path)
	if err != nil {
		return .Not_PE
	}
	defer os.close(f)
	magic: [2]u8
	n, _ := os.read_at(f, magic[:], 0)
	if n != 2 || magic != {'M', 'Z'} {
		return .Not_PE
	}
	if _, ferr := installer.find_footer_in_file(f); ferr == .None {
		return .Dagda_Setup
	}
	return .Other_PE
}

// UPDATE_DIR_PREFIX names the temporary download folders ensure_work_dir makes.
@(private)
UPDATE_DIR_PREFIX :: "dagda-update-"

// sweep_finished_update_dirs removes download folders under root that a Dagda
// setup.exe has finished with: it empties its own folder and writes
// installer.UPDATE_DONE_MARKER, but cannot delete the setup.exe it runs from.
// Folders without the marker belong to downloads still in use and are kept.
@(private)
sweep_finished_update_dirs :: proc(root: string) -> (removed: int) {
	if len(root) == 0 {
		return 0
	}
	entries, err := os.read_all_directory_by_path(root, context.temp_allocator)
	if err != nil {
		return 0
	}
	for e in entries {
		if e.type != .Directory || !strings.has_prefix(e.name, UPDATE_DIR_PREFIX) {
			continue
		}
		marker, _ := filepath.join({e.fullpath, installer.UPDATE_DONE_MARKER}, context.temp_allocator)
		if !os.is_file(marker) {
			continue
		}
		// The marker goes last: while setup.exe still runs, its file cannot
		// be deleted on Windows, and the folder must stay marked for later.
		inner, ierr := os.read_all_directory_by_path(e.fullpath, context.temp_allocator)
		if ierr != nil {
			continue
		}
		all_gone := true
		for f in inner {
			if f.name == installer.UPDATE_DONE_MARKER {
				continue
			}
			if os.remove_all(f.fullpath) != nil {
				all_gone = false
			}
		}
		if all_gone && os.remove_all(e.fullpath) == nil {
			removed += 1
		}
	}
	return removed
}

// windows_command_line joins args the way CommandLineToArgvW splits them:
// an argument with a space, tab or quote (or an empty one) is quoted, and
// backslashes are doubled only where they precede a quote.
@(private)
windows_command_line :: proc(args: []string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	for a, i in args {
		if i > 0 {
			strings.write_byte(&b, ' ')
		}
		if len(a) > 0 && strings.index_any(a, " \t\"") < 0 {
			strings.write_string(&b, a)
			continue
		}
		strings.write_byte(&b, '"')
		slashes := 0
		for j in 0 ..< len(a) {
			c := a[j]
			switch c {
			case '\\':
				slashes += 1
			case '"':
				for _ in 0 ..< slashes * 2 + 1 {
					strings.write_byte(&b, '\\')
				}
				strings.write_byte(&b, '"')
				slashes = 0
			case:
				for _ in 0 ..< slashes {
					strings.write_byte(&b, '\\')
				}
				strings.write_byte(&b, c)
				slashes = 0
			}
		}
		for _ in 0 ..< slashes * 2 {
			strings.write_byte(&b, '\\')
		}
		strings.write_byte(&b, '"')
	}
	return strings.to_string(b)
}
