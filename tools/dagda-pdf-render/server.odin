// Request handlers, safety limits, and PDFium document lifecycle for
// dagda-pdf-render (#521).
package main

import "base:runtime"
import "core:c"
import "core:io"
import "core:math"
import "core:os"
import "core:strings"
import "dagda:dagda"
import proto "dagda:dagda/pdf/proto"

// PDF 1.7 §7.5.2 / Appendix H: `%PDF-` header must appear within the first
// 1024 bytes of a valid PDF file.
PDF_HEADER_SCAN_BYTES :: 1024

Custom_File :: struct {
	handle: ^os.File,
	size:   u64,
}

Open_Doc :: struct {
	handle:     FPDF_DOCUMENT,
	file:       ^Custom_File,
	page_count: u32,
}

Server :: struct {
	api:         ^Pdfium_API,
	limits:      proto.Limits,
	docs:        map[u64]Open_Doc,
	next_doc_id: u64,
}

server_init :: proc(s: ^Server, api: ^Pdfium_API, limits: proto.Limits) {
	s^ = Server{
		api         = api,
		limits      = proto.effective_limits(limits),
		docs        = make(map[u64]Open_Doc),
		next_doc_id = 1,
	}
}

server_close_doc :: proc(s: ^Server, doc_id: u64) {
	d, found := s.docs[doc_id]
	if !found {
		return
	}
	if d.handle != nil && s.api != nil && s.api.FPDF_CloseDocument != nil {
		s.api.FPDF_CloseDocument(d.handle)
	}
	if d.file != nil {
		if d.file.handle != nil {
			os.close(d.file.handle)
		}
		free(d.file)
	}
	delete_key(&s.docs, doc_id)
}

server_destroy :: proc(s: ^Server) {
	if s == nil {
		return
	}
	for _, d in s.docs {
		if d.handle != nil && s.api != nil && s.api.FPDF_CloseDocument != nil {
			s.api.FPDF_CloseDocument(d.handle)
		}
		if d.file != nil {
			if d.file.handle != nil {
				os.close(d.file.handle)
			}
			free(d.file)
		}
	}
	delete(s.docs)
	s.docs = nil
}

// has_pdf_header reports whether the first up to PDF_HEADER_SCAN_BYTES bytes
// contain the `%PDF-` signature.
has_pdf_header :: proc(prefix: []u8) -> bool {
	scan_len := min(len(prefix), PDF_HEADER_SCAN_BYTES)
	if scan_len < 5 {
		return false
	}
	return strings.contains(string(prefix[:scan_len]), "%PDF-")
}

// map_pdfium_error converts a PDFium FPDF_GetLastError() value into our shared
// protocol Error code. `has_header` distinguishes non-PDF inputs (e.g. a PNG
// renamed .pdf) from damaged PDFs, since PDFium reports FPDF_ERR_FORMAT for both.
map_pdfium_error :: proc(pdfium_err: c.ulong, has_header: bool) -> proto.Error {
	switch pdfium_err {
	case FPDF_ERR_FILE:
		return .Not_Found
	case FPDF_ERR_FORMAT:
		return has_header ? .Damaged : .Not_A_Pdf
	case FPDF_ERR_PASSWORD:
		return .Password_Required
	case FPDF_ERR_SECURITY:
		return .Unsupported
	case FPDF_ERR_PAGE:
		return .Damaged
	case FPDF_ERR_UNKNOWN, FPDF_ERR_SUCCESS:
		return has_header ? .Damaged : .Not_A_Pdf
	}
	return has_header ? .Damaged : .Not_A_Pdf
}

// effective_render_max_pixels returns the tighter of the per-request pixel
// budget (when non-zero) and the server's configured pixel limit.
effective_render_max_pixels :: proc(req_max_pixels, limit_max_pixels: u64) -> u64 {
	lim := limit_max_pixels > 0 ? limit_max_pixels : proto.DEFAULT_MAX_PIXELS
	if req_max_pixels > 0 && req_max_pixels < lim {
		return req_max_pixels
	}
	return lim
}

@(private = "file")
is_positive_finite :: proc(v: f32) -> bool {
	return v > 0 && !math.is_nan(v) && !math.is_inf(v)
}

@(private = "file")
custom_get_block :: proc "c" (
	param:    rawptr,
	position: c.ulong,
	pBuf:     [^]u8,
	size:     c.ulong,
) -> c.int {
	context = runtime.default_context()
	if param == nil || pBuf == nil || size == 0 {
		return 0
	}
	cf := (^Custom_File)(param)
	if cf.handle == nil {
		return 0
	}
	pos := u64(position)
	req := u64(size)
	if pos > cf.size || req > cf.size - pos {
		return 0
	}
	if req > u64(max(int)) {
		return 0
	}
	dst := pBuf[:int(req)]
	n, err := os.read_at(cf.handle, dst, i64(pos))
	if err != nil || n != int(req) {
		return 0
	}
	return 1
}

