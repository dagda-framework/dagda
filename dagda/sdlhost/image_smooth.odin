package sdlhost

import "base:runtime"
import "core:math"

// Smooth image sampling and decode-time downscaling (#343).
//
// Image_Source.sampling chooses how an image is resampled when it is
// drawn larger or smaller than its pixels. Nearest, the default, is the
// sampling every image had before: Stretch and Fit draw the uploaded
// texture with the renderer's NEAREST filter. Smooth images are always
// painted on the CPU, as tile and nine-slice fills (#311) and image
// surfaces (#312) are, so the software and GPU renderers produce the same
// pixels at every scale:
//
//   - Magnifying, or within a factor of two of the pixel size, the colour
//     is bilinear between the four nearest pixel centres.
//   - Minifying further, the same bilinear runs on a box-filtered mip
//     level, chosen so a device pixel covers one to two of its pixels.
//     Tile and nine-slice regions skip the mips (they would blend corner
//     art into edges) and sample the full image.
//
// Interpolation is on premultiplied alpha, so transparent pixels never
// darken their neighbours. Samples clamp to the edge of their nine-slice
// region, and wrap inside a tiled region.
//
// max_width / max_height downscale at decode time with an exact area
// (box) filter, also premultiplied. The natural size in points is kept:
// the stored scale grows with the reduction, so layout does not change.

Image_Sampling :: enum {
	Nearest,
	Smooth,
}

// IMAGE_MAX_MIP_LEVELS bounds the mip chain: level k is at least
// 1/2^k of the full size, so 16 levels cover 65536 pixels.
IMAGE_MAX_MIP_LEVELS :: 16

// Decoded_Image is the CPU result of decoding one source, on any thread.
// Its buffers come from `allocator` (runtime.heap_allocator() on async worker
// threads; context.allocator on synchronous host/test calls).
@(private = "package")
Decoded_Image :: struct {
	pixels:        []u8,
	width, height: int,
	scale:         f32,
	mips:          []u8, // levels 1..mip_levels-1, packed
	mip_levels:    int,  // including level 0; 1 = no mips
	below_255:     bool,
	above_0:       bool,
	// #344: animated frames (pixels/mips borrow frames[0] when len > 0) and SVG.
	frames:        []Image_Anim_Frame,
	loop_count:    u32,
	svg:           ^Image_Svg,
	allocator:     runtime.Allocator,
}

@(private = "package")
decoded_image_free :: proc(d: ^Decoded_Image) {
	a := d.allocator.procedure != nil ? d.allocator : runtime.heap_allocator()
	if len(d.frames) > 0 {
		image_anim_frames_free(d.frames, a)
	} else {
		delete(d.pixels, a)
		delete(d.mips, a)
	}
	if d.svg != nil {
		image_svg_free(d.svg)
	}
	d^ = {}
}

// image_source_processed reports a source that takes the #343/#344 path:
// smooth, asynchronous, bounded, or one of the extended formats (WebP, GIF,
// APNG, SVG). Static PNG, JPEG and RGBA sources load exactly as before.
@(private = "package")
image_source_processed :: proc(src: Image_Source) -> bool {
	if src.sampling == .Smooth || src.async || src.max_width > 0 || src.max_height > 0 {
		return true
	}
	#partial switch src.format {
	case .WebP, .GIF, .APNG, .SVG:
		return true
	}
	return false
}

// image_bounded_size is the decode size for w x h under max_w x max_h
// (zero or negative means no bound on that axis), keeping the aspect ratio.
image_bounded_size :: proc(w, h, max_w, max_h: int) -> (int, int) {
	if w <= 0 || h <= 0 {
		return w, h
	}
	k := 1.0
	if max_w > 0 && w > max_w {
		k = min(k, f64(max_w) / f64(w))
	}
	if max_h > 0 && h > max_h {
		k = min(k, f64(max_h) / f64(h))
	}
	if k >= 1 {
		return w, h
	}
	nw := max(1, min(w, int(math.round(f64(w) * k))))
	nh := max(1, min(h, int(math.round(f64(h) * k))))
	if max_w > 0 {
		nw = min(nw, max_w)
	}
	if max_h > 0 {
		nh = min(nh, max_h)
	}
	return nw, nh
}

