package sdlhost

import "base:runtime"
import "core:c"
import "core:image"
import _ "core:image/jpeg"
import _ "core:image/png"
import "core:math"
import "dagda:dagda"
import "dagda:dagda/icons"
import sdl "vendor:sdl3"

// Asset IDs identify immutable pixel content across elements and rebuilds.
// Publish a new ID for new pixels. Removing the ID from App.images evicts
// its texture on the next rebuild. Empty byte slices are unused slots,
// including when id is zero. Raw input is tightly packed RGBA8.
Image_Source :: struct {
	id: u64,
	format: enum {RGBA, PNG, JPEG, WebP, GIF, APNG, SVG},
	width, height: int, // raw input only
	bytes: []u8,
	// Density of the image in pixels per logical point (#311), appended
	// at the end. Zero (unset), negative or non-finite means 1; use 2 for
	// an @2x asset. Natural size in points is pixels divided by scale.
	scale: f32,
	// Smooth images, asynchronous decode and decode-time downscaling
	// (#343, image_smooth.odin and image_async.odin), appended at the end.
	// The zero values load and paint exactly as before.
	//
	// sampling: Nearest (default) or Smooth. A smooth image is resampled
	// on the CPU with bilinear filtering over box-filtered mips, so it
	// paints the same pixels on every renderer.
	sampling: Image_Sampling,
	// async: decode on a worker thread. placeholder (alpha 0 paints
	// nothing) fills the element until the pixels are ready; then the host
	// calls App.on_image and rebuilds.
	async: bool,
	placeholder: dagda.Color,
	// max_width / max_height (pixels, zero = unbounded) shrink a larger
	// image at decode time, keeping its aspect ratio and its natural size
	// in points.
	max_width, max_height: int,
	// Optional monochrome colour override for SVG icons (#344), appended at
	// the end. Zero alpha preserves the SVG's own colours; Graphic.image_tint
	// and Surface_Image.tint override this per element.
	tint: dagda.Color,
}

// image_effective_scale is the declared scale, or 1 when unset or invalid.
image_effective_scale :: proc(scale: f32) -> f32 {
	if !(scale > 0) || math.is_nan(scale) || math.is_inf(scale) { return 1 }
	return scale
}

@(private = "package")
Cached_Image :: struct {
	id: u64,
	texture: ^sdl.Texture,
	width, height: int,
	// Owned RGBA8 copy of the decoded pixels for CPU image fills (#311),
	// created lazily by ensure_image_pixels on first Tile/Nine_Slice use
	// and freed with this cache entry. Nil for Stretch/Fit-only images.
	pixels: []u8,
	scale: f32,
	// Alpha summary of pixels, computed once when the copy is made:
	// has_alpha_below_255 if any alpha is < 255, has_alpha_above_0 if
	// any alpha is > 0. Used by image_fill_translucent without rescanning.
	has_alpha_below_255: bool,
	has_alpha_above_0: bool,
	// #343. smooth: sampled by image_sample_smooth; texture may be nil.
	// mips: levels 1.. of a smooth image (image_mip_level). pending: an
	// asynchronous decode is running; pixels hold the 1x1 placeholder.
	// failed: that decode failed (the entry stops a retry loop). heap:
	// pixels and mips come from the heap allocator (every #343 entry).
	// last_use: Image_Async.draw_tick when it was last drawn. bytes: what
	// the entry holds, for App.image_cache_max_bytes.
	smooth:     bool,
	mips:       []u8,
	mip_levels: int,
	pending:    bool,
	failed:     bool,
	heap:       bool,
	token:      u64,
	last_use:   u64,
	bytes:      i64,
	// #344: animated frame state (WebP/GIF/APNG) and vector raster cache (SVG).
	// Both are nil for static raster images.
	anim:       ^Image_Anim,
	svg:        ^Image_Svg,
	// #363: bumped whenever an animated frame or SVG raster changes, so
	// dirty-region tile hashes invalidate every tile showing this image.
	frame_revision: u64,
	// #442: true only when auto-resolved from dagda/icons (never for App.images).
	is_bundled_icon: bool,
}

