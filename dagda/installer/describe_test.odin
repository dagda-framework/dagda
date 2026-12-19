#+test
package installer

import "core:compress/xz"
import "core:crypto/sha2"
import "core:encoding/endian"
import "core:os"
import "core:path/filepath"
import "core:testing"

@(private = "file")
put_entry :: proc(dst: ^[dynamic]u8, kind: Entry_Kind, path: string, data: string) {
	append(dst, u8(kind))
	plen: [2]u8
	endian.put_u16(plen[:], .Little, u16(len(path)))
	append(dst, ..plen[:])
	sz: [8]u8
	endian.put_u64(sz[:], .Little, u64(len(data)))
	append(dst, ..sz[:])
	append(dst, ..transmute([]u8)path)
	append(dst, ..transmute([]u8)data)
}

// write_setup writes a minimal unsigned setup.exe (fake PE stub, xz archive,
// footer) to path and returns the archive offset.
@(private = "file")
write_setup :: proc(t: ^testing.T, path: string) -> u64 {
	raw := make([dynamic]u8)
	defer delete(raw)
	append(&raw, ..transmute([]u8)string(ARCHIVE_MAGIC))
	cnt: [4]u8
	endian.put_u32(cnt[:], .Little, 4)
	append(&raw, ..cnt[:])
	put_entry(&raw, .Manifest, "install.json", `{"format":1,"id":"dev.dagda.Counter","name":"Dagda Counter","version":"0.5.0","publisher":"Dagda","executable":"counter.exe","icon":"counter.ico","app_id":"{11111111-1111-1111-1111-111111111111}","opens_files":false,"estimated_size_kb":1,"document_types":[],"url_schemes":[],"owned_files":["counter.exe"]}`)
	put_entry(&raw, .UI_Runtime, "dagda-setup-ui.exe", "MZ-window")
	put_entry(&raw, .UI_Runtime, "sub/SDL3.dll", "MZ-sdl")
	put_entry(&raw, .App_File, "counter.exe", "MZ-app")

	archive := make([dynamic]u8)
	defer delete(archive)
	testing.expect(t, xz.compress(&archive, raw[:]) == nil)

	img := make([dynamic]u8, 512)
	defer delete(img)
	img[0], img[1] = 'M', 'Z'
	endian.put_u32(img[0x3C:0x40], .Little, 0x80)
	img[0x80], img[0x81] = 'P', 'E'
	endian.put_u16(img[0x80 + 20:0x80 + 22], .Little, 240)
	opt := 0x80 + 24
	endian.put_u16(img[opt:opt + 2], .Little, 0x20B)
	endian.put_u32(img[opt + 108:opt + 112], .Little, 16)

	off := u64(len(img))
	append(&img, ..archive[:])
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, archive[:])
	ft := Footer{archive_offset = off, archive_length = u64(len(archive))}
	sha2.final(&ctx, ft.archive_sha256[:])
	fb: [FOOTER_SIZE]u8
	encode_footer(ft, &fb)
	append(&img, ..fb[:])
	testing.expect(t, os.write_entire_file(path, img[:]) == nil)
	return off
}

@(test)
test_describe_count_and_extract_ui_runtime :: proc(t: ^testing.T) {
	dir, derr := os.make_directory_temp("", "dagda-describe-*", context.allocator)
	testing.expect(t, derr == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	setup, _ := filepath.join({dir, "setup.exe"}, context.temp_allocator)
	off := write_setup(t, setup)

	testing.expect_value(t, count_ui_runtime(setup), 2)

	d, ierr := describe_install(setup, {})
	defer description_destroy(&d)
	testing.expect_value(t, ierr, Inspect_Error.None)
	testing.expect_value(t, d.name, "Dagda Counter")
	testing.expect_value(t, d.version, "0.5.0")
	testing.expect_value(t, d.installed_version, "")
	testing.expect_value(t, d.mode, Plan_Mode.Install)
	testing.expect_value(t, d.ui_files, 2)
	// Unsigned: the manifest's publisher is not shown.
	testing.expect_value(t, d.publisher, "")

	out, _ := filepath.join({dir, "ui"}, context.temp_allocator)
	n, msg, ok := extract_ui_runtime(setup, out)
	testing.expectf(t, ok, "extract failed: %s", msg)
	testing.expect_value(t, n, 2)
	win, _ := filepath.join({out, "dagda-setup-ui.exe"}, context.temp_allocator)
	sdl, _ := filepath.join({out, "sub", "SDL3.dll"}, context.temp_allocator)
	app, _ := filepath.join({out, "counter.exe"}, context.temp_allocator)
	got_win, _ := os.read_entire_file(win, context.temp_allocator)
	got_sdl, _ := os.read_entire_file(sdl, context.temp_allocator)
	testing.expect_value(t, string(got_win), "MZ-window")
	testing.expect_value(t, string(got_sdl), "MZ-sdl")
	testing.expect(t, !os.exists(app), "app files must not be unpacked with the window")

	// A flipped byte in the archive fails the checksum and unpacks nothing.
	img, _ := os.read_entire_file(setup, context.allocator)
	defer delete(img)
	img[off + 20] ~= 0xFF
	bad, _ := filepath.join({dir, "bad.exe"}, context.temp_allocator)
	testing.expect(t, os.write_entire_file(bad, img) == nil)
	bad_out, _ := filepath.join({dir, "bad-ui"}, context.temp_allocator)
	_, _, bad_ok := extract_ui_runtime(bad, bad_out)
	testing.expect(t, !bad_ok)
	testing.expect(t, !os.exists(bad_out))
}