// image_area_resample reduces src (w x h RGBA8, straight alpha) to nw x nh
// (each no larger than the source) with an exact area filter on
// premultiplied alpha. Integer weights make it deterministic everywhere.
// The result comes from allocator.
@(private = "package")
image_area_resample :: proc(src: []u8, w, h, nw, nh: int, allocator: runtime.Allocator) -> ([]u8, bool) {
	if w <= 0 || h <= 0 || nw <= 0 || nh <= 0 || nw > w || nh > h || len(src) < w * h * 4 {
		return nil, false
	}
	out, err := make([]u8, nw * nh * 4, allocator)
	if err != nil {
		return nil, false
	}
	a := allocator
	// One horizontally reduced row and one output-row accumulator, as
	// premultiplied sums: [a, a*r, a*g, a*b] per output column.
	hrow, e1 := make([]u64, nw * 4, a)
	acc, e2 := make([]u64, nw * 4, a)
	defer delete(hrow, a)
	defer delete(acc, a)
	if e1 != nil || e2 != nil {
		delete(out, allocator)
		return nil, false
	}
	// Positions are integers: along x an input pixel is nw wide and an
	// output pixel w wide (both span w*nw), so overlaps are exact.
	W, NW, H, NH := i64(w), i64(nw), i64(h), i64(nh)
	total := u64(W * H)
	for oy in 0 ..< nh {
		for &v in acc { v = 0 }
		y0 := (i64(oy) * H) / NH
		y1 := ((i64(oy) + 1) * H + NH - 1) / NH
		for y in y0 ..< min(y1, H) {
			lo := max(y * NH, i64(oy) * H)
			hi := min((y + 1) * NH, (i64(oy) + 1) * H)
			if hi <= lo { continue }
			wy := u64(hi - lo)
			for &v in hrow { v = 0 }
			row := src[int(y) * w * 4:]
			for x in 0 ..< W {
				p := row[int(x) * 4:]
				pa := u64(p[3])
				if pa == 0 { continue }
				vals := [4]u64{pa, pa * u64(p[0]), pa * u64(p[1]), pa * u64(p[2])}
				start := x * NW
				end := start + NW
				ox := start / W
				boundary := (ox + 1) * W
				if end <= boundary {
					for c in 0 ..< 4 { hrow[int(ox) * 4 + c] += vals[c] * u64(NW) }
				} else {
					w0 := u64(boundary - start)
					w1 := u64(end - boundary)
					for c in 0 ..< 4 {
						hrow[int(ox) * 4 + c] += vals[c] * w0
						hrow[int(ox + 1) * 4 + c] += vals[c] * w1
					}
				}
			}
			for i in 0 ..< nw * 4 { acc[i] += hrow[i] * wy }
		}
		orow := out[oy * nw * 4:]
		for ox in 0 ..< nw {
			s := acc[ox * 4:]
			o := orow[ox * 4:]
			if s[0] == 0 {
				o[0], o[1], o[2], o[3] = 0, 0, 0, 0
				continue
			}
			half := s[0] / 2
			o[0] = u8(min((s[1] + half) / s[0], 255))
			o[1] = u8(min((s[2] + half) / s[0], 255))
			o[2] = u8(min((s[3] + half) / s[0], 255))
			o[3] = u8(min((s[0] + total / 2) / total, 255))
		}
	}
	return out, true
}

// image_mip_size is the size of mip level k of a w x h image.
image_mip_size :: proc(w, h, k: int) -> (int, int) {
	lw, lh := w, h
	for _ in 0 ..< k {
		lw = max(1, lw / 2)
		lh = max(1, lh / 2)
	}
	return lw, lh
}

