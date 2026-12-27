#+test
package update

import "core:encoding/endian"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:testing"
import "dagda:dagda/installer"

// fake_pe is the smallest PE header installer.find_footer_in_file accepts:
// MZ, a PE signature at 0x80 and a PE32+ optional header whose security
// directory (the Authenticode table) is at cert_offset.
@(private = "file")
fake_pe :: proc(size: int, cert_offset, cert_size: u32) -> [dynamic]u8 {
	buf := make([dynamic]u8, size)
	buf[0], buf[1] = 'M', 'Z'
	pe := 0x80
	endian.put_u32(buf[0x3C:0x40], .Little, u32(pe))
	buf[pe], buf[pe + 1] = 'P', 'E'
	endian.put_u16(buf[pe + 20:pe + 22], .Little, 240)
	opt := pe + 24
	endian.put_u16(buf[opt:opt + 2], .Little, 0x20B)
	dd := opt + 112
	endian.put_u32(buf[dd - 4:dd], .Little, 16)
	sec := dd + 4 * 8
	endian.put_u32(buf[sec:sec + 4], .Little, cert_offset)
	endian.put_u32(buf[sec + 4:sec + 8], .Little, cert_size)
	return buf
}

@(private = "file")
append_payload :: proc(img: ^[dynamic]u8) {
	archive := "fake-archive"
	off := u64(len(img))
	append(img, ..transmute([]u8)archive)
	ft: [installer.FOOTER_SIZE]u8
	installer.encode_footer({archive_offset = off, archive_length = u64(len(archive))}, &ft)
	append(img, ..ft[:])
}

@(private = "file")
write_tmp :: proc(t: ^testing.T, dir, name: string, data: []u8) -> string {
	path, _ := filepath.join({dir, name}, context.temp_allocator)
	testing.expect(t, os.write_entire_file(path, data) == nil)
	return path
}

@(test)
test_windows_artifact_kind_by_footer :: proc(t: ^testing.T) {
	dir, err := os.make_directory_temp("", "dagda-artifact-test-*", context.temp_allocator)
	testing.expect(t, err == nil)
	defer os.remove_all(dir)

	// Unsigned Dagda setup.exe: stub, archive, footer.
	unsigned := fake_pe(512, 0, 0)
	defer delete(unsigned)
	append_payload(&unsigned)
	testing.expect_value(t, windows_artifact_kind(write_tmp(t, dir, "dagda.exe", unsigned[:])), Windows_Artifact.Dagda_Setup)

	// Signed: the Authenticode table follows the footer, after up to 7 bytes
	// of padding.
	signed := fake_pe(512, 0, 0)
	defer delete(signed)
	append_payload(&signed)
	for _ in 0 ..< 4 {
		append(&signed, 0)
	}
	cert := len(signed)
	for _ in 0 ..< 64 {
		append(&signed, 0xAB)
	}
	sec := 0x80 + 24 + 112 + 4 * 8
	endian.put_u32(signed[sec:sec + 4], .Little, u32(cert))
	endian.put_u32(signed[sec + 4:sec + 8], .Little, 64)
	testing.expect_value(t, windows_artifact_kind(write_tmp(t, dir, "signed.exe", signed[:])), Windows_Artifact.Dagda_Setup)

	// Any other installer is a PE with no footer, and is refused.
	other := fake_pe(4096, 0, 0)
	defer delete(other)
	testing.expect_value(t, windows_artifact_kind(write_tmp(t, dir, "other.exe", other[:])), Windows_Artifact.Other_PE)

	testing.expect_value(t, windows_artifact_kind(write_tmp(t, dir, "notes.txt", transmute([]u8)string("not an installer"))), Windows_Artifact.Not_PE)
	testing.expect_value(t, windows_artifact_kind(fmt.tprintf("%s/missing.exe", dir)), Windows_Artifact.Not_PE)
}

// Only dagda-update-* folders that hold the done marker are removed.
@(test)
test_sweep_finished_update_dirs :: proc(t: ^testing.T) {
	root, err := os.make_directory_temp("", "dagda-sweep-test-*", context.temp_allocator)
	testing.expect(t, err == nil)
	defer os.remove_all(root)

	mk :: proc(root, name: string, marker: bool) -> string {
		d, _ := filepath.join({root, name}, context.temp_allocator)
		_ = os.make_directory(d)
		setup, _ := filepath.join({d, "update-1.1.0.exe"}, context.temp_allocator)
		_ = os.write_entire_file(setup, transmute([]u8)string("MZ"))
		if marker {
			m, _ := filepath.join({d, installer.UPDATE_DONE_MARKER}, context.temp_allocator)
			_ = os.write_entire_file(m, transmute([]u8)string("done\n"))
		}
		return d
	}
	done := mk(root, "dagda-update-111", true)
	busy := mk(root, "dagda-update-222", false)
	other := mk(root, "something-else", true)

	testing.expect_value(t, sweep_finished_update_dirs(root), 1)
	testing.expect(t, !os.exists(done))
	testing.expect(t, os.is_dir(busy))
	testing.expect(t, os.is_dir(other))
	testing.expect_value(t, sweep_finished_update_dirs(""), 0)
}

@(test)
test_windows_command_line_quoting :: proc(t: ^testing.T) {
	cases := [?]struct {
		args: []string,
		want: string,
	}{
		{{"--socket", `C:\tmp\app.sock`}, `--socket C:\tmp\app.sock`},
		{{"--socket", `C:\a b\app.sock`}, `--socket "C:\a b\app.sock"`},
		{{""}, `""`},
		{{`say "hi"`}, `"say \"hi\""`},
		{{`C:\dir with space\`}, `"C:\dir with space\\"`},
		{{`a\\"b`}, `"a\\\\\"b"`},
		{{`plain\path\`}, `plain\path\`},
	}
	for c in cases {
		got := windows_command_line(c.args, context.temp_allocator)
		testing.expect_value(t, got, c.want)
	}
}
