package installer

import "core:compress"
import "core:compress/xz"
import "core:encoding/endian"
import "core:io"
import "core:os"

// Solid-xz flat archive stream format:
//
//   Header (10 bytes):
//     magic:       "DGAR\x00\x01" (6 bytes)
//     entry_count: u32 little-endian
//
//   Entry (repeated entry_count times):
//     kind:     u8 (0 = Manifest, 1 = UI_Runtime, 2 = App_File)
//     path_len: u16 little-endian
//     size:     u64 little-endian
//     path:     [path_len]u8 (UTF-8, '/' separated)
//     data:     [size]u8
//
// Entry 0 is always install.json (kind = .Manifest).
// UI runtime entries (kind = .UI_Runtime) come next (reserved for phase 2, #427).
// App folder files (kind = .App_File) come last.

ARCHIVE_MAGIC :: "DGAR\x00\x01"
MAX_ENTRY_PATH_LEN :: 4096

Entry_Kind :: enum u8 {
	Manifest   = 0,
	UI_Runtime = 1,
	App_File   = 2,
}

Archive_Entry :: struct {
	kind: Entry_Kind,
	path: string,
	size: u64,
}

Archive_Error :: enum {
	None,
	Init_Failed,
	Bad_Magic,
	Truncated,
	Bad_Entry,
	Unsafe_Path,
	Decompress_Failed,
}

// Section_Reader adapts a byte range [offset, offset+length) of an open os.File
// to an io.Stream for streaming xz decompression without loading the entire
// archive into memory.
@(private)
Section_Stream :: struct {
	file:   ^os.File,
	start:  u64,
	length: u64,
	pos:    u64,
}

@(private)
section_stream_proc :: proc(stream_data: rawptr, mode: io.Stream_Mode, p: []u8, offset: i64, whence: io.Seek_From) -> (n: i64, err: io.Error) {
	s := (^Section_Stream)(stream_data)
	switch mode {
	case .Read:
		if s.pos >= s.length {
			return 0, .EOF
		}
		rem := s.length - s.pos
		want := int(min(rem, u64(len(p))))
		got, rerr := os.read_at(s.file, p[:want], i64(s.start + s.pos))
		if got > 0 {
			s.pos += u64(got)
			return i64(got), .None
		}
		if rerr != nil {
			if io_err, ok := rerr.(io.Error); ok {
				return 0, io_err
			}
			return 0, .Unexpected_EOF
		}
		return 0, .EOF
	case .Size:
		return i64(s.length), .None
	case .Query:
		return io.query_utility({.Read, .Size})
	case .Write, .Read_At, .Write_At, .Seek, .Flush, .Close, .Destroy:
		return 0, .Unsupported
	}
	return 0, .Unsupported
}

Archive_Reader :: struct {
	z:           compress.Context,
	xz_reader:   xz.Reader,
	section:     Section_Stream,
	slice_data:  []u8,
	from_stream: bool,
	entry_count: u32,
	entry_index: u32,
	cur_rem:     u64,
	initialized: bool,
}

// archive_reader_init_bytes opens an xz-compressed archive from an in-memory slice.
archive_reader_init_bytes :: proc(ar: ^Archive_Reader, compressed: []u8, allocator := context.allocator) -> Archive_Error {
	ar^ = {}
	ar.slice_data = compressed
	ar.z = compress.init_context_from_slice(&ar.slice_data)
	return _archive_reader_open(ar, allocator)
}

// archive_reader_init_file opens an xz-compressed archive from a file range [offset, offset+length).
// The caller must keep `f` open until `archive_reader_destroy` is called.
archive_reader_init_file :: proc(ar: ^Archive_Reader, f: ^os.File, offset, length: u64, allocator := context.allocator) -> Archive_Error {
	ar^ = {}
	ar.section = Section_Stream{
		file   = f,
		start  = offset,
		length = length,
		pos    = 0,
	}
	stream := io.Stream{
		procedure = section_stream_proc,
		data      = &ar.section,
	}
	ar.z = compress.init_context_from_stream(stream, allocator = allocator)
	ar.from_stream = true
	return _archive_reader_open(ar, allocator)
}

@(private)
_archive_reader_open :: proc(ar: ^Archive_Reader, allocator := context.allocator) -> Archive_Error {
	if err := xz.reader_init(&ar.xz_reader, &ar.z, allocator = allocator); err != nil {
		if ar.from_stream {
			compress.destroy_context(&ar.z)
		}
		return .Init_Failed
	}
	ar.initialized = true

	hdr: [10]u8
	if rerr := _xz_read_exact(&ar.xz_reader, hdr[:]); rerr != .None {
		archive_reader_destroy(ar)
		return rerr
	}
	if string(hdr[0:6]) != ARCHIVE_MAGIC {
		archive_reader_destroy(ar)
		return .Bad_Magic
	}
	ar.entry_count, _ = endian.get_u32(hdr[6:10], .Little)
	return .None
}

