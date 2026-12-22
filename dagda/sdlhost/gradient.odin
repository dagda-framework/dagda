package sdlhost

import "core:c"
import "core:math"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Gradient fills and closed-path polygons for canvas graphics (#264).
//
// Opaque gradients are rasterized deterministically in physical pixels into
// cached RGBA32 textures blitted 1:1 with SDL_SCALEMODE_NEAREST and
// SDL_BLENDMODE_BLEND (zero readback on both software and GPU renderers).
//
// Translucent gradients (stops with 0 < a < 255, transitions between a == 0
// and a == 255, or element opacity < 1) on the window render target use a
// clipped backbuffer readback over draw_clip (which can cover the full window
// for a full-window translucent fill) on both software and GPU renderers,
// composite with exact IEEE-754 / 255.0 blending, and blit with
// SDL_BLENDMODE_NONE. Caching retains the rasterized source pixels to avoid
// re-rasterization on redraws (not the backbuffer readback). This guarantees
// bit-identical pixels across SDL3's software renderer, hardware GPU renderers
// (OpenGL, OpenGLES2, Vulkan, Metal, D3D11), and Mesa llvmpipe, exact PNG
// capture (--snap / --final-frame / driver capture), and stable appearance
// across 1x and 2x display scales.

// Element_Path supplies the closed polygon vertices for a .Path canvas element
// in local normalized element coordinates (0..1 of the element's bounds, just
// like Graphic.start/end for .Line), so resizing or zooming scales the path
// with its bounds. Requires at least 3 finite points.
Element_Path :: struct {
	id:     dagda.Object_Id,
	points: []dagda.Point,
}

GRADIENT_CACHE_MAX_ENTRIES :: 64
GRADIENT_CACHE_MAX_BYTES   :: i64(32 * 1024 * 1024) // 32 MiB retained budget (#264)

@(private = "package")
Gradient_Cache_Key :: struct {
	id:           dagda.Object_Id,
	kind:         dagda.Element_Kind,
	w, h:         i32,
	ox, oy:       i32,
	bw_bits:      u32,
	bh_bits:      u32,
	bx_frac_bits: u32,
	by_frac_bits: u32,
	rx_bits:      u32,
	ry_bits:      u32,
	rot_bits:     u32,
	opacity_bits: u32,
	content_hash: u64,
	corner_style: dagda.Corner_Style,
}

@(private = "package")
Gradient_Cache_Entry :: struct {
	texture:         ^sdl.Texture,
	sw_pixels:       []u8, // cached source RGBA32 pixels for translucent window-target fills
	bytes:           i64,  // pixel payload size (w * h * 4)
	has_translucent: bool,
	last_use:        u64,
}

@(private = "package")
Gradient_Cache :: struct {
	entries:     map[Gradient_Cache_Key]Gradient_Cache_Entry,
	total_bytes: i64,
	tick:        u64,
}

@(private = "package")
gradient_cache_destroy :: proc(c: ^Gradient_Cache) {
	for _, entry in c.entries {
		if entry.texture != nil {
			sdl.DestroyTexture(entry.texture)
		}
		delete(entry.sw_pixels)
	}
	delete(c.entries)
	c^ = {}
}

@(private = "file")
gradient_cache_remove :: proc(c: ^Gradient_Cache, key: Gradient_Cache_Key) {
	if entry, ok := c.entries[key]; ok {
		if entry.texture != nil {
			sdl.DestroyTexture(entry.texture)
		}
		delete(entry.sw_pixels)
		c.total_bytes = max(c.total_bytes - entry.bytes, 0)
		delete_key(&c.entries, key)
	}
}

@(private = "file")
gradient_cache_evict_id :: proc(c: ^Gradient_Cache, id: dagda.Object_Id) {
	for {
		victim: Gradient_Cache_Key
		found := false
		for k in c.entries {
			if k.id == id {
				victim = k
				found = true
				break
			}
		}
		if !found {
			break
		}
		gradient_cache_remove(c, victim)
	}
}

@(private = "package")
gradient_cache_prune :: proc(c: ^Gradient_Cache) {
	for len(c.entries) > GRADIENT_CACHE_MAX_ENTRIES || c.total_bytes > GRADIENT_CACHE_MAX_BYTES {
		oldest_key: Gradient_Cache_Key
		oldest_tick: u64 = max(u64)
		found := false
		for k, v in c.entries {
			if !found || v.last_use < oldest_tick {
				oldest_key = k
				oldest_tick = v.last_use
				found = true
			}
		}
		if !found {
			break
		}
		gradient_cache_remove(c, oldest_key)
	}
}

// host_resolve_gradients validates and normalizes App.gradients into
// host-owned storage (clamping stop positions to [0, 1] and stably sorting
// stops by position ascending; first valid entry wins per ID).
// Returns false on allocation failure.
@(private = "package")
host_resolve_gradients :: proc(h: ^Host) -> bool {
	clear(&h.gradients)
	clear(&h.gradient_stops)
	h.frame.gradients = nil

	if len(h.app.gradients) == 0 {
		return true
	}

	outer: for entry in h.app.gradients {
		if !dagda.gradient_valid(entry.gradient) {
			continue
		}
		for seen in h.gradients {
			if seen.id == entry.id {
				continue outer
			}
		}
		el, found := dagda.find(h.frame, entry.id)
		if !found || el.window_overlay {
			continue
		}
		switch el.kind {
		case .Rectangle, .Ellipse, .Path, .Label, .Button:
		case .Frame, .Handle, .Line, .Image, .Custom:
			continue
		}

		start := len(h.gradient_stops)
		for s in entry.gradient.stops {
			clamped := dagda.Gradient_Stop{
				position = clamp(s.position, 0, 1),
				color    = s.color,
			}
			prev_s := len(h.gradient_stops)
			if n, err := append(&h.gradient_stops, clamped); err != nil || n != 1 || len(h.gradient_stops) != prev_s + 1 {
				clear(&h.gradients)
				clear(&h.gradient_stops)
				return false
			}
		}
		count := len(h.gradient_stops) - start
		// Stable insertion sort by stop position ascending.
		slice := h.gradient_stops[start : start + count]
		for i := 1; i < len(slice); i += 1 {
			key := slice[i]
			j := i - 1
			for j >= 0 && slice[j].position > key.position {
				slice[j + 1] = slice[j]
				j -= 1
			}
			slice[j + 1] = key
		}

		// Keep entry.gradient.stops's length until the fixup pass below
		// rebinds every slice into h.gradient_stops after all appends complete.
		resolved := entry
		prev_g := len(h.gradients)
		if n, err := append(&h.gradients, resolved); err != nil || n != 1 || len(h.gradients) != prev_g + 1 {
			clear(&h.gradients)
			clear(&h.gradient_stops)
			return false
		}
	}

	offset := 0
	for &entry in h.gradients {
		count := len(entry.gradient.stops)
		entry.gradient.stops = h.gradient_stops[offset : offset + count]
		offset += count
	}
	h.frame.gradients = h.gradients[:]
	return true
}

@(private = "package")
path_points_for :: proc(h: ^Host, id: dagda.Object_Id) -> ([]dagda.Point, bool) {
	if h != nil && len(h.transitions.tracks) > 0 {
		if tr, ok := h.transitions.tracks[id]; ok && tr.exiting {
			if len(tr.snap_path_points) < 3 {
				return nil, false
			}
			return tr.snap_path_points, true
		}
	}
	for entry in h.app.paths {
		if entry.id != id {
			continue
		}
		if len(entry.points) < 3 {
			return nil, false
		}
		for p in entry.points {
			if math.is_nan(p.x) || math.is_inf(p.x) || math.is_nan(p.y) || math.is_inf(p.y) {
				return nil, false
			}
		}
		return entry.points, true
	}
	return nil, false
}

@(private = "file")
fnv1a_u32 :: proc(h: u64, v: u32) -> u64 {
	res := h ~ u64(v)
	return res * 1099511628211
}

@(private = "file")
fnv1a_f32 :: proc(h: u64, v: f32) -> u64 {
	// Normalize -0.0 to +0.0 so hash is canonical.
	f := v == 0 ? f32(0) : v
	return fnv1a_u32(h, transmute(u32)f)
}

@(private = "file")
gradient_content_hash :: proc(grad: dagda.Gradient, path_pts: []dagda.Point) -> u64 {
	h: u64 = 14695981039346656037
	h = fnv1a_u32(h, u32(grad.kind))
	switch grad.kind {
	case .Linear:
		h = fnv1a_f32(h, grad.angle_degrees)
	case .Radial:
		h = fnv1a_f32(h, grad.center.x)
		h = fnv1a_f32(h, grad.center.y)
		h = fnv1a_f32(h, grad.radius)
	}
	h = fnv1a_u32(h, u32(len(grad.stops)))
	for s in grad.stops {
		h = fnv1a_f32(h, s.position)
		col_u32 := u32(s.color.r) | (u32(s.color.g) << 8) | (u32(s.color.b) << 16) | (u32(s.color.a) << 24)
		h = fnv1a_u32(h, col_u32)
	}
	h = fnv1a_u32(h, u32(len(path_pts)))
	for p in path_pts {
		h = fnv1a_f32(h, p.x)
		h = fnv1a_f32(h, p.y)
	}
	return h
}

@(private = "file")
scale_color_opacity :: proc(col: dagda.Color, opacity: f32) -> dagda.Color {
	if opacity >= 1 {
		return col
	}
	c := col
	c.a = u8(clamp(math.round(f32(col.a) * opacity), 0, 255))
	return c
}

@(private = "file")
eval_gradient_color :: proc(grad: dagda.Gradient, u, v, w, h, opacity: f32) -> dagda.Color {
	t: f32
	switch grad.kind {
	case .Linear:
		t = dagda.gradient_linear_t(u, v, w, h, grad.angle_degrees)
	case .Radial:
		t = dagda.gradient_radial_t(u, v, grad.center, grad.radius)
	}
	return scale_color_opacity(dagda.gradient_sample_stops(grad.stops, t), opacity)
}

@(private = "file")
point_in_polygon :: proc(pts: []sdl.FPoint, px, py: f32) -> bool {
	inside := false
	n := len(pts)
	j := n - 1
	for i in 0 ..< n {
		yi, yj := pts[i].y, pts[j].y
		if (yi > py) != (yj > py) {
			xi, xj := pts[i].x, pts[j].x
			x_int := xi + (py - yi) * (xj - xi) / (yj - yi)
			if px < x_int {
				inside = !inside
			}
		}
		j = i
	}
	return inside
}

@(private = "file")
polygon_scanline_xs :: proc(pts: []sdl.FPoint, y: f32, xs: ^[dynamic]f32) {
	clear(xs)
	n := len(pts)
	j := n - 1
	for i in 0 ..< n {
		yi, yj := pts[i].y, pts[j].y
		if (yi <= y && yj > y) || (yj <= y && yi > y) {
			xi, xj := pts[i].x, pts[j].x
			x_int := xi + (y - yi) * (xj - xi) / (yj - yi)
			append(xs, x_int)
		}
		j = i
	}
	// Insertion sort intersections ascending.
	for i := 1; i < len(xs); i += 1 {
		key := xs[i]
		k := i - 1
		for k >= 0 && xs[k] > key {
			xs[k + 1] = xs[k]
			k -= 1
		}
		xs[k + 1] = key
	}
}

@(private = "file")
gradient_has_translucent :: proc(grad: dagda.Gradient, opacity: f32) -> bool {
	if opacity < 1 {
		return true
	}
	has_opaque := false
	has_zero := false
	for s in grad.stops {
		if s.color.a > 0 && s.color.a < 255 {
			return true
		}
		if s.color.a == 255 {
			has_opaque = true
		} else {
			has_zero = true
		}
	}
	// Stops transitioning between 0 and 255 produce translucent pixels in between.
	return has_opaque && has_zero
}

// gradient_blend_exact composites a translucent RGBA32 gradient buffer over
// the window backbuffer region draw_clip (which may cover the full window for
// a full-window translucent fill) via clipped readback on both software and
// GPU renderers, using exact IEEE-754 / 255.0 blending and blitting with
// SDL_BLENDMODE_NONE. Opaque gradients stay on the cached texture path without
// readback. This eliminates driver-specific 8-bit GL_SRC_ALPHA rounding
// differences across SDL software, hardware OpenGL, and Mesa llvmpipe (#264).
@(private = "package")
gradient_blend_exact :: proc(r: ^sdl.Renderer, draw_clip: sdl.Rect, src_rgba: []u8, upload: ^sdl.Texture = nil) -> bool {
	cw, ch := int(draw_clip.w), int(draw_clip.h)
	if cw <= 0 || ch <= 0 || len(src_rgba) < cw * ch * 4 {
		return false
	}
	area := draw_clip
	surf := sdl.RenderReadPixels(r, &area)
	if surf == nil {
		return false
	}
	defer sdl.DestroySurface(surf)

	rgba_surf := surf
	converted := false
	if surf.format != .RGBA32 {
		rgba_surf = sdl.ConvertSurface(surf, .RGBA32)
		if rgba_surf == nil {
			return false
		}
		converted = true
	}
	defer if converted { sdl.DestroySurface(rgba_surf) }

	if rgba_surf.pixels == nil || int(rgba_surf.w) < cw || int(rgba_surf.h) < ch {
		return false
	}

	out, oerr := make([]u8, cw * ch * 4)
	if oerr != nil || len(out) != cw * ch * 4 {
		return false
	}
	defer delete(out)

	pitch := int(rgba_surf.pitch)
	dst_bytes := ([^]u8)(rgba_surf.pixels)
	for row in 0 ..< ch {
		src_row := row * cw * 4
		dst_row := row * pitch
		for col in 0 ..< cw {
			src_off := src_row + col * 4
			dst_off := dst_row + col * 4
			sa := src_rgba[src_off + 3]
			if sa == 0 {
				out[src_off + 0] = dst_bytes[dst_off + 0]
				out[src_off + 1] = dst_bytes[dst_off + 1]
				out[src_off + 2] = dst_bytes[dst_off + 2]
				out[src_off + 3] = dst_bytes[dst_off + 3]
			} else if sa == 255 {
				out[src_off + 0] = src_rgba[src_off + 0]
				out[src_off + 1] = src_rgba[src_off + 1]
				out[src_off + 2] = src_rgba[src_off + 2]
				out[src_off + 3] = 255
			} else {
				fa := f32(sa) / 255.0
				inv := 1.0 - fa
				out[src_off + 0] = u8(clamp(math.floor(f32(src_rgba[src_off + 0]) * fa + f32(dst_bytes[dst_off + 0]) * inv + 0.5), 0, 255))
				out[src_off + 1] = u8(clamp(math.floor(f32(src_rgba[src_off + 1]) * fa + f32(dst_bytes[dst_off + 1]) * inv + 0.5), 0, 255))
				out[src_off + 2] = u8(clamp(math.floor(f32(src_rgba[src_off + 2]) * fa + f32(dst_bytes[dst_off + 2]) * inv + 0.5), 0, 255))
				out[src_off + 3] = u8(clamp(math.floor(f32(sa) + f32(dst_bytes[dst_off + 3]) * inv + 0.5), 0, 255))
			}
		}
	}

	tex := upload
	if tex == nil {
		tex = sdl.CreateTexture(r, .RGBA32, .STATIC, draw_clip.w, draw_clip.h)
		if tex == nil { return false }
		_ = sdl.SetTextureBlendMode(tex, sdl.BLENDMODE_NONE)
		_ = sdl.SetTextureScaleMode(tex, .NEAREST)
	}
	defer if upload == nil { sdl.DestroyTexture(tex) }
	if !sdl.UpdateTexture(tex, nil, raw_data(out), draw_clip.w * 4) { return false }
	dst := sdl.FRect{f32(draw_clip.x), f32(draw_clip.y), f32(draw_clip.w), f32(draw_clip.h)}
	return sdl.RenderTexture(r, tex, nil, &dst)
}

// draw_gradient_fill paints a linear or radial gradient inside the element's
// shape (rectangle, rounded rectangle, ellipse, closed path, or full-element
// background), honoring rotation and opacity, via a cached physical-pixel
// RGBA32 texture so software and GPU renderers produce identical output.
@(private = "package")
draw_gradient_fill :: proc(
	h: ^Host,
	el: dagda.Resolved_Element,
	bounds: sdl.FRect,
	grad: dagda.Gradient,
	corner_radius: f32,
	path_pts: []dagda.Point,
	sx, sy: f32,
	angle: f32,
	opacity: f32,
	clip: sdl.Rect,
	corner_style: dagda.Corner_Style = .Circular,
) -> bool {
	r := h.renderer
	if r == nil || !(bounds.w > 0 && bounds.h > 0) || opacity <= 0 {
		return false
	}
	if el.kind == .Path && len(path_pts) < 3 {
		return false
	}

	b := bounds
	if el.kind == .Ellipse && corner_radius > 0 && sx > 0 && sy > 0 {
		factor := min(1, 2 * corner_radius / min(b.w / sx, b.h / sy))
		b.w *= factor
		b.h *= factor
		b.x += (bounds.w - b.w) / 2
		b.y += (bounds.h - b.h) / 2
	}

	rx: f32 = 0
	ry: f32 = 0
	if el.kind == .Ellipse {
		rx, ry = b.w * 0.5, b.h * 0.5
	} else if el.kind != .Path && corner_radius > 0 {
		rx = clamp(corner_radius * sx, 0, b.w * 0.5)
		ry = clamp(corner_radius * sy, 0, b.h * 0.5)
	}

	vis_box := b
	if angle != 0 {
		aabb := dagda.rotated_aabb({b.x, b.y, b.w, b.h}, angle)
		vis_box = {aabb.x, aabb.y, aabb.width, aabb.height}
	}
	draw_clip := intersect_sdl_rect(clip, canvas_clip_rect(vis_box))
	if draw_clip.w <= 0 || draw_clip.h <= 0 {
		return false
	}

	cw, ch := int(draw_clip.w), int(draw_clip.h)
	// Guard against absurd texture sizes on extreme zoom.
	if cw > 16384 || ch > 16384 {
		return false
	}

	cstyle := el.kind == .Ellipse ? dagda.Corner_Style.Circular : corner_style
	bx_floor := math.floor(b.x)
	by_floor := math.floor(b.y)
	key := Gradient_Cache_Key{
		id           = el.info.id,
		kind         = el.kind,
		w            = draw_clip.w,
		h            = draw_clip.h,
		ox           = draw_clip.x - i32(bx_floor),
		oy           = draw_clip.y - i32(by_floor),
		bw_bits      = transmute(u32)b.w,
		bh_bits      = transmute(u32)b.h,
		bx_frac_bits = transmute(u32)(b.x - bx_floor),
		by_frac_bits = transmute(u32)(b.y - by_floor),
		rx_bits      = transmute(u32)rx,
		ry_bits      = transmute(u32)ry,
		rot_bits     = transmute(u32)(angle == 0 ? f32(0) : angle),
		opacity_bits = transmute(u32)clamp(opacity, 0, 1),
		content_hash = gradient_content_hash(grad, path_pts),
		corner_style = cstyle,
	}

	h.gradient_cache.tick += 1
	dst := sdl.FRect{f32(draw_clip.x), f32(draw_clip.y), f32(draw_clip.w), f32(draw_clip.h)}
	exact_blend := host_is_main_target(h) && gradient_has_translucent(grad, opacity)
	if entry, cached := &h.gradient_cache.entries[key]; cached {
		entry.last_use = h.gradient_cache.tick
		if exact_blend && len(entry.sw_pixels) == cw * ch * 4 {
			if gradient_blend_exact(r, draw_clip, entry.sw_pixels) {
				return true
			}
		}
		if entry.texture != nil {
			return sdl.RenderTexture(r, entry.texture, nil, &dst)
		}
	}

	pixels, perr := make([]u8, cw * ch * 4)
	if perr != nil || len(pixels) != cw * ch * 4 {
		return false
	}
	keep_pixels := false
	defer if !keep_pixels { delete(pixels) }

	// Element pixel extents in local unrotated space (endpoint-inclusive so
	// top/bottom rows hit t=0 / t=1 exactly at any height and display scale).
	first_x := math.ceil(b.x - 0.5)
	last_x := math.ceil(b.x + b.w - 0.5) - 1
	first_y := math.ceil(b.y - 0.5)
	last_y := math.ceil(b.y + b.h - 0.5) - 1
	span_x := last_x - first_x
	span_y := last_y - first_y

	poly_stack: [64]sdl.FPoint
	poly_heap: []sdl.FPoint
	defer delete(poly_heap)
	poly: []sdl.FPoint
	if el.kind == .Path {
		if len(path_pts) <= len(poly_stack) {
			poly = poly_stack[:len(path_pts)]
		} else {
			buf, err := make([]sdl.FPoint, len(path_pts))
			if err != nil || len(buf) != len(path_pts) {
				return false
			}
			poly_heap = buf
			poly = poly_heap
		}
		for p, i in path_pts {
			poly[i] = {b.x + p.x * b.w, b.y + p.y * b.h}
		}
	}

	if angle == 0 {
		// Axis-aligned fast paths.
		if el.kind == .Path {
			xs := make([dynamic]f32, 0, min(len(poly), 16))
			defer delete(xs)
			for row in 0 ..< ch {
				iy := int(draw_clip.y) + row
				py := f32(iy) + 0.5
				v := span_y > 0 ? clamp((f32(iy) - first_y) / span_y, 0, 1) : f32(0.5)
				polygon_scanline_xs(poly, py, &xs)
				row_off := row * cw * 4
				for pair := 0; pair + 1 < len(xs); pair += 2 {
					x0 := max(int(math.ceil(xs[pair] - 0.5)), int(draw_clip.x))
					x1 := min(int(math.ceil(xs[pair + 1] - 0.5)), int(draw_clip.x) + cw)
					for ix in x0 ..< x1 {
						u := span_x > 0 ? clamp((f32(ix) - first_x) / span_x, 0, 1) : f32(0.5)
						col := eval_gradient_color(grad, u, v, b.w, b.h, opacity)
						off := row_off + (ix - int(draw_clip.x)) * 4
						pixels[off + 0] = col.r
						pixels[off + 1] = col.g
						pixels[off + 2] = col.b
						pixels[off + 3] = col.a
					}
				}
			}
		} else {
			// Rectangle, rounded rectangle, ellipse, or full-element background.
			// Check for pure vertical linear gradient (dx == 0) to evaluate once per row.
			is_pure_vertical := false
			if grad.kind == .Linear {
				rad := f64(grad.angle_degrees) * (math.PI / 180.0)
				if math.abs(math.cos(rad)) < 1e-12 {
					is_pure_vertical = true
				}
			}
			for row in 0 ..< ch {
				iy := int(draw_clip.y) + row
				local_y := f32(iy) + 0.5 - b.y
				if local_y < 0 || local_y > b.h {
					continue
				}
				inset := corner_inset(local_y, b.h, rx, ry, b.w, cstyle)
				x0 := max(int(math.ceil(b.x + inset - 0.5)), int(draw_clip.x))
				x1 := min(int(math.ceil(b.x + b.w - inset - 0.5)), int(draw_clip.x) + cw)
				if x1 <= x0 {
					continue
				}
				v := span_y > 0 ? clamp((f32(iy) - first_y) / span_y, 0, 1) : f32(0.5)
				row_off := row * cw * 4
				if is_pure_vertical {
					col := eval_gradient_color(grad, 0.5, v, b.w, b.h, opacity)
					for ix in x0 ..< x1 {
						off := row_off + (ix - int(draw_clip.x)) * 4
						pixels[off + 0] = col.r
						pixels[off + 1] = col.g
						pixels[off + 2] = col.b
						pixels[off + 3] = col.a
					}
				} else {
					for ix in x0 ..< x1 {
						u := span_x > 0 ? clamp((f32(ix) - first_x) / span_x, 0, 1) : f32(0.5)
						col := eval_gradient_color(grad, u, v, b.w, b.h, opacity)
						off := row_off + (ix - int(draw_clip.x)) * 4
						pixels[off + 0] = col.r
						pixels[off + 1] = col.g
						pixels[off + 2] = col.b
						pixels[off + 3] = col.a
					}
				}
			}
		}
	} else {
		// Rotated shape: un-rotate each pixel center back into element-local space.
		rad := -angle * (math.PI / 180.0)
		cs := math.cos(rad)
		sn := math.sin(rad)
		cx := b.x + b.w * 0.5
		cy := b.y + b.h * 0.5
		for row in 0 ..< ch {
			py := f32(int(draw_clip.y) + row) + 0.5
			dy := py - cy
			row_off := row * cw * 4
			for col_i in 0 ..< cw {
				px := f32(int(draw_clip.x) + col_i) + 0.5
				dx := px - cx
				lx := cx + dx * cs - dy * sn
				ly := cy + dx * sn + dy * cs
				inside := false
				if el.kind == .Path {
					inside = point_in_polygon(poly, lx, ly)
				} else {
					local_y := ly - b.y
					if local_y >= 0 && local_y <= b.h {
						inset := corner_inset(local_y, b.h, rx, ry, b.w, cstyle)
						inside = lx >= b.x + inset && lx <= b.x + b.w - inset
					}
				}
				if !inside {
					continue
				}
				u := span_x > 0 ? clamp(((lx - 0.5) - first_x) / span_x, 0, 1) : f32(0.5)
				v := span_y > 0 ? clamp(((ly - 0.5) - first_y) / span_y, 0, 1) : f32(0.5)
				col := eval_gradient_color(grad, u, v, b.w, b.h, opacity)
				off := row_off + col_i * 4
				pixels[off + 0] = col.r
				pixels[off + 1] = col.g
				pixels[off + 2] = col.b
				pixels[off + 3] = col.a
			}
		}
	}

	entry_bytes := i64(cw) * i64(ch) * 4
	can_cache := entry_bytes <= GRADIENT_CACHE_MAX_BYTES

	if exact_blend && gradient_blend_exact(r, draw_clip, pixels) {
		if can_cache {
			gradient_cache_evict_id(&h.gradient_cache, el.info.id)
			if _, merr := map_insert(&h.gradient_cache.entries, key, Gradient_Cache_Entry{
				sw_pixels       = pixels,
				bytes           = entry_bytes,
				has_translucent = true,
				last_use        = h.gradient_cache.tick,
			}); merr == nil {
				h.gradient_cache.total_bytes += entry_bytes
				keep_pixels = true
				gradient_cache_prune(&h.gradient_cache)
			}
		}
		return true
	}

	tex := sdl.CreateTexture(r, .RGBA32, .STATIC, draw_clip.w, draw_clip.h)
	if tex == nil {
		return false
	}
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
	gradient_cache_evict_id(&h.gradient_cache, el.info.id)
	if _, merr := map_insert(&h.gradient_cache.entries, key, Gradient_Cache_Entry{
		texture  = tex,
		bytes    = entry_bytes,
		last_use = h.gradient_cache.tick,
	}); merr != nil {
		sdl.DestroyTexture(tex)
	} else {
		h.gradient_cache.total_bytes += entry_bytes
		gradient_cache_prune(&h.gradient_cache)
	}
	return rendered
}

// draw_path_solid paints a solid-filled .Path polygon (when no gradient is
// bound) using scanline even-odd rasterization, honoring rotation.
@(private = "package")
draw_path_solid :: proc(r: ^sdl.Renderer, b: sdl.FRect, fill: dagda.Color, path_pts: []dagda.Point, angle: f32, clip: sdl.Rect) {
	if fill.a == 0 || len(path_pts) < 3 {
		return
	}
	poly_stack: [64]sdl.FPoint
	poly_heap: []sdl.FPoint
	defer delete(poly_heap)
	poly: []sdl.FPoint
	if len(path_pts) <= len(poly_stack) {
		poly = poly_stack[:len(path_pts)]
	} else {
		buf, err := make([]sdl.FPoint, len(path_pts))
		if err != nil || len(buf) != len(path_pts) {
			return
		}
		poly_heap = buf
		poly = poly_heap
	}
	center := sdl.FPoint{b.x + b.w * 0.5, b.y + b.h * 0.5}
	cs, sn: f32 = 1, 0
	if angle != 0 {
		rad := angle * (math.PI / 180.0)
		cs = math.cos(rad)
		sn = math.sin(rad)
	}
	for p, i in path_pts {
		pt := sdl.FPoint{b.x + p.x * b.w, b.y + p.y * b.h}
		if angle != 0 {
			dx, dy := pt.x - center.x, pt.y - center.y
			pt = {center.x + dx * cs - dy * sn, center.y + dx * sn + dy * cs}
		}
		poly[i] = pt
	}
	xs := make([dynamic]f32, 0, min(len(poly), 16))
	defer delete(xs)
	for iy in clip.y ..< clip.y + clip.h {
		y := f32(iy)
		polygon_scanline_xs(poly, y + 0.5, &xs)
		for pair := 0; pair + 1 < len(xs); pair += 2 {
			paint_span(r, y, xs[pair], xs[pair + 1], fill)
		}
	}
}

// draw_path_stroke draws the closed outline of a .Path polygon (solid or dashed).
@(private = "package")
draw_path_stroke :: proc(r: ^sdl.Renderer, b: sdl.FRect, g: Graphic, path_pts: []dagda.Point, sx, sy, angle: f32) {
	if g.stroke.a == 0 || !(g.stroke_width > 0) || len(path_pts) < 3 {
		return
	}
	poly_stack: [64]sdl.FPoint
	poly_heap: []sdl.FPoint
	defer delete(poly_heap)
	poly: []sdl.FPoint
	if len(path_pts) <= len(poly_stack) {
		poly = poly_stack[:len(path_pts)]
	} else {
		buf, err := make([]sdl.FPoint, len(path_pts))
		if err != nil || len(buf) != len(path_pts) {
			return
		}
		poly_heap = buf
		poly = poly_heap
	}
	center := sdl.FPoint{b.x + b.w * 0.5, b.y + b.h * 0.5}
	cs, sn: f32 = 1, 0
	if angle != 0 {
		rad := angle * (math.PI / 180.0)
		cs = math.cos(rad)
		sn = math.sin(rad)
	}
	for p, i in path_pts {
		pt := sdl.FPoint{b.x + p.x * b.w, b.y + p.y * b.h}
		if angle != 0 {
			dx, dy := pt.x - center.x, pt.y - center.y
			pt = {center.x + dx * cs - dy * sn, center.y + dx * sn + dy * cs}
		}
		poly[i] = pt
	}
	n := len(poly)
	for i in 0 ..< n {
		a := poly[i]
		z := poly[(i + 1) % n]
		draw_line_segment_pub(r, a, z, g, sx, sy, true, true)
	}
}
