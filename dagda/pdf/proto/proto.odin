// Shared framed IPC protocol, error codes, and safety limits for Dagda's
// out-of-process PDF renderer (#521).
//
// Imported by both `dagda/pdf` (the app-side client) and `tools/dagda-pdf-render`
// (the isolated PDFium helper process). Pure Odin with no SDL or PDFium
// dependency.
//
// Wire framing (little-endian throughout):
//   - 4-byte u32le `length`: payload byte count ONLY (excludes the 5-byte header).
//   - 1-byte u8    `kind`:   Frame_Kind discriminator.
//   - `length` bytes of payload.
//
// Every byte coming off the pipe is treated as untrusted: frame lengths,
// document/page limits, float finiteness, error codes, and Rendered
// `width * height * 4` byte counts are verified before allocating or reading
// pixel payloads.
package pdf_proto

import "core:encoding/endian"
import "core:io"
import "core:math"
import "dagda:dagda"

HEADER_BYTES :: 5

// Shared default safety limits enforced by both app and helper.
DEFAULT_MAX_FILE_BYTES    :: u64(256 * 1024 * 1024)      // 256 MiB input file limit
DEFAULT_MAX_PAGES         :: u32(10_000)                 // maximum pages per document
DEFAULT_MAX_PIXELS        :: u64(64 * 1024 * 1024)       // 64 MP rendered page budget
DEFAULT_MAX_AXIS_PX       :: u32(16_384)                 // maximum width or height in px
MAX_FRAME_PAYLOAD         :: u32(256 * 1024 * 1024 + 16) // 256 MiB RGBA + 16 B Rendered header
DEFAULT_RENDER_TIMEOUT_MS :: u64(10_000)                 // 10 s per page render
MAX_PATH_BYTES            :: u32(32 * 1024)              // maximum UTF-8 path length in Open

Limits :: struct {
	max_file_bytes: u64,
	max_pages:      u32,
	max_pixels:     u64,
	max_axis_px:    u32,
}

DEFAULT_LIMITS :: Limits{
	max_file_bytes = DEFAULT_MAX_FILE_BYTES,
	max_pages      = DEFAULT_MAX_PAGES,
	max_pixels     = DEFAULT_MAX_PIXELS,
	max_axis_px    = DEFAULT_MAX_AXIS_PX,
}

// effective_limits replaces any zero field in lim with its default.
effective_limits :: proc(lim: Limits) -> Limits {
	out := lim
	if out.max_file_bytes == 0 { out.max_file_bytes = DEFAULT_MAX_FILE_BYTES }
	if out.max_pages == 0      { out.max_pages = DEFAULT_MAX_PAGES }
	if out.max_pixels == 0     { out.max_pixels = DEFAULT_MAX_PIXELS }
	if out.max_axis_px == 0    { out.max_axis_px = DEFAULT_MAX_AXIS_PX }
	return out
}

// Error codes shared between `dagda/pdf` and `dagda-pdf-render`.
Error :: enum u8 {
	None              = 0,
	Not_Found         = 1,
	Not_A_Pdf         = 2,
	Damaged           = 3,
	Password_Required = 4,
	Unsupported       = 5,
	Too_Large         = 6,
	Timed_Out         = 7,
	Helper_Crashed    = 8,
	Helper_Missing    = 9,
}

error_name :: proc(e: Error) -> string {
	switch e {
	case .None:              return "none"
	case .Not_Found:         return "not_found"
	case .Not_A_Pdf:         return "not_a_pdf"
	case .Damaged:           return "damaged"
	case .Password_Required: return "password_required"
	case .Unsupported:       return "unsupported"
	case .Too_Large:         return "too_large"
	case .Timed_Out:         return "timed_out"
	case .Helper_Crashed:    return "helper_crashed"
	case .Helper_Missing:    return "helper_missing"
	}
	return "unknown"
}

error_from_u8 :: proc(raw: u8) -> (Error, bool) {
	if raw < u8(Error.Not_Found) || raw > u8(Error.Helper_Missing) {
		return .None, false
	}
	return Error(raw), true
}

Frame_Kind :: enum u8 {
	// Requests (app -> helper)
	Req_Open      = 1,
	Req_Page_Info = 2,
	Req_Render    = 3,
	Req_Close     = 4,
	Req_Quit      = 5,

	// Replies (helper -> app)
	Rep_Error    = 128,
	Rep_Opened   = 129,
	Rep_Pages    = 130,
	Rep_Rendered = 131,
}

Frame_Header :: struct {
	length: u32,
	kind:   Frame_Kind,
}

