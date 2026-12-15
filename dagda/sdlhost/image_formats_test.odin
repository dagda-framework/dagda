#+test
package sdlhost

import "base:runtime"
import "core:hash"
import "core:sync"
import "core:testing"
import "core:time"
import "dagda:dagda"
import sdl "vendor:sdl3"

@(private = "file")
fmt_read_px :: proc(r: ^sdl.Renderer, surface: ^sdl.Surface, x, y: i32) -> sdl.Color {
	sdl.FlushRenderer(r)
	c: sdl.Color
	_ = sdl.ReadSurfacePixel(surface, x, y, &c.r, &c.g, &c.b, &c.a)
	return c
}

@(private = "file")
Fmt_Async_Scene :: struct {
	el:      dagda.Canvas_Element,
	calls:   int,
	last_ok: bool,
	last_w:  int,
	last_h:  int,
}

@(private = "file")
fmt_async_canvas :: proc(data: rawptr) -> dagda.Canvas {
	s := (^Fmt_Async_Scene)(data)
	return {size = {24, 24}, elements = ([^]dagda.Canvas_Element)(&s.el)[:1]}
}

@(private = "file")
fmt_async_on_image :: proc(data: rawptr, id: u64, w, h: int, ok: bool) {
	_ = id
	s := (^Fmt_Async_Scene)(data)
	s.calls += 1
	s.last_ok, s.last_w, s.last_h = ok, w, h
}

// Unit tests for WebP (still and animated), animated GIF, APNG, SVG icons,
// host-clock animation lifecycle, offscreen pausing, reduced motion, idle
// wakeups, and --clock driven (#344).

// --- Synthetic test-asset builders -----------------------------------------

// Solid 16x16 lossy VP8 WebP encoded with cwebp (approx RGBA 220, 90, 40, 255).
@(private = "file")
TEST_LOSSY_VP8_WEBP := [72]u8{
	0x52, 0x49, 0x46, 0x46, 0x40, 0x00, 0x00, 0x00, 0x57, 0x45, 0x42, 0x50, 0x56, 0x50, 0x38, 0x20,
	0x34, 0x00, 0x00, 0x00, 0xf0, 0x01, 0x00, 0x9d, 0x01, 0x2a, 0x10, 0x00, 0x10, 0x00, 0x00, 0xc0,
	0x12, 0x25, 0xa0, 0x02, 0x74, 0xba, 0x01, 0xf8, 0x00, 0x04, 0xc8, 0x00, 0x00, 0xfe, 0xda, 0x26,
	0xff, 0xef, 0xbe, 0x1e, 0xf7, 0xc3, 0xde, 0xf8, 0x7f, 0x9c, 0x5f, 0xfe, 0xa7, 0x4f, 0xea, 0x74,
	0xfe, 0xa7, 0x4f, 0xfe, 0x9c, 0xe0, 0x00, 0x00,
}

@(private = "file")
Bit_Writer_LE :: struct {
	buf:  [dynamic]u8,
	acc:  u64,
	bits: uint,
}

@(private = "file")
bw_put :: proc(w: ^Bit_Writer_LE, val: u64, nbits: uint) {
	w.acc |= (val & ((u64(1) << nbits) - 1)) << w.bits
	w.bits += nbits
	for w.bits >= 8 {
		append(&w.buf, u8(w.acc & 0xFF))
		w.acc >>= 8
		w.bits -= 8
	}
}

@(private = "file")
bw_flush :: proc(w: ^Bit_Writer_LE) {
	if w.bits > 0 {
		append(&w.buf, u8(w.acc & 0xFF))
		w.acc = 0
		w.bits = 0
	}
}

// make_vp8l_chunk_solid encodes a valid lossless VP8L chunk payload for a
// solid-colour w x h RGBA image using 1-symbol simple prefix codes.
@(private = "file")
make_vp8l_payload_solid :: proc(w, h: int, c: dagda.Color, allocator := context.allocator) -> []u8 {
	bw := Bit_Writer_LE{buf = make([dynamic]u8, 0, 32, allocator)}
	bw_put(&bw, 0x2F, 8) // VP8L signature
	bw_put(&bw, u64(w - 1), 14)
	bw_put(&bw, u64(h - 1), 14)
	bw_put(&bw, c.a < 255 ? 1 : 0, 1) // alpha_is_used
	bw_put(&bw, 0, 3)                 // version 0
	bw_put(&bw, 0, 1)                 // no transforms
	bw_put(&bw, 0, 1)                 // no color cache
	bw_put(&bw, 0, 1)                 // no meta prefix codes
	// 5 single-symbol simple prefix codes: Green, Red, Blue, Alpha, Distance.
	syms := [5]u8{c.g, c.r, c.b, c.a, 0}
	for s in syms {
		bw_put(&bw, 1, 1) // simple code
		bw_put(&bw, 0, 1) // 1 symbol (num_symbols - 1 = 0)
		bw_put(&bw, 1, 1) // 8-bit first symbol
		bw_put(&bw, u64(s), 8)
	}
	bw_flush(&bw)
	return bw.buf[:]
}

@(private = "file")
append_riff_chunk :: proc(out: ^[dynamic]u8, tag: string, payload: []u8) {
	for i in 0 ..< 4 { append(out, tag[i]) }
	sz := u32(len(payload))
	append(out, u8(sz), u8(sz >> 8), u8(sz >> 16), u8(sz >> 24))
	append(out, ..payload)
	if (len(payload) & 1) != 0 {
		append(out, 0)
	}
}

@(private = "file")
make_still_webp_solid :: proc(w, h: int, c: dagda.Color, allocator := context.allocator) -> []u8 {
	vp8l := make_vp8l_payload_solid(w, h, c, allocator)
	defer delete(vp8l, allocator)
	out := make([dynamic]u8, 0, 32 + len(vp8l), allocator)
	append(&out, 'R', 'I', 'F', 'F', 0, 0, 0, 0, 'W', 'E', 'B', 'P')
	append_riff_chunk(&out, "VP8L", vp8l)
	riff_sz := u32(len(out) - 8)
	out[4], out[5], out[6], out[7] = u8(riff_sz), u8(riff_sz >> 8), u8(riff_sz >> 16), u8(riff_sz >> 24)
	return out[:]
}

@(private = "file")
Test_Webp_Frame :: struct {
	x, y, w, h: int,
	color:      dagda.Color,
	delay_ms:   u32,
	dispose_bg: bool,
	no_blend:   bool,
}

@(private = "file")
make_anim_webp :: proc(cw, ch: int, loop_count: u16, frames: []Test_Webp_Frame, allocator := context.allocator) -> []u8 {
	out := make([dynamic]u8, 0, 256, allocator)
	append(&out, 'R', 'I', 'F', 'F', 0, 0, 0, 0, 'W', 'E', 'B', 'P')
	vp8x := [10]u8{
		0x12, // alpha + animation flags
		0, 0, 0,
		u8(cw - 1), u8((cw - 1) >> 8), u8((cw - 1) >> 16),
		u8(ch - 1), u8((ch - 1) >> 8), u8((ch - 1) >> 16),
	}
	append_riff_chunk(&out, "VP8X", vp8x[:])
	anim := [6]u8{0, 0, 0, 0, u8(loop_count), u8(loop_count >> 8)}
	append_riff_chunk(&out, "ANIM", anim[:])

	for f in frames {
		vp8l := make_vp8l_payload_solid(f.w, f.h, f.color, allocator)
		defer delete(vp8l, allocator)
		anmf := make([dynamic]u8, 0, 24 + len(vp8l), allocator)
		defer delete(anmf)
		hx, hy := u32(f.x / 2), u32(f.y / 2)
		fw, fh := u32(f.w - 1), u32(f.h - 1)
		flags: u8 = (f.dispose_bg ? 0x01 : 0) | (f.no_blend ? 0x02 : 0)
		append(&anmf,
			u8(hx), u8(hx >> 8), u8(hx >> 16),
			u8(hy), u8(hy >> 8), u8(hy >> 16),
			u8(fw), u8(fw >> 8), u8(fw >> 16),
			u8(fh), u8(fh >> 8), u8(fh >> 16),
			u8(f.delay_ms), u8(f.delay_ms >> 8), u8(f.delay_ms >> 16),
			flags,
		)
		append_riff_chunk(&anmf, "VP8L", vp8l)
		append_riff_chunk(&out, "ANMF", anmf[:])
	}
	riff_sz := u32(len(out) - 8)
	out[4], out[5], out[6], out[7] = u8(riff_sz), u8(riff_sz >> 8), u8(riff_sz >> 16), u8(riff_sz >> 24)
	return out[:]
}