// image_mip_bytes returns the total byte size of packed mip levels 1.. for a w x h RGBA8 image.
@(private = "package")
image_mip_bytes :: proc(w, h: int) -> i64 {
	if w <= 1 && h <= 1 {
		return 0
	}
	total: i64 = 0
	levels := 1
	for levels < IMAGE_MAX_MIP_LEVELS {
		lw, lh := image_mip_size(w, h, levels)
		pw, ph := image_mip_size(w, h, levels - 1)
		if lw == pw && lh == ph { break }
		total += i64(lw) * i64(lh) * 4
		levels += 1
	}
	return total
}

// image_build_mips_buf builds packed mip levels 1.. for one w x h RGBA8 buffer.
@(private = "file")
image_build_mips_buf :: proc(base: []u8, w, h: int, allocator := context.allocator) -> (mips: []u8, levels: int, ok: bool) {
	if w <= 1 && h <= 1 {
		return nil, 1, true
	}
	total := 0
	levels = 1
	for levels < IMAGE_MAX_MIP_LEVELS {
		lw, lh := image_mip_size(w, h, levels)
		pw, ph := image_mip_size(w, h, levels - 1)
		if lw == pw && lh == ph { break }
		total += lw * lh * 4
		levels += 1
	}
	a := allocator
	buf, err := make([]u8, total, a)
	if err != nil {
		return nil, 1, false
	}
	prev := base
	pw, ph := w, h
	off := 0
	for k in 1 ..< levels {
		lw, lh := image_mip_size(w, h, k)
		lvl, rok := image_area_resample(prev, pw, ph, lw, lh, a)
		if !rok {
			delete(buf, a)
			return nil, 1, false
		}
		copy(buf[off:], lvl)
		delete(lvl, a)
		prev = buf[off:off + lw * lh * 4]
		off += lw * lh * 4
		pw, ph = lw, lh
	}
	return buf, levels, true
}

// image_build_mips fills d.mips with levels 1.. by halving with the area
// filter until both sides are one pixel.
@(private = "package")
image_build_mips :: proc(d: ^Decoded_Image) -> bool {
	a := d.allocator.procedure != nil ? d.allocator : runtime.heap_allocator()
	mips, levels, ok := image_build_mips_buf(d.pixels, d.width, d.height, a)
	if !ok {
		return false
	}
	d.mips = mips
	d.mip_levels = levels
	return true
}