Decode_Status :: enum u8 {
	Ok = 0,
	Eof,
	Truncated,
	Oversized,
	Invalid_Kind,
	Invalid_Payload,
	Limit_Exceeded,
	Io_Error,
	Alloc_Failed,
}

// --- Request types -----------------------------------------------------------

Req_Open :: struct {
	req_id: u64,
	path:   string,
}

Req_Page_Info :: struct {
	req_id: u64,
	doc:    u64,
}

Req_Render :: struct {
	req_id:     u64,
	doc:        u64,
	page:       u32,
	scale:      f32,
	max_pixels: u64,
}

Req_Close :: struct {
	doc: u64,
}

Req_Quit :: struct {}

Request :: union {
	Req_Open,
	Req_Page_Info,
	Req_Render,
	Req_Close,
	Req_Quit,
}

// --- Reply types -------------------------------------------------------------

Rep_Error :: struct {
	req_id: u64,
	code:   Error,
}

Rep_Opened :: struct {
	req_id:     u64,
	doc:        u64,
	page_count: u32,
}

Rep_Pages :: struct {
	req_id:   u64,
	sizes_pt: []dagda.Size,
}

Rep_Rendered :: struct {
	req_id: u64,
	width:  u32,
	height: u32,
	rgba:   []u8,
}

Reply :: union {
	Rep_Error,
	Rep_Opened,
	Rep_Pages,
	Rep_Rendered,
}

request_destroy :: proc(req: ^Request, allocator := context.allocator) {
	if req == nil {
		return
	}
	#partial switch &r in req {
	case Req_Open:
		delete(r.path, allocator)
	}
	req^ = nil
}

reply_destroy :: proc(rep: ^Reply, allocator := context.allocator) {
	if rep == nil {
		return
	}
	#partial switch &r in rep {
	case Rep_Pages:
		delete(r.sizes_pt, allocator)
	case Rep_Rendered:
		delete(r.rgba, allocator)
	}
	rep^ = nil
}

// --- Shared dimension & limit checks -----------------------------------------

// check_render_dimensions validates width and height against pixel and axis
// budgets without u32/u64 overflow and returns the exact RGBA8 byte count.
check_render_dimensions :: proc(
	width, height: u32,
	max_pixels: u64 = DEFAULT_MAX_PIXELS,
	max_axis: u32 = DEFAULT_MAX_AXIS_PX,
) -> (rgba_bytes: u64, ok: bool) {
	eff_pixels := max_pixels > 0 ? max_pixels : DEFAULT_MAX_PIXELS
	eff_axis := max_axis > 0 ? max_axis : DEFAULT_MAX_AXIS_PX
	if width == 0 || height == 0 {
		return 0, false
	}
	if width > eff_axis || height > eff_axis {
		return 0, false
	}
	pixels := u64(width) * u64(height)
	if pixels > eff_pixels {
		return 0, false
	}
	bytes := pixels * 4
	if bytes + 16 > u64(MAX_FRAME_PAYLOAD) {
		return 0, false
	}
	return bytes, true
}

// compute_render_dimensions maps a page's size in PDF points (1/72 in) and
// scale (pixels per point) to integer output pixel dimensions, enforcing axis
// and pixel budgets identically on both app and helper.
compute_render_dimensions :: proc(
	size_pt: dagda.Size,
	scale: f32,
	max_pixels: u64 = DEFAULT_MAX_PIXELS,
	max_axis: u32 = DEFAULT_MAX_AXIS_PX,
) -> (width, height: u32, ok: bool) {
	if !is_positive_finite(size_pt.width) || !is_positive_finite(size_pt.height) || !is_positive_finite(scale) {
		return 0, 0, false
	}
	eff_axis := max_axis > 0 ? max_axis : DEFAULT_MAX_AXIS_PX
	wf := math.round(f64(size_pt.width) * f64(scale))
	hf := math.round(f64(size_pt.height) * f64(scale))
	if math.is_nan(wf) || math.is_inf(wf) || math.is_nan(hf) || math.is_inf(hf) {
		return 0, 0, false
	}
	if wf < 1 { wf = 1 }
	if hf < 1 { hf = 1 }
	if wf > f64(eff_axis) || hf > f64(eff_axis) {
		return 0, 0, false
	}
	w := u32(wf)
	h := u32(hf)
	if _, dim_ok := check_render_dimensions(w, h, max_pixels, eff_axis); !dim_ok {
		return 0, 0, false
	}
	return w, h, true
}

