package installer

import "core:crypto/sha2"
import "core:encoding/endian"
import "core:io"
import "core:os"

// Payload layout appended to the stub PE executable:
//
//   setup.exe = stub PE image
//             | [0..7 bytes alignment padding]
//             | archive (solid xz stream)
//             | footer (60 bytes):
//                 magic:          "DAGDASETUP\x00\x01" (12 bytes)
//                 archive_offset: u64 little-endian     (8 bytes)
//                 archive_length: u64 little-endian     (8 bytes)
//                 archive_sha256: [32]u8                (32 bytes)
//             | [optional 0..7 bytes Authenticode padding]
//             | [optional Authenticode WIN_CERTIFICATE table]
//
// When signtool signs setup.exe, it appends the Authenticode certificate table
// after the footer and records its file offset in PE data directory entry 4
// (IMAGE_DIRECTORY_ENTRY_SECURITY). find_footer reads that directory to locate
// the footer whether the executable is signed or unsigned.

FOOTER_MAGIC :: "DAGDASETUP\x00\x01"
FOOTER_SIZE  :: 60

Footer :: struct {
	archive_offset: u64,
	archive_length: u64,
	archive_sha256: [32]u8,
	footer_offset:  u64,
	signed_pe:      bool,
}

Payload_Error :: enum {
	None,
	Open_Failed,
	Read_Failed,
	Not_PE,
	Footer_Not_Found,
	Invalid_Range,
	Hash_Mismatch,
}

// pe_security_directory parses the PE header from the first bytes of an image
// and returns the file offset and size of the Authenticode certificate table
// (IMAGE_DIRECTORY_ENTRY_SECURITY, index 4). Both are 0 for an unsigned PE.
pe_security_directory :: proc(header: []u8) -> (cert_offset: u32, cert_size: u32, ok: bool) {
	if len(header) < 0x40 || header[0] != 'M' || header[1] != 'Z' {
		return 0, 0, false
	}
	pe_off, _ := endian.get_u32(header[0x3C:0x40], .Little)
	if u64(pe_off) + 24 > u64(len(header)) {
		return 0, 0, false
	}
	pe := int(pe_off)
	if header[pe] != 'P' || header[pe + 1] != 'E' || header[pe + 2] != 0 || header[pe + 3] != 0 {
		return 0, 0, false
	}
	opt_size, _ := endian.get_u16(header[pe + 20:pe + 22], .Little)
	opt := pe + 24
	if opt + int(opt_size) > len(header) || opt + 2 > len(header) {
		return 0, 0, false
	}
	magic, _ := endian.get_u16(header[opt:opt + 2], .Little)
	dd_rel := 0
	if magic == 0x20B { // PE32+
		dd_rel = 112
	} else if magic == 0x10B { // PE32
		dd_rel = 96
	} else {
		return 0, 0, false
	}
	dd := opt + dd_rel
	if dd > opt + int(opt_size) || dd < 4 {
		return 0, 0, false
	}
	ndirs, _ := endian.get_u32(header[dd - 4:dd], .Little)
	if ndirs <= 4 {
		return 0, 0, true
	}
	sec_dir := dd + 4 * 8
	if sec_dir + 8 > opt + int(opt_size) || sec_dir + 8 > len(header) {
		return 0, 0, false
	}
	cert_off, _ := endian.get_u32(header[sec_dir:sec_dir + 4], .Little)
	cert_sz, _ := endian.get_u32(header[sec_dir + 4:sec_dir + 8], .Little)
	return cert_off, cert_sz, true
}

// encode_footer serializes a Footer into a 60-byte buffer.
encode_footer :: proc(f: Footer, out: ^[FOOTER_SIZE]u8) {
	copy(out[0:12], FOOTER_MAGIC)
	endian.put_u64(out[12:20], .Little, f.archive_offset)
	endian.put_u64(out[20:28], .Little, f.archive_length)
	sha := f.archive_sha256
	copy(out[28:60], sha[:])
}

// parse_footer decodes a 60-byte footer buffer.
parse_footer :: proc(buf: []u8) -> (f: Footer, ok: bool) {
	if len(buf) != FOOTER_SIZE {
		return {}, false
	}
	if string(buf[0:12]) != FOOTER_MAGIC {
		return {}, false
	}
	f.archive_offset, _ = endian.get_u64(buf[12:20], .Little)
	f.archive_length, _ = endian.get_u64(buf[20:28], .Little)
	copy(f.archive_sha256[:], buf[28:60])
	return f, true
}