server_handle_open :: proc(s: ^Server, w: io.Writer, req: proto.Req_Open) -> proto.Decode_Status {
	f, oerr := os.open(req.path, {.Read})
	if oerr != nil {
		return proto.write_reply(w, proto.Rep_Error{req_id = req.req_id, code = .Not_Found}, s.limits)
	}

	fi, serr := os.fstat(f, context.temp_allocator)
	if serr != nil {
		os.close(f)
		return proto.write_reply(w, proto.Rep_Error{req_id = req.req_id, code = .Not_Found}, s.limits)
	}
	if fi.type != .Regular {
		os.close(f)
		return proto.write_reply(w, proto.Rep_Error{req_id = req.req_id, code = .Not_Found}, s.limits)
	}
	if fi.size < 0 {
		os.close(f)
		return proto.write_reply(w, proto.Rep_Error{req_id = req.req_id, code = .Damaged}, s.limits)
	}
	file_size := u64(fi.size)
	if file_size > s.limits.max_file_bytes || file_size > u64(max(c.ulong)) {
		os.close(f)
		return proto.write_reply(w, proto.Rep_Error{req_id = req.req_id, code = .Too_Large}, s.limits)
	}
	if file_size == 0 {
		os.close(f)
		return proto.write_reply(w, proto.Rep_Error{req_id = req.req_id, code = .Not_A_Pdf}, s.limits)
	}

	header_buf: [PDF_HEADER_SCAN_BYTES]u8
	scan_len := int(min(file_size, u64(PDF_HEADER_SCAN_BYTES)))
	nread, rerr := os.read_at(f, header_buf[:scan_len], 0)
	if rerr != nil || nread < scan_len {
		os.close(f)
		return proto.write_reply(w, proto.Rep_Error{req_id = req.req_id, code = .Damaged}, s.limits)
	}
	if !has_pdf_header(header_buf[:nread]) {
		os.close(f)
		return proto.write_reply(w, proto.Rep_Error{req_id = req.req_id, code = .Not_A_Pdf}, s.limits)
	}

	cf, aerr := new(Custom_File)
	if aerr != nil {
		os.close(f)
		return proto.write_reply(w, proto.Rep_Error{req_id = req.req_id, code = .Too_Large}, s.limits)
	}
	cf.handle = f
	cf.size = file_size

	fa := FPDF_FILEACCESS{
		m_FileLen  = c.ulong(file_size),
		m_GetBlock = custom_get_block,
		m_Param    = cf,
	}
	doc := s.api.FPDF_LoadCustomDocument(&fa, nil)
	if doc == nil {
		pdf_err := s.api.FPDF_GetLastError()
		os.close(cf.handle)
		free(cf)
		code := map_pdfium_error(pdf_err, has_header = true)
		return proto.write_reply(w, proto.Rep_Error{req_id = req.req_id, code = code}, s.limits)
	}

	page_count := s.api.FPDF_GetPageCount(doc)
	if page_count <= 0 {
		s.api.FPDF_CloseDocument(doc)
		os.close(cf.handle)
		free(cf)
		return proto.write_reply(w, proto.Rep_Error{req_id = req.req_id, code = .Damaged}, s.limits)
	}
	if u32(page_count) > s.limits.max_pages {
		s.api.FPDF_CloseDocument(doc)
		os.close(cf.handle)
		free(cf)
		return proto.write_reply(w, proto.Rep_Error{req_id = req.req_id, code = .Too_Large}, s.limits)
	}

	doc_id := s.next_doc_id
	s.next_doc_id += 1
	s.docs[doc_id] = Open_Doc{
		handle     = doc,
		file       = cf,
		page_count = u32(page_count),
	}
	return proto.write_reply(w, proto.Rep_Opened{
		req_id     = req.req_id,
		doc        = doc_id,
		page_count = u32(page_count),
	}, s.limits)
}

server_handle_page_info :: proc(s: ^Server, w: io.Writer, req: proto.Req_Page_Info) -> proto.Decode_Status {
	d, found := s.docs[req.doc]
	if !found {
		return proto.write_reply(w, proto.Rep_Error{req_id = req.req_id, code = .Not_Found}, s.limits)
	}
	sizes, err := make([]dagda.Size, int(d.page_count))
	if err != nil {
		return proto.write_reply(w, proto.Rep_Error{req_id = req.req_id, code = .Too_Large}, s.limits)
	}
	defer delete(sizes)

	for i in 0 ..< int(d.page_count) {
		sz: FS_SIZEF
		if s.api.FPDF_GetPageSizeByIndexF(d.handle, c.int(i), &sz) == 0 {
			return proto.write_reply(w, proto.Rep_Error{req_id = req.req_id, code = .Damaged}, s.limits)
		}
		wf := f32(sz.width)
		hf := f32(sz.height)
		if !is_positive_finite(wf) || !is_positive_finite(hf) {
			return proto.write_reply(w, proto.Rep_Error{req_id = req.req_id, code = .Damaged}, s.limits)
		}
		sizes[i] = {wf, hf}
	}
	return proto.write_reply(w, proto.Rep_Pages{
		req_id   = req.req_id,
		sizes_pt = sizes,
	}, s.limits)
}

