package sdlhost

import "base:runtime"
import "core:c"
import "core:math"
import "dagda:dagda"
import sdl "vendor:sdl3"

// SVG icon decoding, target-size/density CPU rasterization, monochrome tinting,
// and per-(size, density, tint) caching (#344).
//
// An Image_Source with format = .SVG goes through the same decode path and
// cache as raster images (#343): async decode, placeholder, App.on_image, and
// App.image_cache_max_bytes all apply. When drawn, the SVG is rasterized on
// the CPU at the element's exact device-pixel target size (incorporating
// display density and canvas scale) with optional monochrome tinting
// (Graphic.image_tint / Surface_Image.tint / Image_Source.tint), cached on the
// entry, and painted through the CPU image-fill / image-surface path so the
// software and GPU renderers produce identical pixels at 1x and 2x.

SVG_MAX_RASTER_DIM :: 4096
SVG_MAX_CACHED_VARIANTS :: 32

@(private = "package")
Svg_Raster_Key :: struct {
	w, h: int,
	tint: dagda.Color,
}

@(private = "package")
Svg_Raster :: struct {
	key:       Svg_Raster_Key,
	pixels:    []u8, // heap-allocated straight-alpha RGBA8
	below_255: bool,
	above_0:   bool,
	last_use:  u64,
	bytes:     i64,
}

@(private = "package")
Image_Svg :: struct {
	source:       []u8, // heap copy of validated SVG bytes
	natural_w:    f32,  // intrinsic width in logical points
	natural_h:    f32,  // intrinsic height in logical points
	default_tint: dagda.Color,
	max_w, max_h: int,
	rasters:      [dynamic]Svg_Raster,
}

@(private = "package")
image_svg_free :: proc(svg: ^Image_Svg) {
	if svg == nil {
		return
	}
	a := runtime.heap_allocator()
	delete(svg.source, a)
	for &r in svg.rasters {
		delete(r.pixels, a)
	}
	delete(svg.rasters)
	free(svg, a)
}

@(private = "file")
svg_clamp_dim :: proc(w, h, max_w, max_h: int) -> (int, int) {
	rw := max(1, w)
	rh := max(1, h)
	cap_w := max_w > 0 ? min(max_w, SVG_MAX_RASTER_DIM) : SVG_MAX_RASTER_DIM
	cap_h := max_h > 0 ? min(max_h, SVG_MAX_RASTER_DIM) : SVG_MAX_RASTER_DIM
	return image_bounded_size(rw, rh, cap_w, cap_h)
}

@(private = "package")
svg_rasterize_heap :: proc(source: []u8, w, h: int, tint: dagda.Color) -> ([]u8, bool) {
	if len(source) == 0 || w <= 0 || h <= 0 || w > SVG_MAX_RASTER_DIM || h > SVG_MAX_RASTER_DIM {
		return nil, false
	}
	a := runtime.heap_allocator()
	buf, err := make([]u8, w * h * 4, a)
	if err != nil {
		return nil, false
	}
	has_tint: c.int = tint.a > 0 ? 1 : 0
	ok := dagda_svg_rasterize(
		raw_data(source), c.size_t(len(source)),
		c.int(w), c.int(h),
		has_tint, tint.r, tint.g, tint.b, tint.a,
		raw_data(buf),
	)
	if ok == 0 {
		delete(buf, a)
		return nil, false
	}
	return buf, true
}

