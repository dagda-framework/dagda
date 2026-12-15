package sdlhost

import "base:runtime"
import "core:c"
import "core:slice"

// WebP decoding, still and animated (#344).
//
// Still images (VP8, VP8L, VP8X+ALPH) decode directly through the vendored
// simplewebp.h decoder after checking header dimensions against the shared
// pixel budget. Animated WebP containers (VP8X with animation flag + ANIM +
// ANMF chunks per RFC 9649) are pre-scanned for frame count, dimensions, and
// working-set + mip byte budgets before allocating the canvas, then each ANMF
// frame's sub-chunks (optional ALPH + VP8/VP8L) are wrapped into a minimal
// RIFF WEBP buffer, decoded by simplewebp, and composited onto the RGBA8 canvas.

@(private = "file")
webp_u16_le :: proc(b: []u8) -> u16 {
	return u16(b[0]) | (u16(b[1]) << 8)
}

@(private = "file")
webp_u24_le :: proc(b: []u8) -> u32 {
	return u32(b[0]) | (u32(b[1]) << 8) | (u32(b[2]) << 16)
}

@(private = "file")
webp_u32_le :: proc(b: []u8) -> u32 {
	return u32(b[0]) | (u32(b[1]) << 8) | (u32(b[2]) << 16) | (u32(b[3]) << 24)
}

@(private = "file")
webp_put_u32_le :: proc(dst: []u8, v: u32) {
	dst[0] = u8(v)
	dst[1] = u8(v >> 8)
	dst[2] = u8(v >> 16)
	dst[3] = u8(v >> 24)
}

@(private = "file")
webp_put_u24_le :: proc(dst: []u8, v: u32) {
	dst[0] = u8(v)
	dst[1] = u8(v >> 8)
	dst[2] = u8(v >> 16)
}

@(private = "file")
webp_fourcc :: proc(b: []u8, s: string) -> bool {
	return len(b) >= 4 && b[0] == s[0] && b[1] == s[1] && b[2] == s[2] && b[3] == s[3]
}

// webp_is_header reports whether bytes begin with a RIFF/WEBP header.
@(private = "package")
webp_is_header :: proc(bytes: []u8) -> bool {
	return len(bytes) >= 12 && webp_fourcc(bytes[0:4], "RIFF") && webp_fourcc(bytes[8:12], "WEBP")
}

// webp_decode_still_rgba decodes a single-image WebP buffer to a straight-alpha
// RGBA8 slice allocated from allocator. Safe to call on any thread.
@(private = "file")
webp_decode_still_rgba :: proc(
	bytes: []u8,
	max_pixels: i64,
	allocator: runtime.Allocator,
) -> (pixels: []u8, w, h: int, ok: bool) {
	if !webp_is_header(bytes) {
		return nil, 0, 0, false
	}
	eff_cap := image_effective_max_pixels(max_pixels)
	cw, ch: c.int
	raw := dagda_webp_decode(raw_data(bytes), c.size_t(len(bytes)), c.size_t(eff_cap), &cw, &ch)
	if raw == nil {
		return nil, 0, 0, false
	}
	defer dagda_imgdec_free(raw)
	w, h = int(cw), int(ch)
	if !image_dims_within_budget(w, h, eff_cap) {
		return nil, 0, 0, false
	}
	n := w * h * 4
	out, err := make([]u8, n, allocator)
	if err != nil {
		return nil, 0, 0, false
	}
	copy(out, slice.from_ptr(raw, n))
	return out, w, h, true
}