// make_test_gif builds a valid GIF89a with a 4-colour global palette; each
// frame fills the canvas with a single palette index using uncompressed LZW
// (clear code before overflowing). loop_reps < 0 omits NETSCAPE2.0 (play once).
@(private = "file")
make_test_gif :: proc(
	w, h: int,
	palette: [4][3]u8,
	frame_indices: []u8,
	delays_cs: []u16,
	loop_reps: int,
	allocator := context.allocator,
) -> []u8 {
	out := make([dynamic]u8, 0, 256, allocator)
	append(&out, 'G', 'I', 'F', '8', '9', 'a')
	append(&out, u8(w), u8(w >> 8), u8(h), u8(h >> 8))
	append(&out, 0x91, 0x00, 0x00) // GCT flag + 4 entries (size=1 -> 2^(1+1)=4)
	for c in palette {
		append(&out, c[0], c[1], c[2])
	}
	if loop_reps >= 0 {
		append(&out, 0x21, 0xFF, 0x0B)
		for ch in "NETSCAPE2.0" { append(&out, u8(ch)) }
		append(&out, 0x03, 0x01, u8(loop_reps), u8(loop_reps >> 8), 0x00)
	}
	for fidx, fi in frame_indices {
		delay := fi < len(delays_cs) ? delays_cs[fi] : 10
		append(&out, 0x21, 0xF9, 0x04, 0x04, u8(delay), u8(delay >> 8), 0x00, 0x00)
		append(&out, 0x2C, 0, 0, 0, 0, u8(w), u8(w >> 8), u8(h), u8(h >> 8), 0x00)
		// LZW min code size = 2 (clear=4, eoi=5, codes 3 bits wide until 8).
		append(&out, 0x02)
		bw := Bit_Writer_LE{buf = make([dynamic]u8, 0, 64, allocator)}
		defer delete(bw.buf)
		bw_put(&bw, 4, 3) // clear
		total := w * h
		since_clear := 0
		for _ in 0 ..< total {
			bw_put(&bw, u64(fidx & 3), 3)
			since_clear += 1
			if since_clear == 2 {
				bw_put(&bw, 4, 3) // reset before code width grows to 4 bits
				since_clear = 0
			}
		}
		bw_put(&bw, 5, 3) // EOI
		bw_flush(&bw)
		pos := 0
		for pos < len(bw.buf) {
			chunk := min(255, len(bw.buf) - pos)
			append(&out, u8(chunk))
			append(&out, ..bw.buf[pos : pos + chunk])
			pos += chunk
		}
		append(&out, 0x00)
	}
	append(&out, 0x3B)
	return out[:]
}

// zlib_store_rgba wraps raw PNG scanlines (filter byte 0 + RGBA rows) into a
// valid uncompressed (stored) zlib stream with exact Adler-32 checksum.
@(private = "file")
zlib_store_rgba :: proc(w, h: int, c: dagda.Color, allocator := context.allocator) -> []u8 {
	raw_len := h * (1 + w * 4)
	raw := make([]u8, raw_len, allocator)
	defer delete(raw, allocator)
	for y in 0 ..< h {
		row := y * (1 + w * 4)
		raw[row] = 0 // filter None
		for x in 0 ..< w {
			o := row + 1 + x * 4
			raw[o + 0], raw[o + 1], raw[o + 2], raw[o + 3] = c.r, c.g, c.b, c.a
		}
	}
	out := make([dynamic]u8, 0, raw_len + 16, allocator)
	append(&out, 0x78, 0x01) // zlib header (deflate, 32K, no dict)
	pos := 0
	for pos < len(raw) {
		n := min(65535, len(raw) - pos)
		final_bit: u8 = (pos + n == len(raw)) ? 1 : 0
		append(&out, final_bit)
		ln := u16(n)
		nln := ~ln
		append(&out, u8(ln), u8(ln >> 8), u8(nln), u8(nln >> 8))
		append(&out, ..raw[pos : pos + n])
		pos += n
	}
	adler := hash.adler32(raw)
	append(&out, u8(adler >> 24), u8(adler >> 16), u8(adler >> 8), u8(adler))
	return out[:]
}

@(private = "file")
Test_Apng_Frame :: struct {
	x, y, w, h: int,
	color:      dagda.Color,
	delay_num:  u16,
	delay_den:  u16,
	dispose_op: u8,
	blend_op:   u8,
}

@(private = "file")
make_test_apng :: proc(cw, ch: int, num_plays: u32, frames: []Test_Apng_Frame, allocator := context.allocator) -> []u8 {
	out := make([dynamic]u8, 0, 512, allocator)
	append(&out, 0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A)
	put_be32 :: proc(dst: []u8, v: u32) {
		dst[0], dst[1], dst[2], dst[3] = u8(v >> 24), u8(v >> 16), u8(v >> 8), u8(v)
	}
	put_chunk :: proc(out: ^[dynamic]u8, tag: [4]u8, payload: []u8) {
		base := len(out)
		resize(out, base + 12 + len(payload))
		put_be32(out[base : base + 4], u32(len(payload)))
		t := tag
		copy(out[base + 4 : base + 8], t[:])
		if len(payload) > 0 { copy(out[base + 8 : base + 8 + len(payload)], payload) }
		crc := hash.crc32(out[base + 4 : base + 8 + len(payload)])
		put_be32(out[base + 8 + len(payload) : base + 12 + len(payload)], crc)
	}
	ihdr: [13]u8
	put_be32(ihdr[0:4], u32(cw))
	put_be32(ihdr[4:8], u32(ch))
	ihdr[8], ihdr[9], ihdr[10], ihdr[11], ihdr[12] = 8, 6, 0, 0, 0 // 8-bit RGBA
	put_chunk(&out, {'I', 'H', 'D', 'R'}, ihdr[:])

	actl: [8]u8
	put_be32(actl[0:4], u32(len(frames)))
	put_be32(actl[4:8], num_plays)
	put_chunk(&out, {'a', 'c', 'T', 'L'}, actl[:])

	seq: u32 = 0
	for f, i in frames {
		fctl: [26]u8
		put_be32(fctl[0:4], seq); seq += 1
		put_be32(fctl[4:8], u32(f.w))
		put_be32(fctl[8:12], u32(f.h))
		put_be32(fctl[12:16], u32(f.x))
		put_be32(fctl[16:20], u32(f.y))
		fctl[20], fctl[21] = u8(f.delay_num >> 8), u8(f.delay_num)
		fctl[22], fctl[23] = u8(f.delay_den >> 8), u8(f.delay_den)
		fctl[24] = f.dispose_op
		fctl[25] = f.blend_op
		put_chunk(&out, {'f', 'c', 'T', 'L'}, fctl[:])

		z := zlib_store_rgba(f.w, f.h, f.color, allocator)
		defer delete(z, allocator)
		if i == 0 {
			put_chunk(&out, {'I', 'D', 'A', 'T'}, z)
		} else {
			fdat := make([]u8, 4 + len(z), allocator)
			defer delete(fdat, allocator)
			put_be32(fdat[0:4], seq); seq += 1
			copy(fdat[4:], z)
			put_chunk(&out, {'f', 'd', 'A', 'T'}, fdat)
		}
	}
	put_chunk(&out, {'I', 'E', 'N', 'D'}, nil)
	return out[:]
}

// --- Tests -----------------------------------------------------------------

@(test)
test_webp_still_and_animated_decode :: proc(t: ^testing.T) {
	// 1. Lossy VP8 still WebP.
	lossy, ok_lossy := image_decode_webp(TEST_LOSSY_VP8_WEBP[:], 1)
	defer decoded_image_free(&lossy)
	testing.expect(t, ok_lossy)
	testing.expect_value(t, lossy.width, 16)
	testing.expect_value(t, lossy.height, 16)
	testing.expect_value(t, len(lossy.frames), 0)
	if len(lossy.pixels) >= 4 {
		// Lossy VP8 of (220, 90, 40, 255): within +/-12 per channel.
		testing.expect(t, abs(int(lossy.pixels[0]) - 220) <= 12)
		testing.expect(t, abs(int(lossy.pixels[1]) - 90) <= 12)
		testing.expect(t, abs(int(lossy.pixels[2]) - 40) <= 12)
		testing.expect_value(t, lossy.pixels[3], u8(255))
	}

	// 2. Lossless VP8L still WebP with alpha.
	still_bytes := make_still_webp_solid(8, 6, {40, 180, 90, 200})
	defer delete(still_bytes)
	still, ok_still := image_decode_webp(still_bytes, 1)
	defer decoded_image_free(&still)
	testing.expect(t, ok_still)
	testing.expect_value(t, still.width, 8)
	testing.expect_value(t, still.height, 6)
	testing.expect_value(t, len(still.frames), 0)
	if len(still.pixels) >= 4 {
		testing.expect_value(t, [4]u8{still.pixels[0], still.pixels[1], still.pixels[2], still.pixels[3]}, [4]u8{40, 180, 90, 200})
	}

	// 3. Animated WebP: 3 frames testing sub-rect, blend, and dispose-to-background.
	anim_spec := [?]Test_Webp_Frame{
		{x = 0, y = 0, w = 8, h = 8, color = {200, 40, 40, 255}, delay_ms = 80, dispose_bg = false, no_blend = true},
		{x = 4, y = 4, w = 4, h = 4, color = {40, 200, 40, 255}, delay_ms = 120, dispose_bg = true, no_blend = false},
		{x = 0, y = 0, w = 4, h = 4, color = {40, 40, 220, 255}, delay_ms = 150, dispose_bg = false, no_blend = true},
	}
	anim_bytes := make_anim_webp(8, 8, 0, anim_spec[:])
	defer delete(anim_bytes)
	anim, ok_anim := image_decode_webp(anim_bytes, 1)
	defer decoded_image_free(&anim)
	testing.expect(t, ok_anim)
	testing.expect_value(t, anim.width, 8)
	testing.expect_value(t, anim.height, 8)
	testing.expect_value(t, len(anim.frames), 3)
	testing.expect_value(t, anim.loop_count, u32(0))
	if len(anim.frames) == 3 {
		testing.expect_value(t, anim.frames[0].delay_ms, u32(80))
		testing.expect_value(t, anim.frames[1].delay_ms, u32(120))
		testing.expect_value(t, anim.frames[2].delay_ms, u32(150))
		// Frame 0: whole canvas red.
		testing.expect_value(t, anim.frames[0].pixels[0], u8(200))
		// Frame 1: top-left stays red, bottom-right (4,4) is green.
		f1_tl := anim.frames[1].pixels[0:4]
		f1_br := anim.frames[1].pixels[(4 * 8 + 4) * 4 : (4 * 8 + 4) * 4 + 4]
		testing.expect_value(t, [4]u8{f1_tl[0], f1_tl[1], f1_tl[2], f1_tl[3]}, [4]u8{200, 40, 40, 255})
		testing.expect_value(t, [4]u8{f1_br[0], f1_br[1], f1_br[2], f1_br[3]}, [4]u8{40, 200, 40, 255})
		// Frame 2: frame 1 disposed bottom-right to transparent; top-left is now blue.
		f2_tl := anim.frames[2].pixels[0:4]
		f2_br := anim.frames[2].pixels[(4 * 8 + 4) * 4 : (4 * 8 + 4) * 4 + 4]
		testing.expect_value(t, [4]u8{f2_tl[0], f2_tl[1], f2_tl[2], f2_tl[3]}, [4]u8{40, 40, 220, 255})
		testing.expect_value(t, [4]u8{f2_br[0], f2_br[1], f2_br[2], f2_br[3]}, [4]u8{0, 0, 0, 0})
	}

	// 4. Corrupt/truncated WebP fails cleanly without leaks.
	junk := [?]u8{'R', 'I', 'F', 'F', 4, 0, 0, 0, 'W', 'E', 'B', 'P', 0, 0}
	bad, ok_bad := image_decode_webp(junk[:], 1)
	defer decoded_image_free(&bad)
	testing.expect(t, !ok_bad)
}

