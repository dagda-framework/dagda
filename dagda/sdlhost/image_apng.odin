package sdlhost

import "base:runtime"
import "core:hash"
import "core:image"
import _ "core:image/png"
import "core:math"

// Animated PNG (APNG) decoding (#344), built on Odin's core:image/png.
//
// Parses acTL, fcTL and fdAT chunks per the W3C PNG 3rd Edition / APNG spec.
// Each frame's sub-image (IDAT for frame 0 when preceded by fcTL, or fdAT with
// its 4-byte sequence number stripped) is wrapped into a minimal standard PNG
// with the frame's IHDR dimensions and the file's shared PLTE/tRNS chunks,
// decoded via core:image/png, and composited onto the canvas according to
// dispose_op (NONE, BACKGROUND, PREVIOUS) and blend_op (SOURCE, OVER).

@(private = "file")
PNG_SIG := [8]u8{0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A}

@(private = "file")
APNG_DISPOSE_NONE :: u8(0)
@(private = "file")
APNG_DISPOSE_BACKGROUND :: u8(1)
@(private = "file")
APNG_DISPOSE_PREVIOUS :: u8(2)

@(private = "file")
APNG_BLEND_SOURCE :: u8(0)
@(private = "file")
APNG_BLEND_OVER :: u8(1)

@(private = "file")
apng_u16_be :: proc(b: []u8) -> u16 {
	return (u16(b[0]) << 8) | u16(b[1])
}

@(private = "file")
apng_u32_be :: proc(b: []u8) -> u32 {
	return (u32(b[0]) << 24) | (u32(b[1]) << 16) | (u32(b[2]) << 8) | u32(b[3])
}

@(private = "file")
apng_put_u32_be :: proc(dst: []u8, v: u32) {
	dst[0] = u8(v >> 24)
	dst[1] = u8(v >> 16)
	dst[2] = u8(v >> 8)
	dst[3] = u8(v)
}

@(private = "file")
apng_is_png :: proc(bytes: []u8) -> bool {
	if len(bytes) < 33 {
		return false
	}
	for i in 0 ..< 8 {
		if bytes[i] != PNG_SIG[i] {
			return false
		}
	}
	return true
}

@(private = "file")
apng_tag_eq :: proc(b: []u8, tag: string) -> bool {
	return len(b) >= 4 && b[0] == tag[0] && b[1] == tag[1] && b[2] == tag[2] && b[3] == tag[3]
}

// png_has_actl reports whether bytes is a PNG with an acTL chunk declaring
// more than one animation frame. Per the APNG spec, acTL must appear before
// the first IDAT chunk, so static PNGs stop scanning after 1-2 headers.
@(private = "package")
png_has_actl :: proc(bytes: []u8) -> bool {
	if !apng_is_png(bytes) {
		return false
	}
	pos := 8
	for pos + 12 <= len(bytes) {
		sz := int(apng_u32_be(bytes[pos : pos + 4]))
		tag := bytes[pos + 4 : pos + 8]
		if sz < 0 || pos + 12 + sz > len(bytes) {
			return false
		}
		if apng_tag_eq(tag, "acTL") {
			if sz != 8 {
				return false
			}
			num_frames := apng_u32_be(bytes[pos + 8 : pos + 12])
			return num_frames > 1
		}
		if apng_tag_eq(tag, "IDAT") || apng_tag_eq(tag, "IEND") {
			return false
		}
		pos += 12 + sz
	}
	return false
}

@(private = "file")
Apng_Fctl :: struct {
	w, h:       int,
	x, y:       int,
	delay_num:  u16,
	delay_den:  u16,
	dispose_op: u8,
	blend_op:   u8,
}

@(private = "file")
apng_append_chunk :: proc(out: ^[dynamic]u8, tag: [4]u8, payload: []u8) -> bool {
	base := len(out)
	if err := resize(out, base + 12 + len(payload)); err != nil {
		return false
	}
	apng_put_u32_be(out[base : base + 4], u32(len(payload)))
	t := tag
	copy(out[base + 4 : base + 8], t[:])
	if len(payload) > 0 {
		copy(out[base + 8 : base + 8 + len(payload)], payload)
	}
	crc := hash.crc32(out[base + 4 : base + 8 + len(payload)])
	apng_put_u32_be(out[base + 8 + len(payload) : base + 12 + len(payload)], crc)
	return true
}