@(private = "file")
is_positive_finite :: proc(v: f32) -> bool {
	return v > 0 && !math.is_nan(v) && !math.is_inf(v)
}

@(private = "file")
valid_open_path :: proc(path: string) -> bool {
	if len(path) == 0 || u64(len(path)) > u64(MAX_PATH_BYTES) {
		return false
	}
	for b in transmute([]u8)path {
		if b == 0 {
			return false
		}
	}
	return true
}

@(private = "file")
kind_is_request :: proc(k: u8) -> bool {
	return k >= u8(Frame_Kind.Req_Open) && k <= u8(Frame_Kind.Req_Quit)
}

@(private = "file")
kind_is_reply :: proc(k: u8) -> bool {
	return k >= u8(Frame_Kind.Rep_Error) && k <= u8(Frame_Kind.Rep_Rendered)
}

// --- Header encode/decode ----------------------------------------------------

encode_header :: proc(dst: []u8, hdr: Frame_Header) -> bool {
	if len(dst) < HEADER_BYTES || hdr.length > MAX_FRAME_PAYLOAD {
		return false
	}
	endian.put_u32(dst[0:4], .Little, hdr.length)
	dst[4] = u8(hdr.kind)
	return true
}

decode_header :: proc(src: []u8) -> (hdr: Frame_Header, status: Decode_Status) {
	if len(src) == 0 {
		return {}, .Eof
	}
	if len(src) < HEADER_BYTES {
		return {}, .Truncated
	}
	length, _ := endian.get_u32(src[0:4], .Little)
	raw_kind := src[4]
	if !kind_is_request(raw_kind) && !kind_is_reply(raw_kind) {
		return {}, .Invalid_Kind
	}
	if length > MAX_FRAME_PAYLOAD {
		return {}, .Oversized
	}
	return Frame_Header{length = length, kind = Frame_Kind(raw_kind)}, .Ok
}

// --- Request payload size, encode, decode ------------------------------------

request_kind_and_payload_len :: proc(req: Request, limits := DEFAULT_LIMITS) -> (kind: Frame_Kind, payload_len: u32, status: Decode_Status) {
	_ = effective_limits(limits)
	switch r in req {
	case Req_Open:
		if !valid_open_path(r.path) {
			return {}, 0, .Invalid_Payload
		}
		return .Req_Open, u32(8 + 4 + len(r.path)), .Ok
	case Req_Page_Info:
		return .Req_Page_Info, 16, .Ok
	case Req_Render:
		if !is_positive_finite(r.scale) {
			return {}, 0, .Invalid_Payload
		}
		return .Req_Render, 32, .Ok
	case Req_Close:
		return .Req_Close, 8, .Ok
	case Req_Quit:
		return .Req_Quit, 0, .Ok
	}
	return {}, 0, .Invalid_Kind
}

// encode_request encodes a complete framed request (header + payload) into a
// newly allocated byte slice.
encode_request :: proc(req: Request, limits := DEFAULT_LIMITS, allocator := context.allocator) -> (frame: []u8, status: Decode_Status) {
	kind, payload_len, st := request_kind_and_payload_len(req, limits)
	if st != .Ok {
		return nil, st
	}
	buf, err := make([]u8, HEADER_BYTES + int(payload_len), allocator)
	if err != nil {
		return nil, .Alloc_Failed
	}
	if !encode_header(buf[:HEADER_BYTES], {length = payload_len, kind = kind}) {
		delete(buf, allocator)
		return nil, .Oversized
	}
	p := buf[HEADER_BYTES:]
	switch r in req {
	case Req_Open:
		endian.put_u64(p[0:8], .Little, r.req_id)
		endian.put_u32(p[8:12], .Little, u32(len(r.path)))
		copy(p[12:], transmute([]u8)r.path)
	case Req_Page_Info:
		endian.put_u64(p[0:8], .Little, r.req_id)
		endian.put_u64(p[8:16], .Little, r.doc)
	case Req_Render:
		endian.put_u64(p[0:8], .Little, r.req_id)
		endian.put_u64(p[8:16], .Little, r.doc)
		endian.put_u32(p[16:20], .Little, r.page)
		endian.put_f32(p[20:24], .Little, r.scale)
		endian.put_u64(p[24:32], .Little, r.max_pixels)
	case Req_Close:
		endian.put_u64(p[0:8], .Little, r.doc)
	case Req_Quit:
	}
	return buf, .Ok
}

