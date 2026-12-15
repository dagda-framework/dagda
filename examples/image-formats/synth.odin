package main

import "core:hash"
import "dagda:dagda"

// Deterministic synthetic assets for examples/image-formats (#344), so the
// example compiles and runs with zero external binary files.
//
// The three animated assets (WebP, GIF, APNG) each use 4 frames (100 ms per
// frame, 400 ms cycle) exercising partial sub-frames, transparency / alpha
// blending, and frame disposal modes (background/2 and previous/3).

// Real 16x16 lossy VP8 WebP encoded with cwebp (warm orange, ~220, 90, 40).
LOSSY_VP8_WEBP := [72]u8{
	0x52, 0x49, 0x46, 0x46, 0x40, 0x00, 0x00, 0x00, 0x57, 0x45, 0x42, 0x50, 0x56, 0x50, 0x38, 0x20,
	0x34, 0x00, 0x00, 0x00, 0xf0, 0x01, 0x00, 0x9d, 0x01, 0x2a, 0x10, 0x00, 0x10, 0x00, 0x00, 0xc0,
	0x12, 0x25, 0xa0, 0x02, 0x74, 0xba, 0x01, 0xf8, 0x00, 0x04, 0xc8, 0x00, 0x00, 0xfe, 0xda, 0x26,
	0xff, 0xef, 0xbe, 0x1e, 0xf7, 0xc3, 0xde, 0xf8, 0x7f, 0x9c, 0x5f, 0xfe, 0xa7, 0x4f, 0xea, 0x74,
	0xfe, 0xa7, 0x4f, 0xfe, 0x9c, 0xe0, 0x00, 0x00,
}

SVG_COLOR_ICON :: `<svg xmlns="http://www.w3.org/2000/svg" width="48" height="48" viewBox="0 0 48 48">` +
	`<circle cx="24" cy="24" r="21" fill="#2864dc"/>` +
	`<polygon points="24,7 29,19 42,19 31,27 35,40 24,32 13,40 17,27 6,19 19,19" fill="#f5c542"/>` +
	`</svg>`

SVG_MONO_ICON :: `<svg xmlns="http://www.w3.org/2000/svg" width="48" height="48" viewBox="0 0 48 48">` +
	`<polygon points="24,4 44,24 24,44 4,24" fill="currentColor"/>` +
	`</svg>`

@(private = "file")
Bit_Writer :: struct {
	buf:  [dynamic]u8,
	acc:  u64,
	bits: uint,
}

@(private = "file")
bw_put :: proc(w: ^Bit_Writer, val: u64, nbits: uint) {
	w.acc |= (val & ((u64(1) << nbits) - 1)) << w.bits
	w.bits += nbits
	for w.bits >= 8 {
		append(&w.buf, u8(w.acc & 0xFF))
		w.acc >>= 8
		w.bits -= 8
	}
}

@(private = "file")
bw_flush :: proc(w: ^Bit_Writer) {
	if w.bits > 0 {
		append(&w.buf, u8(w.acc & 0xFF))
		w.acc = 0
		w.bits = 0
	}
}

@(private = "file")
make_vp8l_solid :: proc(w, h: int, c: dagda.Color) -> []u8 {
	bw := Bit_Writer{buf = make([dynamic]u8, 0, 32)}
	bw_put(&bw, 0x2F, 8)
	bw_put(&bw, u64(w - 1), 14)
	bw_put(&bw, u64(h - 1), 14)
	bw_put(&bw, c.a < 255 ? 1 : 0, 1)
	bw_put(&bw, 0, 3)
	bw_put(&bw, 0, 1)
	bw_put(&bw, 0, 1)
	bw_put(&bw, 0, 1)
	syms := [5]u8{c.g, c.r, c.b, c.a, 0}
	for s in syms {
		bw_put(&bw, 1, 1)
		bw_put(&bw, 0, 1)
		bw_put(&bw, 1, 1)
		bw_put(&bw, u64(s), 8)
	}
	bw_flush(&bw)
	return bw.buf[:]
}

@(private = "file")
riff_chunk :: proc(out: ^[dynamic]u8, tag: string, payload: []u8) {
	for i in 0 ..< 4 { append(out, tag[i]) }
	sz := u32(len(payload))
	append(out, u8(sz), u8(sz >> 8), u8(sz >> 16), u8(sz >> 24))
	append(out, ..payload)
	if (len(payload) & 1) != 0 { append(out, 0) }
}

synth_still_webp :: proc(w, h: int, c: dagda.Color) -> []u8 {
	vp8l := make_vp8l_solid(w, h, c)
	defer delete(vp8l)
	out := make([dynamic]u8, 0, 32 + len(vp8l))
	append(&out, 'R', 'I', 'F', 'F', 0, 0, 0, 0, 'W', 'E', 'B', 'P')
	riff_chunk(&out, "VP8L", vp8l)
	sz := u32(len(out) - 8)
	out[4], out[5], out[6], out[7] = u8(sz), u8(sz >> 8), u8(sz >> 16), u8(sz >> 24)
	return out[:]
}

Webp_Anim_Spec :: struct {
	x, y, w, h: int,
	color:      dagda.Color,
	delay_ms:   u32,
	dispose_bg: bool,
	no_blend:   bool,
}