// apng_decode_subframe builds a minimal standard PNG from the frame's IHDR
// dimensions, shared PLTE/tRNS chunks and IDAT payloads, then decodes it to
// straight-alpha RGBA8 using core:image/png.
@(private = "file")
apng_decode_subframe :: proc(
	ihdr_tail: [5]u8, // bit_depth, color_type, compression, filter, interlace
	plte: []u8,
	trns: []u8,
	idat_slices: [][]u8,
	fw, fh: int,
	allocator: runtime.Allocator,
) -> (pixels: []u8, ok: bool) {
	if fw <= 0 || fh <= 0 || len(idat_slices) == 0 {
		return nil, false
	}
	total_idat := 0
	for s in idat_slices {
		total_idat += 12 + len(s)
	}
	png_buf := make([dynamic]u8, 0, 8 + 25 + len(plte) + len(trns) + total_idat + 12, allocator)
	defer delete(png_buf)

	if _, err := append(&png_buf, ..PNG_SIG[:]); err != nil {
		return nil, false
	}
	ihdr: [13]u8
	apng_put_u32_be(ihdr[0:4], u32(fw))
	apng_put_u32_be(ihdr[4:8], u32(fh))
	tail := ihdr_tail
	copy(ihdr[8:13], tail[:])
	if !apng_append_chunk(&png_buf, {'I', 'H', 'D', 'R'}, ihdr[:]) {
		return nil, false
	}
	if len(plte) > 0 {
		if !apng_append_chunk(&png_buf, {'P', 'L', 'T', 'E'}, plte) {
			return nil, false
		}
	}
	if len(trns) > 0 {
		if !apng_append_chunk(&png_buf, {'t', 'R', 'N', 'S'}, trns) {
			return nil, false
		}
	}
	for s in idat_slices {
		if !apng_append_chunk(&png_buf, {'I', 'D', 'A', 'T'}, s) {
			return nil, false
		}
	}
	if !apng_append_chunk(&png_buf, {'I', 'E', 'N', 'D'}, nil) {
		return nil, false
	}

	context.allocator = allocator
	img, err := image.load_from_bytes(png_buf[:], {.alpha_add_if_missing})
	defer image.destroy(img)
	if err != nil || img == nil || img.channels != 4 || img.width != fw || img.height != fh {
		return nil, false
	}
	if img.depth == 16 {
		rgba16, rok := image.to_rgba16(img)
		if !rok {
			return nil, false
		}
		out, aerr := make([]u8, len(rgba16) * 4, allocator)
		if aerr != nil {
			return nil, false
		}
		for px, i in rgba16 {
			for ch in 0 ..< 4 {
				out[4 * i + ch] = u8(px[ch] >> 8)
			}
		}
		return out, true
	}
	if img.depth != 8 {
		return nil, false
	}
	src_px := img.pixels[:]
	if len(src_px) != fw * fh * 4 {
		return nil, false
	}
	out, aerr := make([]u8, len(src_px), allocator)
	if aerr != nil {
		return nil, false
	}
	copy(out, src_px)
	return out, true
}

@(private = "file")
apng_fctl_delay_ms :: proc(num, den: u16) -> u32 {
	if num == 0 {
		return image_anim_normalize_delay(0)
	}
	d := den == 0 ? u32(100) : u32(den)
	ms := math.round(f64(num) * 1000.0 / f64(d))
	return max(u32(1), u32(ms))
}

