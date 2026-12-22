package sdlhost

import "base:runtime"
import "core:c"
import "core:math"
import "core:sync"
import "dagda:dagda"
import "dagda:dagda/icons"
import sdl "vendor:sdl3"

// SVG icon decoding, cached parsed NSVGimage, async worker CPU rasterization,
// monochrome tinting, and bounded per-(size, density, tint) caching (#344).
//
// An Image_Source with format = .SVG parses the SVG XML ONCE via
// dagda_svg_parse and keeps the sanitized, read-only NSVGimage handle in a
// ref-counted Svg_Doc. When drawn at a new device-pixel size, density, or
// monochrome tint (Graphic.image_tint / Surface_Image.tint / Image_Source.tint),
// rasterization is offloaded to the #343 worker pool (never blocking the host
// thread): until the crisp raster is ready, the host displays the previous
// matching-tint raster (or nothing for a brand-new tint) and rebuilds when the
// worker finishes. Cached raster variants are pruned after 2 unused frames and
// counted against App.image_cache_max_bytes.

SVG_MAX_RASTER_DIM :: 4096
SVG_MAX_CACHED_VARIANTS :: 16
SVG_VARIANT_KEEP_FRAMES :: u64(2)

@(private = "package")
Svg_Doc :: struct {
	handle: rawptr, // sanitized read-only NSVGimage* from dagda_svg_parse
	bytes:  i64,    // approximate heap memory held by NSVGimage
	refs:   int,    // atomic refcount shared with async SVG raster workers
}

@(private = "package")
svg_doc_retain :: proc(doc: ^Svg_Doc) {
	if doc != nil {
		sync.atomic_add(&doc.refs, 1)
	}
}

@(private = "package")
svg_doc_release :: proc(doc: ^Svg_Doc) {
	if doc == nil {
		return
	}
	if sync.atomic_sub(&doc.refs, 1) == 1 {
		dagda_svg_free(doc.handle)
		free(doc, runtime.heap_allocator())
	}
}

@(private = "package")
Svg_Raster_Key :: struct {
	w, h: int,
	tint: dagda.Color,
}

@(private = "package")
Svg_Raster :: struct {
	key:       Svg_Raster_Key,
	pixels:    []u8, // heap-allocated straight-alpha RGBA8 (from worker)
	below_255: bool,
	above_0:   bool,
	last_use:  u64,
	bytes:     i64,
}

@(private = "package")
Image_Svg :: struct {
	doc:          ^Svg_Doc,
	natural_w:    f32, // intrinsic width in logical points
	natural_h:    f32, // intrinsic height in logical points
	default_tint: dagda.Color,
	max_w, max_h: int,
	rasters:      [dynamic]Svg_Raster,
	pending_keys: [dynamic]Svg_Raster_Key,
	allocator:    runtime.Allocator,
}

@(private = "package")
image_svg_free :: proc(svg: ^Image_Svg) {
	if svg == nil {
		return
	}
	a := svg.allocator.procedure != nil ? svg.allocator : context.allocator
	heap := runtime.heap_allocator()
	svg_doc_release(svg.doc)
	for &r in svg.rasters {
		delete(r.pixels, heap)
	}
	delete(svg.rasters)
	delete(svg.pending_keys)
	free(svg, a)
}

@(private = "file")
svg_clamp_dim :: proc(w, h, max_w, max_h: int, max_pixels: i64 = 0) -> (int, int) {
	rw := max(1, w)
	rh := max(1, h)
	cap_w := max_w > 0 ? min(max_w, SVG_MAX_RASTER_DIM) : SVG_MAX_RASTER_DIM
	cap_h := max_h > 0 ? min(max_h, SVG_MAX_RASTER_DIM) : SVG_MAX_RASTER_DIM
	rw, rh = image_bounded_size(rw, rh, cap_w, cap_h)
	pix_cap := image_effective_max_pixels(max_pixels)
	if i64(rw) * i64(rh) > pix_cap {
		k := math.sqrt(f64(pix_cap) / (f64(rw) * f64(rh)))
		rw = max(1, int(math.floor(f64(rw) * k)))
		rh = max(1, int(math.floor(f64(rh) * k)))
		for i64(rw) * i64(rh) > pix_cap && (rw > 1 || rh > 1) {
			if rw >= rh { rw -= 1 } else { rh -= 1 }
		}
	}
	return rw, rh
}

// svg_rasterize_doc rasterizes an already-parsed Svg_Doc to a newly allocated
// straight-alpha RGBA8 buffer using allocator. Safe to call concurrently from
// multiple worker threads without mutating doc.
@(private = "package")
svg_rasterize_doc :: proc(
	doc: ^Svg_Doc,
	w, h: int,
	tint: dagda.Color,
	max_pixels: i64,
	allocator: runtime.Allocator,
) -> ([]u8, bool) {
	if doc == nil || doc.handle == nil || w <= 0 || h <= 0 || w > SVG_MAX_RASTER_DIM || h > SVG_MAX_RASTER_DIM {
		return nil, false
	}
	eff_cap := image_effective_max_pixels(max_pixels)
	if !image_dims_within_budget(w, h, eff_cap) {
		return nil, false
	}
	buf, err := make([]u8, w * h * 4, allocator)
	if err != nil {
		return nil, false
	}
	has_tint: c.int = tint.a > 0 ? 1 : 0
	ok := dagda_svg_rasterize_parsed(
		doc.handle,
		c.int(w), c.int(h),
		c.size_t(eff_cap),
		has_tint, tint.r, tint.g, tint.b, tint.a,
		raw_data(buf),
	)
	if ok == 0 {
		delete(buf, allocator)
		return nil, false
	}
	return buf, true
}

