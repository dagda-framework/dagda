#+test
package installer

import "core:crypto/sha2"
import "core:encoding/endian"
import "core:os"
import "core:path/filepath"
import "core:testing"

@(private = "file")
make_fake_pe :: proc(stub_size: int, cert_offset, cert_size: u32, allocator := context.allocator) -> [dynamic]u8 {
	buf := make([dynamic]u8, stub_size, allocator)
	buf[0] = 'M'
	buf[1] = 'Z'
	pe_off := u32(0x80)
	endian.put_u32(buf[0x3C:0x40], .Little, pe_off)
	buf[pe_off] = 'P'
	buf[pe_off + 1] = 'E'
	buf[pe_off + 2] = 0
	buf[pe_off + 3] = 0
	opt_size := u16(240)
	endian.put_u16(buf[pe_off + 20:pe_off + 22], .Little, opt_size)
	opt := int(pe_off) + 24
	endian.put_u16(buf[opt:opt + 2], .Little, 0x20B) // PE32+
	dd := opt + 112
	endian.put_u32(buf[dd - 4:dd], .Little, 16) // NumberOfRvaAndSizes
	// Security directory is entry 4
	sec := dd + 4 * 8
	endian.put_u32(buf[sec:sec + 4], .Little, cert_offset)
	endian.put_u32(buf[sec + 4:sec + 8], .Little, cert_size)
	return buf
}

@(private = "file")
sha256_bytes :: proc(data: []u8) -> [32]u8 {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, data)
	out: [32]u8
	sha2.final(&ctx, out[:])
	return out
}

@(test)
test_footer_unsigned_and_signed :: proc(t: ^testing.T) {
	archive := transmute([]u8)string("fake-xz-archive-payload-bytes")
	sha := sha256_bytes(archive)

	// 1. Unsigned PE: stub + archive + footer.
	img := make_fake_pe(512, 0, 0)
	defer delete(img)
	arch_off := u64(len(img))
	append(&img, ..archive)
	ft_in := Footer{
		archive_offset = arch_off,
		archive_length = u64(len(archive)),
		archive_sha256 = sha,
	}
	ft_bytes: [FOOTER_SIZE]u8
	encode_footer(ft_in, &ft_bytes)
	append(&img, ..ft_bytes[:])

	got, err := find_footer_in_bytes(img[:])
	testing.expect_value(t, err, Payload_Error.None)
	testing.expect_value(t, got.signed_pe, false)
	testing.expect_value(t, got.archive_offset, arch_off)
	testing.expect_value(t, got.archive_length, u64(len(archive)))
	testing.expect_value(t, verify_archive_hash_bytes(img[:], got), Payload_Error.None)

	// 2. Signed PE with 5 bytes of alignment padding + certificate table.
	cert_pad := [5]u8{}
	append(&img, ..cert_pad[:])
	cert_off := u32(len(img))
	cert_blob := [64]u8{0 = 0x40, 5 = 0x02, 6 = 0x02}
	append(&img, ..cert_blob[:])
	// Patch PE security directory.
	sec := 0x80 + 24 + 112 + 4 * 8
	endian.put_u32(img[sec:sec + 4], .Little, cert_off)
	endian.put_u32(img[sec + 4:sec + 8], .Little, u32(len(cert_blob)))

	got_signed, err_signed := find_footer_in_bytes(img[:])
	testing.expect_value(t, err_signed, Payload_Error.None)
	testing.expect_value(t, got_signed.signed_pe, true)
	testing.expect_value(t, got_signed.archive_offset, arch_off)
	testing.expect_value(t, got_signed.archive_length, u64(len(archive)))
	testing.expect_value(t, verify_archive_hash_bytes(img[:], got_signed), Payload_Error.None)

	// 3. Also test file-based lookup + hash verification.
	tmp_dir := os.get_env("TMPDIR", context.temp_allocator)
	if len(tmp_dir) == 0 {
		tmp_dir = "build/tmp"
	}
	_ = os.make_directory_all(tmp_dir)
	tmp_file, _ := filepath.join({tmp_dir, "dagda-installer-payload-test.exe"}, context.temp_allocator)
	werr := os.write_entire_file(tmp_file, img[:])
	testing.expect(t, werr == nil)
	defer _ = os.remove(tmp_file)

	f, oerr := os.open(tmp_file)
	testing.expect(t, oerr == nil)
	defer os.close(f)

	file_ft, ferr := find_footer_in_file(f)
	testing.expect_value(t, ferr, Payload_Error.None)
	testing.expect_value(t, file_ft.signed_pe, true)
	testing.expect_value(t, file_ft.archive_offset, arch_off)
	testing.expect_value(t, verify_archive_hash(f, file_ft), Payload_Error.None)

	// 4. Corrupt one byte in the archive -> Hash_Mismatch.
	img[arch_off] ~= 0xFF
	testing.expect_value(t, verify_archive_hash_bytes(img[:], got_signed), Payload_Error.Hash_Mismatch)
}

@(test)
test_footer_rejects_bad_inputs :: proc(t: ^testing.T) {
	// Not a PE
	junk := [128]u8{}
	_, err := find_footer_in_bytes(junk[:])
	testing.expect_value(t, err, Payload_Error.Not_PE)

	// Valid PE without footer
	img := make_fake_pe(512, 0, 0)
	defer delete(img)
	_, err = find_footer_in_bytes(img[:])
	testing.expect_value(t, err, Payload_Error.Footer_Not_Found)
}