// decode_request_payload decodes a request payload given its validated header.
decode_request_payload :: proc(
	hdr: Frame_Header,
	payload: []u8,
	limits := DEFAULT_LIMITS,
	allocator := context.allocator,
) -> (req: Request, status: Decode_Status) {
	lim := effective_limits(limits)
	if !kind_is_request(u8(hdr.kind)) {
		return nil, .Invalid_Kind
	}
	if hdr.length > MAX_FRAME_PAYLOAD {
		return nil, .Oversized
	}
	if u64(len(payload)) < u64(hdr.length) {
		return nil, .Truncated
	}
	if u64(len(payload)) != u64(hdr.length) {
		return nil, .Invalid_Payload
	}
	#partial switch hdr.kind {
	case .Req_Open:
		if len(payload) < 12 {
			return nil, .Invalid_Payload
		}
		req_id, _ := endian.get_u64(payload[0:8], .Little)
		path_len, _ := endian.get_u32(payload[8:12], .Little)
		if path_len == 0 || path_len > MAX_PATH_BYTES || u64(len(payload)) != 12 + u64(path_len) {
			return nil, .Invalid_Payload
		}
		raw_path := payload[12 : 12 + path_len]
		for b in raw_path {
			if b == 0 {
				return nil, .Invalid_Payload
			}
		}
		copied, err := make([]u8, int(path_len), allocator)
		if err != nil {
			return nil, .Alloc_Failed
		}
		copy(copied, raw_path)
		return Req_Open{req_id = req_id, path = string(copied)}, .Ok

	case .Req_Page_Info:
		if len(payload) != 16 {
			return nil, .Invalid_Payload
		}
		req_id, _ := endian.get_u64(payload[0:8], .Little)
		doc, _ := endian.get_u64(payload[8:16], .Little)
		return Req_Page_Info{req_id = req_id, doc = doc}, .Ok

	case .Req_Render:
		if len(payload) != 32 {
			return nil, .Invalid_Payload
		}
		req_id, _ := endian.get_u64(payload[0:8], .Little)
		doc, _ := endian.get_u64(payload[8:16], .Little)
		page, _ := endian.get_u32(payload[16:20], .Little)
		scale, _ := endian.get_f32(payload[20:24], .Little)
		max_pixels, _ := endian.get_u64(payload[24:32], .Little)
		if !is_positive_finite(scale) {
			return nil, .Invalid_Payload
		}
		if page >= lim.max_pages {
			return nil, .Limit_Exceeded
		}
		return Req_Render{
			req_id     = req_id,
			doc        = doc,
			page       = page,
			scale      = scale,
			max_pixels = max_pixels,
		}, .Ok

	case .Req_Close:
		if len(payload) != 8 {
			return nil, .Invalid_Payload
		}
		doc, _ := endian.get_u64(payload[0:8], .Little)
		return Req_Close{doc = doc}, .Ok

	case .Req_Quit:
		if len(payload) != 0 {
			return nil, .Invalid_Payload
		}
		return Req_Quit{}, .Ok
	}
	return nil, .Invalid_Kind
}

decode_request :: proc(
	frame: []u8,
	limits := DEFAULT_LIMITS,
	allocator := context.allocator,
) -> (req: Request, status: Decode_Status) {
	hdr, st := decode_header(frame)
	if st != .Ok {
		return nil, st
	}
	if !kind_is_request(u8(hdr.kind)) {
		return nil, .Invalid_Kind
	}
	return decode_request_payload(hdr, frame[HEADER_BYTES:], limits, allocator)
}

// --- Reply payload size, encode, decode --------------------------------------

reply_kind_and_payload_len :: proc(rep: Reply, limits := DEFAULT_LIMITS) -> (kind: Frame_Kind, payload_len: u32, status: Decode_Status) {
	lim := effective_limits(limits)
	switch r in rep {
	case Rep_Error:
		if _, ok := error_from_u8(u8(r.code)); !ok {
			return {}, 0, .Invalid_Payload
		}
		return .Rep_Error, 9, .Ok
	case Rep_Opened:
		if r.page_count > lim.max_pages {
			return {}, 0, .Limit_Exceeded
		}
		return .Rep_Opened, 20, .Ok
	case Rep_Pages:
		if u64(len(r.sizes_pt)) > u64(lim.max_pages) {
			return {}, 0, .Limit_Exceeded
		}
		for s in r.sizes_pt {
			if !is_positive_finite(s.width) || !is_positive_finite(s.height) {
				return {}, 0, .Invalid_Payload
			}
		}
		total := u64(12) + u64(len(r.sizes_pt)) * 8
		if total > u64(MAX_FRAME_PAYLOAD) {
			return {}, 0, .Oversized
		}
		return .Rep_Pages, u32(total), .Ok
	case Rep_Rendered:
		rgba_bytes, ok := check_render_dimensions(r.width, r.height, lim.max_pixels, lim.max_axis_px)
		if !ok {
			return {}, 0, .Limit_Exceeded
		}
		if u64(len(r.rgba)) != rgba_bytes {
			return {}, 0, .Invalid_Payload
		}
		return .Rep_Rendered, u32(16 + rgba_bytes), .Ok
	}
	return {}, 0, .Invalid_Kind
}