// image_item_ready reports an entry that can be painted: a texture, or the
// CPU pixels of a smooth, pending or SVG image.
@(private = "package")
image_item_ready :: proc(item: Cached_Image) -> bool {
	if item.width <= 0 || item.height <= 0 || item.failed { return false }
	return item.texture != nil || ((item.smooth || item.pending || item.svg != nil) && len(item.pixels) >= item.width * item.height * 4)
}

// cached_image_free releases what one cache entry owns.
@(private = "package")
cached_image_free :: proc(item: ^Cached_Image) {
	if item.texture != nil { sdl.DestroyTexture(item.texture) }
	if item.anim != nil {
		// item.pixels and item.mips borrow from anim.frames[frame_index].
		image_anim_free(item.anim)
	} else if item.heap {
		a := runtime.heap_allocator()
		delete(item.pixels, a)
		delete(item.mips, a)
	} else {
		delete(item.pixels)
		delete(item.mips)
	}
	if item.svg != nil {
		image_svg_free(item.svg)
	}
	item^ = {}
}

destroy_image_cache :: proc(h: ^Host) {
	image_async_destroy(h)
	for &item in h.image_cache { cached_image_free(&item) }
	delete(h.image_cache)
	h.image_async.anim_count = 0
	h.image_async.svg_count = 0
}

prune_image_cache :: proc(h: ^Host) {
	outer: for i := len(h.image_cache)-1; i >= 0; i -= 1 {
		if h.image_cache[i].is_bundled_icon {
			continue outer
		}
		for src in h.app.images {
			if len(src.bytes) != 0 && src.id == h.image_cache[i].id { continue outer }
		}
		if h.image_cache[i].anim != nil && h.image_async.anim_count > 0 {
			h.image_async.anim_count -= 1
		}
		if h.image_cache[i].svg != nil && h.image_async.svg_count > 0 {
			h.image_async.svg_count -= 1
		}
		cached_image_free(&h.image_cache[i])
		unordered_remove(&h.image_cache, i)
	}
}

upload_rgba :: proc(r: ^sdl.Renderer, w, h: int, pixels: []u8) -> ^sdl.Texture {
	if w <= 0 || w > int(max(c.int))/4 || h <= 0 || h > int(max(c.int)) { return nil }
	if len(pixels)/(4*w) != h || len(pixels)%(4*w) != 0 { return nil }
	tex := sdl.CreateTexture(r, .RGBA32, .STATIC, c.int(w), c.int(h))
	if tex == nil { return nil }
	if !sdl.UpdateTexture(tex, nil, raw_data(pixels), c.int(4*w)) ||
	   !sdl.SetTextureBlendMode(tex, sdl.BLENDMODE_BLEND) ||
	   !sdl.SetTextureScaleMode(tex, .NEAREST) {
		sdl.DestroyTexture(tex)
		return nil
	}
	return tex
}

load_image :: proc(r: ^sdl.Renderer, src: Image_Source, max_pixels: i64 = 0) -> Cached_Image {
	scale := image_effective_scale(src.scale)
	if !image_source_header_within_budget(src, max_pixels) {
		return {}
	}
	if src.format == .RGBA {
		tex := upload_rgba(r, src.width, src.height, src.bytes)
		return {id = src.id, texture = tex, width = src.width, height = src.height, scale = scale}
	}
	want := src.format == .PNG ? image.Which_File_Type.PNG : image.Which_File_Type.JPEG
	if image.which_bytes(src.bytes) != want { return {} }
	img, err := image.load_from_bytes(src.bytes, {.alpha_add_if_missing})
	// A failed PNG decode may still own a partial image.
	defer image.destroy(img)
	if err != nil || img == nil { return {} }
	if img.channels != 4 || !image_dims_within_budget(img.width, img.height, max_pixels) { return {} }
	pixels := img.pixels[:]
	if img.depth == 16 {
		rgba, ok := image.to_rgba16(img)
		if !ok { return {} }
		buf, alloc_err := make([]u8, len(rgba)*4)
		if alloc_err != nil { return {} }
		defer delete(buf)
		for pixel, i in rgba {
			for c in 0..<4 { buf[4*i+c] = u8(pixel[c] >> 8) }
		}
		tex := upload_rgba(r, img.width, img.height, buf)
		return {id = src.id, texture = tex, width = img.width, height = img.height, scale = scale}
	}
	if img.depth != 8 { return {} }
	tex := upload_rgba(r, img.width, img.height, pixels)
	return {id = src.id, texture = tex, width = img.width, height = img.height, scale = scale}
}