// image_decode_apng decodes an APNG (or static PNG passed with format = .APNG)
// into Decoded_Image on the heap allocator. Safe to run on any worker thread.
@(private = "package")
image_decode_apng :: proc(bytes: []u8, scale: f32) -> (d: Decoded_Image, ok: bool) {
	if !apng_is_png(bytes) {
		return {}, false
	}
	a := runtime.heap_allocator()
	context.allocator = a

	// If there is no multi-frame acTL, decode as a regular static PNG.
	if !png_has_actl(bytes) {
		img, err := image.load_from_bytes(bytes, {.alpha_add_if_missing})
		defer image.destroy(img)
		if err != nil || img == nil || img.channels != 4 {
			return {}, false
		}
		if img.depth == 16 {
			rgba16, rok := image.to_rgba16(img)
			if !rok {
				return {}, false
			}
			out, aerr := make([]u8, len(rgba16) * 4, a)
			if aerr != nil {
				return {}, false
			}
			for px, i in rgba16 {
				for ch in 0 ..< 4 {
					out[4 * i + ch] = u8(px[ch] >> 8)
				}
			}
			return Decoded_Image{pixels = out, width = img.width, height = img.height, scale = scale, mip_levels = 1}, true
		}
		if img.depth != 8 {
			return {}, false
		}
		out, aerr := make([]u8, len(img.pixels), a)
		if aerr != nil {
			return {}, false
		}
		copy(out, img.pixels[:])
		return Decoded_Image{pixels = out, width = img.width, height = img.height, scale = scale, mip_levels = 1}, true
	}

	// Parse IHDR, acTL, PLTE, tRNS, fcTL, IDAT, fdAT in order.
	has_ihdr := false
	canvas_w, canvas_h := 0, 0
	ihdr_tail: [5]u8
	num_frames: u32 = 0
	num_plays: u32 = 0
	plte: []u8
	trns: []u8

	Apng_Raw_Frame :: struct {
		fctl:  Apng_Fctl,
		idats: [dynamic][]u8,
	}
	raw_frames := make([dynamic]Apng_Raw_Frame, 0, 4, a)
	defer {
		for &rf in raw_frames {
			delete(rf.idats)
		}
		delete(raw_frames)
	}

	seen_idat := false
	expected_seq: u32 = 0
	has_fctl_before_idat := false

	pos := 8
	for pos + 12 <= len(bytes) {
		sz := int(apng_u32_be(bytes[pos : pos + 4]))
		tag := bytes[pos + 4 : pos + 8]
		if sz < 0 || pos + 12 + sz > len(bytes) {
			return {}, false
		}
		payload := bytes[pos + 8 : pos + 8 + sz]
		pos += 12 + sz

		if apng_tag_eq(tag, "IHDR") {
			if sz != 13 || has_ihdr {
				return {}, false
			}
			canvas_w = int(apng_u32_be(payload[0:4]))
			canvas_h = int(apng_u32_be(payload[4:8]))
			copy(ihdr_tail[:], payload[8:13])
			has_ihdr = true
		} else if apng_tag_eq(tag, "acTL") {
			if sz != 8 || seen_idat {
				return {}, false
			}
			num_frames = apng_u32_be(payload[0:4])
			num_plays = apng_u32_be(payload[4:8])
		} else if apng_tag_eq(tag, "PLTE") {
			plte = payload
		} else if apng_tag_eq(tag, "tRNS") {
			trns = payload
		} else if apng_tag_eq(tag, "fcTL") {
			if sz != 26 || !has_ihdr {
				return {}, false
			}
			seq := apng_u32_be(payload[0:4])
			if seq != expected_seq {
				return {}, false
			}
			expected_seq += 1
			if len(raw_frames) >= IMAGE_ANIM_MAX_FRAMES {
				return {}, false
			}
			fw := int(apng_u32_be(payload[4:8]))
			fh := int(apng_u32_be(payload[8:12]))
			fx := int(apng_u32_be(payload[12:16]))
			fy := int(apng_u32_be(payload[16:20]))
			if fw <= 0 || fh <= 0 || fx < 0 || fy < 0 || fx + fw > canvas_w || fy + fh > canvas_h {
				return {}, false
			}
			rf := Apng_Raw_Frame{
				fctl = {
					w          = fw,
					h          = fh,
					x          = fx,
					y          = fy,
					delay_num  = apng_u16_be(payload[20:22]),
					delay_den  = apng_u16_be(payload[22:24]),
					dispose_op = payload[24],
					blend_op   = payload[25],
				},
				idats = make([dynamic][]u8, 0, 2, a),
			}
			if !seen_idat && len(raw_frames) == 0 {
				has_fctl_before_idat = true
			}
			if _, err := append(&raw_frames, rf); err != nil {
				delete(rf.idats)
				return {}, false
			}
		} else if apng_tag_eq(tag, "IDAT") {
			seen_idat = true
			if has_fctl_before_idat && len(raw_frames) == 1 {
				if _, err := append(&raw_frames[0].idats, payload); err != nil {
					return {}, false
				}
			}
		} else if apng_tag_eq(tag, "fdAT") {
			if sz < 4 || len(raw_frames) == 0 {
				return {}, false
			}
			seq := apng_u32_be(payload[0:4])
			if seq != expected_seq {
				return {}, false
			}
			expected_seq += 1
			if _, err := append(&raw_frames[len(raw_frames) - 1].idats, payload[4:]); err != nil {
				return {}, false
			}
		} else if apng_tag_eq(tag, "IEND") {
			break
		}
	}

	if !has_ihdr || canvas_w <= 0 || canvas_h <= 0 || canvas_w > 16384 || canvas_h > 16384 ||
	   len(raw_frames) == 0 || num_frames == 0 {
		return {}, false
	}
	canvas_bytes := canvas_w * canvas_h * 4
	if i64(canvas_bytes) * i64(len(raw_frames)) > IMAGE_ANIM_MAX_DECODE_BYTES {
		return {}, false
	}

	canvas, cerr := make([]u8, canvas_bytes, a)
	if cerr != nil {
		return {}, false
	}
	defer delete(canvas, a)
	prev_canvas, perr := make([]u8, canvas_bytes, a)
	if perr != nil {
		return {}, false
	}
	defer delete(prev_canvas, a)

	frames := make([dynamic]Image_Anim_Frame, 0, len(raw_frames), a)
	free_frames :: proc(frames: ^[dynamic]Image_Anim_Frame, a: runtime.Allocator) {
		for &f in frames {
			delete(f.pixels, a)
			delete(f.mips, a)
		}
		delete(frames^)
	}

	for &rf, idx in raw_frames {
		if len(rf.idats) == 0 {
			free_frames(&frames, a)
			return {}, false
		}
		sub_px, sok := apng_decode_subframe(ihdr_tail, plte, trns, rf.idats[:], rf.fctl.w, rf.fctl.h, a)
		if !sok {
			free_frames(&frames, a)
			return {}, false
		}
		// Per APNG spec: if first frame has DISPOSE_OP_PREVIOUS, treat as BACKGROUND.
		dispose := rf.fctl.dispose_op
		if idx == 0 && dispose == APNG_DISPOSE_PREVIOUS {
			dispose = APNG_DISPOSE_BACKGROUND
		}
		if dispose == APNG_DISPOSE_PREVIOUS {
			copy(prev_canvas, canvas)
		}
		blend_over := rf.fctl.blend_op == APNG_BLEND_OVER
		image_composite_rect(canvas, canvas_w, canvas_h, sub_px, rf.fctl.x, rf.fctl.y, rf.fctl.w, rf.fctl.h, blend_over)
		delete(sub_px, a)

		snap, serr := make([]u8, canvas_bytes, a)
		if serr != nil {
			free_frames(&frames, a)
			return {}, false
		}
		copy(snap, canvas)
		b255, a0 := image_alpha_flags(snap)
		frame := Image_Anim_Frame{
			pixels     = snap,
			mip_levels = 1,
			delay_ms   = apng_fctl_delay_ms(rf.fctl.delay_num, rf.fctl.delay_den),
			below_255  = b255,
			above_0    = a0,
		}
		if _, aerr := append(&frames, frame); aerr != nil {
			delete(snap, a)
			free_frames(&frames, a)
			return {}, false
		}

		switch dispose {
		case APNG_DISPOSE_BACKGROUND:
			image_clear_rect(canvas, canvas_w, canvas_h, rf.fctl.x, rf.fctl.y, rf.fctl.w, rf.fctl.h)
		case APNG_DISPOSE_PREVIOUS:
			copy(canvas, prev_canvas)
		}
	}

	if len(frames) == 1 {
		px := frames[0].pixels
		delete(frames)
		return Decoded_Image{
			pixels = px, width = canvas_w, height = canvas_h, scale = scale, mip_levels = 1,
		}, true
	}

	return Decoded_Image{
		pixels     = frames[0].pixels,
		width      = canvas_w,
		height     = canvas_h,
		scale      = scale,
		mip_levels = 1,
		frames     = frames[:],
		loop_count = num_plays,
	}, true
}