// encode_reply encodes a complete framed reply (header + payload) into a newly
// allocated byte slice.
encode_reply :: proc(rep: Reply, limits := DEFAULT_LIMITS, allocator := context.allocator) -> (frame: []u8, status: Decode_Status) {
	kind, payload_len, st := reply_kind_and_payload_len(rep, limits)
	if st != .Ok {
		return nil, st
	}
	buf, err := make([]u8, HEADER_BYTES + int(payload_len), allocator)
	if err != nil {
		return nil, .Alloc_Failed
	}
	if !encode_header(buf[:HEADER_BYTES], {length = payload_len, kind = kind}) {
		delete(buf, allocator)
		return nil, .Oversized
	}
	p := buf[HEADER_BYTES:]
	switch r in rep {
	case Rep_Error:
		endian.put_u64(p[0:8], .Little, r.req_id)
		p[8] = u8(r.code)
	case Rep_Opened:
		endian.put_u64(p[0:8], .Little, r.req_id)
		endian.put_u64(p[8:16], .Little, r.doc)
		endian.put_u32(p[16:20], .Little, r.page_count)
	case Rep_Pages:
		endian.put_u64(p[0:8], .Little, r.req_id)
		endian.put_u32(p[8:12], .Little, u32(len(r.sizes_pt)))
		off := 12
		for s in r.sizes_pt {
			endian.put_f32(p[off : off + 4], .Little, s.width)
			endian.put_f32(p[off + 4 : off + 8], .Little, s.height)
			off += 8
		}
	case Rep_Rendered:
		endian.put_u64(p[0:8], .Little, r.req_id)
		endian.put_u32(p[8:12], .Little, r.width)
		endian.put_u32(p[12:16], .Little, r.height)
		copy(p[16:], r.rgba)
	}
	return buf, .Ok
}

// decode_reply_payload decodes a reply payload given its validated header.
decode_reply_payload :: proc(
	hdr: Frame_Header,
	payload: []u8,
	limits := DEFAULT_LIMITS,
	allocator := context.allocator,
) -> (rep: Reply, status: Decode_Status) {
	lim := effective_limits(limits)
	if !kind_is_reply(u8(hdr.kind)) {
		return nil, .Invalid_Kind
	}
	if hdr.length > MAX_FRAME_PAYLOAD {
		return nil, .Oversized
	}
	if u64(len(payload)) < u64(hdr.length) {
		return nil, .Truncated
	}
	if u64(len(payload)) != u64(hdr.length) {
		return nil, .Invalid_Payload
	}
	#partial switch hdr.kind {
	case .Rep_Error:
		if len(payload) != 9 {
			return nil, .Invalid_Payload
		}
		req_id, _ := endian.get_u64(payload[0:8], .Little)
		code, ok := error_from_u8(payload[8])
		if !ok {
			return nil, .Invalid_Payload
		}
		return Rep_Error{req_id = req_id, code = code}, .Ok

	case .Rep_Opened:
		if len(payload) != 20 {
			return nil, .Invalid_Payload
		}
		req_id, _ := endian.get_u64(payload[0:8], .Little)
		doc, _ := endian.get_u64(payload[8:16], .Little)
		page_count, _ := endian.get_u32(payload[16:20], .Little)
		if page_count > lim.max_pages {
			return nil, .Limit_Exceeded
		}
		return Rep_Opened{req_id = req_id, doc = doc, page_count = page_count}, .Ok

	case .Rep_Pages:
		if len(payload) < 12 {
			return nil, .Invalid_Payload
		}
		req_id, _ := endian.get_u64(payload[0:8], .Little)
		count, _ := endian.get_u32(payload[8:12], .Little)
		if count > lim.max_pages {
			return nil, .Limit_Exceeded
		}
		if u64(len(payload)) != 12 + u64(count) * 8 {
			return nil, .Invalid_Payload
		}
		sizes, err := make([]dagda.Size, int(count), allocator)
		if err != nil {
			return nil, .Alloc_Failed
		}
		off := 12
		for i in 0 ..< int(count) {
			w, _ := endian.get_f32(payload[off : off + 4], .Little)
			h, _ := endian.get_f32(payload[off + 4 : off + 8], .Little)
			if !is_positive_finite(w) || !is_positive_finite(h) {
				delete(sizes, allocator)
				return nil, .Invalid_Payload
			}
			sizes[i] = {w, h}
			off += 8
		}
		return Rep_Pages{req_id = req_id, sizes_pt = sizes}, .Ok

	case .Rep_Rendered:
		if len(payload) < 16 {
			return nil, .Invalid_Payload
		}
		req_id, _ := endian.get_u64(payload[0:8], .Little)
		width, _ := endian.get_u32(payload[8:12], .Little)
		height, _ := endian.get_u32(payload[12:16], .Little)
		rgba_bytes, ok := check_render_dimensions(width, height, lim.max_pixels, lim.max_axis_px)
		if !ok {
			return nil, .Limit_Exceeded
		}
		if u64(len(payload)) != 16 + rgba_bytes {
			return nil, .Invalid_Payload
		}
		rgba, err := make([]u8, int(rgba_bytes), allocator)
		if err != nil {
			return nil, .Alloc_Failed
		}
		copy(rgba, payload[16:])
		return Rep_Rendered{req_id = req_id, width = width, height = height, rgba = rgba}, .Ok
	}
	return nil, .Invalid_Kind
}