synth_anim_webp_frames :: proc(cw, ch: int, frames: []Webp_Anim_Spec) -> []u8 {
	out := make([dynamic]u8, 0, 256)
	append(&out, 'R', 'I', 'F', 'F', 0, 0, 0, 0, 'W', 'E', 'B', 'P')
	vp8x := [10]u8{
		0x12, 0, 0, 0,
		u8(cw - 1), u8((cw - 1) >> 8), u8((cw - 1) >> 16),
		u8(ch - 1), u8((ch - 1) >> 8), u8((ch - 1) >> 16),
	}
	riff_chunk(&out, "VP8X", vp8x[:])
	anim := [6]u8{0, 0, 0, 0, 0, 0} // infinite loop
	riff_chunk(&out, "ANIM", anim[:])
	for f in frames {
		vp8l := make_vp8l_solid(f.w, f.h, f.color)
		defer delete(vp8l)
		anmf := make([dynamic]u8, 0, 24 + len(vp8l))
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
		riff_chunk(&anmf, "VP8L", vp8l)
		riff_chunk(&out, "ANMF", anmf[:])
	}
	sz := u32(len(out) - 8)
	out[4], out[5], out[6], out[7] = u8(sz), u8(sz >> 8), u8(sz >> 16), u8(sz >> 24)
	return out[:]
}

Gif_Anim_Spec :: struct {
	x, y, w, h: int,
	left_idx:   u8,
	right_idx:  u8,
	delay_cs:   u16,
	dispose:    u8,
	has_trans:  bool,
	trans_idx:  u8,
}

synth_anim_gif_frames :: proc(cw, ch: int, palette: [4][3]u8, frames: []Gif_Anim_Spec) -> []u8 {
	out := make([dynamic]u8, 0, 512)
	append(&out, 'G', 'I', 'F', '8', '9', 'a')
	// GCT 4 entries, bg_index = 0 (proves browser-matching transparent disposal 2).
	append(&out, u8(cw), u8(cw >> 8), u8(ch), u8(ch >> 8), 0x91, 0x00, 0x00)
	for c in palette { append(&out, c[0], c[1], c[2]) }
	// NETSCAPE2.0 infinite loop.
	append(&out, 0x21, 0xFF, 0x0B)
	for ch_b in "NETSCAPE2.0" { append(&out, u8(ch_b)) }
	append(&out, 0x03, 0x01, 0x00, 0x00, 0x00)

	for f in frames {
		eflags: u8 = ((f.dispose & 0x07) << 2) | (f.has_trans ? 0x01 : 0x00)
		append(&out, 0x21, 0xF9, 0x04, eflags, u8(f.delay_cs), u8(f.delay_cs >> 8), f.trans_idx, 0x00)
		append(&out, 0x2C, u8(f.x), u8(f.x >> 8), u8(f.y), u8(f.y >> 8), u8(f.w), u8(f.w >> 8), u8(f.h), u8(f.h >> 8), 0x00, 0x02)
		bw := Bit_Writer{buf = make([dynamic]u8, 0, 128)}
		defer delete(bw.buf)
		bw_put(&bw, 4, 3)
		since := 0
		for _ in 0 ..< f.h {
			for x in 0 ..< f.w {
				idx := x < f.w / 2 ? f.left_idx : f.right_idx
				bw_put(&bw, u64(idx & 3), 3)
				since += 1
				if since == 2 {
					bw_put(&bw, 4, 3)
					since = 0
				}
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

@(private = "file")
zlib_store_rgba :: proc(w, h: int, c: dagda.Color) -> []u8 {
	raw := make([]u8, h * (1 + w * 4))
	defer delete(raw)
	for y in 0 ..< h {
		row := y * (1 + w * 4)
		raw[row] = 0
		for x in 0 ..< w {
			o := row + 1 + x * 4
			raw[o + 0], raw[o + 1], raw[o + 2], raw[o + 3] = c.r, c.g, c.b, c.a
		}
	}
	out := make([dynamic]u8, 0, len(raw) + 16)
	append(&out, 0x78, 0x01)
	pos := 0
	for pos < len(raw) {
		n := min(65535, len(raw) - pos)
		append(&out, pos + n == len(raw) ? 1 : 0)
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

Apng_Anim_Spec :: struct {
	x, y, w, h: int,
	color:      dagda.Color,
	delay_num:  u16,
	delay_den:  u16,
	dispose_op: u8,
	blend_op:   u8,
}

synth_apng_frames :: proc(cw, ch: int, frames: []Apng_Anim_Spec) -> []u8 {
	out := make([dynamic]u8, 0, 1024)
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
	ihdr[8], ihdr[9] = 8, 6
	put_chunk(&out, {'I', 'H', 'D', 'R'}, ihdr[:])

	actl: [8]u8
	put_be32(actl[0:4], u32(len(frames)))
	put_be32(actl[4:8], 0) // infinite loop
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

		z := zlib_store_rgba(f.w, f.h, f.color)
		defer delete(z)
		if i == 0 {
			put_chunk(&out, {'I', 'D', 'A', 'T'}, z)
		} else {
			fdat := make([]u8, 4 + len(z))
			defer delete(fdat)
			put_be32(fdat[0:4], seq); seq += 1
			copy(fdat[4:], z)
			put_chunk(&out, {'f', 'd', 'A', 'T'}, fdat)
		}
	}
	put_chunk(&out, {'I', 'E', 'N', 'D'}, nil)
	return out[:]
}