@(test)
test_gif_still_and_animated_decode :: proc(t: ^testing.T) {
	pal := [4][3]u8{{220, 40, 40}, {40, 200, 60}, {50, 80, 230}, {240, 210, 50}}

	// Still 1-frame GIF.
	still_bytes := make_test_gif(6, 4, pal, {2}, {10}, -1)
	defer delete(still_bytes)
	still, ok_still := image_decode_gif(still_bytes, 1)
	defer decoded_image_free(&still)
	testing.expect(t, ok_still)
	testing.expect_value(t, still.width, 6)
	testing.expect_value(t, still.height, 4)
	testing.expect_value(t, len(still.frames), 0)
	if len(still.pixels) >= 4 {
		testing.expect_value(t, [4]u8{still.pixels[0], still.pixels[1], still.pixels[2], still.pixels[3]}, [4]u8{50, 80, 230, 255})
	}

	// Animated 3-frame GIF with infinite loop (NETSCAPE2.0 count = 0).
	anim_bytes := make_test_gif(4, 4, pal, {0, 1, 2}, {10, 15, 20}, 0)
	defer delete(anim_bytes)
	anim, ok_anim := image_decode_gif(anim_bytes, 1)
	defer decoded_image_free(&anim)
	testing.expect(t, ok_anim)
	testing.expect_value(t, len(anim.frames), 3)
	testing.expect_value(t, anim.loop_count, u32(0))
	if len(anim.frames) == 3 {
		testing.expect_value(t, anim.frames[0].delay_ms, u32(100))
		testing.expect_value(t, anim.frames[1].delay_ms, u32(150))
		testing.expect_value(t, anim.frames[2].delay_ms, u32(200))
		testing.expect_value(t, anim.frames[0].pixels[0], u8(220))
		testing.expect_value(t, anim.frames[1].pixels[1], u8(200))
		testing.expect_value(t, anim.frames[2].pixels[2], u8(230))
	}

	// Finite loop count: NETSCAPE2.0 repetitions = 2 -> total 3 plays.
	fin_bytes := make_test_gif(4, 4, pal, {0, 1}, {10, 10}, 2)
	defer delete(fin_bytes)
	fin, ok_fin := image_decode_gif(fin_bytes, 1)
	defer decoded_image_free(&fin)
	testing.expect(t, ok_fin)
	testing.expect_value(t, fin.loop_count, u32(3))

	// Garbage rejected.
	bad_data := [?]u8{'G', 'I', 'F', '8', '9', 'a', 0, 0}
	bad, ok_bad := image_decode_gif(bad_data[:], 1)
	defer decoded_image_free(&bad)
	testing.expect(t, !ok_bad)
}

@(test)
test_apng_decode_and_png_opt_in :: proc(t: ^testing.T) {
	spec := [?]Test_Apng_Frame{
		{x = 0, y = 0, w = 8, h = 8, color = {200, 30, 30, 255}, delay_num = 1, delay_den = 10, dispose_op = 0, blend_op = 0},
		{x = 4, y = 0, w = 4, h = 4, color = {30, 200, 30, 255}, delay_num = 15, delay_den = 100, dispose_op = 2, blend_op = 0}, // PREVIOUS
		{x = 0, y = 4, w = 4, h = 4, color = {30, 30, 210, 255}, delay_num = 2, delay_den = 10, dispose_op = 1, blend_op = 1},  // BACKGROUND + OVER
	}
	bytes := make_test_apng(8, 8, 0, spec[:])
	defer delete(bytes)

	testing.expect(t, png_has_actl(bytes))

	// Explicit .APNG animates all 3 frames.
	src_apng := Image_Source{id = 1, format = .APNG, bytes = bytes}
	testing.expect(t, image_source_processed(src_apng))
	dec, ok := image_decode_processed(src_apng)
	defer decoded_image_free(&dec)
	testing.expect(t, ok)
	testing.expect_value(t, dec.width, 8)
	testing.expect_value(t, dec.height, 8)
	testing.expect_value(t, len(dec.frames), 3)
	testing.expect_value(t, dec.loop_count, u32(0))
	if len(dec.frames) == 3 {
		testing.expect_value(t, dec.frames[0].delay_ms, u32(100))
		testing.expect_value(t, dec.frames[1].delay_ms, u32(150))
		testing.expect_value(t, dec.frames[2].delay_ms, u32(200))
		// Frame 1 top-right (4,0) is green; frame 2 restored previous (red) there and put blue at (0,4).
		f1_tr := dec.frames[1].pixels[4 * 4 : 4 * 4 + 4]
		f2_tr := dec.frames[2].pixels[4 * 4 : 4 * 4 + 4]
		f2_bl := dec.frames[2].pixels[(4 * 8 + 0) * 4 : (4 * 8 + 0) * 4 + 4]
		testing.expect_value(t, [4]u8{f1_tr[0], f1_tr[1], f1_tr[2], f1_tr[3]}, [4]u8{30, 200, 30, 255})
		testing.expect_value(t, [4]u8{f2_tr[0], f2_tr[1], f2_tr[2], f2_tr[3]}, [4]u8{200, 30, 30, 255})
		testing.expect_value(t, [4]u8{f2_bl[0], f2_bl[1], f2_bl[2], f2_bl[3]}, [4]u8{30, 30, 210, 255})
	}

	// .PNG stays strictly static (animation is opt-in via .APNG).
	src_png := Image_Source{id = 2, format = .PNG, bytes = bytes}
	testing.expect(t, !image_source_processed(src_png))
	dec_static, ok_static := image_decode_processed(src_png)
	defer decoded_image_free(&dec_static)
	testing.expect(t, ok_static)
	testing.expect_value(t, len(dec_static.frames), 0)
	testing.expect_value(t, dec_static.width, 8)
	testing.expect_value(t, dec_static.height, 8)
}

@(test)
test_svg_rasterize_size_density_tint_and_cache :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	svg_str := `<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24"><circle cx="12" cy="12" r="10" fill="currentColor"/></svg>`
	svg_bytes := transmute([]u8)svg_str

	surface := sdl.CreateSurface(96, 96, .RGBA32)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	r := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, r != nil) { return }
	defer sdl.DestroyRenderer(r)

	h := Host{renderer = r, viewport = {48, 48}}
	defer image_fill_cache_destroy(&h.image_fill_cache)
	defer destroy_image_cache(&h)

	sources := [?]Image_Source{{id = 10, format = .SVG, bytes = svg_bytes}}
	h.app.images = sources[:]

	// Frame 1: tinted blue (24x24) and red (48x48) miss the untinted base raster,
	// queue worker rasterization without blocking the host, and paint nothing yet.
	sdl.SetRenderDrawColor(r, 255, 255, 255, 255)
	sdl.RenderClear(r)
	image_frame_begin(&h)
	g1 := Graphic{id = 1, image_id = 10, image_fit = .Fit, image_tint = {20, 100, 240, 255}}
	draw_image(&h, g1, {0, 0, 24, 24}, 1, 1)
	g2 := Graphic{id = 2, image_id = 10, image_fit = .Fit, image_tint = {230, 40, 50, 255}}
	draw_image(&h, g2, {24, 0, 48, 48}, 2, 2)
	testing.expect_value(t, fmt_read_px(r, surface, 12, 12), sdl.Color{255, 255, 255, 255})

	// Wait for worker rasterization and drain into cache.
	testing.expect(t, image_async_wait(&h, 10 * time.Second))
	testing.expect(t, image_async_drain(&h))

	// Frame 2: both target-size tinted rasters hit cache and paint crisp.
	sdl.SetRenderDrawColor(r, 255, 255, 255, 255)
	sdl.RenderClear(r)
	image_frame_begin(&h)
	draw_image(&h, g1, {0, 0, 24, 24}, 1, 1)
	draw_image(&h, g2, {24, 0, 48, 48}, 2, 2)

	c1 := fmt_read_px(r, surface, 12, 12)
	c2 := fmt_read_px(r, surface, 48, 24)
	testing.expect_value(t, c1, sdl.Color{20, 100, 240, 255})
	testing.expect_value(t, c2, sdl.Color{230, 40, 50, 255})
	testing.expect_value(t, fmt_read_px(r, surface, 0, 0), sdl.Color{255, 255, 255, 255})

	// Cache holds two distinct rasters (24x24 blue and 48x48 red).
	entry := cached_image_entry_ptr(&h, 10)
	if testing.expect(t, entry != nil && entry.svg != nil) {
		testing.expect_value(t, len(entry.svg.rasters), 2)
		// Drawing the same sizes/tints again hits cache without enqueueing worker jobs.
		image_frame_begin(&h)
		draw_image(&h, g1, {0, 0, 24, 24}, 1, 1)
		draw_image(&h, g2, {24, 0, 48, 48}, 2, 2)
		testing.expect(t, !image_async_busy(&h))
		testing.expect_value(t, len(entry.svg.rasters), 2)

		// Resizing blue icon to 36x36 immediately displays the previous blue raster
		// (no blank flash!) while queuing 36x36 on the worker.
		sdl.SetRenderDrawColor(r, 255, 255, 255, 255)
		sdl.RenderClear(r)
		image_frame_begin(&h)
		draw_image(&h, g1, {0, 0, 36, 36}, 1, 1)
		testing.expect_value(t, fmt_read_px(r, surface, 18, 18), sdl.Color{20, 100, 240, 255})
		testing.expect(t, image_async_wait(&h, 10 * time.Second))
		testing.expect(t, image_async_drain(&h))
	}

	// Invalid SVG fails cleanly.
	bad_svg := transmute([]u8)string("not an svg at all")
	bad, ok_bad := image_decode_svg({id = 11, format = .SVG, bytes = bad_svg})
	defer decoded_image_free(&bad)
	testing.expect(t, !ok_bad)
}