// image_decode_processed decodes src for the #343/#344 path: pixels (or
// animated frames, or SVG), then the decode-time downscale, then the mips of
// a smooth image. It never touches SDL, so a worker can run it.
@(private = "package")
image_decode_processed :: proc(
	src: Image_Source,
	max_pixels: i64 = 0,
	allocator := context.allocator,
) -> (d: Decoded_Image, ok: bool) {
	context.allocator = allocator
	a := allocator
	scale := image_effective_scale(src.scale)
	smooth := src.sampling == .Smooth

	switch src.format {
	case .SVG:
		return image_decode_svg(src, max_pixels, a)
	case .WebP:
		d, ok = image_decode_webp(src.bytes, scale, max_pixels, smooth, src.max_width, src.max_height, a)
		if !ok { return {}, false }
	case .GIF:
		d, ok = image_decode_gif(src.bytes, scale, max_pixels, smooth, src.max_width, src.max_height, a)
		if !ok { return {}, false }
	case .APNG:
		d, ok = image_decode_apng(src.bytes, scale, max_pixels, smooth, src.max_width, src.max_height, a)
		if !ok { return {}, false }
	case .RGBA, .PNG, .JPEG:
		pixels, w, h, pok := image_source_pixels(src, max_pixels)
		if !pok { return {}, false }
		d = {pixels = pixels, width = w, height = h, scale = scale, mip_levels = 1, allocator = a}
	}

	w, h := d.width, d.height
	nw, nh := image_bounded_size(w, h, src.max_width, src.max_height)
	if nw != w || nh != h {
		if len(d.frames) > 0 {
			for &f in d.frames {
				small, rok := image_area_resample(f.pixels, w, h, nw, nh, a)
				if !rok {
					decoded_image_free(&d)
					return {}, false
				}
				delete(f.pixels, a)
				f.pixels = small
				f.below_255, f.above_0 = image_alpha_flags(small)
			}
			d.pixels = d.frames[0].pixels
		} else {
			small, rok := image_area_resample(d.pixels, w, h, nw, nh, a)
			if !rok {
				decoded_image_free(&d)
				return {}, false
			}
			delete(d.pixels, a)
			d.pixels = small
		}
		// Keep the natural width in points: pixels / scale.
		d.scale = d.scale * f32(nw) / f32(w)
		d.width, d.height = nw, nh
	}
	if smooth {
		if len(d.frames) > 0 {
			per_frame := i64(d.width) * i64(d.height) * 4 + image_mip_bytes(d.width, d.height)
			if per_frame * i64(len(d.frames)) > IMAGE_ANIM_MAX_DECODE_BYTES {
				decoded_image_free(&d)
				return {}, false
			}
			for &f in d.frames {
				mips, levels, mok := image_build_mips_buf(f.pixels, d.width, d.height, a)
				if !mok {
					decoded_image_free(&d)
					return {}, false
				}
				f.mips = mips
				f.mip_levels = levels
			}
			d.mips = d.frames[0].mips
			d.mip_levels = d.frames[0].mip_levels
		} else if !image_build_mips(&d) {
			decoded_image_free(&d)
			return {}, false
		}
	}
	if len(d.frames) > 0 {
		d.below_255 = d.frames[0].below_255
		d.above_0 = d.frames[0].above_0
	} else {
		d.below_255, d.above_0 = image_alpha_flags(d.pixels)
	}
	d.allocator = a
	return d, true
}

// image_mip_level returns the pixels and size of mip level k of item.
@(private = "package")
image_mip_level :: proc(item: Cached_Image, k: int) -> ([]u8, int, int) {
	if k <= 0 || k >= item.mip_levels {
		return item.pixels, item.width, item.height
	}
	off := 0
	for i in 1 ..< k {
		lw, lh := image_mip_size(item.width, item.height, i)
		off += lw * lh * 4
	}
	lw, lh := image_mip_size(item.width, item.height, k)
	if off + lw * lh * 4 > len(item.mips) {
		return item.pixels, item.width, item.height
	}
	return item.mips[off:off + lw * lh * 4], lw, lh
}

// Smooth_Axis is one axis of a smooth sample: the source coordinate in
// full-size pixels, the region [lo, hi) it may read, the source pixels per
// device pixel, and whether the region repeats.
@(private = "package")
Smooth_Axis :: struct {
	src:    f32,
	lo, hi: f32,
	ratio:  f32,
	wrap:   bool,
}

// slice_axis_smooth is slice_axis_src with the region bounds and the
// footprint a smooth sample needs. dev is device pixels per point.
@(private = "package")
slice_axis_smooth :: proc(axis: Slice_Axis, x: f32, tile: bool, dev: f32) -> Smooth_Axis {
	src, region := slice_axis_src(axis, x, tile)
	out := Smooth_Axis{src = src, ratio = 1}
	switch region {
	case 0:
		out.lo, out.hi = 0, axis.src_left
		if axis.dest_left > 0 { out.ratio = axis.src_left / axis.dest_left }
	case 2:
		out.lo, out.hi = axis.src_total - axis.src_right, axis.src_total
		if axis.dest_right > 0 { out.ratio = axis.src_right / axis.dest_right }
	case:
		out.lo, out.hi = axis.src_left, axis.src_total - axis.src_right
		centre_dest := axis.dest_total - axis.dest_left - axis.dest_right
		if tile {
			out.ratio = axis.scale
			out.wrap = true
		} else if centre_dest > 0 {
			out.ratio = (out.hi - out.lo) / centre_dest
		}
	}
	if dev > 0 { out.ratio /= dev }
	return out
}