// image_decode_svg validates and measures an SVG source and rasterizes its
// base intrinsic bitmap on the heap allocator. Safe to run on any thread.
@(private = "package")
image_decode_svg :: proc(src: Image_Source) -> (d: Decoded_Image, ok: bool) {
	if len(src.bytes) == 0 {
		return {}, false
	}
	nat_w, nat_h: c.float
	if dagda_svg_measure(raw_data(src.bytes), c.size_t(len(src.bytes)), &nat_w, &nat_h) == 0 {
		return {}, false
	}
	if !(nat_w > 0) || !(nat_h > 0) || math.is_nan(f32(nat_w)) || math.is_inf(f32(nat_w)) ||
	   math.is_nan(f32(nat_h)) || math.is_inf(f32(nat_h)) {
		return {}, false
	}

	a := runtime.heap_allocator()
	scale := image_effective_scale(src.scale)
	base_w, base_h := svg_clamp_dim(
		max(1, int(math.round(f32(nat_w) * scale))),
		max(1, int(math.round(f32(nat_h) * scale))),
		src.max_width, src.max_height,
	)
	pixels, rok := svg_rasterize_heap(src.bytes, base_w, base_h, src.tint)
	if !rok {
		return {}, false
	}

	svg_copy, serr := make([]u8, len(src.bytes), a)
	if serr != nil {
		delete(pixels, a)
		return {}, false
	}
	copy(svg_copy, src.bytes)

	svg, nerr := new(Image_Svg, a)
	if nerr != nil {
		delete(pixels, a)
		delete(svg_copy, a)
		return {}, false
	}
	svg.source = svg_copy
	svg.natural_w = f32(nat_w)
	svg.natural_h = f32(nat_h)
	svg.default_tint = src.tint
	svg.max_w = src.max_width
	svg.max_h = src.max_height
	svg.rasters = make([dynamic]Svg_Raster, 0, 4, a)

	b255, a0 := image_alpha_flags(pixels)
	eff_scale := f32(base_w) / f32(nat_w)
	return Decoded_Image{
		pixels     = pixels,
		width      = base_w,
		height     = base_h,
		scale      = eff_scale,
		mip_levels = 1,
		below_255  = b255,
		above_0    = a0,
		svg        = svg,
	}, true
}

// svg_raster_lookup finds or rasterizes the cached SVG bitmap at exact target
// pixel dimensions (target_w x target_h) with optional tint override, keeping
// memory accounted under App.image_cache_max_bytes.
@(private = "package")
svg_raster_lookup :: proc(
	h: ^Host,
	entry: ^Cached_Image,
	target_w, target_h: int,
	tint: dagda.Color,
) -> (view: Cached_Image, ok: bool) {
	if entry == nil || entry.svg == nil {
		return {}, false
	}
	svg := entry.svg
	eff_tint := tint.a > 0 ? tint : svg.default_tint
	rw, rh := svg_clamp_dim(target_w, target_h, svg.max_w, svg.max_h)
	key := Svg_Raster_Key{w = rw, h = rh, tint = eff_tint}

	// Fast hit against the entry's base raster when size & tint match.
	if rw == entry.width && rh == entry.height && eff_tint == svg.default_tint && len(entry.pixels) >= rw * rh * 4 {
		entry.last_use = h.image_async.draw_tick
		return Cached_Image{
			id                  = entry.id,
			width               = entry.width,
			height              = entry.height,
			pixels              = entry.pixels,
			scale               = f32(rw) / svg.natural_w,
			has_alpha_below_255 = entry.has_alpha_below_255,
			has_alpha_above_0   = entry.has_alpha_above_0,
			svg                 = svg,
		}, true
	}

	for &r in svg.rasters {
		if r.key == key {
			r.last_use = h.image_async.draw_tick
			entry.last_use = h.image_async.draw_tick
			return Cached_Image{
				id                  = entry.id,
				width               = rw,
				height              = rh,
				pixels              = r.pixels,
				scale               = f32(rw) / svg.natural_w,
				has_alpha_below_255 = r.below_255,
				has_alpha_above_0   = r.above_0,
				svg                 = svg,
			}, true
		}
	}

	pixels, rok := svg_rasterize_heap(svg.source, rw, rh, eff_tint)
	if !rok {
		return {}, false
	}
	b255, a0 := image_alpha_flags(pixels)
	rbytes := i64(len(pixels))

	// Prune oldest variants on this SVG if over per-SVG cap (keeping current-frame ones).
	a := runtime.heap_allocator()
	for len(svg.rasters) >= SVG_MAX_CACHED_VARIANTS {
		victim := -1
		oldest := max(u64)
		for r, i in svg.rasters {
			if r.last_use >= h.image_async.draw_tick {
				continue
			}
			if victim < 0 || r.last_use < oldest {
				victim = i
				oldest = r.last_use
			}
		}
		if victim < 0 {
			break
		}
		entry.bytes = max(entry.bytes - svg.rasters[victim].bytes, 0)
		delete(svg.rasters[victim].pixels, a)
		unordered_remove(&svg.rasters, victim)
	}

	raster := Svg_Raster{
		key       = key,
		pixels    = pixels,
		below_255 = b255,
		above_0   = a0,
		last_use  = h.image_async.draw_tick,
		bytes     = rbytes,
	}
	if _, aerr := append(&svg.rasters, raster); aerr != nil {
		delete(pixels, a)
		return {}, false
	}
	entry_id := entry.id
	entry.bytes += rbytes
	entry.last_use = h.image_async.draw_tick
	image_cache_enforce_cap(h)

	return Cached_Image{
		id                  = entry_id,
		width               = rw,
		height              = rh,
		pixels              = pixels,
		scale               = f32(rw) / svg.natural_w,
		has_alpha_below_255 = b255,
		has_alpha_above_0   = a0,
		svg                 = svg,
	}, true
}