@(private = "file")
Anim_Scene :: struct {
	el: dagda.Canvas_Element,
}

@(private = "file")
anim_scene_canvas :: proc(data: rawptr) -> dagda.Canvas {
	s := (^Anim_Scene)(data)
	return {size = {32, 32}, elements = ([^]dagda.Canvas_Element)(&s.el)[:1]}
}

@(test)
test_anim_driven_clock_offscreen_pause_and_reduced_motion :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	surface := sdl.CreateSurface(32, 32, .RGBA32)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	r := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, r != nil) { return }
	defer sdl.DestroyRenderer(r)

	pal := [4][3]u8{{220, 30, 30}, {30, 200, 40}, {40, 60, 230}, {0, 0, 0}}
	gif_bytes := make_test_gif(8, 8, pal, {0, 1, 2}, {10, 10, 10}, 0) // 100ms per frame, infinite
	defer delete(gif_bytes)

	h := Host{renderer = r, viewport = {32, 32}}
	host_clock_init(&h, driven = true)
	h.app.reduced_motion = .Off
	defer host_clock_destroy(&h.clock)
	defer dagda.frame_destroy(&h.frame)
	defer dagda.frame_destroy(&h.driver_frame)
	defer image_fill_cache_destroy(&h.image_fill_cache)
	defer destroy_image_cache(&h)

	scene := Anim_Scene{el = {info = {1, "anim.gif"}, kind = .Image, bounds = {4, 4, 16, 16}}}
	h.app.user_data = &scene
	h.app.canvas = anim_scene_canvas
	sources := [?]Image_Source{{id = 1, format = .GIF, bytes = gif_bytes}}
	graphics := [?]Graphic{{id = 1, image_id = 1}}
	h.app.images = sources[:]
	h.app.graphics = graphics[:]

	// Frame 0 at t = 0: red.
	if !testing.expect(t, host_rebuild_frame(&h)) { return }
	host_draw(&h)
	testing.expect_value(t, h.image_async.anim_count, 1)
	testing.expect_value(t, fmt_read_px(r, surface, 12, 12), sdl.Color{220, 30, 30, 255})

	// Driven clock +100ms -> frame 1: green.
	adv, _, _, changed, failed := host_clock_advance(&h, 100)
	testing.expect(t, !failed && changed)
	testing.expect_value(t, adv, u64(100))
	host_draw(&h)
	testing.expect_value(t, fmt_read_px(r, surface, 12, 12), sdl.Color{30, 200, 40, 255})

	// clock settle must terminate immediately (infinite loop is repeating work).
	_, _, settled, capped, _, sfailed := host_clock_settle(&h)
	testing.expect(t, !sfailed && settled && !capped)

	// Move image offscreen -> repaints without it -> pauses!
	scene.el.bounds = {100, 100, 16, 16}
	if !testing.expect(t, host_rebuild_frame(&h)) { return }
	host_draw(&h)
	_, _, _, off_changed, _ := host_clock_advance(&h, 500)
	testing.expect(t, !off_changed)
	// Still at frame 1 (green) when brought back onscreen!
	scene.el.bounds = {4, 4, 16, 16}
	if !testing.expect(t, host_rebuild_frame(&h)) { return }
	host_draw(&h)
	testing.expect_value(t, fmt_read_px(r, surface, 12, 12), sdl.Color{30, 200, 40, 255})

	// Advance +100ms after returning onscreen -> frame 2: blue.
	_, _, _, resumed_changed, _ := host_clock_advance(&h, 100)
	testing.expect(t, resumed_changed)
	host_draw(&h)
	testing.expect_value(t, fmt_read_px(r, surface, 12, 12), sdl.Color{40, 60, 230, 255})

	// Reduced motion ON snaps back to frame 0 (red) and holds it across +500ms.
	h.reduced_motion_override = .On
	image_anim_apply_reduced_motion(&h)
	host_draw(&h)
	testing.expect_value(t, fmt_read_px(r, surface, 12, 12), sdl.Color{220, 30, 30, 255})
	_, _, _, rm_changed, _ := host_clock_advance(&h, 500)
	testing.expect(t, !rm_changed)
	host_draw(&h)
	testing.expect_value(t, fmt_read_px(r, surface, 12, 12), sdl.Color{220, 30, 30, 255})
}

@(test)
test_anim_zero_overhead_and_idle_wait_ms :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	surface := sdl.CreateSurface(16, 16, .RGBA32)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	r := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, r != nil) { return }
	defer sdl.DestroyRenderer(r)

	h := Host{renderer = r, viewport = {16, 16}}
	h.app.reduced_motion = .Off
	defer image_fill_cache_destroy(&h.image_fill_cache)
	defer destroy_image_cache(&h)

	// Without animated images: anim_count is 0 and wait_ms is untouched.
	testing.expect_value(t, h.image_async.anim_count, 0)
	testing.expect_value(t, image_anim_wait_ms(&h, 0, 1000), i32(1000))
	testing.expect(t, !image_anim_tick(&h, 500))

	// With a 500ms-per-frame animated GIF: wait_ms respects the 500ms delay (not 16ms!).
	pal := [4][3]u8{{200, 0, 0}, {0, 200, 0}, {0, 0, 0}, {0, 0, 0}}
	gif_bytes := make_test_gif(4, 4, pal, {0, 1}, {50, 50}, 0) // 500ms per frame
	defer delete(gif_bytes)
	sources := [?]Image_Source{{id = 1, format = .GIF, bytes = gif_bytes}}
	h.app.images = sources[:]
	image_frame_begin(&h)
	draw_image(&h, {id = 1, image_id = 1}, {0, 0, 16, 16}, 1, 1)
	testing.expect_value(t, h.image_async.anim_count, 1)

	// Sync last_step_ms to 1000 so we test exact wait deltas cleanly.
	entry := cached_image_entry_ptr(&h, 1)
	if testing.expect(t, entry != nil && entry.anim != nil) {
		entry.anim.last_step_ms = 1000
		entry.anim.clock_synced = true
		entry.anim.was_visible = true
		// At now=1000, next frame is at 1500 -> wait_ms=1000 narrows to 500; wait_ms=100 stays 100!
		testing.expect_value(t, image_anim_wait_ms(&h, 1000, 1000), i32(500))
		testing.expect_value(t, image_anim_wait_ms(&h, 1000, 100), i32(100))
		testing.expect_value(t, image_anim_wait_ms(&h, 1460, 100), i32(40))
		// Under reduced motion, idle wait is never shortened.
		h.reduced_motion_override = .On
		testing.expect_value(t, image_anim_wait_ms(&h, 1460, 100), i32(100))
	}
}