archive_reader_destroy :: proc(ar: ^Archive_Reader) {
	if ar.initialized {
		xz.reader_destroy(&ar.xz_reader)
		if ar.from_stream {
			compress.destroy_context(&ar.z)
		}
		ar.initialized = false
	}
}

@(private)
_xz_read_exact :: proc(r: ^xz.Reader, buf: []u8) -> Archive_Error {
	got := 0
	for got < len(buf) {
		n, err := xz.reader_read(r, buf[got:])
		got += n
		if err != nil {
			if io_err, ok := err.(io.Error); ok && io_err == .EOF {
				if got == len(buf) {
					return .None
				}
				return .Truncated
			}
			return .Decompress_Failed
		}
		if n == 0 {
			return .Truncated
		}
	}
	return .None
}

// archive_next advances to the next entry header. If the previous entry had
// unread bytes, they are skipped automatically.
// Returns has_more = false at the end of the archive.
// `entry.path` is allocated with `allocator`.
archive_next :: proc(ar: ^Archive_Reader, allocator := context.allocator) -> (entry: Archive_Entry, has_more: bool, err: Archive_Error) {
	if ar.cur_rem > 0 {
		if serr := archive_skip_data(ar); serr != .None {
			return {}, false, serr
		}
	}
	if ar.entry_index >= ar.entry_count {
		return {}, false, .None
	}
	hdr: [11]u8
	if rerr := _xz_read_exact(&ar.xz_reader, hdr[:]); rerr != .None {
		return {}, false, rerr
	}
	raw_kind := hdr[0]
	if raw_kind > u8(Entry_Kind.App_File) {
		return {}, false, .Bad_Entry
	}
	path_len, _ := endian.get_u16(hdr[1:3], .Little)
	if path_len == 0 || int(path_len) > MAX_ENTRY_PATH_LEN {
		return {}, false, .Bad_Entry
	}
	size, _ := endian.get_u64(hdr[3:11], .Little)

	path_buf := make([]u8, path_len, allocator)
	if rerr := _xz_read_exact(&ar.xz_reader, path_buf); rerr != .None {
		delete(path_buf, allocator)
		return {}, false, rerr
	}
	path := string(path_buf)
	if !safe_archive_path(path) {
		delete(path_buf, allocator)
		return {}, false, .Unsafe_Path
	}

	ar.entry_index += 1
	ar.cur_rem = size
	return Archive_Entry{
		kind = Entry_Kind(raw_kind),
		path = path,
		size = size,
	}, true, .None
}

// archive_read_data reads up to len(dst) bytes from the current entry.
// Returns n = 0, err = .None when the current entry is exhausted.
archive_read_data :: proc(ar: ^Archive_Reader, dst: []u8) -> (n: int, err: Archive_Error) {
	if ar.cur_rem == 0 || len(dst) == 0 {
		return 0, .None
	}
	want := int(min(ar.cur_rem, u64(len(dst))))
	got, rerr := xz.reader_read(&ar.xz_reader, dst[:want])
	ar.cur_rem -= u64(got)
	if rerr != nil {
		if io_err, ok := rerr.(io.Error); ok && io_err == .EOF {
			if ar.cur_rem == 0 {
				return got, .None
			}
			return got, .Truncated
		}
		return got, .Decompress_Failed
	}
	return got, .None
}

// archive_read_all reads the entire current entry into a newly allocated byte slice.
archive_read_all :: proc(ar: ^Archive_Reader, max_bytes: u64 = 16 * 1024 * 1024, allocator := context.allocator) -> (data: []u8, err: Archive_Error) {
	if ar.cur_rem > max_bytes {
		return nil, .Bad_Entry
	}
	buf := make([]u8, int(ar.cur_rem), allocator)
	if rerr := _xz_read_exact(&ar.xz_reader, buf); rerr != .None {
		delete(buf, allocator)
		return nil, rerr
	}
	ar.cur_rem = 0
	return buf, .None
}

// archive_skip_data discards any unread bytes of the current entry.
archive_skip_data :: proc(ar: ^Archive_Reader) -> Archive_Error {
	scratch: [16 * 1024]u8
	for ar.cur_rem > 0 {
		n, err := archive_read_data(ar, scratch[:])
		if err != .None {
			return err
		}
		if n == 0 && ar.cur_rem > 0 {
			return .Truncated
		}
	}
	return .None
}