// svg_target_pixel_size computes the crisp raster pixel dimensions for an SVG
// drawn in box (bw_px x bh_px) at device density (sx_eff, sy_eff) under fit.
@(private = "package")
svg_target_pixel_size :: proc(nat_w, nat_h, bw_px, bh_px, sx_eff, sy_eff: f32, fit: dagda.Image_Fit) -> (int, int) {
	if !(nat_w > 0) || !(nat_h > 0) || !(bw_px > 0) || !(bh_px > 0) {
		return 1, 1
	}
	switch fit {
	case .Stretch:
		return max(1, int(math.round(bw_px))), max(1, int(math.round(bh_px)))
	case .Fit:
		k := min(bw_px / nat_w, bh_px / nat_h)
		return max(1, int(math.round(nat_w * k))), max(1, int(math.round(nat_h * k)))
	case .Cover:
		k := max(bw_px / nat_w, bh_px / nat_h)
		return max(1, int(math.round(nat_w * k))), max(1, int(math.round(nat_h * k)))
	case .Tile, .Nine_Slice:
		sx := sx_eff > 0 ? sx_eff : 1
		sy := sy_eff > 0 ? sy_eff : 1
		return max(1, int(math.round(nat_w * sx))), max(1, int(math.round(nat_h * sy)))
	}
	return max(1, int(math.round(bw_px))), max(1, int(math.round(bh_px)))
}

// draw_svg_image rasterizes an SVG icon at its target size and density with
// optional monochrome colour override and draws it via draw_image_fill_item so
// software and GPU renderers produce identical pixels.
@(private = "package")
draw_svg_image :: proc(
	h: ^Host,
	entry: ^Cached_Image,
	g: Graphic,
	bounds: sdl.FRect,
	sx, sy, canvas_scale, angle, opacity: f32,
) -> bool {
	if entry == nil || entry.svg == nil || !(bounds.w > 0 && bounds.h > 0) || opacity <= 0 {
		return false
	}
	cs_scale := canvas_scale
	if !(cs_scale > 0) || math.is_nan(cs_scale) || math.is_inf(cs_scale) {
		cs_scale = 1
	}
	sx_eff := cs_scale * (sx > 0 ? sx : 1)
	sy_eff := cs_scale * (sy > 0 ? sy : 1)
	fit := dagda.Image_Fit(int(g.image_fit))
	rw, rh := svg_target_pixel_size(entry.svg.natural_w, entry.svg.natural_h, bounds.w, bounds.h, sx_eff, sy_eff, fit)
	eff_tint := g.image_tint.a > 0 ? g.image_tint : entry.svg.default_tint
	view, ok := svg_raster_lookup(h, entry, rw, rh, g.image_tint)
	if !ok {
		return false
	}
	return draw_image_fill_item(h, view, g, bounds, sx, sy, canvas_scale, angle, opacity, eff_tint)
}

// cached_image_entry_ptr returns a pointer to the cache entry for id, loading
// it first if absent.
@(private = "package")
cached_image_entry_ptr :: proc(h: ^Host, id: u64) -> ^Cached_Image {
	_ = cached_image(h, id)
	for &item in h.image_cache {
		if item.id == id {
			if item.failed {
				return nil
			}
			return &item
		}
	}
	return nil
}
