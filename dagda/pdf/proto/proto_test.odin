#+test
package pdf_proto

import "core:bytes"
import "core:encoding/endian"
import "core:math"
import "core:testing"
import "dagda:dagda"

@(test)
test_request_round_trips :: proc(t: ^testing.T) {
	cases := [?]Request{
		Req_Open{req_id = 1, path = "/tmp/sample.pdf"},
		Req_Page_Info{req_id = 2, doc = 42},
		Req_Render{req_id = 3, doc = 42, page = 7, scale = 2.5, max_pixels = 16_000_000},
		Req_Close{doc = 42},
		Req_Quit{},
	}

	for want in cases {
		// 1. Slice encode/decode round-trip.
		frame, est := encode_request(want)
		testing.expect_value(t, est, Decode_Status.Ok)
		defer delete(frame)

		got, dst := decode_request(frame)
		testing.expect_value(t, dst, Decode_Status.Ok)
		defer request_destroy(&got)

		// 2. Streaming write_request / read_request round-trip.
		buf: bytes.Buffer
		defer bytes.buffer_destroy(&buf)
		testing.expect_value(t, write_request(bytes.buffer_to_stream(&buf), want), Decode_Status.Ok)
		testing.expect_value(t, bytes.buffer_length(&buf), len(frame))
		got_io, ist := read_request(bytes.buffer_to_stream(&buf))
		testing.expect_value(t, ist, Decode_Status.Ok)
		defer request_destroy(&got_io)

		switch w in want {
		case Req_Open:
			g, ok := got.(Req_Open)
			testing.expect(t, ok)
			testing.expect_value(t, g.req_id, w.req_id)
			testing.expect_value(t, g.path, w.path)
			gi, ok2 := got_io.(Req_Open)
			testing.expect(t, ok2 && gi.path == w.path && gi.req_id == w.req_id)
		case Req_Page_Info:
			g, ok := got.(Req_Page_Info)
			testing.expect(t, ok && g == w)
			gi, ok2 := got_io.(Req_Page_Info)
			testing.expect(t, ok2 && gi == w)
		case Req_Render:
			g, ok := got.(Req_Render)
			testing.expect(t, ok && g == w)
			gi, ok2 := got_io.(Req_Render)
			testing.expect(t, ok2 && gi == w)
		case Req_Close:
			g, ok := got.(Req_Close)
			testing.expect(t, ok && g == w)
			gi, ok2 := got_io.(Req_Close)
			testing.expect(t, ok2 && gi == w)
		case Req_Quit:
			_, ok := got.(Req_Quit)
			testing.expect(t, ok)
			_, ok2 := got_io.(Req_Quit)
			testing.expect(t, ok2)
		}
	}
}

@(test)
test_reply_round_trips_and_all_errors :: proc(t: ^testing.T) {
	// Every non-None error code round-trips cleanly.
	for raw in u8(Error.Not_Found) ..= u8(Error.Helper_Missing) {
		e, valid := error_from_u8(raw)
		testing.expect(t, valid)
		testing.expect(t, len(error_name(e)) > 0 && error_name(e) != "unknown")
		rep: Reply = Rep_Error{req_id = u64(100 + raw), code = e}
		frame, st := encode_reply(rep)
		testing.expect_value(t, st, Decode_Status.Ok)
		defer delete(frame)

		got, dst := decode_reply(frame)
		testing.expect_value(t, dst, Decode_Status.Ok)
		defer reply_destroy(&got)
		ge, ok := got.(Rep_Error)
		testing.expect(t, ok && ge.req_id == u64(100 + raw) && ge.code == e)
	}

	// Opened
	{
		rep: Reply = Rep_Opened{req_id = 7, doc = 99, page_count = 12}
		buf: bytes.Buffer
		defer bytes.buffer_destroy(&buf)
		testing.expect_value(t, write_reply(bytes.buffer_to_stream(&buf), rep), Decode_Status.Ok)
		got, st := read_reply(bytes.buffer_to_stream(&buf))
		testing.expect_value(t, st, Decode_Status.Ok)
		defer reply_destroy(&got)
		go_, ok := got.(Rep_Opened)
		testing.expect(t, ok && go_.req_id == 7 && go_.doc == 99 && go_.page_count == 12)
	}

	// Pages (0 pages and 40 pages exercising chunked streaming writes)
	{
		sizes: [40]dagda.Size
		for i in 0 ..< len(sizes) {
			sizes[i] = {612 + f32(i), 792 - f32(i)}
		}
		rep: Reply = Rep_Pages{req_id = 8, sizes_pt = sizes[:]}
		buf: bytes.Buffer
		defer bytes.buffer_destroy(&buf)
		testing.expect_value(t, write_reply(bytes.buffer_to_stream(&buf), rep), Decode_Status.Ok)
		got, st := read_reply(bytes.buffer_to_stream(&buf))
		testing.expect_value(t, st, Decode_Status.Ok)
		defer reply_destroy(&got)
		gp, ok := got.(Rep_Pages)
		testing.expect(t, ok && gp.req_id == 8 && len(gp.sizes_pt) == 40)
		testing.expect_value(t, gp.sizes_pt[0], dagda.Size{612, 792})
		testing.expect_value(t, gp.sizes_pt[39], dagda.Size{651, 753})
	}

	// Rendered (exact RGBA payload)
	{
		rgba := [?]u8{
			255, 0, 0, 255, 0, 255, 0, 255,
			0, 0, 255, 255, 255, 255, 255, 255,
		}
		rep: Reply = Rep_Rendered{req_id = 9, width = 2, height = 2, rgba = rgba[:]}
		buf: bytes.Buffer
		defer bytes.buffer_destroy(&buf)
		testing.expect_value(t, write_reply(bytes.buffer_to_stream(&buf), rep), Decode_Status.Ok)
		got, st := read_reply(bytes.buffer_to_stream(&buf))
		testing.expect_value(t, st, Decode_Status.Ok)
		defer reply_destroy(&got)
		gr, ok := got.(Rep_Rendered)
		testing.expect(t, ok && gr.req_id == 9 && gr.width == 2 && gr.height == 2 && len(gr.rgba) == 16)
		for b, i in rgba {
			testing.expect_value(t, gr.rgba[i], b)
		}
	}
}

