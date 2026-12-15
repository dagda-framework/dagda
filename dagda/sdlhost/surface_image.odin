package sdlhost

import "core:math"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Image surfaces (#312). draw_surface_fill composites the image of a
// Surface between its colour (or gradient) and its bevel, per pixel, in
// the same CPU raster and cache entry as the rest of the surface. The
// image pixels come from the #311 CPU copy (ensure_image_pixels) and are
// sampled with the #311 Image_Fill_Map, so Tile and Nine_Slice are the
// same code as Graphic.image_fit. Sampling is nearest, in physical pixels,
// or smooth for an Image_Source.sampling = .Smooth image (#343); both run
// here on the CPU, so software and GPU renderers match at every scale. The image box is the
// shape's bounds and the shape test clips it.

@(private = "package")
Surface_Image_Paint :: struct {
	ok:   bool,
	spec: dagda.Surface_Image,
	item: Cached_Image,
	m:    Image_Fill_Map,
}

// surface_image_lookup returns the image of surf when its id names an
// image whose pixels can be read. An unknown id paints no image.
@(private = "package")
surface_image_lookup :: proc(h: ^Host, surf: dagda.Surface) -> Surface_Image_Paint {
	spec, has := surf.image.?
	if !has || h == nil || h.renderer == nil {
		return {}
	}
	item, ok := ensure_image_pixels(h, spec.id)
	if !ok || item.width <= 0 || item.height <= 0 || len(item.pixels) < item.width * item.height * 4 {
		return {}
	}
	if item.pending {
		// #343: the placeholder colour fills the shape until the decode
		// finishes; a transparent placeholder paints no image.
		if item.pixels[3] == 0 {
			return {}
		}
		spec.fit = .Stretch
		spec.slice_left, spec.slice_top, spec.slice_right, spec.slice_bottom = 0, 0, 0, 0
	}
	return {ok = true, spec = spec, item = item}
}

// surface_image_prepare resolves size-dependent SVG rasters (with optional
// monochrome tint) and records visibility for animated images (#344) once the
// surface's visible box is known. Static raster images return immediately.
@(private = "package")
surface_image_prepare :: proc(h: ^Host, p: ^Surface_Image_Paint, bounds: sdl.FRect, sx, sy, angle: f32) {
	if !p.ok || h == nil {
		return
	}
	if p.item.svg != nil {
		entry := cached_image_entry_ptr(h, p.spec.id)
		if entry == nil || entry.svg == nil {
			p.ok = false
			return
		}
		rw, rh := svg_target_pixel_size(entry.svg.natural_w, entry.svg.natural_h, bounds.w, bounds.h, sx, sy, p.spec.fit)
		view, ok := svg_raster_lookup(h, entry, rw, rh, p.spec.tint)
		if !ok {
			p.ok = false
			return
		}
		p.item = view
		return
	}
	if p.item.anim != nil {
		_ = image_anim_mark_visible(h, p.spec.id, bounds, sx, sy, angle)
		if updated, ok := ensure_image_pixels(h, p.spec.id); ok {
			p.item = updated
		}
	}
}

// surface_needs_raster_on is dagda.surface_needs_raster with an image that
// cannot be painted dropped, so an unknown id paints exactly as the same
// surface with no image.
@(private = "package")
surface_needs_raster_on :: proc(h: ^Host, surf: dagda.Surface) -> bool {
	s := surf
	if _, has := s.image.?; has && !surface_image_lookup(h, s).ok {
		s.image = nil
	}
	return dagda.surface_needs_raster(s)
}

// surface_image_layout sets the sampling map for the image box b in
// physical pixels, at sx, sy physical pixels per logical point.
@(private = "package")
surface_image_layout :: proc(p: ^Surface_Image_Paint, bw, bh, sx, sy: f32) {
	if !p.ok {
		return
	}
	if !(sx > 0) || !(sy > 0) {
		p.ok = false
		return
	}
	s := p.spec
	p.m = image_fill_map(p.item, s.fit, s.slice_left, s.slice_top, s.slice_right, s.slice_bottom,
		s.slice_tile_center, bw / sx, bh / sy)
}

// surface_image_sample returns the image colour at local physical offset
// (local_x, local_y) from the box's top-left, with opacity applied the way
// #311 applies it. Alpha 0 means no image here.
@(private = "package")
surface_image_sample :: proc(p: ^Surface_Image_Paint, local_x, local_y, sx, sy, opacity: f32) -> dagda.Color {
	if p.item.smooth {
		// #343: filtered, at sx, sy device pixels per point.
		c, ok := image_fill_map_smooth(&p.m, p.item, local_x / sx, local_y / sy, sx, sy)
		if !ok {
			return {}
		}
		a := c[3]
		if opacity < 1 {
			a = u8(clamp(math.round(f32(a) * clamp(opacity, 0, 1)), 0, 255))
		}
		return {c[0], c[1], c[2], a}
	}
	off, ok := image_fill_map_offset(p.m, p.item, local_x / sx, local_y / sy)
	if !ok {
		return {}
	}
	px := p.item.pixels
	a := px[off + 3]
	if opacity < 1 {
		a = u8(clamp(math.round(f32(a) * clamp(opacity, 0, 1)), 0, 255))
	}
	return {px[off + 0], px[off + 1], px[off + 2], a}
}

// surface_image_over composites a straight-alpha image pixel over the
// surface colour. Over an opaque colour it is the gradient readback blend
// (surface_blend); over a transparent colour it is the image pixel itself,
// so an image-only surface paints the same pixels as a #311 fill; between,
// it is the straight-alpha over.
@(private = "package")
surface_image_over :: proc(dst, src: dagda.Color) -> dagda.Color {
	sa := src.a
	if sa == 0 {
		return dst
	}
	if sa == 255 || dst.a == 0 {
		return src
	}
	fa := f32(sa) / 255
	inv := 1 - fa
	if dst.a == 255 {
		return {
			u8(clamp(math.floor(f32(src.r) * fa + f32(dst.r) * inv + 0.5), 0, 255)),
			u8(clamp(math.floor(f32(src.g) * fa + f32(dst.g) * inv + 0.5), 0, 255)),
			u8(clamp(math.floor(f32(src.b) * fa + f32(dst.b) * inv + 0.5), 0, 255)),
			255,
		}
	}
	da := f32(dst.a) / 255
	oa := fa + da * inv
	k := da * inv
	return {
		u8(clamp(math.floor((f32(src.r) * fa + f32(dst.r) * k) / oa + 0.5), 0, 255)),
		u8(clamp(math.floor((f32(src.g) * fa + f32(dst.g) * k) / oa + 0.5), 0, 255)),
		u8(clamp(math.floor((f32(src.b) * fa + f32(dst.b) * k) / oa + 0.5), 0, 255)),
		u8(clamp(math.floor(oa * 255 + 0.5), 0, 255)),
	}
}

// surface_image_translucent reports a raster that can hold partial alpha
// because of the image: a translucent image pixel over a colour or
// gradient that is not opaque everywhere. Over an opaque base every
// composited pixel is opaque.
@(private = "package")
surface_image_translucent :: proc(p: Surface_Image_Paint, surf: dagda.Surface, grad: dagda.Gradient, has_grad: bool) -> bool {
	if !p.ok || !p.item.has_alpha_below_255 {
		return false
	}
	if has_grad {
		for s in grad.stops {
			if s.color.a < 255 {
				return true
			}
		}
		return false
	}
	return surf.color.a < 255
}

// surface_image_hash mixes the image into the surface cache key. With no
// image the hash is unchanged.
@(private = "package")
surface_image_hash :: proc(h: u64, p: Surface_Image_Paint) -> u64 {
	if !p.ok {
		return h
	}
	mix :: proc(h: u64, v: u64) -> u64 {
		return (h ~ v) * 1099511628211
	}
	bits :: proc(v: f32) -> u64 {
		f := v == 0 ? f32(0) : v
		return u64(transmute(u32)f)
	}
	s := p.spec
	out := mix(h, 0x1312)
	out = mix(out, s.id)
	out = mix(out, u64(s.fit))
	out = mix(out, bits(s.slice_left))
	out = mix(out, bits(s.slice_top))
	out = mix(out, bits(s.slice_right))
	out = mix(out, bits(s.slice_bottom))
	out = mix(out, s.slice_tile_center ? 1 : 0)
	out = mix(out, u64(p.item.width))
	out = mix(out, u64(p.item.height))
	out = mix(out, bits(image_effective_scale(p.item.scale)))
	if p.item.smooth || p.item.pending {
		// #343; unchanged for nearest images.
		out = mix(out, p.item.smooth ? 0x343 : 0x344)
		if p.item.pending {
			px := p.item.pixels
			out = mix(out, u64(px[0]) | u64(px[1]) << 8 | u64(px[2]) << 16 | u64(px[3]) << 24)
		}
	}
	if p.item.anim != nil {
		out = mix(out, 0x344A)
		out = mix(out, u64(p.item.anim.frame_index))
	}
	if p.item.svg != nil {
		eff_tint := p.spec.tint.a > 0 ? p.spec.tint : p.item.svg.default_tint
		out = mix(out, 0x344B)
		out = mix(out, u64(eff_tint.r) | u64(eff_tint.g) << 8 | u64(eff_tint.b) << 16 | u64(eff_tint.a) << 24)
	}
	return out
}
