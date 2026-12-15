package sdlhost

import "base:runtime"
import "core:c"
import "core:slice"

// GIF decoding, still and animated (#344).
//
// Uses the vendored stb_image.h GIF decoder (compiled with STBI_ONLY_GIF and
// STBI_NO_FAILURE_STRINGS), which handles LZW, interlacing, global/local colour
// tables, transparency, and all four GIF disposal modes. Loop count is read
// from the NETSCAPE2.0 / ANIMEXTS1.0 application extension block.

@(private = "file")
gif_is_header :: proc(bytes: []u8) -> bool {
	if len(bytes) < 6 {
		return false
	}
	return bytes[0] == 'G' && bytes[1] == 'I' && bytes[2] == 'F' && bytes[3] == '8' &&
	       (bytes[4] == '7' || bytes[4] == '9') && bytes[5] == 'a'
}

// gif_parse_loop_count scans for the standard NETSCAPE2.0 or ANIMEXTS1.0
// looping extension. Returns 0 for infinite looping, or the total play count
// (1 + repeat_count). If no looping extension is present, returns 1 (play once
// per GIF89a).
@(private = "file")
gif_parse_loop_count :: proc(bytes: []u8) -> u32 {
	if len(bytes) < 19 {
		return 1
	}
	// Pattern: 21 FF 0B ("NETSCAPE2.0" | "ANIMEXTS1.0") 03 01 <lo> <hi>
	for i := 6; i + 19 <= len(bytes); i += 1 {
		if bytes[i] != 0x21 || bytes[i + 1] != 0xFF || bytes[i + 2] != 0x0B {
			continue
		}
		app := string(bytes[i + 3 : i + 14])
		if app != "NETSCAPE2.0" && app != "ANIMEXTS1.0" {
			continue
		}
		if bytes[i + 14] == 0x03 && bytes[i + 15] == 0x01 {
			reps := u32(bytes[i + 16]) | (u32(bytes[i + 17]) << 8)
			if reps == 0 {
				return 0 // infinite
			}
			return reps + 1
		}
	}
	return 1
}

// image_decode_gif decodes a still or animated GIF into Decoded_Image on the
// heap allocator. Safe to run on any worker thread.
@(private = "package")
image_decode_gif :: proc(bytes: []u8, scale: f32) -> (d: Decoded_Image, ok: bool) {
	if !gif_is_header(bytes) {
		return {}, false
	}
	cw, ch, cframes: c.int
	delays_ptr: [^]c.int
	raw := dagda_gif_decode(raw_data(bytes), c.size_t(len(bytes)), &cw, &ch, &cframes, &delays_ptr)
	if raw == nil {
		return {}, false
	}
	defer {
		dagda_imgdec_free(raw)
		if delays_ptr != nil {
			dagda_imgdec_free(delays_ptr)
		}
	}

	w, h, nframes := int(cw), int(ch), int(cframes)
	if w <= 0 || h <= 0 || nframes <= 0 || nframes > IMAGE_ANIM_MAX_FRAMES {
		return {}, false
	}
	frame_bytes := w * h * 4
	if i64(frame_bytes) * i64(nframes) > IMAGE_ANIM_MAX_DECODE_BYTES {
		return {}, false
	}

	a := runtime.heap_allocator()
	all_pixels := slice.from_ptr(raw, frame_bytes * nframes)

	if nframes == 1 {
		px, err := make([]u8, frame_bytes, a)
		if err != nil {
			return {}, false
		}
		copy(px, all_pixels)
		return Decoded_Image{
			pixels = px, width = w, height = h, scale = scale, mip_levels = 1,
		}, true
	}

	frames, ferr := make([]Image_Anim_Frame, nframes, a)
	if ferr != nil {
		return {}, false
	}
	delays := delays_ptr != nil ? slice.from_ptr(delays_ptr, nframes) : nil
	for i in 0 ..< nframes {
		px, perr := make([]u8, frame_bytes, a)
		if perr != nil {
			for j in 0 ..< i {
				delete(frames[j].pixels, a)
			}
			delete(frames, a)
			return {}, false
		}
		copy(px, all_pixels[i * frame_bytes : (i + 1) * frame_bytes])
		raw_delay := delays != nil && delays[i] > 0 ? u32(delays[i]) : 0
		b255, a0 := image_alpha_flags(px)
		frames[i] = {
			pixels     = px,
			mip_levels = 1,
			delay_ms   = image_anim_normalize_delay(raw_delay),
			below_255  = b255,
			above_0    = a0,
		}
	}

	return Decoded_Image{
		pixels     = frames[0].pixels,
		width      = w,
		height     = h,
		scale      = scale,
		mip_levels = 1,
		frames     = frames,
		loop_count = gif_parse_loop_count(bytes),
	}, true
}
