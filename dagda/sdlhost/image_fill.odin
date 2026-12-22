package sdlhost

import "core:c"
import "core:math"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Tile and nine-slice image fills (#311), and every fill of a smooth or
// pending image (#343, image_smooth.odin).
//
// The whole filled area is rasterized on the CPU into one RGBA32 texture,
// as gradients do (#264), and blitted 1:1 with NEAREST. There is no quad
// per tile or slice, so there are no seams at fractional scales, and the
// software and GPU renderers produce identical pixels. Translucent fills
// on the window target go through gradient_blend_exact for the same
// reason gradients do.
//
// An image's natural size in logical points is pixels / Image_Source.scale
// (default 1, 2 for an @2x asset). Tile repeats at that natural size,
// anchored to the element's top-left. Nine-slice insets are in image
// pixels and are divided by the same scale, so corners draw at their
// natural size; edges stretch along one axis and the centre stretches in
// both, or tiles at natural size when Graphic.slice_tile_center is set.
// When the element is smaller than the corners, the corners scale down
// proportionally and the centre disappears.

IMAGE_FILL_CACHE_MAX_ENTRIES :: 64
IMAGE_FILL_CACHE_MAX_BYTES :: i64(32 * 1024 * 1024)

// image_natural_size is the image size in logical points.
image_natural_size :: proc(item: Cached_Image) -> (f32, f32) {
	scale := image_effective_scale(item.scale)
	return f32(item.width) / scale, f32(item.height) / scale
}

@(private = "file")
image_fill_mod :: proc(x, y: f32) -> f32 {
	if !(y > 0) { return 0 }
	m := math.mod(x, y)
	return m < 0 ? m + y : m
}

// One nine-slice axis: source insets in pixels, destination insets in points.
Slice_Axis :: struct {
	dest_total, dest_left, dest_right: f32, // points
	src_total, src_left, src_right:    f32, // pixels
	scale:                             f32, // pixels per point
}

slice_axis :: proc(dest_total: f32, src_total_px: int, inset_left, inset_right, scale: f32) -> Slice_Axis {
	s := image_effective_scale(scale)
	total := max(f32(src_total_px), 0)
	clamp_inset :: proc(v, total: f32) -> f32 {
		if !(v > 0) || math.is_nan(v) { return 0 }
		return min(v, total)
	}
	left := clamp_inset(inset_left, total)
	right := clamp_inset(inset_right, total)
	if left + right > total && left + right > 0 {
		f := total / (left + right)
		left *= f
		right *= f
	}
	dest_left := left / s
	dest_right := right / s
	if dest_left + dest_right > dest_total && dest_left + dest_right > 0 {
		// Element smaller than the corners: scale them down proportionally.
		f := max(dest_total, 0) / (dest_left + dest_right)
		dest_left *= f
		dest_right *= f
	}
	return {
		dest_total = max(dest_total, 0), dest_left = dest_left, dest_right = dest_right,
		src_total = total, src_left = left, src_right = right, scale = s,
	}
}

// slice_axis_src maps a destination point on one axis to a source pixel
// coordinate. region is 0 for the leading corner/edge, 1 for the centre
// and 2 for the trailing corner/edge. tile repeats the centre at natural
// size instead of stretching it.
slice_axis_src :: proc(axis: Slice_Axis, x: f32, tile: bool) -> (src_px: f32, region: int) {
	if x < axis.dest_left {
		if axis.dest_left <= 0 { return 0, 0 }
		return x / axis.dest_left * axis.src_left, 0
	}
	if axis.dest_right > 0 && x >= axis.dest_total - axis.dest_right {
		start := axis.dest_total - axis.dest_right
		return axis.src_total - axis.src_right + (x - start) / axis.dest_right * axis.src_right, 2
	}
	centre_dest := axis.dest_total - axis.dest_left - axis.dest_right
	centre_src := axis.src_total - axis.src_left - axis.src_right
	if centre_dest <= 0 || centre_src <= 0 { return axis.src_left, 1 }
	local := x - axis.dest_left
	if tile {
		return axis.src_left + image_fill_mod(local, centre_src / axis.scale) * axis.scale, 1
	}
	return axis.src_left + local / centre_dest * centre_src, 1
}

// tile_src maps a destination point to a source pixel coordinate for Tile.
tile_src :: proc(local_pt, tile_pt, scale: f32) -> f32 {
	return image_fill_mod(local_pt, tile_pt) * image_effective_scale(scale)
}

@(private = "file")
image_fill_sample_index :: proc(src_px: f32, limit: int) -> int {
	if limit <= 0 { return 0 }
	if !(src_px > 0) { return 0 }
	return min(int(math.floor(src_px)), limit - 1)
}

// Image_Fill_Map maps a point inside a filled box, in logical points from
// its top-left, to a source pixel. The #311 Graphic fills and the #312
// image surfaces share it, so there is one Tile and one Nine_Slice.
// Stretch is a nine-slice with zero insets. Fit is a stretch into the
// largest box of the image's aspect ratio, centred.
Image_Fill_Map :: struct {
	fit:            dagda.Image_Fit,
	scale:          f32,
	nat_w, nat_h:   f32,
	axis_x, axis_y: Slice_Axis,
	fit_x, fit_y:   f32, // Fit: top-left of the fitted image, in points
	tile_center:    bool,
	level:          Smooth_Level, // #343: the mip level a smooth image samples
}

image_fill_map :: proc(
	item: Cached_Image, fit: dagda.Image_Fit,
	slice_left, slice_top, slice_right, slice_bottom: f32, tile_center: bool,
	ew_pt, eh_pt: f32,
) -> Image_Fill_Map {
	scale := image_effective_scale(item.scale)
	nat_w, nat_h := image_natural_size(item)
	m := Image_Fill_Map{fit = fit, scale = scale, nat_w = nat_w, nat_h = nat_h, tile_center = tile_center}
	switch fit {
	case .Tile:
	case .Nine_Slice:
		m.axis_x = slice_axis(ew_pt, item.width, slice_left, slice_right, scale)
		m.axis_y = slice_axis(eh_pt, item.height, slice_top, slice_bottom, scale)
	case .Stretch:
		m.axis_x = slice_axis(ew_pt, item.width, 0, 0, scale)
		m.axis_y = slice_axis(eh_pt, item.height, 0, 0, scale)
	case .Fit, .Cover:
		// Fit is the largest box of the image's aspect ratio inside the
		// element; Cover (#343) the smallest that covers it, cropped.
		k: f32 = 0
		if nat_w > 0 && nat_h > 0 {
			k = fit == .Cover ? max(ew_pt / nat_w, eh_pt / nat_h) : min(ew_pt / nat_w, eh_pt / nat_h)
		}
		fw := nat_w * k
		fh := nat_h * k
		m.fit_x = (ew_pt - fw) / 2
		m.fit_y = (eh_pt - fh) / 2
		m.axis_x = slice_axis(fw, item.width, 0, 0, scale)
		m.axis_y = slice_axis(fh, item.height, 0, 0, scale)
	}
	return m
}

// image_fill_map_offset returns the byte offset of the source pixel for
// (x_pt, y_pt). False means the point shows no image (outside a Fit box).
image_fill_map_offset :: proc(m: Image_Fill_Map, item: Cached_Image, x_pt, y_pt: f32) -> (int, bool) {
	src_x, src_y: f32
	switch m.fit {
	case .Tile:
		src_x = tile_src(x_pt, m.nat_w, m.scale)
		src_y = tile_src(y_pt, m.nat_h, m.scale)
	case .Nine_Slice:
		reg_x, reg_y: int
		src_x, reg_x = slice_axis_src(m.axis_x, x_pt, false)
		src_y, reg_y = slice_axis_src(m.axis_y, y_pt, false)
		if m.tile_center && reg_x == 1 && reg_y == 1 {
			src_x, _ = slice_axis_src(m.axis_x, x_pt, true)
			src_y, _ = slice_axis_src(m.axis_y, y_pt, true)
		}
	case .Stretch:
		src_x, _ = slice_axis_src(m.axis_x, x_pt, false)
		src_y, _ = slice_axis_src(m.axis_y, y_pt, false)
	case .Fit:
		fx := x_pt - m.fit_x
		fy := y_pt - m.fit_y
		if !(fx >= 0 && fy >= 0 && fx < m.axis_x.dest_total && fy < m.axis_y.dest_total) {
			return 0, false
		}
		src_x, _ = slice_axis_src(m.axis_x, fx, false)
		src_y, _ = slice_axis_src(m.axis_y, fy, false)
	case .Cover:
		src_x, _ = slice_axis_src(m.axis_x, x_pt - m.fit_x, false)
		src_y, _ = slice_axis_src(m.axis_y, y_pt - m.fit_y, false)
	}
	ix := image_fill_sample_index(src_x, item.width)
	iy := image_fill_sample_index(src_y, item.height)
	return (iy * item.width + ix) * 4, true
}

// rasterize_image_fill fills dst (cw*ch RGBA32, origin at device pixel
// clip_x, clip_y) with the Tile or Nine_Slice fill of bounds. Pixels
// outside the bounds or the rounded corner stay transparent.
rasterize_image_fill :: proc(
	dst: []u8, cw, ch: int, clip_x, clip_y: i32,
	item: Cached_Image, g: Graphic,
	bounds: sdl.FRect, rx, ry, sx_eff, sy_eff, angle, opacity: f32,
) {
	if cw <= 0 || ch <= 0 || len(dst) < cw * ch * 4 { return }
	if item.width <= 0 || item.height <= 0 || len(item.pixels) < item.width * item.height * 4 { return }
	if !(sx_eff > 0) || !(sy_eff > 0) { return }
	fit := dagda.Image_Fit(int(g.image_fit))
	// Stretch, Fit and Cover reach the CPU only for smooth, pending or SVG
	// images (#343, #344); nearest Stretch and Fit keep the texture path.
	if fit != .Tile && fit != .Nine_Slice && !item.smooth && !item.pending && item.svg == nil && fit != .Cover { return }
	sl, st, sr, sb := g.slice_left, g.slice_top, g.slice_right, g.slice_bottom
	if item.pending {
		// A placeholder fills the whole box, whatever the fit.
		fit = .Stretch
		sl, st, sr, sb = 0, 0, 0, 0
	}
	m := image_fill_map(item, fit, sl, st, sr, sb,
		g.slice_tile_center, bounds.w / sx_eff, bounds.h / sy_eff)

	cx := bounds.x + bounds.w * 0.5
	cy := bounds.y + bounds.h * 0.5
	rad := -angle * (math.PI / 180.0)
	cs := math.cos(rad)
	sn := math.sin(rad)

	for row in 0 ..< ch {
		py := f32(clip_y + i32(row)) + 0.5
		row_off := row * cw * 4
		for col in 0 ..< cw {
			px := f32(clip_x + i32(col)) + 0.5
			lx, ly := px, py
			if angle != 0 {
				dx, dy := px - cx, py - cy
				lx = cx + dx * cs - dy * sn
				ly = cy + dx * sn + dy * cs
			}
			local_x := lx - bounds.x
			local_y := ly - bounds.y
			if local_x < 0 || local_y < 0 || local_x >= bounds.w || local_y >= bounds.h { continue }
			if rx > 0 || ry > 0 {
				inset := corner_inset(local_y, bounds.h, rx, ry, bounds.w, g.corner_style)
				if local_x < inset || local_x >= bounds.w - inset { continue }
			}
			off := row_off + col * 4
			a: u8
			if item.smooth {
				c, has_src := image_fill_map_smooth(&m, item, local_x / sx_eff, local_y / sy_eff, sx_eff, sy_eff)
				if !has_src { continue }
				dst[off + 0] = c[0]
				dst[off + 1] = c[1]
				dst[off + 2] = c[2]
				a = c[3]
			} else {
				src_off, has_src := image_fill_map_offset(m, item, local_x / sx_eff, local_y / sy_eff)
				if !has_src { continue }
				dst[off + 0] = item.pixels[src_off + 0]
				dst[off + 1] = item.pixels[src_off + 1]
				dst[off + 2] = item.pixels[src_off + 2]
				a = item.pixels[src_off + 3]
			}
			if opacity < 1 {
				a = u8(clamp(math.round(f32(a) * clamp(opacity, 0, 1)), 0, 255))
			}
			dst[off + 3] = a
		}
	}
}

@(private = "package")
Image_Fill_Cache_Key :: struct {
	id:           dagda.Object_Id,
	image_id:     u64,
	fit:          int,
	w, h:         i32,
	ox, oy:       i32,
	bw_bits:      u32,
	bh_bits:      u32,
	bx_frac_bits: u32,
	by_frac_bits: u32,
	rx_bits:      u32,
	ry_bits:      u32,
	corner_style: dagda.Corner_Style,
	rot_bits:     u32,
	opacity_bits: u32,
	sx_bits:      u32,
	sy_bits:      u32,
	img_w, img_h: i32,
	img_scale_bits: u32,
	slice_bits:   [4]u32,
	tile_center:  bool,
	// #343: smooth sampling, and a pending image's placeholder colour.
	smooth:       bool,
	pending:      bool,
	placeholder:  [4]u8,
	// #344: current animation frame index (0 for static) and SVG tint override.
	anim_frame:   i32,
	tint:         [4]u8,
}

@(private = "package")
Image_Fill_Cache_Entry :: struct {
	texture:  ^sdl.Texture,
	sw_pixels: []u8,
	bytes:    i64,
	last_use: u64,
}

@(private = "package")
Image_Fill_Cache :: struct {
	entries:     map[Image_Fill_Cache_Key]Image_Fill_Cache_Entry,
	total_bytes: i64,
	tick:        u64,
}

@(private = "package")
image_fill_cache_destroy :: proc(cache: ^Image_Fill_Cache) {
	for _, entry in cache.entries {
		if entry.texture != nil { sdl.DestroyTexture(entry.texture) }
		delete(entry.sw_pixels)
	}
	delete(cache.entries)
	cache^ = {}
}

@(private = "file")
image_fill_cache_remove :: proc(cache: ^Image_Fill_Cache, key: Image_Fill_Cache_Key) {
	if entry, ok := cache.entries[key]; ok {
		if entry.texture != nil { sdl.DestroyTexture(entry.texture) }
		delete(entry.sw_pixels)
		cache.total_bytes = max(cache.total_bytes - entry.bytes, 0)
		delete_key(&cache.entries, key)
	}
}

@(private = "package")
image_fill_cache_evict_id :: proc(cache: ^Image_Fill_Cache, id: dagda.Object_Id) {
	for {
		victim: Image_Fill_Cache_Key
		found := false
		for k in cache.entries {
			if k.id == id { victim = k; found = true; break }
		}
		if !found { break }
		image_fill_cache_remove(cache, victim)
	}
}

@(private = "file")
image_fill_cache_prune :: proc(cache: ^Image_Fill_Cache) {
	for len(cache.entries) > IMAGE_FILL_CACHE_MAX_ENTRIES || cache.total_bytes > IMAGE_FILL_CACHE_MAX_BYTES {
		oldest_key: Image_Fill_Cache_Key
		oldest_tick: u64 = max(u64)
		found := false
		for k, v in cache.entries {
			if !found || v.last_use < oldest_tick {
				oldest_key = k
				oldest_tick = v.last_use
				found = true
			}
		}
		if !found { break }
		image_fill_cache_remove(cache, oldest_key)
	}
}

@(private = "package")
image_fill_translucent :: proc(item: Cached_Image, opacity: f32) -> bool {
	// Uses the alpha flags stored when the pixel copy was made; it never
	// rescans the source pixels, so cache hits cost O(1) here.
	if opacity < 1 { return item.has_alpha_above_0 }
	return item.has_alpha_below_255
}

// draw_image_fill rasterizes a Tile, Nine_Slice, Cover, smooth, pending or SVG
// fill on the CPU and blits it as one texture, honouring corner radius,
// rotation and opacity.
draw_image_fill :: proc(h: ^Host, g: Graphic, bounds: sdl.FRect, sx, sy, canvas_scale, angle, opacity: f32) -> bool {
	r := h.renderer
	if r == nil || !(bounds.w > 0 && bounds.h > 0) || opacity <= 0 { return false }
	if entry := cached_image_entry_ptr(h, g.image_id); entry != nil {
		if entry.svg != nil {
			return draw_svg_image(h, entry, g, bounds, sx, sy, canvas_scale, angle, opacity)
		}
		if entry.anim != nil {
			_ = image_anim_mark_visible(h, g.image_id, bounds, sx, sy, angle)
		}
	}
	item, pixels_ok := ensure_image_pixels(h, g.image_id)
	if !pixels_ok || !image_item_ready(item) { return false }
	return draw_image_fill_item(h, item, g, bounds, sx, sy, canvas_scale, angle, opacity)
}

@(private = "package")
draw_image_fill_item :: proc(h: ^Host, item: Cached_Image, g: Graphic, bounds: sdl.FRect, sx, sy, canvas_scale, angle, opacity: f32, tint: dagda.Color = {}) -> bool {
	r := h.renderer
	if r == nil || !(bounds.w > 0 && bounds.h > 0) || opacity <= 0 { return false }
	if len(item.pixels) < item.width * item.height * 4 { return false }

	cs_scale := canvas_scale
	if !(cs_scale > 0) || math.is_nan(cs_scale) || math.is_inf(cs_scale) { cs_scale = 1 }
	sx_eff := cs_scale * (sx > 0 ? sx : 1)
	sy_eff := cs_scale * (sy > 0 ? sy : 1)
	rx: f32 = 0
	ry: f32 = 0
	if g.corner_radius > 0 {
		rx = clamp(g.corner_radius * sx_eff, 0, bounds.w * 0.5)
		ry = clamp(g.corner_radius * sy_eff, 0, bounds.h * 0.5)
	}

	vis_box := bounds
	if angle != 0 {
		aabb := dagda.rotated_aabb({bounds.x, bounds.y, bounds.w, bounds.h}, angle)
		vis_box = {aabb.x, aabb.y, aabb.width, aabb.height}
	}
	draw_clip := intersect_sdl_rect(canvas_clip_rect(vis_box),
		canvas_clip_rect({0, 0, h.viewport.width * sx, h.viewport.height * sy}))
	if sdl.RenderClipEnabled(r) {
		previous: sdl.Rect
		sdl.GetRenderClipRect(r, &previous)
		draw_clip = intersect_sdl_rect(draw_clip, previous)
	}
	if draw_clip.w <= 0 || draw_clip.h <= 0 { return false }
	cw, ch := int(draw_clip.w), int(draw_clip.h)
	if cw > 16384 || ch > 16384 { return false }

	bx_floor := math.floor(bounds.x)
	by_floor := math.floor(bounds.y)
	key := Image_Fill_Cache_Key{
		id = g.id, image_id = g.image_id, fit = int(g.image_fit),
		w = draw_clip.w, h = draw_clip.h,
		ox = draw_clip.x - i32(bx_floor), oy = draw_clip.y - i32(by_floor),
		bw_bits = transmute(u32)bounds.w, bh_bits = transmute(u32)bounds.h,
		bx_frac_bits = transmute(u32)(bounds.x - bx_floor),
		by_frac_bits = transmute(u32)(bounds.y - by_floor),
		rx_bits = transmute(u32)rx, ry_bits = transmute(u32)ry,
		corner_style = g.corner_style,
		rot_bits = transmute(u32)(angle == 0 ? f32(0) : angle),
		opacity_bits = transmute(u32)clamp(opacity, 0, 1),
		sx_bits = transmute(u32)sx_eff, sy_bits = transmute(u32)sy_eff,
		img_w = i32(item.width), img_h = i32(item.height),
		img_scale_bits = transmute(u32)image_effective_scale(item.scale),
		slice_bits = {
			transmute(u32)(g.slice_left == 0 ? f32(0) : g.slice_left),
			transmute(u32)(g.slice_top == 0 ? f32(0) : g.slice_top),
			transmute(u32)(g.slice_right == 0 ? f32(0) : g.slice_right),
			transmute(u32)(g.slice_bottom == 0 ? f32(0) : g.slice_bottom),
		},
		tile_center = g.slice_tile_center,
		smooth = item.smooth,
		pending = item.pending,
		anim_frame = item.anim != nil ? i32(item.anim.frame_index) : 0,
		tint = {tint.r, tint.g, tint.b, tint.a},
	}
	if item.pending {
		key.placeholder = {item.pixels[0], item.pixels[1], item.pixels[2], item.pixels[3]}
	}

	h.image_fill_cache.tick += 1
	dst := sdl.FRect{f32(draw_clip.x), f32(draw_clip.y), f32(draw_clip.w), f32(draw_clip.h)}
	exact_blend := host_is_main_target(h) && image_fill_translucent(item, opacity)
	if entry, cached := &h.image_fill_cache.entries[key]; cached {
		entry.last_use = h.image_fill_cache.tick
		if exact_blend && len(entry.sw_pixels) == cw * ch * 4 {
			if gradient_blend_exact(r, draw_clip, entry.sw_pixels) { return true }
		}
		if entry.texture != nil {
			return sdl.RenderTexture(r, entry.texture, nil, &dst)
		}
	}

	pixels, perr := make([]u8, cw * ch * 4)
	if perr != nil || len(pixels) != cw * ch * 4 { return false }
	keep_pixels := false
	defer if !keep_pixels { delete(pixels) }
	rasterize_image_fill(pixels, cw, ch, draw_clip.x, draw_clip.y, item, g, bounds, rx, ry, sx_eff, sy_eff, angle, opacity)

	entry_bytes := i64(cw) * i64(ch) * 4
	can_cache := entry_bytes <= IMAGE_FILL_CACHE_MAX_BYTES
	cache_pixels :: proc(h: ^Host, key: Image_Fill_Cache_Key, entry: Image_Fill_Cache_Entry, bytes: i64) -> bool {
		image_fill_cache_evict_id(&h.image_fill_cache, key.id)
		if _, merr := map_insert(&h.image_fill_cache.entries, key, entry); merr != nil {
			return false
		}
		h.image_fill_cache.total_bytes += bytes
		image_fill_cache_prune(&h.image_fill_cache)
		return true
	}

	if exact_blend && gradient_blend_exact(r, draw_clip, pixels) {
		if can_cache {
			if cache_pixels(h, key, {sw_pixels = pixels, bytes = entry_bytes, last_use = h.image_fill_cache.tick}, entry_bytes) {
				keep_pixels = true
			}
		}
		return true
	}

	tex := sdl.CreateTexture(r, .RGBA32, .STATIC, draw_clip.w, draw_clip.h)
	if tex == nil { return false }
	_ = sdl.SetTextureBlendMode(tex, sdl.BLENDMODE_BLEND)
	_ = sdl.SetTextureScaleMode(tex, .NEAREST)
	if !sdl.UpdateTexture(tex, nil, raw_data(pixels), draw_clip.w * 4) {
		sdl.DestroyTexture(tex)
		return false
	}
	rendered := sdl.RenderTexture(r, tex, nil, &dst)
	if !can_cache {
		sdl.DestroyTexture(tex)
		return rendered
	}
	if !cache_pixels(h, key, {texture = tex, bytes = entry_bytes, last_use = h.image_fill_cache.tick}, entry_bytes) {
		sdl.DestroyTexture(tex)
	}
	return rendered
}