// find_footer_in_bytes locates and validates the payload footer in an in-memory
// PE image (signed or unsigned). It does not hash the archive.
find_footer_in_bytes :: proc(data: []u8) -> (footer: Footer, err: Payload_Error) {
	if len(data) < 0x40 + FOOTER_SIZE {
		return {}, .Not_PE
	}
	cert_off, cert_sz, ok := pe_security_directory(data)
	if !ok {
		return {}, .Not_PE
	}
	payload_end := u64(len(data))
	is_signed := false
	if cert_off != 0 && cert_sz != 0 {
		if u64(cert_off) > u64(len(data)) || u64(cert_off) + u64(cert_sz) > u64(len(data)) {
			return {}, .Invalid_Range
		}
		payload_end = u64(cert_off)
		is_signed = true
	}
	if payload_end < FOOTER_SIZE {
		return {}, .Footer_Not_Found
	}
	// signtool may pad up to 7 zero bytes before appending the certificate table.
	max_pad := u64(7) if is_signed else u64(0)
	for pad := u64(0); pad <= max_pad; pad += 1 {
		if payload_end < FOOTER_SIZE + pad {
			break
		}
		foff := payload_end - FOOTER_SIZE - pad
		f, parsed := parse_footer(data[foff:foff + FOOTER_SIZE])
		if parsed {
			if f.archive_offset < 0x40 || f.archive_length == 0 ||
			   f.archive_offset > foff || f.archive_length > foff - f.archive_offset {
				return {}, .Invalid_Range
			}
			f.footer_offset = foff
			f.signed_pe = is_signed
			return f, .None
		}
	}
	return {}, .Footer_Not_Found
}

// find_footer_in_file locates and validates the payload footer in an open file.
// It reads only the PE header and the tail before the optional certificate table.
find_footer_in_file :: proc(f: ^os.File) -> (footer: Footer, err: Payload_Error) {
	file_size, sz_err := os.file_size(f)
	if sz_err != nil || file_size < 0x40 + FOOTER_SIZE {
		return {}, .Not_PE
	}
	// Read enough of the PE header to reach the optional header data directories.
	hdr_buf: [4096]u8
	hdr_len := int(min(i64(len(hdr_buf)), file_size))
	n, rerr := os.read_at(f, hdr_buf[:hdr_len], 0)
	if rerr != nil || n < 0x40 {
		return {}, .Read_Failed
	}
	cert_off, cert_sz, ok := pe_security_directory(hdr_buf[:n])
	if !ok {
		return {}, .Not_PE
	}
	payload_end := u64(file_size)
	is_signed := false
	if cert_off != 0 && cert_sz != 0 {
		if u64(cert_off) > u64(file_size) || u64(cert_off) + u64(cert_sz) > u64(file_size) {
			return {}, .Invalid_Range
		}
		payload_end = u64(cert_off)
		is_signed = true
	}
	if payload_end < FOOTER_SIZE {
		return {}, .Footer_Not_Found
	}
	max_pad := u64(7) if is_signed else u64(0)
	tail_len := min(payload_end, FOOTER_SIZE + max_pad)
	tail_start := payload_end - tail_len
	tail_buf: [FOOTER_SIZE + 7]u8
	tn, terr := os.read_at(f, tail_buf[:tail_len], i64(tail_start))
	if terr != nil || u64(tn) != tail_len {
		return {}, .Read_Failed
	}
	for pad := u64(0); pad <= max_pad; pad += 1 {
		if tail_len < FOOTER_SIZE + pad {
			break
		}
		rel := tail_len - FOOTER_SIZE - pad
		parsed, pok := parse_footer(tail_buf[rel:rel + FOOTER_SIZE])
		if pok {
			foff := tail_start + rel
			if parsed.archive_offset < 0x40 || parsed.archive_length == 0 ||
			   parsed.archive_offset > foff || parsed.archive_length > foff - parsed.archive_offset {
				return {}, .Invalid_Range
			}
			parsed.footer_offset = foff
			parsed.signed_pe = is_signed
			return parsed, .None
		}
	}
	return {}, .Footer_Not_Found
}

// verify_archive_hash hashes the archive range in an open file and checks it
// against footer.archive_sha256.
verify_archive_hash :: proc(f: ^os.File, footer: Footer) -> Payload_Error {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	buf: [64 * 1024]u8
	rem := footer.archive_length
	off := footer.archive_offset
	for rem > 0 {
		want := int(min(rem, u64(len(buf))))
		n, rerr := os.read_at(f, buf[:want], i64(off))
		if n <= 0 || (rerr != nil && rerr != io.Error.EOF) {
			return .Read_Failed
		}
		sha2.update(&ctx, buf[:n])
		off += u64(n)
		rem -= u64(n)
	}
	got: [32]u8
	sha2.final(&ctx, got[:])
	if got != footer.archive_sha256 {
		return .Hash_Mismatch
	}
	return .None
}

// verify_archive_hash_bytes hashes an in-memory archive slice against footer.
verify_archive_hash_bytes :: proc(data: []u8, footer: Footer) -> Payload_Error {
	if footer.archive_offset + footer.archive_length > u64(len(data)) {
		return .Invalid_Range
	}
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, data[footer.archive_offset:footer.archive_offset + footer.archive_length])
	got: [32]u8
	sha2.final(&ctx, got[:])
	if got != footer.archive_sha256 {
		return .Hash_Mismatch
	}
	return .None
}