// image_source_pixels returns an owned RGBA8 copy of src's pixels, decoded
// again from the source bytes. Used lazily for Tile/Nine_Slice fills only.
@(private = "package")
image_source_pixels :: proc(src: Image_Source, max_pixels: i64 = 0) -> (pixels: []u8, width, height: int, ok: bool) {
	if !image_source_header_within_budget(src, max_pixels) {
		return nil, 0, 0, false
	}
	if src.format == .RGBA {
		if src.width <= 0 || src.height <= 0 || len(src.bytes) != 4*src.width*src.height { return nil, 0, 0, false }
		buf, err := make([]u8, len(src.bytes))
		if err != nil { return nil, 0, 0, false }
		copy(buf, src.bytes)
		return buf, src.width, src.height, true
	}
	want := src.format == .PNG ? image.Which_File_Type.PNG : image.Which_File_Type.JPEG
	if image.which_bytes(src.bytes) != want { return nil, 0, 0, false }
	img, err := image.load_from_bytes(src.bytes, {.alpha_add_if_missing})
	defer image.destroy(img)
	if err != nil || img == nil || img.channels != 4 || !image_dims_within_budget(img.width, img.height, max_pixels) {
		return nil, 0, 0, false
	}
	if img.depth == 16 {
		rgba, rok := image.to_rgba16(img)
		if !rok { return nil, 0, 0, false }
		buf, alloc_err := make([]u8, len(rgba)*4)
		if alloc_err != nil { return nil, 0, 0, false }
		for pixel, i in rgba {
			for c in 0..<4 { buf[4*i+c] = u8(pixel[c] >> 8) }
		}
		return buf, img.width, img.height, true
	}
	if img.depth != 8 { return nil, 0, 0, false }
	src_pixels := img.pixels[:]
	buf, alloc_err := make([]u8, len(src_pixels))
	if alloc_err != nil { return nil, 0, 0, false }
	copy(buf, src_pixels)
	return buf, img.width, img.height, true
}

// image_alpha_flags summarises the alpha channel of an RGBA8 buffer once.
@(private = "package")
image_alpha_flags :: proc(pixels: []u8) -> (below_255: bool, above_0: bool) {
	for i := 3; i < len(pixels); i += 4 {
		if pixels[i] < 255 { below_255 = true }
		if pixels[i] > 0 { above_0 = true }
		if below_255 && above_0 { break }
	}
	return
}

// ensure_image_pixels creates the owned CPU pixel copy for a cached image
// on first Tile/Nine_Slice use and returns the updated cache entry. The copy
// lives in the cache entry and is freed by destroy_image_cache/prune_image_cache.
// Stretch/Fit draws never call this, so they hold no CPU copy.
@(private = "package")
ensure_image_pixels :: proc(h: ^Host, id: u64) -> (Cached_Image, bool) {
	item := cached_image(h, id)
	if !image_item_ready(item) { return {}, false }
	idx := -1
	for it, i in h.image_cache {
		if it.id == id { idx = i; break }
	}
	if idx < 0 { return {}, false }
	entry := &h.image_cache[idx]
	if entry.width > 0 && entry.height > 0 && len(entry.pixels) >= entry.width*entry.height*4 {
		return entry^, true
	}
	for src in h.app.images {
		if len(src.bytes) == 0 || src.id != id { continue }
		pixels, w, height, ok := image_source_pixels(src, image_max_pixels(h))
		if !ok { return {}, false }
		if w != entry.width || height != entry.height || len(pixels) != w*height*4 {
			delete(pixels)
			return {}, false
		}
		delete(entry.pixels)
		entry.pixels = pixels
		entry.bytes += i64(len(pixels))
		entry.has_alpha_below_255, entry.has_alpha_above_0 = image_alpha_flags(pixels)
		return entry^, true
	}
	return {}, false
}

