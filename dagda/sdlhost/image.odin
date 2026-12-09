package sdlhost

import "core:c"
import "core:image"
import _ "core:image/jpeg"
import _ "core:image/png"
import "core:math"
import sdl "vendor:sdl3"

// Asset IDs identify immutable pixel content across elements and rebuilds.
// Publish a new ID for new pixels. Removing the ID from App.images evicts
// its texture on the next rebuild. Empty byte slices are unused slots,
// including when id is zero. Raw input is tightly packed RGBA8.
Image_Source :: struct {
	id: u64,
	format: enum {RGBA, PNG, JPEG},
	width, height: int, // raw input only
	bytes: []u8,
	// Density of the image in pixels per logical point (#311), appended
	// at the end. Zero (unset), negative or non-finite means 1; use 2 for
	// an @2x asset. Natural size in points is pixels divided by scale.
	scale: f32,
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
}

destroy_image_cache :: proc(h: ^Host) {
	for item in h.image_cache { sdl.DestroyTexture(item.texture); delete(item.pixels) }
	delete(h.image_cache)
}

prune_image_cache :: proc(h: ^Host) {
	outer: for i := len(h.image_cache)-1; i >= 0; i -= 1 {
		for src in h.app.images {
			if len(src.bytes) != 0 && src.id == h.image_cache[i].id { continue outer }
		}
		sdl.DestroyTexture(h.image_cache[i].texture)
		delete(h.image_cache[i].pixels)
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

load_image :: proc(r: ^sdl.Renderer, src: Image_Source) -> Cached_Image {
	scale := image_effective_scale(src.scale)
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
	if img.channels != 4 { return {} }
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
image_source_pixels :: proc(src: Image_Source) -> (pixels: []u8, width, height: int, ok: bool) {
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
	if err != nil || img == nil || img.channels != 4 { return nil, 0, 0, false }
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
	if item.texture == nil { return {}, false }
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
		pixels, w, height, ok := image_source_pixels(src)
		if !ok { return {}, false }
		if w != entry.width || height != entry.height || len(pixels) != w*height*4 {
			delete(pixels)
			return {}, false
		}
		delete(entry.pixels)
		entry.pixels = pixels
		entry.has_alpha_below_255, entry.has_alpha_above_0 = image_alpha_flags(pixels)
		return entry^, true
	}
	return {}, false
}

cached_image :: proc(h: ^Host, id: u64) -> Cached_Image {
	for item in h.image_cache {
		if item.id == id { return item }
	}
	for src in h.app.images {
		if len(src.bytes) == 0 || src.id != id { continue }
		item := load_image(h.renderer, src)
		if item.texture == nil { return {} }
		count, err := append(&h.image_cache, item)
		if err != nil || count != 1 {
			sdl.DestroyTexture(item.texture)
			return {}
		}
		return item
	}
	return {}
}

draw_image :: proc(h: ^Host, g: Graphic, bounds: sdl.FRect, sx, sy: f32, angle: f32 = 0, opacity: f32 = 1, canvas_scale: f32 = 1) {
	if opacity <= 0 { return }
	if g.image_fit == .Tile || g.image_fit == .Nine_Slice {
		_ = draw_image_fill(h, g, bounds, sx, sy, canvas_scale, angle, opacity)
		return
	}
	item := cached_image(h, g.image_id)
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