@(test)
test_formats_async_decode_and_cache_cap :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	surface := sdl.CreateSurface(24, 24, .RGBA32)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	r := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, r != nil) { return }
	defer sdl.DestroyRenderer(r)

	webp_bytes := make_still_webp_solid(8, 8, {90, 180, 210, 255})
	defer delete(webp_bytes)
	svg_str := `<svg xmlns="http://www.w3.org/2000/svg" width="16" height="16" viewBox="0 0 16 16"><rect width="16" height="16" fill="#22aa44"/></svg>`
	svg_bytes := transmute([]u8)svg_str

	h := Host{renderer = r, viewport = {24, 24}}
	defer dagda.frame_destroy(&h.frame)
	defer dagda.frame_destroy(&h.driver_frame)
	defer image_fill_cache_destroy(&h.image_fill_cache)
	defer destroy_image_cache(&h)

	s := Fmt_Async_Scene{el = {info = {1, "pic"}, kind = .Image, bounds = {0, 0, 16, 16}}}
	h.app.user_data = &s
	h.app.canvas = fmt_async_canvas
	h.app.on_image = fmt_async_on_image
	sources := [?]Image_Source{
		{id = 1, format = .WebP, bytes = webp_bytes, async = true, placeholder = {11, 22, 33, 255}},
		{id = 2, format = .SVG, bytes = svg_bytes, async = true, placeholder = {44, 55, 66, 255}},
	}
	graphics := [?]Graphic{{id = 1, image_id = 1}}
	h.app.images = sources[:]
	h.app.graphics = graphics[:]

	if !testing.expect(t, host_rebuild_frame(&h)) { return }
	host_draw(&h)
	testing.expect_value(t, fmt_read_px(r, surface, 8, 8), sdl.Color{11, 22, 33, 255})
	testing.expect(t, image_async_wait(&h, 10 * time.Second))
	if !testing.expect(t, host_rebuild_frame(&h)) { return }
	testing.expect_value(t, s.calls, 1)
	testing.expect(t, s.last_ok)
	testing.expect_value(t, s.last_w, 8)
	host_draw(&h)
	testing.expect_value(t, fmt_read_px(r, surface, 8, 8), sdl.Color{90, 180, 210, 255})

	// Switch graphic to async SVG, verify placeholder -> on_image -> green SVG pixels.
	graphics[0].image_id = 2
	if !testing.expect(t, host_rebuild_frame(&h)) { return }
	host_draw(&h)
	testing.expect_value(t, fmt_read_px(r, surface, 8, 8), sdl.Color{44, 55, 66, 255})
	testing.expect(t, image_async_wait(&h, 10 * time.Second))
	if !testing.expect(t, host_rebuild_frame(&h)) { return }
	testing.expect_value(t, s.calls, 2)
	testing.expect(t, s.last_ok)
	testing.expect_value(t, s.last_w, 16)
	host_draw(&h)
	testing.expect_value(t, fmt_read_px(r, surface, 8, 8), sdl.Color{0x22, 0xaa, 0x44, 255})
}

@(test)
test_cli_clock_driven_flag :: proc(t: ^testing.T) {
	opts, ok := parse_cli_args({"--clock", "driven", "--socket", "/tmp/a.sock"})
	testing.expect(t, ok)
	testing.expect(t, opts.driven_clock)

	opts_real, ok_real := parse_cli_args({"--clock", "real"})
	testing.expect(t, ok_real)
	testing.expect(t, !opts_real.driven_clock)

	_, ok_bad := parse_cli_args({"--clock", "bogus"})
	testing.expect(t, !ok_bad)

	_, ok_headless := parse_cli_args({"--clock", "driven", "--snap", "out.png"})
	testing.expect(t, !ok_headless)
}

@(test)
test_anim_finite_loop_smooth_surface_and_cache_eviction :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	surface := sdl.CreateSurface(32, 32, .RGBA32)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	r := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, r != nil) { return }
	defer sdl.DestroyRenderer(r)

	// 2-frame animated WebP with finite loop_count = 1 (plays frame 0 -> frame 1, then stops).
	anim_spec := [?]Test_Webp_Frame{
		{x = 0, y = 0, w = 8, h = 8, color = {210, 50, 50, 255}, delay_ms = 100, dispose_bg = false, no_blend = true},
		{x = 0, y = 0, w = 8, h = 8, color = {50, 90, 220, 255}, delay_ms = 100, dispose_bg = false, no_blend = true},
	}
	webp_bytes := make_anim_webp(8, 8, 1, anim_spec[:])
	defer delete(webp_bytes)

	svg_str := `<svg xmlns="http://www.w3.org/2000/svg" width="16" height="16" viewBox="0 0 16 16"><circle cx="8" cy="8" r="7" fill="black"/></svg>`
	svg_bytes := transmute([]u8)svg_str

	h := Host{renderer = r, viewport = {32, 32}}
	host_clock_init(&h, driven = true)
	h.app.reduced_motion = .Off
	defer host_clock_destroy(&h.clock)
	defer dagda.frame_destroy(&h.frame)
	defer dagda.frame_destroy(&h.driver_frame)
	defer delete(h.surface_reports)
	defer surface_cache_destroy(&h.surface_cache)
	defer image_fill_cache_destroy(&h.image_fill_cache)
	defer destroy_image_cache(&h)

	Scene2 :: struct {
		els: [2]dagda.Canvas_Element,
	}
	scene2_canvas :: proc(data: rawptr) -> dagda.Canvas {
		s := (^Scene2)(data)
		return {size = {32, 32}, elements = s.els[:]}
	}
	s2 := Scene2{
		els = {
			{info = {1, "anim.surf"}, kind = .Rectangle, bounds = {0, 0, 16, 16}},
			{info = {2, "svg.surf"}, kind = .Rectangle, bounds = {16, 0, 16, 16}},
		},
	}
	h.app.user_data = &s2
	h.app.canvas = scene2_canvas
	sources := [?]Image_Source{
		{id = 1, format = .WebP, bytes = webp_bytes, sampling = .Smooth},
		{id = 2, format = .SVG, bytes = svg_bytes},
	}
	graphics := [?]Graphic{
		{id = 1, surface = dagda.Surface{image = dagda.Surface_Image{id = 1, fit = .Cover}}},
		{id = 2, surface = dagda.Surface{image = dagda.Surface_Image{id = 2, fit = .Fit, tint = {40, 210, 110, 255}}}},
	}
	h.app.images = sources[:]
	h.app.graphics = graphics[:]

	if !testing.expect(t, host_rebuild_frame(&h)) { return }
	host_draw(&h)
	// Settle async worker rasterization for the green-tinted SVG on the surface.
	testing.expect(t, image_async_wait(&h, 10 * time.Second))
	if !testing.expect(t, host_rebuild_frame(&h)) { return }
	host_draw(&h)
	testing.expect_value(t, h.image_async.anim_count, 1)
	testing.expect_value(t, fmt_read_px(r, surface, 8, 8), sdl.Color{210, 50, 50, 255})
	testing.expect_value(t, fmt_read_px(r, surface, 24, 8), sdl.Color{40, 210, 110, 255})

	// Finite loop settles cleanly onto frame 1 (blue) and stays there.
	_, _, settled, capped, changed, failed := host_clock_settle(&h)
	testing.expect(t, !failed && settled && !capped && changed)
	host_draw(&h)
	testing.expect_value(t, fmt_read_px(r, surface, 8, 8), sdl.Color{50, 90, 220, 255})

	// Evicting the animated image under image_cache_max_bytes decrements anim_count.
	h.app.image_cache_max_bytes = 1 // force eviction of anything not drawn on latest tick
	image_frame_begin(&h)
	// Draw only the SVG on this tick (animated WebP is now older than draw_tick).
	draw_image(&h, {id = 9, image_id = 2, image_fit = .Fit, image_tint = {255, 0, 0, 255}}, {0, 0, 12, 12}, 1, 1)
	testing.expect(t, image_async_wait(&h, 10 * time.Second))
	_ = image_async_drain(&h)
	testing.expect_value(t, h.image_async.anim_count, 0)
}

@(test)
test_svg_2x_raster_sharper_than_1x :: proc(t: ^testing.T) {
	// Diagonal triangle SVG: parse ONCE into Svg_Doc, then rasterize natively at
	// 24x24 (1x) and 48x48 (2x) from the cached NSVGimage without re-parsing.
	svg_str := `<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24"><polygon points="2,22 22,2 22,22" fill="#2040a0"/></svg>`
	svg_bytes := transmute([]u8)svg_str

	dec, dok := image_decode_svg({id = 1, format = .SVG, bytes = svg_bytes})
	defer decoded_image_free(&dec)
	if !testing.expect(t, dok && dec.svg != nil && dec.svg.doc != nil) {
		return
	}
	p1, ok1 := svg_rasterize_doc(dec.svg.doc, 24, 24, {}, 0, context.allocator)
	defer delete(p1)
	p2, ok2 := svg_rasterize_doc(dec.svg.doc, 48, 48, {}, 0, context.allocator)
	defer delete(p2)
	testing.expect(t, ok1 && ok2)
	if !ok1 || !ok2 {
		return
	}
	diffs := 0
	for y in 0 ..< 48 {
		for x in 0 ..< 48 {
			o1 := ((y / 2) * 24 + (x / 2)) * 4
			o2 := (y * 48 + x) * 4
			if p1[o1 + 3] != p2[o2 + 3] {
				diffs += 1
			}
		}
	}
	testing.expect(t, diffs > 10)
}

// --- Hostile input & security regression tests (#344) ----------------------