cached_image :: proc(h: ^Host, id: u64) -> Cached_Image {
	for &item in h.image_cache {
		if item.id == id {
			item.last_use = h.image_async.draw_tick
			if item.failed { return {} }
			return item
		}
	}
	for src in h.app.images {
		if len(src.bytes) == 0 || src.id != id { continue }
		if image_source_processed(src) {
			// #343: smooth, asynchronous or bounded (image_async.odin).
			return image_load_processed(h, src)
		}
		item := load_image(h.renderer, src, image_max_pixels(h))
		if item.texture == nil { return {} }
		item.last_use = h.image_async.draw_tick
		item.bytes = i64(item.width) * i64(item.height) * 4
		count, err := append(&h.image_cache, item)
		if err != nil || count != 1 {
			sdl.DestroyTexture(item.texture)
			return {}
		}
		image_cache_enforce_cap(h)
		return item
	}
	if ic, ok := icons.from_image_id(id); ok {
		src := Image_Source{
			id     = id,
			format = .SVG,
			bytes  = icons.svg_bytes(ic),
		}
		res := image_load_processed(h, src)
		if !res.failed {
			for &it in h.image_cache {
				if it.id == id {
					it.is_bundled_icon = true
					break
				}
			}
		}
		return res
	}
	return {}
}

draw_image :: proc(h: ^Host, g: Graphic, bounds: sdl.FRect, sx, sy: f32, angle: f32 = 0, opacity: f32 = 1, canvas_scale: f32 = 1) {
	if opacity <= 0 { return }
	if g.image_fit == .Tile || g.image_fit == .Nine_Slice || g.image_fit == .Cover {
		_ = draw_image_fill(h, g, bounds, sx, sy, canvas_scale, angle, opacity)
		return
	}
	item := cached_image(h, g.image_id)
	if item.svg != nil {
		if entry := cached_image_entry_ptr(h, g.image_id); entry != nil {
			_ = draw_svg_image(h, entry, g, bounds, sx, sy, canvas_scale, angle, opacity)
		}
		return
	}
	if item.anim != nil {
		_ = image_anim_mark_visible(h, g.image_id, bounds, sx, sy, angle)
		item = cached_image(h, g.image_id)
	}
	if item.smooth || item.pending {
		// #343: smooth images and placeholders paint on the CPU.
		if item.pending && item.pixels[3] == 0 { return }
		_ = draw_image_fill(h, g, bounds, sx, sy, canvas_scale, angle, opacity)
		return
	}
	if item.texture == nil { return }
	dest := bounds
	if g.image_fit == .Fit {
		// Fit uses the natural size in points (pixels / scale, #311); at
		// the default scale of 1 this is exactly the old pixel size.
		nat_w, nat_h := image_natural_size(item)
		if !(nat_w > 0) || !(nat_h > 0) { return }
		scale := min(bounds.w/sx/nat_w, bounds.h/sy/nat_h)
		dest.w, dest.h = nat_w*scale*sx, nat_h*scale*sy
		dest.x += (bounds.w-dest.w)/2
		dest.y += (bounds.h-dest.h)/2
	}
	if angle != 0 {
		_ = render_texture_rotated_quad(h.renderer, item.texture, dest, angle, opacity)
	} else {
		prev_alpha: u8 = 255
		mod_alpha := opacity < 1
		if mod_alpha {
			_ = sdl.GetTextureAlphaMod(item.texture, &prev_alpha)
			_ = sdl.SetTextureAlphaMod(item.texture, u8(clamp(math.round(opacity * 255), 0, 255)))
		}
		defer if mod_alpha {
			_ = sdl.SetTextureAlphaMod(item.texture, prev_alpha)
		}
		sdl.RenderTexture(h.renderer, item.texture, nil, &dest)
	}
}
