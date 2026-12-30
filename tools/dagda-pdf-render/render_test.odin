#+test
package main

import "core:bytes"
import "core:c"
import "core:math"
import "core:strings"
import "core:testing"
import "dagda:dagda"
import proto "dagda:dagda/pdf/proto"

@(test)
test_has_pdf_header :: proc(t: ^testing.T) {
	testing.expect(t, !has_pdf_header(nil))
	testing.expect(t, !has_pdf_header([]u8{}))
	testing.expect(t, !has_pdf_header([]u8{'%', 'P', 'D', 'F'}))
	testing.expect(t, has_pdf_header([]u8{'%', 'P', 'D', 'F', '-', '1', '.', '4'}))

	// PNG magic bytes must be rejected as non-PDF.
	png := []u8{0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a, 0, 0, 0, 13}
	testing.expect(t, !has_pdf_header(png))

	// Header within the first 1024 bytes is accepted (PDF 1.7 Appendix H).
	padded := make([]u8, 1024)
	defer delete(padded)
	copy(padded[512:], "%PDF-1.7\n")
	testing.expect(t, has_pdf_header(padded))

	// Header strictly past the 1024-byte scan window is rejected.
	too_late := make([]u8, 1200)
	defer delete(too_late)
	copy(too_late[1024:], "%PDF-1.7\n")
	testing.expect(t, !has_pdf_header(too_late))
}

@(test)
test_map_pdfium_error :: proc(t: ^testing.T) {
	testing.expect_value(t, map_pdfium_error(FPDF_ERR_FILE, true), proto.Error.Not_Found)
	testing.expect_value(t, map_pdfium_error(FPDF_ERR_FILE, false), proto.Error.Not_Found)
	testing.expect_value(t, map_pdfium_error(FPDF_ERR_FORMAT, true), proto.Error.Damaged)
	testing.expect_value(t, map_pdfium_error(FPDF_ERR_FORMAT, false), proto.Error.Not_A_Pdf)
	testing.expect_value(t, map_pdfium_error(FPDF_ERR_PASSWORD, true), proto.Error.Password_Required)
	testing.expect_value(t, map_pdfium_error(FPDF_ERR_SECURITY, true), proto.Error.Unsupported)
	testing.expect_value(t, map_pdfium_error(FPDF_ERR_PAGE, true), proto.Error.Damaged)
	testing.expect_value(t, map_pdfium_error(FPDF_ERR_UNKNOWN, true), proto.Error.Damaged)
	testing.expect_value(t, map_pdfium_error(FPDF_ERR_UNKNOWN, false), proto.Error.Not_A_Pdf)
	testing.expect_value(t, map_pdfium_error(c.ulong(99), true), proto.Error.Damaged)
}

@(test)
test_effective_render_max_pixels :: proc(t: ^testing.T) {
	testing.expect_value(t, effective_render_max_pixels(0, 0), proto.DEFAULT_MAX_PIXELS)
	testing.expect_value(t, effective_render_max_pixels(0, 1_000_000), u64(1_000_000))
	testing.expect_value(t, effective_render_max_pixels(500_000, 1_000_000), u64(500_000))
	// Request cannot raise budget above server limit.
	testing.expect_value(t, effective_render_max_pixels(2_000_000, 1_000_000), u64(1_000_000))
}

@(test)
test_parse_limits_args :: proc(t: ^testing.T) {
	lim, ok, _ := parse_limits_args(nil)
	testing.expect(t, ok)
	testing.expect_value(t, lim, proto.DEFAULT_LIMITS)

	args := []string{
		"--max-file-bytes", "1048576",
		"--max-pages=42",
		"--max-pixels", "250000",
		"--max-axis-px=2048",
	}
	lim2, ok2, _ := parse_limits_args(args)
	testing.expect(t, ok2)
	testing.expect_value(t, lim2.max_file_bytes, u64(1048576))
	testing.expect_value(t, lim2.max_pages, u32(42))
	testing.expect_value(t, lim2.max_pixels, u64(250000))
	testing.expect_value(t, lim2.max_axis_px, u32(2048))

	bad_cases := [][]string{
		{"--unknown"},
		{"--max-file-bytes"},
		{"--max-file-bytes", "0"},
		{"--max-file-bytes", "-5"},
		{"--max-file-bytes", "123abc"},
		{"--max-pages", "4294967296"},
		{"--max-pixels="},
		{"--max-axis-px", "0"},
	}
	for tc in bad_cases {
		_, bok, _ := parse_limits_args(tc)
		testing.expect(t, !bok)
	}
}