decode_reply :: proc(
	frame: []u8,
	limits := DEFAULT_LIMITS,
	allocator := context.allocator,
) -> (rep: Reply, status: Decode_Status) {
	hdr, st := decode_header(frame)
	if st != .Ok {
		return nil, st
	}
	if !kind_is_reply(u8(hdr.kind)) {
		return nil, .Invalid_Kind
	}
	return decode_reply_payload(hdr, frame[HEADER_BYTES:], limits, allocator)
}

// --- Streaming I/O helpers (verify sizes before reading/allocating) ----------

@(private = "file")
read_exact_io :: proc(r: io.Reader, dst: []u8) -> (read_any: bool, status: Decode_Status) {
	if len(dst) == 0 {
		return false, .Ok
	}
	total := 0
	for total < len(dst) {
		n, err := io.read(r, dst[total:])
		if n > 0 {
			total += n
			read_any = true
		}
		if err != .None {
			if err == .EOF {
				return read_any, total == 0 ? .Eof : .Truncated
			}
			return read_any, .Io_Error
		}
		if n == 0 {
			return read_any, total == 0 ? .Eof : .Truncated
		}
	}
	return true, .Ok
}

@(private = "file")
write_all_io :: proc(w: io.Writer, src: []u8) -> Decode_Status {
	total := 0
	for total < len(src) {
		n, err := io.write(w, src[total:])
		if n > 0 {
			total += n
		}
		if err != .None || n == 0 {
			return .Io_Error
		}
	}
	return .Ok
}

read_header_io :: proc(r: io.Reader) -> (hdr: Frame_Header, status: Decode_Status) {
	raw: [HEADER_BYTES]u8
	_, st := read_exact_io(r, raw[:])
	if st != .Ok {
		return {}, st
	}
	return decode_header(raw[:])
}

// write_request writes a framed request directly to w without copying large
// payloads.
write_request :: proc(w: io.Writer, req: Request, limits := DEFAULT_LIMITS) -> Decode_Status {
	kind, payload_len, st := request_kind_and_payload_len(req, limits)
	if st != .Ok {
		return st
	}
	hdr_buf: [HEADER_BYTES]u8
	if !encode_header(hdr_buf[:], {length = payload_len, kind = kind}) {
		return .Oversized
	}
	if wst := write_all_io(w, hdr_buf[:]); wst != .Ok {
		return wst
	}
	switch r in req {
	case Req_Open:
		meta: [12]u8
		endian.put_u64(meta[0:8], .Little, r.req_id)
		endian.put_u32(meta[8:12], .Little, u32(len(r.path)))
		if wst := write_all_io(w, meta[:]); wst != .Ok { return wst }
		return write_all_io(w, transmute([]u8)r.path)
	case Req_Page_Info:
		buf: [16]u8
		endian.put_u64(buf[0:8], .Little, r.req_id)
		endian.put_u64(buf[8:16], .Little, r.doc)
		return write_all_io(w, buf[:])
	case Req_Render:
		buf: [32]u8
		endian.put_u64(buf[0:8], .Little, r.req_id)
		endian.put_u64(buf[8:16], .Little, r.doc)
		endian.put_u32(buf[16:20], .Little, r.page)
		endian.put_f32(buf[20:24], .Little, r.scale)
		endian.put_u64(buf[24:32], .Little, r.max_pixels)
		return write_all_io(w, buf[:])
	case Req_Close:
		buf: [8]u8
		endian.put_u64(buf[0:8], .Little, r.doc)
		return write_all_io(w, buf[:])
	case Req_Quit:
		return .Ok
	}
	return .Invalid_Kind
}