@(test)
test_truncated_oversized_and_malformed_frames :: proc(t: ^testing.T) {
	// Empty buffer -> Eof; 1..4 bytes -> Truncated.
	_, st0 := decode_header(nil)
	testing.expect_value(t, st0, Decode_Status.Eof)
	for n in 1 ..< HEADER_BYTES {
		partial := [HEADER_BYTES]u8{1, 0, 0, 0, u8(Frame_Kind.Req_Quit)}
		_, st := decode_header(partial[:n])
		testing.expect_value(t, st, Decode_Status.Truncated)
	}

	// Oversized length (> 256 MiB + 16) rejected at header decode before reading.
	oversized: [HEADER_BYTES]u8
	endian.put_u32(oversized[0:4], .Little, MAX_FRAME_PAYLOAD + 1)
	oversized[4] = u8(Frame_Kind.Rep_Rendered)
	_, ost := decode_header(oversized[:])
	testing.expect_value(t, ost, Decode_Status.Oversized)

	// Streaming read_reply rejects oversized header without reading payload.
	{
		buf: bytes.Buffer
		defer bytes.buffer_destroy(&buf)
		bytes.buffer_write(&buf, oversized[:])
		_, st := read_reply(bytes.buffer_to_stream(&buf))
		testing.expect_value(t, st, Decode_Status.Oversized)
	}

	// Unknown kind rejected.
	bad_kind := [HEADER_BYTES]u8{0, 0, 0, 0, 99}
	_, kst := decode_header(bad_kind[:])
	testing.expect_value(t, kst, Decode_Status.Invalid_Kind)

	// Request kind passed to decode_reply (and vice versa) rejected.
	q_frame, qst := encode_request(Req_Quit{})
	testing.expect_value(t, qst, Decode_Status.Ok)
	defer delete(q_frame)
	_, wrong_dir := decode_reply(q_frame)
	testing.expect_value(t, wrong_dir, Decode_Status.Invalid_Kind)

	// Truncated payload on streaming read_reply (header says 20 bytes, only 10 available).
	{
		opened, st := encode_reply(Rep_Opened{req_id = 1, doc = 2, page_count = 3})
		testing.expect_value(t, st, Decode_Status.Ok)
		defer delete(opened)

		buf: bytes.Buffer
		defer bytes.buffer_destroy(&buf)
		bytes.buffer_write(&buf, opened[:HEADER_BYTES + 10])
		_, rst := read_reply(bytes.buffer_to_stream(&buf))
		testing.expect_value(t, rst, Decode_Status.Truncated)
	}

	// Trailing garbage byte rejected.
	{
		opened, st := encode_reply(Rep_Opened{req_id = 1, doc = 2, page_count = 3})
		testing.expect_value(t, st, Decode_Status.Ok)
		defer delete(opened)
		extended := make([]u8, len(opened) + 1)
		defer delete(extended)
		copy(extended, opened)
		_, tst := decode_reply(extended)
		testing.expect_value(t, tst, Decode_Status.Invalid_Payload)
	}

	// Invalid error codes (0 and 255) rejected.
	for bad_code in ([?]u8{0, 255}) {
		raw: [HEADER_BYTES + 9]u8
		encode_header(raw[:HEADER_BYTES], {length = 9, kind = .Rep_Error})
		raw[HEADER_BYTES + 8] = bad_code
		_, est := decode_reply(raw[:])
		testing.expect_value(t, est, Decode_Status.Invalid_Payload)
	}

	// Hostile Rendered frame claiming huge length with mismatched width/height
	// is rejected BEFORE allocating or reading pixel data.
	{
		raw: [HEADER_BYTES + 16]u8
		endian.put_u32(raw[0:4], .Little, MAX_FRAME_PAYLOAD) // claims 256 MiB + 16
		raw[4] = u8(Frame_Kind.Rep_Rendered)
		endian.put_u64(raw[5:13], .Little, 77)
		endian.put_u32(raw[13:17], .Little, 2) // 2x2 = 16 B != 256 MiB
		endian.put_u32(raw[17:21], .Little, 2)
		buf: bytes.Buffer
		defer bytes.buffer_destroy(&buf)
		bytes.buffer_write(&buf, raw[:])
		_, st := read_reply(bytes.buffer_to_stream(&buf))
		testing.expect_value(t, st, Decode_Status.Invalid_Payload)
	}

	// Hostile Rendered frame exceeding max_axis or max_pixels rejected before pixel read.
	{
		raw: [HEADER_BYTES + 16]u8
		endian.put_u32(raw[0:4], .Little, 16 + 4)
		raw[4] = u8(Frame_Kind.Rep_Rendered)
		endian.put_u64(raw[5:13], .Little, 78)
		endian.put_u32(raw[13:17], .Little, DEFAULT_MAX_AXIS_PX + 1)
		endian.put_u32(raw[17:21], .Little, 1)
		buf: bytes.Buffer
		defer bytes.buffer_destroy(&buf)
		bytes.buffer_write(&buf, raw[:])
		_, st := read_reply(bytes.buffer_to_stream(&buf))
		testing.expect_value(t, st, Decode_Status.Limit_Exceeded)
	}

	// Open with empty path or embedded NUL rejected.
	_, st_empty := encode_request(Req_Open{req_id = 1, path = ""})
	testing.expect_value(t, st_empty, Decode_Status.Invalid_Payload)
	_, st_nul := encode_request(Req_Open{req_id = 1, path = "a\x00b.pdf"})
	testing.expect_value(t, st_nul, Decode_Status.Invalid_Payload)

	// Render with NaN / non-positive scale or out-of-range page rejected.
	_, st_nan := encode_request(Req_Render{req_id = 1, doc = 1, page = 0, scale = math.nan_f32()})
	testing.expect_value(t, st_nan, Decode_Status.Invalid_Payload)
	_, st_zero := encode_request(Req_Render{req_id = 1, doc = 1, page = 0, scale = 0})
	testing.expect_value(t, st_zero, Decode_Status.Invalid_Payload)

	// Opened exceeding max_pages rejected.
	_, st_pages := encode_reply(Rep_Opened{req_id = 1, doc = 1, page_count = DEFAULT_MAX_PAGES + 1})
	testing.expect_value(t, st_pages, Decode_Status.Limit_Exceeded)

	// Pages with non-positive or infinite size rejected.
	bad_sizes := [?]dagda.Size{{100, math.inf_f32(1)}}
	_, st_inf := encode_reply(Rep_Pages{req_id = 1, sizes_pt = bad_sizes[:]})
	testing.expect_value(t, st_inf, Decode_Status.Invalid_Payload)
}

@(test)
test_dimension_limits_and_compute :: proc(t: ^testing.T) {
	// Standard US Letter (612 x 792 pt) at 2x scale -> 1224 x 1584 px.
	w, h, ok := compute_render_dimensions({612, 792}, 2.0)
	testing.expect(t, ok)
	testing.expect_value(t, w, u32(1224))
	testing.expect_value(t, h, u32(1584))

	// Giant hostile page box (1e9 x 1e9 pt) rejected cleanly.
	_, _, ok_giant := compute_render_dimensions({1e9, 1e9}, 1.0)
	testing.expect(t, !ok_giant)

	// Axis cap (16384) and pixel cap (64 MP): 16384 x 4096 = 64 MP fits; 16384 x 4097 exceeds.
	bytes_ok, ok_max := check_render_dimensions(16384, 4096)
	testing.expect(t, ok_max)
	testing.expect_value(t, bytes_ok, u64(64 * 1024 * 1024) * 4)
	_, ok_over := check_render_dimensions(16384, 4097)
	testing.expect(t, !ok_over)
	_, ok_axis := check_render_dimensions(16385, 1)
	testing.expect(t, !ok_axis)
	_, ok_zero := check_render_dimensions(0, 100)
	testing.expect(t, !ok_zero)
}