@(private = "file")
HOSTILE_GIF_HUGE_SCREEN :: #load("testdata/hostile/gif_huge_screen_1f.gif")
@(private = "file")
HOSTILE_GIF_16K_2F :: #load("testdata/hostile/gif_16k_2f.gif")
@(private = "file")
HOSTILE_GIF_1000_600F :: #load("testdata/hostile/gif_1000_600f.gif")
@(private = "file")
HOSTILE_GIF_DELAY1 :: #load("testdata/hostile/gif_delay1.gif")
@(private = "file")
HOSTILE_GIF_TRUNC :: #load("testdata/hostile/gif_trunc.gif")
@(private = "file")
HOSTILE_GIF_HDR_ONLY :: #load("testdata/hostile/gif_hdr_only.gif")
@(private = "file")
HOSTILE_GIF_FUZZ1 :: #load("testdata/hostile/gif_fuzz_crash1.bin")
@(private = "file")
HOSTILE_GIF_FUZZ2 :: #load("testdata/hostile/gif_fuzz_crash2.bin")
@(private = "file")
HOSTILE_GIF_FUZZ3 :: #load("testdata/hostile/gif_fuzz_crash3.bin")
@(private = "file")
HOSTILE_SVG_ROUNDCAP :: #load("testdata/hostile/svg_roundcap.svg")
@(private = "file")
HOSTILE_SVG_BIGSTROKE :: #load("testdata/hostile/svg_bigstroke.svg")
@(private = "file")
HOSTILE_SVG_HUGE_DIMS :: #load("testdata/hostile/svg_huge_dims.svg")
@(private = "file")
HOSTILE_SVG_NEG_DIMS :: #load("testdata/hostile/svg_neg_dims.svg")
@(private = "file")
HOSTILE_SVG_TINY_DIMS :: #load("testdata/hostile/svg_tiny_dims.svg")
@(private = "file")
HOSTILE_SVG_USE_CYCLE :: #load("testdata/hostile/svg_use_cycle.svg")
@(private = "file")
HOSTILE_SVG_ENTITY :: #load("testdata/hostile/svg_entity.svg")
@(private = "file")
HOSTILE_SVG_TRUNC :: #load("testdata/hostile/svg_trunc.svg")
@(private = "file")
HOSTILE_WEBP_BIG16K :: #load("testdata/hostile/big16k.webp")
@(private = "file")
HOSTILE_WEBP_ANIM_16K :: #load("testdata/hostile/webp_anim_16k_valid.webp")
@(private = "file")
HOSTILE_WEBP_ANIM_8000 :: #load("testdata/hostile/webp_anim_8000_valid.webp")
@(private = "file")
HOSTILE_WEBP_DELAY1 :: #load("testdata/hostile/webp_anim_delay1.webp")
@(private = "file")
HOSTILE_WEBP_TRUNC :: #load("testdata/hostile/webp_trunc.webp")
@(private = "file")
HOSTILE_WEBP_VP8L_16K_TRUNC :: #load("testdata/hostile/webp_vp8l_16k_trunc.webp")
@(private = "file")
HOSTILE_APNG_DELAY1 :: #load("testdata/hostile/apng_delay1ms.png")
@(private = "file")
HOSTILE_APNG_TRUNC :: #load("testdata/hostile/apng_trunc.png")
@(private = "file")
HOSTILE_PNG_HUGE_IHDR :: #load("testdata/hostile/png_huge_ihdr.png")

@(test)
test_hostile_gif_prescan_rejects_before_stb :: proc(t: ^testing.T) {
	t0 := time.tick_now()
	cases := [?][]u8{
		HOSTILE_GIF_HUGE_SCREEN,
		HOSTILE_GIF_16K_2F,
		HOSTILE_GIF_1000_600F,
		HOSTILE_GIF_TRUNC,
		HOSTILE_GIF_HDR_ONLY,
		HOSTILE_GIF_FUZZ1,
		HOSTILE_GIF_FUZZ2,
		HOSTILE_GIF_FUZZ3,
	}
	for data in cases {
		dec, ok := image_decode_gif(data, 1)
		defer decoded_image_free(&dec)
		testing.expect(t, !ok)
	}

	// Synthesize a 64x64 4097-frame GIF (exceeds IMAGE_ANIM_MAX_FRAMES = 4096).
	many := make([dynamic]u8, 0, 120_000)
	defer delete(many)
	append(&many, 'G', 'I', 'F', '8', '9', 'a', 64, 0, 64, 0, 0x80, 0, 0, 0, 0, 0, 255, 255, 255)
	for _ in 0 ..< 4097 {
		append(&many, 0x21, 0xF9, 0x04, 0x04, 10, 0, 0, 0)
		append(&many, 0x2C, 0, 0, 0, 0, 1, 0, 1, 0, 0, 2, 2, 0x4C, 1, 0)
	}
	append(&many, 0x3B)
	dec_many, ok_many := image_decode_gif(many[:], 1)
	defer decoded_image_free(&dec_many)
	testing.expect(t, !ok_many)

	// Pre-scan must reject all 9 hostile GIFs quickly without calling stb.
	elapsed := time.tick_since(t0)
	testing.expect(t, elapsed < 500 * time.Millisecond)
}

@(test)
test_hostile_svg_sanitization_and_bounds :: proc(t: ^testing.T) {
	t0 := time.tick_now()

	// Rejected SVGs (negative/NaN dimensions or truncated with no shapes).
	for data in ([?][]u8{HOSTILE_SVG_NEG_DIMS, HOSTILE_SVG_TRUNC}) {
		dec, ok := image_decode_svg({id = 1, format = .SVG, bytes = data})
		defer decoded_image_free(&dec)
		testing.expect(t, !ok)
	}

	// Sanitized hostile SVGs must parse and rasterize cleanly without stalling.
	for data in ([?][]u8{HOSTILE_SVG_ROUNDCAP, HOSTILE_SVG_BIGSTROKE, HOSTILE_SVG_USE_CYCLE, HOSTILE_SVG_ENTITY}) {
		dec, ok := image_decode_svg({id = 1, format = .SVG, bytes = data})
		defer decoded_image_free(&dec)
		testing.expect(t, ok)
		if ok && dec.svg != nil && dec.svg.doc != nil {
			px, rok := svg_rasterize_doc(dec.svg.doc, 200, 200, {}, 0, context.allocator)
			defer delete(px)
			testing.expect(t, rok)
		}
	}

	// Exercise the non-uniform raster size that overflowed fixed-point edges.
	for data in ([?][]u8{
		#load("testdata/hostile/crash_svg_21.svg"),
		#load("testdata/hostile/crash_svg_22.svg"),
		#load("testdata/hostile/crash_svg_23.svg"),
	}) {
		dec, ok := image_decode_svg({id = 1, format = .SVG, bytes = data})
		defer decoded_image_free(&dec)
		if testing.expect(t, ok) {
			px, rok := svg_rasterize_doc(dec.svg.doc, 256, 64, {}, 0, context.allocator)
			defer delete(px)
			testing.expect(t, rok)
		}
	}

	// Extreme aspect / huge-dimension SVGs clamp safely without OOM.
	for data in ([?][]u8{HOSTILE_SVG_HUGE_DIMS, HOSTILE_SVG_TINY_DIMS}) {
		dec, ok := image_decode_svg({id = 1, format = .SVG, bytes = data, max_width = 64, max_height = 64})
		defer decoded_image_free(&dec)
		testing.expect(t, ok)
		testing.expect(t, dec.width <= 64 && dec.height <= 64)
	}

	elapsed := time.tick_since(t0)
	testing.expect(t, elapsed < 500 * time.Millisecond)
}

@(test)
test_hostile_shared_pixel_budget_and_caps :: proc(t: ^testing.T) {
	// 1. Hostile WebP (36-byte 16383^2 still, 16k anim, 8000^2 anim, truncated) rejected before allocating.
	for data in ([?][]u8{
		HOSTILE_WEBP_BIG16K,
		HOSTILE_WEBP_ANIM_16K,
		HOSTILE_WEBP_ANIM_8000,
		HOSTILE_WEBP_TRUNC,
		HOSTILE_WEBP_VP8L_16K_TRUNC,
	}) {
		dec, ok := image_decode_webp(data, 1)
		defer decoded_image_free(&dec)
		testing.expect(t, !ok)
	}

	// 2. Hostile PNG / APNG rejected from header before allocating.
	{
		px, _, _, pok := image_source_pixels({id = 1, format = .PNG, bytes = HOSTILE_PNG_HUGE_IHDR})
		defer delete(px)
		testing.expect(t, !pok)
	}
	{
		dec, ok := image_decode_apng(HOSTILE_APNG_TRUNC, 1)
		defer decoded_image_free(&dec)
		testing.expect(t, !ok)
	}

	// 3. Minimal JPEG header declaring 16384x16384 (268 MP > 64 MP) rejected from SOF header.
	fake_jpg := [?]u8{
		0xFF, 0xD8, // SOI
		0xFF, 0xC0, // SOF0
		0x00, 0x0B, // length 11
		0x08,       // precision 8
		0x40, 0x00, // height = 16384
		0x40, 0x00, // width = 16384
		0x01, 0x01, 0x11, 0x00,
		0xFF, 0xD9, // EOI
	}
	jw, jh, jok := jpeg_header_dimensions(fake_jpg[:])
	testing.expect(t, jok && jw == 16384 && jh == 16384)
	testing.expect(t, !image_source_header_within_budget({id = 1, format = .JPEG, bytes = fake_jpg[:]}))

	// 4. Custom App.image_max_pixels applies uniformly across RGBA, PNG, JPEG, WebP, GIF.
	small_webp := make_still_webp_solid(8, 8, {10, 20, 30, 255})
	defer delete(small_webp)
	{
		dec_reject, ok_reject := image_decode_webp(small_webp, 1, max_pixels = 32)
		defer decoded_image_free(&dec_reject)
		testing.expect(t, !ok_reject)
	}
	{
		dec_ok, ok_ok := image_decode_webp(small_webp, 1, max_pixels = 64)
		defer decoded_image_free(&dec_ok)
		testing.expect(t, ok_ok)
	}
	pal := [4][3]u8{{10, 20, 30}, {40, 50, 60}, {0, 0, 0}, {0, 0, 0}}
	small_gif := make_test_gif(8, 8, pal, {0}, {10}, -1)
	defer delete(small_gif)
	{
		dec_reject, ok_reject := image_decode_gif(small_gif, 1, max_pixels = 32)
		defer decoded_image_free(&dec_reject)
		testing.expect(t, !ok_reject)
	}
	testing.expect(t, !image_source_header_within_budget({id = 1, format = .RGBA, width = 8, height = 8}, max_pixels = 32))
	testing.expect(t, image_source_header_within_budget({id = 1, format = .RGBA, width = 4, height = 8}, max_pixels = 32))

	// 5. APNG working-set cap rejects 8192x8192 1-frame APNG (canvas + 2*sub + frame > 256 MB) before allocating.
	// Build a minimal header-only 8192x8192 APNG with 1x1 fcTL and empty compressed data.
	big_apng := make([dynamic]u8, 0, 256)
	defer delete(big_apng)
	append(&big_apng, 0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A)
	put32 := proc(dst: []u8, v: u32) {
		dst[0], dst[1], dst[2], dst[3] = u8(v >> 24), u8(v >> 16), u8(v >> 8), u8(v)
	}
	put_chk := proc(out: ^[dynamic]u8, tag: [4]u8, payload: []u8) {
		base := len(out)
		resize(out, base + 12 + len(payload))
		out[base + 0] = u8(u32(len(payload)) >> 24)
		out[base + 1] = u8(u32(len(payload)) >> 16)
		out[base + 2] = u8(u32(len(payload)) >> 8)
		out[base + 3] = u8(u32(len(payload)))
		t := tag
		copy(out[base + 4 : base + 8], t[:])
		if len(payload) > 0 { copy(out[base + 8 : base + 8 + len(payload)], payload) }
		crc := hash.crc32(out[base + 4 : base + 8 + len(payload)])
		out[base + 8 + len(payload) + 0] = u8(crc >> 24)
		out[base + 8 + len(payload) + 1] = u8(crc >> 16)
		out[base + 8 + len(payload) + 2] = u8(crc >> 8)
		out[base + 8 + len(payload) + 3] = u8(crc)
	}
	ihdr: [13]u8
	put32(ihdr[0:4], 8192); put32(ihdr[4:8], 8192); ihdr[8] = 8; ihdr[9] = 6
	put_chk(&big_apng, {'I', 'H', 'D', 'R'}, ihdr[:])
	actl: [8]u8
	put32(actl[0:4], 2); put32(actl[4:8], 0)
	put_chk(&big_apng, {'a', 'c', 'T', 'L'}, actl[:])
	fctl: [26]u8
	put32(fctl[0:4], 0); put32(fctl[4:8], 8192); put32(fctl[8:12], 8192); fctl[21] = 1; fctl[23] = 10
	put_chk(&big_apng, {'f', 'c', 'T', 'L'}, fctl[:])
	put_chk(&big_apng, {'I', 'D', 'A', 'T'}, {0x78, 0x01, 0x00})
	put_chk(&big_apng, {'I', 'E', 'N', 'D'}, nil)
	dec_big_apng, ok_big_apng := image_decode_apng(big_apng[:], 1)
	defer decoded_image_free(&dec_big_apng)
	testing.expect(t, !ok_big_apng)
}

