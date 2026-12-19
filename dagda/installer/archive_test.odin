#+test
package installer

import "core:compress/xz"
import "core:encoding/endian"
import "core:testing"

@(private = "file")
append_archive_entry :: proc(dst: ^[dynamic]u8, kind: Entry_Kind, path: string, data: []u8) {
	append(dst, u8(kind))
	plen: [2]u8
	endian.put_u16(plen[:], .Little, u16(len(path)))
	append(dst, ..plen[:])
	sz: [8]u8
	endian.put_u64(sz[:], .Little, u64(len(data)))
	append(dst, ..sz[:])
	append(dst, ..transmute([]u8)path)
	append(dst, ..data)
}

@(test)
test_archive_round_trip_and_skip :: proc(t: ^testing.T) {
	raw := make([dynamic]u8)
	defer delete(raw)
	append(&raw, ..transmute([]u8)string(ARCHIVE_MAGIC))
	cnt: [4]u8
	endian.put_u32(cnt[:], .Little, 3)
	append(&raw, ..cnt[:])

	manifest_json := `{"format":1,"id":"dev.dagda.Counter","name":"Dagda Counter","version":"0.5.0","publisher":"Dagda","executable":"counter.exe","icon":"counter.ico","app_id":"{11111111-1111-1111-1111-111111111111}","opens_files":false,"estimated_size_kb":100,"document_types":[],"url_schemes":[],"owned_files":["counter.exe"]}`
	ui_blob := "reserved-ui-runtime-bytes"
	app_blob := "MZ-fake-counter-exe-bytes"

	append_archive_entry(&raw, .Manifest, "install.json", transmute([]u8)manifest_json)
	append_archive_entry(&raw, .UI_Runtime, "dagda-setup-ui.exe", transmute([]u8)ui_blob)
	append_archive_entry(&raw, .App_File, "bin/counter.exe", transmute([]u8)app_blob)

	compressed := make([dynamic]u8)
	defer delete(compressed)
	cerr := xz.compress(&compressed, raw[:])
	testing.expect(t, cerr == nil)

	ar: Archive_Reader
	testing.expect_value(t, archive_reader_init_bytes(&ar, compressed[:]), Archive_Error.None)
	defer archive_reader_destroy(&ar)

	// Entry 0: Manifest
	e0, more0, err0 := archive_next(&ar)
	defer delete(e0.path)
	testing.expect_value(t, err0, Archive_Error.None)
	testing.expect(t, more0)
	testing.expect_value(t, e0.kind, Entry_Kind.Manifest)
	testing.expect_value(t, e0.path, "install.json")
	mbytes, rerr0 := archive_read_all(&ar)
	defer delete(mbytes)
	testing.expect_value(t, rerr0, Archive_Error.None)
	m, merr := parse_install_manifest(mbytes)
	defer install_manifest_destroy(&m)
	testing.expect_value(t, merr, Manifest_Error.None)
	testing.expect_value(t, m.id, "dev.dagda.Counter")

	// Entry 1: UI_Runtime (skip unread data automatically when calling archive_next)
	e1, more1, err1 := archive_next(&ar)
	defer delete(e1.path)
	testing.expect_value(t, err1, Archive_Error.None)
	testing.expect(t, more1)
	testing.expect_value(t, e1.kind, Entry_Kind.UI_Runtime)
	testing.expect_value(t, e1.path, "dagda-setup-ui.exe")

	// Entry 2: App_File
	e2, more2, err2 := archive_next(&ar)
	defer delete(e2.path)
	testing.expect_value(t, err2, Archive_Error.None)
	testing.expect(t, more2)
	testing.expect_value(t, e2.kind, Entry_Kind.App_File)
	testing.expect_value(t, e2.path, "bin/counter.exe")
	abytes, rerr2 := archive_read_all(&ar)
	defer delete(abytes)
	testing.expect_value(t, rerr2, Archive_Error.None)
	testing.expect_value(t, string(abytes), app_blob)

	// End of archive
	_, more3, err3 := archive_next(&ar)
	testing.expect_value(t, err3, Archive_Error.None)
	testing.expect(t, !more3)
}

@(test)
test_archive_rejects_unsafe_paths :: proc(t: ^testing.T) {
	bad_paths := []string{"../escape.exe", "a/../b", "/abs.exe", "C:drive.exe", "back\\slash.exe"}
	for bad in bad_paths {
		raw := make([dynamic]u8)
		defer delete(raw)
		append(&raw, ..transmute([]u8)string(ARCHIVE_MAGIC))
		cnt: [4]u8
		endian.put_u32(cnt[:], .Little, 1)
		append(&raw, ..cnt[:])
		append_archive_entry(&raw, .App_File, bad, transmute([]u8)string("x"))

		compressed := make([dynamic]u8)
		defer delete(compressed)
		testing.expect(t, xz.compress(&compressed, raw[:]) == nil)

		ar: Archive_Reader
		testing.expect_value(t, archive_reader_init_bytes(&ar, compressed[:]), Archive_Error.None)
		defer archive_reader_destroy(&ar)

		_, _, err := archive_next(&ar)
		testing.expect_value(t, err, Archive_Error.Unsafe_Path)
	}
}
