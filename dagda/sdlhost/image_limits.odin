package sdlhost

// Shared decoded-image dimension and pixel budgets (#344).
//
// Every image format (RGBA, PNG, JPEG, WebP, GIF, APNG, SVG) enforces one
// shared single-image pixel budget (default IMAGE_DEFAULT_MAX_PIXELS = 64 MP,
// configurable via App.image_max_pixels) checked from the image header BEFORE
// allocating pixel buffers.

IMAGE_MAX_DIM :: 16384
IMAGE_DEFAULT_MAX_PIXELS :: i64(64 * 1024 * 1024)
IMAGE_HARD_MAX_PIXELS :: i64(IMAGE_MAX_DIM) * i64(IMAGE_MAX_DIM)

// image_effective_max_pixels resolves a pixel budget: 0 means the default
// (64 megapixels), negative means unbounded up to IMAGE_HARD_MAX_PIXELS.
@(private = "package")
image_effective_max_pixels :: proc(limit: i64) -> i64 {
	if limit == 0 {
		return IMAGE_DEFAULT_MAX_PIXELS
	}
	if limit < 0 {
		return IMAGE_HARD_MAX_PIXELS
	}
	return min(limit, IMAGE_HARD_MAX_PIXELS)
}

// image_max_pixels returns the host's effective per-image pixel budget.
@(private = "package")
image_max_pixels :: proc(h: ^Host) -> i64 {
	if h == nil {
		return IMAGE_DEFAULT_MAX_PIXELS
	}
	return image_effective_max_pixels(h.app.image_max_pixels)
}

// image_dims_within_budget reports whether w x h fits the dimension and pixel caps.
@(private = "package")
image_dims_within_budget :: proc(w, h: int, max_pixels: i64 = 0) -> bool {
	if w <= 0 || h <= 0 || w > IMAGE_MAX_DIM || h > IMAGE_MAX_DIM {
		return false
	}
	cap := image_effective_max_pixels(max_pixels)
	return i64(w) <= cap / i64(h)
}

// png_header_dimensions reads width and height from a PNG IHDR chunk without
// allocating or decompressing image data.
@(private = "package")
png_header_dimensions :: proc(bytes: []u8) -> (w, h: int, ok: bool) {
	if len(bytes) < 24 {
		return 0, 0, false
	}
	sig := [8]u8{0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A}
	for i in 0 ..< 8 {
		if bytes[i] != sig[i] {
			return 0, 0, false
		}
	}
	ihdr_len := (u32(bytes[8]) << 24) | (u32(bytes[9]) << 16) | (u32(bytes[10]) << 8) | u32(bytes[11])
	if ihdr_len != 13 || bytes[12] != 'I' || bytes[13] != 'H' || bytes[14] != 'D' || bytes[15] != 'R' {
		return 0, 0, false
	}
	wu := (u32(bytes[16]) << 24) | (u32(bytes[17]) << 16) | (u32(bytes[18]) << 8) | u32(bytes[19])
	hu := (u32(bytes[20]) << 24) | (u32(bytes[21]) << 16) | (u32(bytes[22]) << 8) | u32(bytes[23])
	if wu == 0 || hu == 0 || wu > u32(IMAGE_MAX_DIM) || hu > u32(IMAGE_MAX_DIM) {
		return 0, 0, false
	}
	return int(wu), int(hu), true
}

// jpeg_header_dimensions scans JPEG SOF markers to read width and height
// without allocating or decoding scan data.
@(private = "package")
jpeg_header_dimensions :: proc(bytes: []u8) -> (w, h: int, ok: bool) {
	if len(bytes) < 4 || bytes[0] != 0xFF || bytes[1] != 0xD8 {
		return 0, 0, false
	}
	pos := 2
	for pos < len(bytes) {
		// Advance to marker prefix 0xFF.
		if bytes[pos] != 0xFF {
			return 0, 0, false
		}
		for pos < len(bytes) && bytes[pos] == 0xFF {
			pos += 1
		}
		if pos >= len(bytes) {
			return 0, 0, false
		}
		marker := bytes[pos]
		pos += 1
		if marker == 0xD9 || marker == 0xDA {
			// EOI or Start of Scan before SOF.
			return 0, 0, false
		}
		if marker == 0x00 || marker == 0x01 || (marker >= 0xD0 && marker <= 0xD8) {
			// Standalone / stuffed marker without length.
			continue
		}
		if pos + 2 > len(bytes) {
			return 0, 0, false
		}
		seg_len := int((u16(bytes[pos]) << 8) | u16(bytes[pos + 1]))
		if seg_len < 2 || pos + seg_len > len(bytes) {
			return 0, 0, false
		}
		is_sof := (marker >= 0xC0 && marker <= 0xC3) ||
		          (marker >= 0xC5 && marker <= 0xC7) ||
		          (marker >= 0xC9 && marker <= 0xCB) ||
		          (marker >= 0xCD && marker <= 0xCF)
		if is_sof {
			if seg_len < 7 {
				return 0, 0, false
			}
			hu := (u16(bytes[pos + 3]) << 8) | u16(bytes[pos + 4])
			wu := (u16(bytes[pos + 5]) << 8) | u16(bytes[pos + 6])
			if wu == 0 || hu == 0 {
				return 0, 0, false
			}
			return int(wu), int(hu), true
		}
		pos += seg_len
	}
	return 0, 0, false
}

// image_source_header_within_budget checks header dimensions of RGBA, PNG,
// JPEG, and APNG sources before any decoder allocates pixel memory.
@(private = "package")
image_source_header_within_budget :: proc(src: Image_Source, max_pixels: i64 = 0) -> bool {
	#partial switch src.format {
	case .RGBA:
		return image_dims_within_budget(src.width, src.height, max_pixels)
	case .PNG, .APNG:
		w, h, ok := png_header_dimensions(src.bytes)
		return ok && image_dims_within_budget(w, h, max_pixels)
	case .JPEG:
		w, h, ok := jpeg_header_dimensions(src.bytes)
		return ok && image_dims_within_budget(w, h, max_pixels)
	}
	return true
}