@(private = "file")
smooth_index :: proc(i, lo, hi: int, wrap: bool) -> int {
	if hi <= lo { return lo }
	if wrap {
		n := hi - lo + 1
		r := (i - lo) % n
		if r < 0 { r += n }
		return lo + r
	}
	return clamp(i, lo, hi)
}

@(private = "package")
Smooth_Taps :: struct {
	i0, i1: int,
	t:      f32,
}

@(private = "file")
smooth_axis_taps :: #force_inline proc(a: Smooth_Axis, f: f32, n: int) -> Smooth_Taps {
	lo := clamp(int(math.floor(a.lo / f)), 0, n - 1)
	hi := clamp(int(math.ceil(a.hi / f)) - 1, lo, n - 1)
	u := a.src / f - 0.5
	base := math.floor(u)
	b := int(base)
	return {smooth_index(b, lo, hi, a.wrap), smooth_index(b + 1, lo, hi, a.wrap), u - base}
}

// Smooth_Level is the mip level one smooth fill samples: its pixels and
// size, and the full-size pixels per level pixel on each axis.
@(private = "package")
Smooth_Level :: struct {
	pix:    []u8,
	w, h:   int,
	fx, fy: f32,
	// Stretch, Fit and Cover map points to level pixels linearly:
	// u = x_pt * kx + ox (centre-based), and likewise v. The taps of the
	// last row are kept, since a raster asks for a whole row at one y.
	linear:         bool,
	kx, ox, ky, oy: f32,
	row_y:          f32,
	row_ok:         bool,
	row:            Smooth_Taps,
}

// image_smooth_level picks the level for a footprint of ratio source
// pixels per device pixel: level 0 up to a factor of two, then the level
// at which a device pixel covers one to two level pixels.
@(private = "package")
image_smooth_level :: proc(item: Cached_Image, ratio: f32, allow_mips: bool) -> Smooth_Level {
	level := 0
	if allow_mips && ratio >= 2 && item.mip_levels > 1 {
		level = min(int(math.floor(math.log2(ratio))), item.mip_levels - 1)
	}
	pix, lw, lh := image_mip_level(item, level)
	return {pix = pix, w = lw, h = lh, fx = f32(item.width) / f32(lw), fy = f32(item.height) / f32(lh)}
}

// image_sample_level returns the bilinear, premultiplied sample of one
// level at (ax.src, ay.src), as straight alpha.
@(private = "package")
image_sample_level :: proc(lv: ^Smooth_Level, ax, ay: Smooth_Axis) -> [4]u8 {
	tx := smooth_axis_taps(ax, lv.fx, lv.w)
	ty := smooth_axis_taps(ay, lv.fy, lv.h)
	pix := lv.pix
	r0 := ty.i0 * lv.w
	r1 := ty.i1 * lv.w
	taps := [4]int{(r0 + tx.i0) * 4, (r0 + tx.i1) * 4, (r1 + tx.i0) * 4, (r1 + tx.i1) * 4}
	weights := [4]f32{(1 - tx.t) * (1 - ty.t), tx.t * (1 - ty.t), (1 - tx.t) * ty.t, tx.t * ty.t}
	sa, sr, sg, sb: f32
	#unroll for i in 0 ..< 4 {
		wgt := weights[i]
		o := taps[i]
		pa := f32(pix[o + 3]) * wgt
		sa += pa
		sr += f32(pix[o + 0]) * pa
		sg += f32(pix[o + 1]) * pa
		sb += f32(pix[o + 2]) * pa
	}
	if !(sa > 0) {
		return {}
	}
	inv := 1 / sa
	return {
		u8(clamp(sr * inv + 0.5, 0, 255)),
		u8(clamp(sg * inv + 0.5, 0, 255)),
		u8(clamp(sb * inv + 0.5, 0, 255)),
		u8(clamp(sa + 0.5, 0, 255)),
	}
}