// read_request reads one framed request from r, bounding payload size per kind
// before allocating.
read_request :: proc(
	r: io.Reader,
	limits := DEFAULT_LIMITS,
	allocator := context.allocator,
) -> (req: Request, status: Decode_Status) {
	hdr, st := read_header_io(r)
	if st != .Ok {
		return nil, st
	}
	if !kind_is_request(u8(hdr.kind)) {
		return nil, .Invalid_Kind
	}
	max_for_kind: u32
	#partial switch hdr.kind {
	case .Req_Open:      max_for_kind = 12 + MAX_PATH_BYTES
	case .Req_Page_Info: max_for_kind = 16
	case .Req_Render:    max_for_kind = 32
	case .Req_Close:     max_for_kind = 8
	case .Req_Quit:      max_for_kind = 0
	}
	if hdr.length > max_for_kind {
		return nil, .Oversized
	}
	if hdr.length == 0 {
		return decode_request_payload(hdr, nil, limits, allocator)
	}
	// Small requests fit on the stack; Open paths use temp allocation.
	if hdr.length <= 64 {
		small: [64]u8
		_, rst := read_exact_io(r, small[:hdr.length])
		if rst != .Ok {
			return nil, rst == .Eof ? .Truncated : rst
		}
		return decode_request_payload(hdr, small[:hdr.length], limits, allocator)
	}
	payload, err := make([]u8, int(hdr.length), allocator)
	if err != nil {
		return nil, .Alloc_Failed
	}
	defer delete(payload, allocator)
	_, rst := read_exact_io(r, payload)
	if rst != .Ok {
		return nil, rst == .Eof ? .Truncated : rst
	}
	return decode_request_payload(hdr, payload, limits, allocator)
}

// write_reply writes a framed reply directly to w without making an extra copy
// of large RGBA buffers.
write_reply :: proc(w: io.Writer, rep: Reply, limits := DEFAULT_LIMITS) -> Decode_Status {
	kind, payload_len, st := reply_kind_and_payload_len(rep, limits)
	if st != .Ok {
		return st
	}
	hdr_buf: [HEADER_BYTES]u8
	if !encode_header(hdr_buf[:], {length = payload_len, kind = kind}) {
		return .Oversized
	}
	if wst := write_all_io(w, hdr_buf[:]); wst != .Ok {
		return wst
	}
	switch r in rep {
	case Rep_Error:
		buf: [9]u8
		endian.put_u64(buf[0:8], .Little, r.req_id)
		buf[8] = u8(r.code)
		return write_all_io(w, buf[:])
	case Rep_Opened:
		buf: [20]u8
		endian.put_u64(buf[0:8], .Little, r.req_id)
		endian.put_u64(buf[8:16], .Little, r.doc)
		endian.put_u32(buf[16:20], .Little, r.page_count)
		return write_all_io(w, buf[:])
	case Rep_Pages:
		meta: [12]u8
		endian.put_u64(meta[0:8], .Little, r.req_id)
		endian.put_u32(meta[8:12], .Little, u32(len(r.sizes_pt)))
		if wst := write_all_io(w, meta[:]); wst != .Ok { return wst }
		chunk: [256]u8 // 32 page sizes per write
		i := 0
		for i < len(r.sizes_pt) {
			n := min(len(r.sizes_pt) - i, 32)
			for j in 0 ..< n {
				s := r.sizes_pt[i + j]
				endian.put_f32(chunk[j * 8 : j * 8 + 4], .Little, s.width)
				endian.put_f32(chunk[j * 8 + 4 : j * 8 + 8], .Little, s.height)
			}
			if wst := write_all_io(w, chunk[:n * 8]); wst != .Ok { return wst }
			i += n
		}
		return .Ok
	case Rep_Rendered:
		meta: [16]u8
		endian.put_u64(meta[0:8], .Little, r.req_id)
		endian.put_u32(meta[8:12], .Little, r.width)
		endian.put_u32(meta[12:16], .Little, r.height)
		if wst := write_all_io(w, meta[:]); wst != .Ok { return wst }
		return write_all_io(w, r.rgba)
	}
	return .Invalid_Kind
}