// image_decode_svg parses and sanitizes an SVG document ONCE, caches the
// parsed NSVGimage handle in Svg_Doc, and rasterizes its base intrinsic bitmap.
// Safe to run on any worker thread when allocator is thread-safe.
@(private = "package")
image_decode_svg :: proc(
	src: Image_Source,
	max_pixels: i64 = 0,
	allocator := context.allocator,
) -> (d: Decoded_Image, ok: bool) {
	if len(src.bytes) == 0 {
		return {}, false
	}
	nat_w, nat_h: c.float
	doc_bytes: c.size_t
	handle := dagda_svg_parse(raw_data(src.bytes), c.size_t(len(src.bytes)), &nat_w, &nat_h, &doc_bytes)
	if handle == nil {
		return {}, false
	}
	if !(nat_w > 0) || !(nat_h > 0) || math.is_nan(f32(nat_w)) || math.is_inf(f32(nat_w)) ||
	   math.is_nan(f32(nat_h)) || math.is_inf(f32(nat_h)) {
		dagda_svg_free(handle)
		return {}, false
	}

	heap := runtime.heap_allocator()
	doc, derr := new(Svg_Doc, heap)
	if derr != nil {
		dagda_svg_free(handle)
		return {}, false
	}
	doc.handle = handle
	doc.bytes = i64(doc_bytes)
	doc.refs = 1

	scale := image_effective_scale(src.scale)
	base_w, base_h := svg_clamp_dim(
		max(1, int(math.round(f32(nat_w) * scale))),
		max(1, int(math.round(f32(nat_h) * scale))),
		src.max_width, src.max_height, max_pixels,
	)
	pixels, rok := svg_rasterize_doc(doc, base_w, base_h, src.tint, max_pixels, allocator)
	if !rok {
		svg_doc_release(doc)
		return {}, false
	}

	svg, nerr := new(Image_Svg, allocator)
	if nerr != nil {
		delete(pixels, allocator)
		svg_doc_release(doc)
		return {}, false
	}
	svg.doc = doc
	svg.natural_w = f32(nat_w)
	svg.natural_h = f32(nat_h)
	svg.default_tint = src.tint
	svg.max_w = src.max_width
	svg.max_h = src.max_height
	svg.rasters = make([dynamic]Svg_Raster, 0, 4, allocator)
	svg.pending_keys = make([dynamic]Svg_Raster_Key, 0, 4, allocator)
	svg.allocator = allocator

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
		allocator  = allocator,
	}, true
}

// svg_prune_stale_variants drops SVG raster variants not drawn in the last
// SVG_VARIANT_KEEP_FRAMES frames, returning memory immediately while keeping
// the SVG entry and parsed NSVGimage intact.
@(private = "package")
svg_prune_stale_variants :: proc(h: ^Host) {
	if h == nil || h.image_async.svg_count == 0 {
		return
	}
	tick := h.image_async.draw_tick
	if tick <= SVG_VARIANT_KEEP_FRAMES {
		return
	}
	cutoff := tick - SVG_VARIANT_KEEP_FRAMES
	heap := runtime.heap_allocator()
	for &item in h.image_cache {
		svg := item.svg
		if svg == nil || len(svg.rasters) == 0 {
			continue
		}
		for i := len(svg.rasters) - 1; i >= 0; i -= 1 {
			if svg.rasters[i].last_use < cutoff {
				item.bytes = max(item.bytes - svg.rasters[i].bytes, 0)
				delete(svg.rasters[i].pixels, heap)
				unordered_remove(&svg.rasters, i)
			}
		}
	}
}

// svg_enqueue_raster queues a worker job to rasterize key from the cached
// parsed Svg_Doc, deduplicating in-flight requests for the same key.
@(private = "file")
svg_enqueue_raster :: proc(h: ^Host, id: u64, svg: ^Image_Svg, key: Svg_Raster_Key) {
	if h == nil || svg == nil || svg.doc == nil {
		return
	}
	for pk in svg.pending_keys {
		if pk == key {
			return
		}
	}
	d := image_decoder_get(h)
	if d == nil {
		return
	}
	svg_doc_retain(svg.doc)
	job := Image_Decode_Job{
		kind       = .Svg_Raster,
		max_pixels = image_max_pixels(h),
		svg_id     = id,
		svg_doc    = svg.doc,
		svg_key    = key,
	}
	if !image_decoder_enqueue(h, d, job) {
		svg_doc_release(svg.doc)
		return
	}
	_, _ = append(&svg.pending_keys, key)
}