// webp_decode_anmf_subimage wraps an ANMF frame's sub-chunks (optional ALPH +
// VP8/VP8L) in a valid still RIFF/WEBP container and decodes it with simplewebp.
@(private = "file")
webp_decode_anmf_subimage :: proc(
	sub: []u8,
	frame_w, frame_h: int,
	max_pixels: i64,
	allocator: runtime.Allocator,
) -> (pixels: []u8, ok: bool) {
	alph_start, alph_len := -1, 0
	img_start, img_len := -1, 0
	pos := 0
	for pos + 8 <= len(sub) {
		tag := sub[pos : pos + 4]
		sz := int(webp_u32_le(sub[pos + 4 : pos + 8]))
		padded := sz + (sz & 1)
		if sz < 0 || pos + 8 + sz > len(sub) {
			break
		}
		if webp_fourcc(tag, "ALPH") && alph_start < 0 {
			alph_start = pos
			alph_len = 8 + sz
		} else if (webp_fourcc(tag, "VP8 ") || webp_fourcc(tag, "VP8L")) && img_start < 0 {
			img_start = pos
			img_len = 8 + sz
		}
		if pos + 8 + padded > len(sub) {
			break
		}
		pos += 8 + padded
	}
	if img_start < 0 {
		return nil, false
	}
	img_padded := img_len + (img_len & 1)
	alph_padded := alph_start >= 0 ? (alph_len + (alph_len & 1)) : 0
	vp8x_size := alph_start >= 0 ? 18 : 0 // 8-byte header + 10-byte VP8X payload
	riff_payload := 4 + vp8x_size + alph_padded + img_padded
	buf, berr := make([]u8, 8 + riff_payload, allocator)
	if berr != nil {
		return nil, false
	}
	defer delete(buf, allocator)

	copy(buf[0:4], "RIFF")
	webp_put_u32_le(buf[4:8], u32(riff_payload))
	copy(buf[8:12], "WEBP")
	off := 12
	if alph_start >= 0 {
		copy(buf[off : off + 4], "VP8X")
		webp_put_u32_le(buf[off + 4 : off + 8], 10)
		buf[off + 8] = 0x10 // alpha flag
		buf[off + 9], buf[off + 10], buf[off + 11] = 0, 0, 0
		webp_put_u24_le(buf[off + 12 : off + 15], u32(frame_w - 1))
		webp_put_u24_le(buf[off + 15 : off + 18], u32(frame_h - 1))
		off += 18
		copy(buf[off : off + alph_len], sub[alph_start : alph_start + alph_len])
		off += alph_padded
	}
	copy(buf[off : off + img_len], sub[img_start : img_start + img_len])

	px, dw, dh, dok := webp_decode_still_rgba(buf, max_pixels, allocator)
	if !dok {
		return nil, false
	}
	if dw != frame_w || dh != frame_h {
		delete(px, allocator)
		return nil, false
	}
	return px, true
}

// image_blend_over_rgba composites a straight-alpha src pixel over dst.
@(private = "package")
image_blend_over_rgba :: proc(dst: []u8, sr, sg, sb, sa: u8) {
	if sa == 0 {
		return
	}
	if sa == 255 || dst[3] == 0 {
		dst[0], dst[1], dst[2], dst[3] = sr, sg, sb, sa
		return
	}
	da := u32(dst[3])
	inv_sa := u32(255 - sa)
	// out_a = sa + da * (255 - sa) / 255, rounded
	out_a_255 := u32(sa) * 255 + da * inv_sa
	out_a := (out_a_255 + 127) / 255
	if out_a == 0 {
		dst[0], dst[1], dst[2], dst[3] = 0, 0, 0, 0
		return
	}
	da_inv := da * inv_sa
	s_255 := u32(sa) * 255
	half := out_a_255 / 2
	dst[0] = u8(min((u32(sr) * s_255 + u32(dst[0]) * da_inv + half) / out_a_255, 255))
	dst[1] = u8(min((u32(sg) * s_255 + u32(dst[1]) * da_inv + half) / out_a_255, 255))
	dst[2] = u8(min((u32(sb) * s_255 + u32(dst[2]) * da_inv + half) / out_a_255, 255))
	dst[3] = u8(min(out_a, 255))
}

// image_composite_rect copies or alpha-blends frame (fw x fh) onto canvas
// (cw x ch) at (fx, fy), clipped to canvas bounds.
@(private = "package")
image_composite_rect :: proc(canvas: []u8, cw, ch: int, frame: []u8, fx, fy, fw, fh: int, blend_over: bool) {
	x0 := max(0, fx)
	y0 := max(0, fy)
	x1 := min(cw, fx + fw)
	y1 := min(ch, fy + fh)
	if x0 >= x1 || y0 >= y1 {
		return
	}
	for y in y0 ..< y1 {
		sy := y - fy
		for x in x0 ..< x1 {
			sx := x - fx
			src_off := (sy * fw + sx) * 4
			dst_off := (y * cw + x) * 4
			if blend_over {
				image_blend_over_rgba(canvas[dst_off : dst_off + 4], frame[src_off], frame[src_off + 1], frame[src_off + 2], frame[src_off + 3])
			} else {
				canvas[dst_off + 0] = frame[src_off + 0]
				canvas[dst_off + 1] = frame[src_off + 1]
				canvas[dst_off + 2] = frame[src_off + 2]
				canvas[dst_off + 3] = frame[src_off + 3]
			}
		}
	}
}