// read_reply reads one framed reply from r. For Rep_Rendered, the 16-byte
// (req_id, width, height) metadata is read and validated against limits and
// `hdr.length == 16 + width*height*4` BEFORE allocating or reading pixel data.
read_reply :: proc(
	r: io.Reader,
	limits := DEFAULT_LIMITS,
	allocator := context.allocator,
) -> (rep: Reply, status: Decode_Status) {
	lim := effective_limits(limits)
	hdr, st := read_header_io(r)
	if st != .Ok {
		return nil, st
	}
	if !kind_is_reply(u8(hdr.kind)) {
		return nil, .Invalid_Kind
	}

	#partial switch hdr.kind {
	case .Rep_Error:
		if hdr.length != 9 {
			return nil, .Invalid_Payload
		}
		buf: [9]u8
		_, rst := read_exact_io(r, buf[:])
		if rst != .Ok {
			return nil, rst == .Eof ? .Truncated : rst
		}
		return decode_reply_payload(hdr, buf[:], lim, allocator)

	case .Rep_Opened:
		if hdr.length != 20 {
			return nil, .Invalid_Payload
		}
		buf: [20]u8
		_, rst := read_exact_io(r, buf[:])
		if rst != .Ok {
			return nil, rst == .Eof ? .Truncated : rst
		}
		return decode_reply_payload(hdr, buf[:], lim, allocator)

	case .Rep_Pages:
		max_pages_len := u64(12) + u64(lim.max_pages) * 8
		if u64(hdr.length) < 12 {
			return nil, .Invalid_Payload
		}
		if u64(hdr.length) > max_pages_len {
			return nil, .Limit_Exceeded
		}
		meta: [12]u8
		_, mst := read_exact_io(r, meta[:])
		if mst != .Ok {
			return nil, mst == .Eof ? .Truncated : mst
		}
		req_id, _ := endian.get_u64(meta[0:8], .Little)
		count, _ := endian.get_u32(meta[8:12], .Little)
		if count > lim.max_pages {
			return nil, .Limit_Exceeded
		}
		if u64(hdr.length) != 12 + u64(count) * 8 {
			return nil, .Invalid_Payload
		}
		sizes, err := make([]dagda.Size, int(count), allocator)
		if err != nil {
			return nil, .Alloc_Failed
		}
		if count > 0 {
			raw, rerr := make([]u8, int(count) * 8, allocator)
			if rerr != nil {
				delete(sizes, allocator)
				return nil, .Alloc_Failed
			}
			defer delete(raw, allocator)
			_, pst := read_exact_io(r, raw)
			if pst != .Ok {
				delete(sizes, allocator)
				return nil, pst == .Eof ? .Truncated : pst
			}
			for i in 0 ..< int(count) {
				w, _ := endian.get_f32(raw[i * 8 : i * 8 + 4], .Little)
				h, _ := endian.get_f32(raw[i * 8 + 4 : i * 8 + 8], .Little)
				if !is_positive_finite(w) || !is_positive_finite(h) {
					delete(sizes, allocator)
					return nil, .Invalid_Payload
				}
				sizes[i] = {w, h}
			}
		}
		return Rep_Pages{req_id = req_id, sizes_pt = sizes}, .Ok

	case .Rep_Rendered:
		if hdr.length < 16 {
			return nil, .Invalid_Payload
		}
		meta: [16]u8
		_, mst := read_exact_io(r, meta[:])
		if mst != .Ok {
			return nil, mst == .Eof ? .Truncated : mst
		}
		req_id, _ := endian.get_u64(meta[0:8], .Little)
		width, _ := endian.get_u32(meta[8:12], .Little)
		height, _ := endian.get_u32(meta[12:16], .Little)
		rgba_bytes, ok := check_render_dimensions(width, height, lim.max_pixels, lim.max_axis_px)
		if !ok {
			return nil, .Limit_Exceeded
		}
		if u64(hdr.length) != 16 + rgba_bytes {
			return nil, .Invalid_Payload
		}
		rgba, err := make([]u8, int(rgba_bytes), allocator)
		if err != nil {
			return nil, .Alloc_Failed
		}
		_, pst := read_exact_io(r, rgba)
		if pst != .Ok {
			delete(rgba, allocator)
			return nil, pst == .Eof ? .Truncated : pst
		}
		return Rep_Rendered{req_id = req_id, width = width, height = height, rgba = rgba}, .Ok
	}
	return nil, .Invalid_Kind
}