// image_sample_smooth returns the filtered straight-alpha colour of item
// at (ax.src, ay.src). allow_mips picks a mip level when minifying.
@(private = "package")
image_sample_smooth :: proc(item: Cached_Image, ax, ay: Smooth_Axis, allow_mips: bool) -> [4]u8 {
	lv := image_smooth_level(item, max(ax.ratio, ay.ratio), allow_mips)
	return image_sample_level(&lv, ax, ay)
}

// image_fill_map_smooth_prepare fixes the mip level of a Stretch, Fit or
// Cover map, whose footprint is the same at every point, so the per-pixel
// sample skips choosing it. Tile and nine-slice sample the full image.
@(private = "package")
image_fill_map_smooth_prepare :: proc(m: ^Image_Fill_Map, item: Cached_Image, dev_x, dev_y: f32) {
	m.level = {}
	if !item.smooth || item.width <= 0 || item.height <= 0 {
		return
	}
	ratio: f32 = 1
	allow := false
	#partial switch m.fit {
	case .Stretch, .Fit, .Cover:
		allow = true
		rx, ry: f32 = 1, 1
		if m.axis_x.dest_total > 0 && dev_x > 0 { rx = m.axis_x.src_total / m.axis_x.dest_total / dev_x }
		if m.axis_y.dest_total > 0 && dev_y > 0 { ry = m.axis_y.src_total / m.axis_y.dest_total / dev_y }
		ratio = max(rx, ry)
	}
	m.level = image_smooth_level(item, ratio, allow)
	if allow && m.axis_x.dest_total > 0 && m.axis_y.dest_total > 0 {
		lv := &m.level
		lv.linear = true
		kx := m.axis_x.src_total / m.axis_x.dest_total / lv.fx
		ky := m.axis_y.src_total / m.axis_y.dest_total / lv.fy
		lv.kx, lv.ky = kx, ky
		lv.ox = -m.fit_x * kx - 0.5
		lv.oy = -m.fit_y * ky - 0.5
	}
}

@(private = "file")
linear_taps :: #force_inline proc(u: f32, n: int) -> Smooth_Taps {
	base := math.floor(u)
	b := int(base)
	return {clamp(b, 0, n - 1), clamp(b + 1, 0, n - 1), u - base}
}

// image_sample_linear is image_sample_level for a linear (Stretch, Fit,
// Cover) map: the same taps and weights, computed directly.
@(private = "file")
image_sample_linear :: proc(lv: ^Smooth_Level, x_pt, y_pt: f32) -> [4]u8 {
	if !lv.row_ok || lv.row_y != y_pt {
		lv.row = linear_taps(y_pt * lv.ky + lv.oy, lv.h)
		lv.row_y = y_pt
		lv.row_ok = true
	}
	ty := lv.row
	tx := linear_taps(x_pt * lv.kx + lv.ox, lv.w)
	pix := lv.pix
	r0 := ty.i0 * lv.w
	r1 := ty.i1 * lv.w
	o00 := (r0 + tx.i0) * 4
	o01 := (r0 + tx.i1) * 4
	o10 := (r1 + tx.i0) * 4
	o11 := (r1 + tx.i1) * 4
	ux, uy := tx.t, ty.t
	w00 := (1 - ux) * (1 - uy)
	w01 := ux * (1 - uy)
	w10 := (1 - ux) * uy
	w11 := ux * uy
	a00 := f32(pix[o00 + 3]) * w00
	a01 := f32(pix[o01 + 3]) * w01
	a10 := f32(pix[o10 + 3]) * w10
	a11 := f32(pix[o11 + 3]) * w11
	sa := a00 + a01 + a10 + a11
	if !(sa > 0) {
		return {}
	}
	inv := 1 / sa
	r := (f32(pix[o00]) * a00 + f32(pix[o01]) * a01 + f32(pix[o10]) * a10 + f32(pix[o11]) * a11) * inv
	g := (f32(pix[o00 + 1]) * a00 + f32(pix[o01 + 1]) * a01 + f32(pix[o10 + 1]) * a10 + f32(pix[o11 + 1]) * a11) * inv
	b := (f32(pix[o00 + 2]) * a00 + f32(pix[o01 + 2]) * a01 + f32(pix[o10 + 2]) * a10 + f32(pix[o11 + 2]) * a11) * inv
	return {
		u8(clamp(r + 0.5, 0, 255)),
		u8(clamp(g + 0.5, 0, 255)),
		u8(clamp(b + 0.5, 0, 255)),
		u8(clamp(sa + 0.5, 0, 255)),
	}
}