server_handle_render :: proc(s: ^Server, w: io.Writer, req: proto.Req_Render) -> proto.Decode_Status {
	d, found := s.docs[req.doc]
	if !found {
		return proto.write_reply(w, proto.Rep_Error{req_id = req.req_id, code = .Not_Found}, s.limits)
	}
	if req.page >= d.page_count {
		return proto.write_reply(w, proto.Rep_Error{req_id = req.req_id, code = .Damaged}, s.limits)
	}

	sz: FS_SIZEF
	if s.api.FPDF_GetPageSizeByIndexF(d.handle, c.int(req.page), &sz) == 0 {
		return proto.write_reply(w, proto.Rep_Error{req_id = req.req_id, code = .Damaged}, s.limits)
	}
	size_pt := dagda.Size{f32(sz.width), f32(sz.height)}
	if !is_positive_finite(size_pt.width) || !is_positive_finite(size_pt.height) {
		return proto.write_reply(w, proto.Rep_Error{req_id = req.req_id, code = .Damaged}, s.limits)
	}

	eff_pixels := effective_render_max_pixels(req.max_pixels, s.limits.max_pixels)
	pw, ph, dim_ok := proto.compute_render_dimensions(size_pt, req.scale, eff_pixels, s.limits.max_axis_px)
	if !dim_ok {
		return proto.write_reply(w, proto.Rep_Error{req_id = req.req_id, code = .Too_Large}, s.limits)
	}
	rgba_bytes, bytes_ok := proto.check_render_dimensions(pw, ph, eff_pixels, s.limits.max_axis_px)
	if !bytes_ok || rgba_bytes > u64(max(int)) {
		return proto.write_reply(w, proto.Rep_Error{req_id = req.req_id, code = .Too_Large}, s.limits)
	}
	stride := u64(pw) * 4
	if stride > u64(max(c.int)) || u64(pw) > u64(max(c.int)) || u64(ph) > u64(max(c.int)) {
		return proto.write_reply(w, proto.Rep_Error{req_id = req.req_id, code = .Too_Large}, s.limits)
	}

	rgba, aerr := make([]u8, int(rgba_bytes))
	if aerr != nil {
		return proto.write_reply(w, proto.Rep_Error{req_id = req.req_id, code = .Too_Large}, s.limits)
	}
	defer delete(rgba)

	page := s.api.FPDF_LoadPage(d.handle, c.int(req.page))
	if page == nil {
		return proto.write_reply(w, proto.Rep_Error{req_id = req.req_id, code = .Damaged}, s.limits)
	}

	bitmap := s.api.FPDFBitmap_CreateEx(
		c.int(pw),
		c.int(ph),
		FPDFBitmap_BGRA,
		raw_data(rgba),
		c.int(stride),
	)
	if bitmap == nil {
		s.api.FPDF_ClosePage(page)
		return proto.write_reply(w, proto.Rep_Error{req_id = req.req_id, code = .Too_Large}, s.limits)
	}

	if s.api.FPDFBitmap_GetStride(bitmap) != c.int(stride) || s.api.FPDFBitmap_GetBuffer(bitmap) != raw_data(rgba) {
		s.api.FPDFBitmap_Destroy(bitmap)
		s.api.FPDF_ClosePage(page)
		return proto.write_reply(w, proto.Rep_Error{req_id = req.req_id, code = .Damaged}, s.limits)
	}

	// White opaque background (0xFFFFFFFF is identical in ARGB/BGRA/RGBA).
	if s.api.FPDFBitmap_FillRect(bitmap, 0, 0, c.int(pw), c.int(ph), FPDF_DWORD(0xFFFFFFFF)) == 0 {
		s.api.FPDFBitmap_Destroy(bitmap)
		s.api.FPDF_ClosePage(page)
		return proto.write_reply(w, proto.Rep_Error{req_id = req.req_id, code = .Damaged}, s.limits)
	}

	// Render page content and static annotations directly in RGBA byte order.
	// Form fields (FPDF_FFLDraw) are intentionally not rendered.
	flags := FPDF_ANNOT | FPDF_REVERSE_BYTE_ORDER
	s.api.FPDF_RenderPageBitmap(bitmap, page, 0, 0, c.int(pw), c.int(ph), 0, flags)

	s.api.FPDFBitmap_Destroy(bitmap)
	s.api.FPDF_ClosePage(page)

	return proto.write_reply(w, proto.Rep_Rendered{
		req_id = req.req_id,
		width  = pw,
		height = ph,
		rgba   = rgba,
	}, s.limits)
}