@(test)
test_anim_short_delay_browser_clamping :: proc(t: ^testing.T) {
	// Browser-style clamping: <= 10 ms -> 100 ms; 11..15 ms -> 16 ms; >= 16 ms -> unchanged.
	testing.expect_value(t, image_anim_normalize_delay(0), u32(100))
	testing.expect_value(t, image_anim_normalize_delay(1), u32(100))
	testing.expect_value(t, image_anim_normalize_delay(10), u32(100))
	testing.expect_value(t, image_anim_normalize_delay(11), u32(16))
	testing.expect_value(t, image_anim_normalize_delay(15), u32(16))
	testing.expect_value(t, image_anim_normalize_delay(16), u32(16))
	testing.expect_value(t, image_anim_normalize_delay(50), u32(50))

	// Hostile 1 ms / 10 ms fixtures across GIF, WebP, and APNG all normalize to 100 ms.
	{
		dec, ok := image_decode_gif(HOSTILE_GIF_DELAY1, 1)
		defer decoded_image_free(&dec)
		testing.expect(t, ok && len(dec.frames) > 1)
		for f in dec.frames { testing.expect_value(t, f.delay_ms, u32(100)) }
	}
	{
		dec, ok := image_decode_webp(HOSTILE_WEBP_DELAY1, 1)
		defer decoded_image_free(&dec)
		testing.expect(t, ok && len(dec.frames) > 1)
		for f in dec.frames { testing.expect_value(t, f.delay_ms, u32(100)) }
	}
	{
		dec, ok := image_decode_apng(HOSTILE_APNG_DELAY1, 1)
		defer decoded_image_free(&dec)
		testing.expect(t, ok && len(dec.frames) > 1)
		for f in dec.frames { testing.expect_value(t, f.delay_ms, u32(100)) }
	}

	// Explicit 12 ms delay clamps to 16 ms in WebP and APNG.
	wspec := [?]Test_Webp_Frame{
		{x = 0, y = 0, w = 4, h = 4, color = {200, 0, 0, 255}, delay_ms = 12, no_blend = true},
		{x = 0, y = 0, w = 4, h = 4, color = {0, 200, 0, 255}, delay_ms = 20, no_blend = true},
	}
	wbytes := make_anim_webp(4, 4, 0, wspec[:])
	defer delete(wbytes)
	wdec, wok := image_decode_webp(wbytes, 1)
	defer decoded_image_free(&wdec)
	testing.expect(t, wok && len(wdec.frames) == 2)
	if len(wdec.frames) == 2 {
		testing.expect_value(t, wdec.frames[0].delay_ms, u32(16))
		testing.expect_value(t, wdec.frames[1].delay_ms, u32(20))
	}
}

@(private = "file")
Test_Gif_Frame :: struct {
	x, y, w, h:   int,
	pixels:       []u8, // palette indices (w * h)
	delay_cs:     u16,
	dispose:      u8,   // 0..3
	has_trans:    bool,
	trans_idx:    u8,
}

@(private = "file")
make_rich_test_gif :: proc(
	cw, ch: int,
	palette: [4][3]u8,
	bg_index: u8,
	frames: []Test_Gif_Frame,
	allocator := context.allocator,
) -> []u8 {
	out := make([dynamic]u8, 0, 256, allocator)
	append(&out, 'G', 'I', 'F', '8', '9', 'a')
	append(&out, u8(cw), u8(cw >> 8), u8(ch), u8(ch >> 8))
	append(&out, 0x91, bg_index, 0x00) // GCT 4 entries, bg_index set
	for c in palette { append(&out, c[0], c[1], c[2]) }
	append(&out, 0x21, 0xFF, 0x0B)
	for ch_b in "NETSCAPE2.0" { append(&out, u8(ch_b)) }
	append(&out, 0x03, 0x01, 0x00, 0x00, 0x00)

	for f in frames {
		eflags: u8 = ((f.dispose & 0x07) << 2) | (f.has_trans ? 0x01 : 0x00)
		append(&out, 0x21, 0xF9, 0x04, eflags, u8(f.delay_cs), u8(f.delay_cs >> 8), f.trans_idx, 0x00)
		append(&out, 0x2C, u8(f.x), u8(f.x >> 8), u8(f.y), u8(f.y >> 8), u8(f.w), u8(f.w >> 8), u8(f.h), u8(f.h >> 8), 0x00)
		append(&out, 0x02)
		bw := Bit_Writer_LE{buf = make([dynamic]u8, 0, 64, allocator)}
		defer delete(bw.buf)
		bw_put(&bw, 4, 3)
		since_clear := 0
		for p in f.pixels {
			bw_put(&bw, u64(p & 3), 3)
			since_clear += 1
			if since_clear == 2 {
				bw_put(&bw, 4, 3)
				since_clear = 0
			}
		}
		bw_put(&bw, 5, 3)
		bw_flush(&bw)
		pos := 0
		for pos < len(bw.buf) {
			chunk := min(255, len(bw.buf) - pos)
			append(&out, u8(chunk))
			append(&out, ..bw.buf[pos : pos + chunk])
			pos += chunk
		}
		append(&out, 0x00)
	}
	append(&out, 0x3B)
	return out[:]
}