// image_clear_rect zeroes (transparent black) a rectangle on canvas.
@(private = "package")
image_clear_rect :: proc(canvas: []u8, cw, ch, rx, ry, rw, rh: int) {
	x0 := max(0, rx)
	y0 := max(0, ry)
	x1 := min(cw, rx + rw)
	y1 := min(ch, ry + rh)
	if x0 >= x1 || y0 >= y1 {
		return
	}
	for y in y0 ..< y1 {
		start := (y * cw + x0) * 4
		end := (y * cw + x1) * 4
		for i in start ..< end {
			canvas[i] = 0
		}
	}
}

// image_decode_webp decodes a still or animated WebP into Decoded_Image using
// allocator. Safe to run on any worker thread when allocator is thread-safe.
@(private = "package")
image_decode_webp :: proc(
	bytes: []u8,
	scale: f32,
	max_pixels: i64 = 0,
	smooth: bool = false,
	max_w: int = 0,
	max_h: int = 0,
	allocator := context.allocator,
) -> (d: Decoded_Image, ok: bool) {
	if !webp_is_header(bytes) {
		return {}, false
	}
	a := allocator
	eff_cap := image_effective_max_pixels(max_pixels)
	riff_size := int(webp_u32_le(bytes[4:8]))
	limit := min(len(bytes), 8 + riff_size)
	if limit < 12 {
		return {}, false
	}

	// Check for extended animated WebP (VP8X chunk with animation bit 0x02).
	is_anim := false
	canvas_w, canvas_h := 0, 0
	if limit >= 30 && webp_fourcc(bytes[12:16], "VP8X") {
		vp8x_sz := int(webp_u32_le(bytes[16:20]))
		if vp8x_sz >= 10 && 20 + vp8x_sz <= limit {
			flags := bytes[20]
			if (flags & 0x02) != 0 {
				is_anim = true
				canvas_w = int(webp_u24_le(bytes[24:27])) + 1
				canvas_h = int(webp_u24_le(bytes[27:30])) + 1
			}
		}
	}

	if !is_anim {
		px, w, h, pok := webp_decode_still_rgba(bytes, eff_cap, a)
		if !pok {
			return {}, false
		}
		return Decoded_Image{
			pixels = px, width = w, height = h, scale = scale, mip_levels = 1, allocator = a,
		}, true
	}

	if !image_dims_within_budget(canvas_w, canvas_h, eff_cap) {
		return {}, false
	}

	// Pre-scan all ANMF chunks BEFORE allocating canvas or decoding frames.
	canvas_bytes := i64(canvas_w) * i64(canvas_h) * 4
	nw, nh := image_bounded_size(canvas_w, canvas_h, max_w, max_h)
	mip_per_frame := smooth ? image_mip_bytes(nw, nh) : 0
	nframes := 0
	max_sub_bytes: i64 = 0
	scan_pos := 12
	for scan_pos + 8 <= limit {
		tag := bytes[scan_pos : scan_pos + 4]
		sz := int(webp_u32_le(bytes[scan_pos + 4 : scan_pos + 8]))
		if sz < 0 || scan_pos + 8 + sz > limit {
			break
		}
		payload := bytes[scan_pos + 8 : scan_pos + 8 + sz]
		if webp_fourcc(tag, "ANMF") && len(payload) >= 16 {
			nframes += 1
			if nframes > IMAGE_ANIM_MAX_FRAMES {
				return {}, false
			}
			fw := int(webp_u24_le(payload[6:9])) + 1
			fh := int(webp_u24_le(payload[9:12])) + 1
			if !image_dims_within_budget(fw, fh, eff_cap) {
				return {}, false
			}
			sub_b := i64(fw) * i64(fh) * 4
			if sub_b > max_sub_bytes {
				max_sub_bytes = sub_b
			}
			// Check working-set + output + mip budget early.
			if i64(nframes) > IMAGE_ANIM_MAX_DECODE_BYTES / max(canvas_bytes + mip_per_frame, 1) {
				return {}, false
			}
			est := i64(nframes) * (canvas_bytes + mip_per_frame) + canvas_bytes + max_sub_bytes
			if est > IMAGE_ANIM_MAX_DECODE_BYTES {
				return {}, false
			}
		}
		padded := sz + (sz & 1)
		if scan_pos + 8 + padded > limit {
			break
		}
		scan_pos += 8 + padded
	}
	if nframes == 0 {
		return {}, false
	}

	canvas, cerr := make([]u8, int(canvas_bytes), a)
	if cerr != nil {
		return {}, false
	}
	defer delete(canvas, a)

	frames := make([dynamic]Image_Anim_Frame, 0, min(nframes, 64), a)
	free_frames :: proc(frames: ^[dynamic]Image_Anim_Frame, a: runtime.Allocator) {
		for &f in frames {
			delete(f.pixels, a)
			delete(f.mips, a)
		}
		delete(frames^)
	}

	loop_count: u32 = 0
	pos := 12
	for pos + 8 <= limit {
		tag := bytes[pos : pos + 4]
		sz := int(webp_u32_le(bytes[pos + 4 : pos + 8]))
		if sz < 0 || pos + 8 + sz > limit {
			break
		}
		payload := bytes[pos + 8 : pos + 8 + sz]
		if webp_fourcc(tag, "ANIM") && len(payload) >= 6 {
			loop_count = u32(webp_u16_le(payload[4:6]))
		} else if webp_fourcc(tag, "ANMF") && len(payload) >= 16 {
			fx := int(webp_u24_le(payload[0:3])) * 2
			fy := int(webp_u24_le(payload[3:6])) * 2
			fw := int(webp_u24_le(payload[6:9])) + 1
			fh := int(webp_u24_le(payload[9:12])) + 1
			dur := webp_u24_le(payload[12:15])
			fflags := payload[15]
			dispose_bg := (fflags & 0x01) != 0
			blend_over := (fflags & 0x02) == 0

			sub_px, sok := webp_decode_anmf_subimage(payload[16:], fw, fh, eff_cap, a)
			if !sok {
				free_frames(&frames, a)
				return {}, false
			}
			image_composite_rect(canvas, canvas_w, canvas_h, sub_px, fx, fy, fw, fh, blend_over)
			delete(sub_px, a)

			snap, serr := make([]u8, int(canvas_bytes), a)
			if serr != nil {
				free_frames(&frames, a)
				return {}, false
			}
			copy(snap, canvas)
			b255, a0 := image_alpha_flags(snap)
			frame := Image_Anim_Frame{
				pixels     = snap,
				mip_levels = 1,
				delay_ms   = image_anim_normalize_delay(dur),
				below_255  = b255,
				above_0    = a0,
			}
			if _, aerr := append(&frames, frame); aerr != nil {
				delete(snap, a)
				free_frames(&frames, a)
				return {}, false
			}

			if dispose_bg {
				image_clear_rect(canvas, canvas_w, canvas_h, fx, fy, fw, fh)
			}
		}
		padded := sz + (sz & 1)
		if pos + 8 + padded > limit {
			break
		}
		pos += 8 + padded
	}

	if len(frames) == 0 {
		free_frames(&frames, a)
		return {}, false
	}
	if len(frames) == 1 {
		px := frames[0].pixels
		delete(frames)
		return Decoded_Image{
			pixels = px, width = canvas_w, height = canvas_h, scale = scale, mip_levels = 1, allocator = a,
		}, true
	}

	return Decoded_Image{
		pixels     = frames[0].pixels,
		width      = canvas_w,
		height     = canvas_h,
		scale      = scale,
		mip_levels = 1,
		frames     = frames[:],
		loop_count = loop_count,
		allocator  = a,
	}, true
}