// image_fill_map_smooth is image_fill_map_offset for a smooth image: the
// filtered colour at (x_pt, y_pt), with dev_x, dev_y device pixels per
// point. False means the point shows no image (outside a Fit box).
@(private = "package")
image_fill_map_smooth :: proc(m: ^Image_Fill_Map, item: Cached_Image, x_pt, y_pt, dev_x, dev_y: f32) -> ([4]u8, bool) {
	if m.level.w <= 0 {
		image_fill_map_smooth_prepare(m, item, dev_x, dev_y)
	}
	if m.level.linear {
		if m.fit == .Fit {
			fx := x_pt - m.fit_x
			fy := y_pt - m.fit_y
			if !(fx >= 0 && fy >= 0 && fx < m.axis_x.dest_total && fy < m.axis_y.dest_total) {
				return {}, false
			}
		}
		return image_sample_linear(&m.level, x_pt, y_pt), true
	}
	ax, ay: Smooth_Axis
	switch m.fit {
	case .Tile:
		w, h := f32(item.width), f32(item.height)
		ax = {src = tile_src(x_pt, m.nat_w, m.scale), lo = 0, hi = w, wrap = true}
		ay = {src = tile_src(y_pt, m.nat_h, m.scale), lo = 0, hi = h, wrap = true}
	case .Nine_Slice:
		_, reg_x := slice_axis_src(m.axis_x, x_pt, false)
		_, reg_y := slice_axis_src(m.axis_y, y_pt, false)
		tile := m.tile_center && reg_x == 1 && reg_y == 1
		ax = slice_axis_smooth(m.axis_x, x_pt, tile, dev_x)
		ay = slice_axis_smooth(m.axis_y, y_pt, tile, dev_y)
	case .Stretch:
		ax = {src = slice_axis_src_full(m.axis_x, x_pt), lo = 0, hi = m.axis_x.src_total}
		ay = {src = slice_axis_src_full(m.axis_y, y_pt), lo = 0, hi = m.axis_y.src_total}
	case .Fit, .Cover:
		fx := x_pt - m.fit_x
		fy := y_pt - m.fit_y
		if m.fit == .Fit && !(fx >= 0 && fy >= 0 && fx < m.axis_x.dest_total && fy < m.axis_y.dest_total) {
			return {}, false
		}
		ax = {src = slice_axis_src_full(m.axis_x, fx), lo = 0, hi = m.axis_x.src_total}
		ay = {src = slice_axis_src_full(m.axis_y, fy), lo = 0, hi = m.axis_y.src_total}
	}
	return image_sample_level(&m.level, ax, ay), true
}

// slice_axis_src_full is slice_axis_src for an axis with no insets.
@(private = "file")
slice_axis_src_full :: #force_inline proc(axis: Slice_Axis, x: f32) -> f32 {
	if axis.dest_total <= 0 || axis.src_total <= 0 {
		return 0
	}
	return x / axis.dest_total * axis.src_total
}