// svg_raster_lookup looks up the cached SVG bitmap at exact target pixel
// dimensions (target_w x target_h) with optional tint override. Never blocks
// the host thread on rasterization: on a miss, queues a worker job against the
// cached parsed NSVGimage and returns the closest previous matching-tint raster
// (or ok = false if no raster with that tint exists yet) until the worker
// finishes and triggers a rebuild.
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
	rw, rh := svg_clamp_dim(target_w, target_h, svg.max_w, svg.max_h, image_max_pixels(h))
	key := Svg_Raster_Key{w = rw, h = rh, tint = eff_tint}
	tick := h.image_async.draw_tick

	// Fast hit against the entry's base raster when size & tint match.
	if rw == entry.width && rh == entry.height && eff_tint == svg.default_tint && len(entry.pixels) >= rw * rh * 4 {
		entry.last_use = tick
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
			r.last_use = tick
			entry.last_use = tick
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

	// Bundled vector icons (#442) at UI sizes (<= 256 px, covering up to
	// 128 pt @ 2x) rasterize synchronously into the variant cache on first
	// miss so toolbars, buttons, menus, and --snap captures paint crisply on
	// frame 1 without blank flicker. Larger icons fall through to the worker
	// and are waited on by image_async_settle in --snap.
	if icons.is_icon_image_id(entry.id) && rw <= 256 && rh <= 256 {
		heap := runtime.heap_allocator()
		if px, rok := svg_rasterize_doc(svg.doc, rw, rh, eff_tint, image_max_pixels(h), heap); rok {
			b255, a0 := image_alpha_flags(px)
			bytes := i64(len(px))
			if len(svg.rasters) >= SVG_MAX_CACHED_VARIANTS {
				// Prefer evicting a variant not used on this draw tick.
				oldest := -1
				for k in 0 ..< len(svg.rasters) {
					if svg.rasters[k].last_use < tick {
						if oldest < 0 || svg.rasters[k].last_use < svg.rasters[oldest].last_use {
							oldest = k
						}
					}
				}
				if oldest < 0 {
					oldest = 0
					for k in 1 ..< len(svg.rasters) {
						if svg.rasters[k].last_use < svg.rasters[oldest].last_use {
							oldest = k
						}
					}
				}
				entry.bytes = max(entry.bytes - svg.rasters[oldest].bytes, 0)
				delete(svg.rasters[oldest].pixels, heap)
				unordered_remove(&svg.rasters, oldest)
			}
			_, aerr := append(&svg.rasters, Svg_Raster{
				key       = key,
				pixels    = px,
				below_255 = b255,
				above_0   = a0,
				last_use  = tick,
				bytes     = bytes,
			})
			if aerr == nil {
				entry.bytes += bytes
				entry.last_use = tick
				image_cache_enforce_cap(h)
				return Cached_Image{
					id                  = entry.id,
					width               = rw,
					height              = rh,
					pixels              = px,
					scale               = f32(rw) / svg.natural_w,
					has_alpha_below_255 = b255,
					has_alpha_above_0   = a0,
					svg                 = svg,
				}, true
			}
			delete(px, heap)
		}
	}

	// Cache miss: queue worker rasterization of the cached parsed NSVGimage.
	entry.last_use = tick
	svg_enqueue_raster(h, entry.id, svg, key)

	// Show the largest previous raster with the matching tint while the target
	// size rasterizes on the worker, or nothing if no matching-tint raster exists.
	best_idx := -1
	best_area: i64 = -1
	for &r, i in svg.rasters {
		if r.key.tint != eff_tint || len(r.pixels) < r.key.w * r.key.h * 4 {
			continue
		}
		area := i64(r.key.w) * i64(r.key.h)
		if area > best_area {
			best_area = area
			best_idx = i
		}
	}
	if best_idx >= 0 {
		r := &svg.rasters[best_idx]
		r.last_use = tick
		return Cached_Image{
			id                  = entry.id,
			width               = r.key.w,
			height              = r.key.h,
			pixels              = r.pixels,
			scale               = f32(r.key.w) / svg.natural_w,
			has_alpha_below_255 = r.below_255,
			has_alpha_above_0   = r.above_0,
			svg                 = svg,
		}, true
	}
	if eff_tint == svg.default_tint && entry.width > 0 && entry.height > 0 && len(entry.pixels) >= entry.width * entry.height * 4 {
		return Cached_Image{
			id                  = entry.id,
			width               = entry.width,
			height              = entry.height,
			pixels              = entry.pixels,
			scale               = f32(entry.width) / svg.natural_w,
			has_alpha_below_255 = entry.has_alpha_below_255,
			has_alpha_above_0   = entry.has_alpha_above_0,
			svg                 = svg,
		}, true
	}
	return {}, false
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

// draw_svg_image paints an SVG icon at its target size and density with
// optional monochrome colour override via draw_image_fill_item so software and
// GPU renderers produce identical pixels.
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