@(test)
test_gif_disposal_2_3_and_transparency :: proc(t: ^testing.T) {
	// Global palette: 0=red (bg_index=0!), 1=green, 2=blue, 3=yellow.
	pal := [4][3]u8{{220, 40, 40}, {40, 200, 60}, {40, 80, 230}, {240, 220, 40}}
	px_f0 := [16]u8{0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0} // 4x4 red
	px_f1 := [4]u8{1, 1, 1, 1}                                       // 2x2 green at (2,2), dispose 2, NO transparency
	px_f2 := [4]u8{3, 2, 3, 2}                                       // 2x2 at (0,0), index 3 transparent, col 1 blue, dispose 3
	px_f3 := [4]u8{3, 3, 3, 3}                                       // 2x2 yellow at (0,2), dispose 1

	spec := [?]Test_Gif_Frame{
		{x = 0, y = 0, w = 4, h = 4, pixels = px_f0[:], delay_cs = 10, dispose = 1, has_trans = false},
		{x = 2, y = 2, w = 2, h = 2, pixels = px_f1[:], delay_cs = 10, dispose = 2, has_trans = false},
		{x = 0, y = 0, w = 2, h = 2, pixels = px_f2[:], delay_cs = 10, dispose = 3, has_trans = true, trans_idx = 3},
		{x = 0, y = 2, w = 2, h = 2, pixels = px_f3[:], delay_cs = 10, dispose = 1, has_trans = false},
	}
	gif_bytes := make_rich_test_gif(4, 4, pal, bg_index = 0, frames = spec[:])
	defer delete(gif_bytes)

	dec, ok := image_decode_gif(gif_bytes, 1)
	defer decoded_image_free(&dec)
	if !testing.expect(t, ok && len(dec.frames) == 4) {
		return
	}
	px_at :: proc(frame: Image_Anim_Frame, w, x, y: int) -> [4]u8 {
		o := (y * w + x) * 4
		return {frame.pixels[o], frame.pixels[o + 1], frame.pixels[o + 2], frame.pixels[o + 3]}
	}

	// Frame 0: full red.
	testing.expect_value(t, px_at(dec.frames[0], 4, 0, 0), [4]u8{220, 40, 40, 255})
	testing.expect_value(t, px_at(dec.frames[0], 4, 2, 2), [4]u8{220, 40, 40, 255})

	// Frame 1: top-left red, bottom-right green.
	testing.expect_value(t, px_at(dec.frames[1], 4, 0, 0), [4]u8{220, 40, 40, 255})
	testing.expect_value(t, px_at(dec.frames[1], 4, 2, 2), [4]u8{40, 200, 60, 255})

	// Frame 2:
	// - (2,2) was cleared by Frame 1's disposal 2 to TRANSPARENT (matching browsers),
	//   NOT opaque global bg color red, even though Frame 1 had no transparency flag!
	// - (0,0) had transparent index 3 -> preserved Frame 0's red!
	// - (1,0) had index 2 -> blue!
	testing.expect_value(t, px_at(dec.frames[2], 4, 2, 2), [4]u8{0, 0, 0, 0})
	testing.expect_value(t, px_at(dec.frames[2], 4, 0, 0), [4]u8{220, 40, 40, 255})
	testing.expect_value(t, px_at(dec.frames[2], 4, 1, 0), [4]u8{40, 80, 230, 255})

	// Frame 3:
	// - (1,0) was restored by Frame 2's disposal 3 back to pre-Frame-2 red!
	// - (2,2) stays transparent!
	// - (0,2) is yellow!
	testing.expect_value(t, px_at(dec.frames[3], 4, 1, 0), [4]u8{220, 40, 40, 255})
	testing.expect_value(t, px_at(dec.frames[3], 4, 2, 2), [4]u8{0, 0, 0, 0})
	testing.expect_value(t, px_at(dec.frames[3], 4, 0, 2), [4]u8{240, 220, 40, 255})
}

@(test)
test_svg_variant_pruning_and_cache_cap :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	svg_str := `<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24"><circle cx="12" cy="12" r="10" fill="currentColor"/></svg>`
	svg_bytes := transmute([]u8)svg_str

	surface := sdl.CreateSurface(128, 128, .RGBA32)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	r := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, r != nil) { return }
	defer sdl.DestroyRenderer(r)

	h := Host{renderer = r, viewport = {128, 128}}
	defer image_fill_cache_destroy(&h.image_fill_cache)
	defer destroy_image_cache(&h)

	sources := [?]Image_Source{{id = 1, format = .SVG, bytes = svg_bytes}}
	h.app.images = sources[:]

	// Draw size 32x32 on tick 1, settle it.
	image_frame_begin(&h) // tick 1
	draw_image(&h, {id = 1, image_id = 1, image_fit = .Fit, image_tint = {10, 20, 200, 255}}, {0, 0, 32, 32}, 1, 1)
	testing.expect(t, image_async_wait(&h, 10 * time.Second))
	_ = image_async_drain(&h)

	// Draw size 48x48 on ticks 2, 3, 4 (32x32 is unused for > 2 frames -> pruned!).
	for _ in 0 ..< 4 {
		image_frame_begin(&h)
		draw_image(&h, {id = 1, image_id = 1, image_fit = .Fit, image_tint = {10, 20, 200, 255}}, {0, 0, 48, 48}, 1, 1)
		testing.expect(t, image_async_wait(&h, 10 * time.Second))
		_ = image_async_drain(&h)
	}
	entry := cached_image_entry_ptr(&h, 1)
	if testing.expect(t, entry != nil && entry.svg != nil) {
		testing.expect_value(t, len(entry.svg.rasters), 1)
		testing.expect_value(t, entry.svg.rasters[0].key.w, 48)
	}

	// Enforce image_cache_max_bytes against SVG variants even while the SVG entry is drawn every frame.
	// 64x64 variant is 16,384 bytes; cap at 20,000 bytes so 48x48 (9,216) + 64x64 (16,384) cannot coexist.
	h.app.image_cache_max_bytes = 20_000
	image_frame_begin(&h)
	draw_image(&h, {id = 1, image_id = 1, image_fit = .Fit, image_tint = {10, 20, 200, 255}}, {0, 0, 64, 64}, 1, 1)
	testing.expect(t, image_async_wait(&h, 10 * time.Second))
	_ = image_async_drain(&h)
	// Both the fallback and the new raster were used this tick. On the
	// next draw only the 64x64 raster is needed.
	image_frame_begin(&h)
	draw_image(&h, {id = 1, image_id = 1, image_fit = .Fit, image_tint = {10, 20, 200, 255}}, {0, 0, 64, 64}, 1, 1)
	image_cache_enforce_cap(&h)
	entry = cached_image_entry_ptr(&h, 1)
	if testing.expect(t, entry != nil && entry.svg != nil) {
		testing.expect(t, entry.bytes <= 20_000)
	}
}

@(test)
test_svg_visible_raster_exceeds_byte_cap :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	surface := sdl.CreateSurface(220, 220, .RGBA32)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	r := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, r != nil) { return }
	defer sdl.DestroyRenderer(r)
	h := Host{renderer = r, viewport = {220, 220}}
	defer image_fill_cache_destroy(&h.image_fill_cache)
	defer destroy_image_cache(&h)
	h.app.image_cache_max_bytes = 100_000
	// A quarter-unit stroke is translucent in the base raster but spans two
	// opaque pixel centres when the document is rasterized at 220x220.
	data := transmute([]u8)string(`<svg width="24" height="24"><rect x="11" width="0.25" height="24" fill="black"/></svg>`)
	sources := [?]Image_Source{{id = 1, format = .SVG, bytes = data}}
	h.app.images = sources[:]
	g := Graphic{id = 1, image_id = 1, image_fit = .Fit}
	image_frame_begin(&h)
	draw_image(&h, g, {0, 0, 220, 220}, 1, 1)
	testing.expect(t, image_async_wait(&h, 10 * time.Second))
	testing.expect(t, image_async_drain(&h))
	for _ in 0 ..< 3 {
		image_frame_begin(&h)
		sdl.SetRenderDrawColor(r, 255, 255, 255, 255)
		sdl.RenderClear(r)
		draw_image(&h, g, {0, 0, 220, 220}, 1, 1)
		image_cache_enforce_cap(&h)
		testing.expect_value(t, fmt_read_px(r, surface, 102, 110), sdl.Color{0, 0, 0, 255})
		testing.expect(t, !image_async_busy(&h))
	}
}

@(test)
test_svg_replaced_doc_discards_queued_result :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	surface := sdl.CreateSurface(48, 48, .RGBA32)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	r := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, r != nil) { return }
	defer sdl.DestroyRenderer(r)
	h := Host{renderer = r, viewport = {48, 48}}
	defer image_fill_cache_destroy(&h.image_fill_cache)
	defer destroy_image_cache(&h)
	red := transmute([]u8)string(`<svg width="24" height="24"><rect width="24" height="24" fill="red"/></svg>`)
	blue := transmute([]u8)string(`<svg width="24" height="24"><rect width="24" height="24" fill="blue"/></svg>`)
	sources := [?]Image_Source{{id = 1, format = .SVG, bytes = red}}
	h.app.images = sources[:]
	g := Graphic{id = 1, image_id = 1, image_fit = .Fit}
	draw_image(&h, g, {0, 0, 48, 48}, 1, 1)
	testing.expect(t, image_async_wait(&h, 10 * time.Second))
	// Retire red before draining its result, then reuse both its ID and key.
	h.app.images = nil
	prune_image_cache(&h)
	sources[0].bytes = blue
	h.app.images = sources[:]
	draw_image(&h, g, {0, 0, 48, 48}, 1, 1)
	testing.expect(t, image_async_wait(&h, 10 * time.Second))
	testing.expect(t, image_async_drain(&h))
	draw_image(&h, g, {0, 0, 48, 48}, 1, 1)
	testing.expect_value(t, fmt_read_px(r, surface, 24, 24), sdl.Color{0, 0, 255, 255})
	testing.expect(t, !image_async_busy(&h))
}

@(test)
test_virtual_time_skips_extra_draw_for_static_images :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	surface := sdl.CreateSurface(16, 16, .RGBA32)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	r := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, r != nil) { return }
	defer sdl.DestroyRenderer(r)

	h := Host{renderer = r, viewport = {16, 16}}
	defer image_fill_cache_destroy(&h.image_fill_cache)
	defer destroy_image_cache(&h)

	rgba := [16]u8{255, 0, 0, 255, 255, 0, 0, 255, 255, 0, 0, 255, 255, 0, 0, 255}
	sources := [?]Image_Source{{id = 1, format = .RGBA, width = 2, height = 2, bytes = rgba[:]}}
	h.app.images = sources[:]
	testing.expect_value(t, h.image_async.draw_tick, u64(0))
	image_anim_advance_virtual(&h, 100)
	// No extra host_draw ran for a static-only app!
	testing.expect_value(t, h.image_async.draw_tick, u64(0))
}
