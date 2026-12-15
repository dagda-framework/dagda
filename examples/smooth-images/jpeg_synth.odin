package main

import "core:math"

// synth_jpeg writes a baseline JPEG of w x h pixels (multiples of 8) whose
// 8x8 blocks are flat colours from colour_at. Every block is DC only, so
// the file is small (about 3 bytes per block) and needs no encoder, but a
// decoder still runs its full per-block pipeline: the example uses it to
// stand in for a camera photo of the same pixel count.
synth_jpeg :: proc(w, h: int, colour_at: proc(bx, by, bw, bh: int) -> [3]f32, allocator := context.allocator) -> []u8 {
	out := make([dynamic]u8, 0, (w / 8) * (h / 8) * 3 + 1024, allocator)
	put16 :: proc(out: ^[dynamic]u8, v: int) {
		append(out, u8(v >> 8), u8(v & 0xff))
	}
	append(&out, 0xFF, 0xD8)
	// One quantisation table of ones.
	append(&out, 0xFF, 0xDB)
	put16(&out, 67)
	append(&out, 0x00)
	for _ in 0 ..< 64 { append(&out, 1) }
	// SOF0: 8-bit, three components, no subsampling, table 0.
	append(&out, 0xFF, 0xC0)
	put16(&out, 17)
	append(&out, 8)
	put16(&out, h)
	put16(&out, w)
	append(&out, 3)
	for id in 1 ..= 3 { append(&out, u8(id), 0x11, 0) }
	// DHT: the standard luminance DC table (categories 0..11) and an AC
	// table with one symbol, end of block, coded as the single bit 0.
	append(&out, 0xFF, 0xC4)
	put16(&out, 2 + 17 + 12 + 17 + 1)
	append(&out, 0x00)
	dc_counts := [16]u8{0, 1, 5, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0}
	for n in dc_counts { append(&out, n) }
	for v in 0 ..< 12 { append(&out, u8(v)) }
	append(&out, 0x10)
	ac_counts := [16]u8{1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0}
	for n in ac_counts { append(&out, n) }
	append(&out, 0x00)
	// SOS
	append(&out, 0xFF, 0xDA)
	put16(&out, 12)
	append(&out, 3)
	for id in 1 ..= 3 { append(&out, u8(id), 0x00) }
	append(&out, 0, 63, 0)

	// Standard DC luminance codes for categories 0..11.
	DC_CODE := [12]u32{0b00, 0b010, 0b011, 0b100, 0b101, 0b110, 0b1110, 0b11110, 0b111110, 0b1111110, 0b11111110, 0b111111110}
	DC_LEN := [12]u32{2, 3, 3, 3, 3, 3, 4, 5, 6, 7, 8, 9}
	Bits :: struct { acc: u32, n: u32, out: ^[dynamic]u8 }
	bits := Bits{out = &out}
	put_bits :: proc(b: ^Bits, v: u32, n: u32) {
		for i := int(n) - 1; i >= 0; i -= 1 {
			b.acc = (b.acc << 1) | ((v >> u32(i)) & 1)
			b.n += 1
			if b.n == 8 {
				byte := u8(b.acc)
				append(b.out, byte)
				if byte == 0xFF { append(b.out, 0x00) }
				b.acc = 0
				b.n = 0
			}
		}
	}
	prev := [3]int{}
	bw, bh := w / 8, h / 8
	for by in 0 ..< bh {
		for bx in 0 ..< bw {
			rgb := colour_at(bx, by, bw, bh)
			y := 0.299 * rgb[0] + 0.587 * rgb[1] + 0.114 * rgb[2]
			cb := -0.168736 * rgb[0] - 0.331264 * rgb[1] + 0.5 * rgb[2] + 128
			cr := 0.5 * rgb[0] - 0.418688 * rgb[1] - 0.081312 * rgb[2] + 128
			comps := [3]f32{y, cb, cr}
			for c in 0 ..< 3 {
				// The DC coefficient is 8 times the block mean, level-shifted.
				dc := int(math.round((clamp(comps[c], 0, 255) - 128) * 8))
				diff := dc - prev[c]
				prev[c] = dc
				mag := abs(diff)
				cat := 0
				for (1 << uint(cat)) <= mag { cat += 1 }
				put_bits(&bits, DC_CODE[cat], DC_LEN[cat])
				if cat > 0 {
					v := diff > 0 ? diff : diff + (1 << uint(cat)) - 1
					put_bits(&bits, u32(v), u32(cat))
				}
				put_bits(&bits, 0, 1) // end of block
			}
		}
	}
	if bits.n > 0 { put_bits(&bits, 0xFF, 8 - bits.n) }
	append(&out, 0xFF, 0xD9)
	return out[:]
}