@(test)
test_dimension_limits_hostile_boxes :: proc(t: ^testing.T) {
	// 1e9 x 1e9 pt MediaBox at 1x scale must be rejected before bitmap creation.
	_, _, ok := proto.compute_render_dimensions({1e9, 1e9}, 1.0)
	testing.expect(t, !ok)

	// Non-positive or non-finite page sizes are rejected.
	_, _, ok_zero := proto.compute_render_dimensions({0, 100}, 1.0)
	testing.expect(t, !ok_zero)
	_, _, ok_neg := proto.compute_render_dimensions({-10, 100}, 1.0)
	testing.expect(t, !ok_neg)
	_, _, ok_nan := proto.compute_render_dimensions({math.nan_f32(), 100}, 1.0)
	testing.expect(t, !ok_nan)
	_, _, ok_inf := proto.compute_render_dimensions({math.inf_f32(1), 100}, 1.0)
	testing.expect(t, !ok_inf)

	// Normal page within budget succeeds.
	w, h, ok_norm := proto.compute_render_dimensions({200, 100}, 2.0, 1_000_000, 16384)
	testing.expect(t, ok_norm)
	testing.expect_value(t, w, u32(400))
	testing.expect_value(t, h, u32(200))

	// Same page rejected when per-request pixel budget is smaller than 400*200=80000.
	_, _, ok_tight := proto.compute_render_dimensions({200, 100}, 2.0, 79_999, 16384)
	testing.expect(t, !ok_tight)
}

@(test)
test_pdfium_lib_path_for_dir :: proc(t: ^testing.T) {
	_, empty_ok := pdfium_lib_path_for_dir("")
	testing.expect(t, !empty_ok)

	p, ok := pdfium_lib_path_for_dir("/opt/dagda/bin")
	defer delete(p)
	testing.expect(t, ok)
	testing.expect(t, strings.has_suffix(p, PDFIUM_LIB_NAME))
}

@(test)
test_run_loop_quit_and_malformed_frames :: proc(t: ^testing.T) {
	srv: Server
	server_init(&srv, nil, proto.DEFAULT_LIMITS)
	defer server_destroy(&srv)

	// Clean EOF returns 0.
	{
		in_buf: bytes.Buffer
		out_buf: bytes.Buffer
		defer bytes.buffer_destroy(&in_buf)
		defer bytes.buffer_destroy(&out_buf)
		code := run_loop(&srv, bytes.buffer_to_stream(&in_buf), bytes.buffer_to_stream(&out_buf))
		testing.expect_value(t, code, 0)
	}

	// Req_Quit returns 0 and emits no reply.
	{
		frame, st := proto.encode_request(proto.Req_Quit{})
		testing.expect_value(t, st, proto.Decode_Status.Ok)
		defer delete(frame)

		in_buf: bytes.Buffer
		out_buf: bytes.Buffer
		defer bytes.buffer_destroy(&in_buf)
		defer bytes.buffer_destroy(&out_buf)
		bytes.buffer_write(&in_buf, frame)

		code := run_loop(&srv, bytes.buffer_to_stream(&in_buf), bytes.buffer_to_stream(&out_buf))
		testing.expect_value(t, code, 0)
		testing.expect_value(t, bytes.buffer_length(&out_buf), 0)
	}

	// Truncated header exits non-zero cleanly.
	{
		in_buf: bytes.Buffer
		out_buf: bytes.Buffer
		defer bytes.buffer_destroy(&in_buf)
		defer bytes.buffer_destroy(&out_buf)
		bytes.buffer_write(&in_buf, []u8{0x01, 0x02})

		code := run_loop(&srv, bytes.buffer_to_stream(&in_buf), bytes.buffer_to_stream(&out_buf))
		testing.expect_value(t, code, 1)
	}

	// Request for missing doc returns Rep_Error(.Not_Found) and then exits 0 on EOF.
	{
		f1, st1 := proto.encode_request(proto.Req_Page_Info{req_id = 7, doc = 999})
		testing.expect_value(t, st1, proto.Decode_Status.Ok)
		defer delete(f1)

		in_buf: bytes.Buffer
		out_buf: bytes.Buffer
		defer bytes.buffer_destroy(&in_buf)
		defer bytes.buffer_destroy(&out_buf)
		bytes.buffer_write(&in_buf, f1)

		code := run_loop(&srv, bytes.buffer_to_stream(&in_buf), bytes.buffer_to_stream(&out_buf))
		testing.expect_value(t, code, 0)

		rep, rst := proto.decode_reply(bytes.buffer_to_bytes(&out_buf))
		defer proto.reply_destroy(&rep)
		testing.expect_value(t, rst, proto.Decode_Status.Ok)
		err_rep, is_err := rep.(proto.Rep_Error)
		testing.expect(t, is_err)
		testing.expect_value(t, err_rep.req_id, u64(7))
		testing.expect_value(t, err_rep.code, proto.Error.Not_Found)
	}
}
