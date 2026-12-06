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
}

@(private = "package")
Cached_Image :: struct {
	id: u64,
	texture: ^sdl.Texture,
	width, height: int,
}

destroy_image_cache :: proc(h: ^Host) {
	for item in h.image_cache { sdl.DestroyTexture(item.texture) }
	delete(h.image_cache)
}

prune_image_cache :: proc(h: ^Host) {
	outer: for i := len(h.image_cache)-1; i >= 0; i -= 1 {
		for src in h.app.images {
			if len(src.bytes) != 0 && src.id == h.image_cache[i].id { continue outer }
		}
		sdl.DestroyTexture(h.image_cache[i].texture)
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
	if src.format == .RGBA {
		return {src.id, upload_rgba(r, src.width, src.height, src.bytes), src.width, src.height}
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
		return {src.id, upload_rgba(r, img.width, img.height, buf), img.width, img.height}
	}
	if img.depth != 8 { return {} }
	return {src.id, upload_rgba(r, img.width, img.height, pixels), img.width, img.height}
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

draw_image :: proc(h: ^Host, g: Graphic, bounds: sdl.FRect, sx, sy: f32, angle: f32 = 0, opacity: f32 = 1) {
	if opacity <= 0 { return }
	item := cached_image(h, g.image_id)
	if item.texture == nil { return }
	dest := bounds
	if g.image_fit == .Fit {
		scale := min(bounds.w/sx/f32(item.width), bounds.h/sy/f32(item.height))
		dest.w, dest.h = f32(item.width)*scale*sx, f32(item.height)*scale*sy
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
