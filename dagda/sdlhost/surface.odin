package sdlhost

import "core:math"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Surface fills (#312). A gradient or a bevel is rasterized in physical
// pixels into a cached RGBA32 texture, the same way a gradient fill is, so
// a software renderer and a GPU renderer match at 1x and 2x. A flat colour
// does not come through here: the caller keeps the existing fill path.
// Opaque pixels blit with SDL_BLENDMODE_BLEND. A pixel with a partial alpha
// is composited with the same IEEE-754 / 255 readback as a translucent gradient.

SURFACE_CACHE_MAX_ENTRIES :: 64
SURFACE_CACHE_MAX_BYTES   :: i64(32 * 1024 * 1024)

@(private = "package")
Surface_Cache_Key :: struct {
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
	sx_bits:      u32,
	sy_bits:      u32,
	content_hash: u64,
	corner_style: dagda.Corner_Style,
}

@(private = "package")
Surface_Cache_Entry :: struct {
	texture:         ^sdl.Texture,
	sw_pixels:       []u8,
	bytes:           i64,
	has_translucent: bool,
	last_use:        u64,
	// An opaque surface with anti-aliased edges: texture holds it with the
	// edge pixels cleared, sw_pixels all of it, and only edge_rects
	// (relative to the draw clip) are read back (surface_edge.odin).
	edge_rects:      [4]sdl.Rect,
	edge_count:      int,
}

@(private = "package")
Surface_Cache :: struct {
	entries:     map[Surface_Cache_Key]Surface_Cache_Entry,
	total_bytes: i64,
	tick:        u64,
	// The surface report index (surface_reports.odin), rebuilt with the
	// frame. Empty when the app uses no button or graphic surface.
	report_buttons:  [dynamic]Surface_Report_Button,
	report_graphics: [dynamic]Surface_Report_Graphic,
	report_lookup:   map[dagda.Object_Id]Surface_Report_Lookup,
	// The upload texture and scratch for edge composites (surface_edge.odin).
	edge_texture:    ^sdl.Texture,
	edge_renderer:   ^sdl.Renderer,
	edge_tw:         int,
	edge_th:         int,
	edge_scratch:    [dynamic]u8,
}

@(private = "package")
surface_cache_destroy :: proc(c: ^Surface_Cache) {
	if c == nil {
		return
	}
	for _, entry in c.entries {
		if entry.texture != nil {
			sdl.DestroyTexture(entry.texture)
		}
		delete(entry.sw_pixels)
	}
	delete(c.entries)
	delete(c.report_buttons)
	delete(c.report_graphics)
	delete(c.report_lookup)
	if c.edge_texture != nil {
		sdl.DestroyTexture(c.edge_texture)
	}
	delete(c.edge_scratch)
	c^ = {}
}

@(private = "file")
surface_cache_remove :: proc(c: ^Surface_Cache, key: Surface_Cache_Key) {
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
surface_cache_evict_id :: proc(c: ^Surface_Cache, id: dagda.Object_Id) {
	for {
		victim: Surface_Cache_Key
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
		surface_cache_remove(c, victim)
	}
}

@(private = "file")
surface_cache_prune :: proc(c: ^Surface_Cache) {
	for len(c.entries) > SURFACE_CACHE_MAX_ENTRIES || c.total_bytes > SURFACE_CACHE_MAX_BYTES {
		oldest_key: Surface_Cache_Key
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
		surface_cache_remove(c, oldest_key)
	}
}

@(private = "file")
fnv1a_u32_s :: proc(h: u64, v: u32) -> u64 {
	return (h ~ u64(v)) * 1099511628211
}

@(private = "file")
fnv1a_f32_s :: proc(h: u64, v: f32) -> u64 {
	f := v == 0 ? f32(0) : v
	return fnv1a_u32_s(h, transmute(u32)f)
}

@(private = "file")
fnv1a_color :: proc(h: u64, c: dagda.Color) -> u64 {
	col := u32(c.r) | (u32(c.g) << 8) | (u32(c.b) << 16) | (u32(c.a) << 24)
	return fnv1a_u32_s(h, col)
}

@(private = "file")
surface_content_hash :: proc(base: dagda.Color, grad: dagda.Gradient, has_grad: bool, bev: dagda.Bevel, has_bev: bool, path_pts: []dagda.Point) -> u64 {
	h: u64 = 14695981039346656037
	h = fnv1a_color(h, base)
	h = fnv1a_u32_s(h, has_grad ? 1 : 0)
	if has_grad {
		h = fnv1a_u32_s(h, u32(grad.kind))
		switch grad.kind {
		case .Linear:
			h = fnv1a_f32_s(h, grad.angle_degrees)
		case .Radial:
			h = fnv1a_f32_s(h, grad.center.x)
			h = fnv1a_f32_s(h, grad.center.y)
			h = fnv1a_f32_s(h, grad.radius)
		}
		h = fnv1a_u32_s(h, u32(len(grad.stops)))
		for s in grad.stops {
			h = fnv1a_f32_s(h, s.position)
			h = fnv1a_color(h, s.color)
		}
	}
	h = fnv1a_u32_s(h, has_bev ? 1 : 0)
	if has_bev {
		h = fnv1a_u32_s(h, u32(bev.kind))
		h = fnv1a_f32_s(h, bev.width)
		h = fnv1a_color(h, bev.light)
		h = fnv1a_color(h, bev.dark)
	}
	h = fnv1a_u32_s(h, u32(len(path_pts)))
	for p in path_pts {
		h = fnv1a_f32_s(h, p.x)
		h = fnv1a_f32_s(h, p.y)
	}
	return h
}

@(private = "file")
surface_partial_alpha :: proc(c: dagda.Color) -> bool {
	return c.a > 0 && c.a < 255
}

@(private = "file")
surface_has_translucent :: proc(base: dagda.Color, grad: dagda.Gradient, has_grad: bool, bev: dagda.Bevel, has_bev: bool, opacity: f32) -> bool {
	if opacity < 1 || surface_partial_alpha(base) {
		return true
	}
	if has_bev && (surface_partial_alpha(bev.light) || surface_partial_alpha(bev.dark)) {
		return true
	}
	if !has_grad {
		return false
	}
	has_opaque := false
	has_zero := false
	for s in grad.stops {
		if surface_partial_alpha(s.color) {
			return true
		}
		if s.color.a == 255 {
			has_opaque = true
		} else {
			has_zero = true
		}
	}
	return has_opaque && has_zero
}

@(private = "package")
surface_scale_alpha :: proc(col: dagda.Color, opacity: f32) -> dagda.Color {
	if opacity >= 1 {
		return col
	}
	c := col
	c.a = u8(clamp(math.round(f32(col.a) * opacity), 0, 255))
	return c
}

// surface_blend composites src over dst with the gradient readback formula.
@(private = "package")
surface_blend :: proc(dst, src: dagda.Color) -> dagda.Color {
	sa := src.a
	if sa == 0 {
		return dst
	}
	if sa == 255 {
		return {src.r, src.g, src.b, 255}
	}
	fa := f32(sa) / 255
	inv := 1 - fa
	return {
		u8(clamp(math.floor(f32(src.r) * fa + f32(dst.r) * inv + 0.5), 0, 255)),
		u8(clamp(math.floor(f32(src.g) * fa + f32(dst.g) * inv + 0.5), 0, 255)),
		u8(clamp(math.floor(f32(src.b) * fa + f32(dst.b) * inv + 0.5), 0, 255)),
		u8(clamp(math.floor(f32(sa) + f32(dst.a) * inv + 0.5), 0, 255)),
	}
}

@(private = "package")
surface_fill_color :: proc(base: dagda.Color, grad: dagda.Gradient, has_grad: bool, u, v, w, h, opacity: f32) -> dagda.Color {
	col := base
	if has_grad {
		t: f32
		switch grad.kind {
		case .Linear:
			t = dagda.gradient_linear_t(u, v, w, h, grad.angle_degrees)
		case .Radial:
			t = dagda.gradient_radial_t(u, v, grad.center, grad.radius)
		}
		col = dagda.gradient_sample_stops(grad.stops, t)
	}
	return surface_scale_alpha(col, opacity)
}

@(private = "package")
surface_inside_round :: proc(lx, ly: f32, b: sdl.FRect, rx, ry: f32, corner_style: dagda.Corner_Style = .Circular) -> bool {
	local_y := ly - b.y
	if local_y < 0 || local_y > b.h {
		return false
	}
	inset := corner_inset(local_y, b.h, rx, ry, b.w, corner_style)
	return lx >= b.x + inset && lx <= b.x + b.w - inset
}

// surface_band_normal reports whether (lx, ly), already inside the outer
// shape, lies in the bevel band, and the outward normal in local space.
// A sharp rectangle uses the nearest side, so the whole top edge and the
// whole left edge stay one colour. A rounded corner, and a full ellipse
// (its corner centres meet at the ellipse centre), uses the outward normal
// of that curve.
@(private = "package")
surface_band_normal :: proc(lx, ly: f32, b: sdl.FRect, rx, ry, bev_x, bev_y: f32, corner_style: dagda.Corner_Style = .Circular) -> (band: bool, nx, ny: f32) {
	iw := b.w - 2 * bev_x
	ih := b.h - 2 * bev_y
	if iw > 0 && ih > 0 {
		inner := sdl.FRect{b.x + bev_x, b.y + bev_y, iw, ih}
		irx := max(f32(0), rx - bev_x)
		iry := max(f32(0), ry - bev_y)
		if surface_inside_round(lx, ly, inner, irx, iry, corner_style) {
			return false, 0, 0
		}
	}
	nx, ny = surface_outer_normal(lx, ly, b, rx, ry, corner_style)
	return true, nx, ny
}

// surface_outer_normal is the outward normal surface_band_normal uses. It
// holds at any point near the shape, inside it or just outside, so an edge
// pixel whose centre is outside still gets its side's bevel colour.
@(private = "package")
surface_outer_normal :: proc(lx, ly: f32, b: sdl.FRect, rx, ry: f32, corner_style: dagda.Corner_Style = .Circular) -> (nx, ny: f32) {
	if rx > 0 && ry > 0 {
		if corner_style == .Continuous {
			sx := dagda.corner_style_reach(rx, b.w, .Continuous)
			sy := dagda.corner_style_reach(ry, b.h, .Continuous)
			in_left := lx < b.x + sx
			in_right := lx > b.x + b.w - sx
			in_top := ly < b.y + sy
			in_bottom := ly > b.y + b.h - sy
			if (in_left || in_right) && (in_top || in_bottom) {
				ccx := in_left ? b.x + sx : b.x + b.w - sx
				ccy := in_top ? b.y + sy : b.y + b.h - sy
				dx := lx - ccx
				dy := ly - ccy
				if dx != 0 || dy != 0 {
					sx2 := sx * sx
					sy2 := sy * sy
					return (dx * dx * dx) / (sx2 * sx2), (dy * dy * dy) / (sy2 * sy2)
				}
			}
		} else {
			in_left := lx < b.x + rx
			in_right := lx > b.x + b.w - rx
			in_top := ly < b.y + ry
			in_bottom := ly > b.y + b.h - ry
			if (in_left || in_right) && (in_top || in_bottom) {
				ccx := in_left ? b.x + rx : b.x + b.w - rx
				ccy := in_top ? b.y + ry : b.y + b.h - ry
				dx := lx - ccx
				dy := ly - ccy
				if dx != 0 || dy != 0 {
					return dx / (rx * rx), dy / (ry * ry)
				}
			}
		}
	}
	dL := lx - b.x
	dR := b.x + b.w - lx
	dT := ly - b.y
	dB := b.y + b.h - ly
	m := dL
	if dR < m { m = dR }
	if dT < m { m = dT }
	if dB < m { m = dB }
	if dL == m { nx -= 1 }
	if dR == m { nx += 1 }
	if dT == m { ny -= 1 }
	if dB == m { ny += 1 }
	return nx, ny
}

@(private = "package")
surface_rotate_normal :: proc(nx, ny, angle: f32) -> (f32, f32) {
	if angle == 0 {
		return nx, ny
	}
	rad := angle * (math.PI / 180)
	cs := math.cos(rad)
	sn := math.sin(rad)
	return nx * cs - ny * sn, nx * sn + ny * cs
}

@(private = "package")
surface_point_in_polygon :: proc(pts: []sdl.FPoint, px, py: f32) -> bool {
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

// surface_path_band returns the band flag and the outward normal of the
// nearest edge. bw is the bevel width in the same pixels as poly.
@(private = "package")
surface_path_band :: proc(poly: []sdl.FPoint, lx, ly, bw: f32) -> (band: bool, nx, ny: f32) {
	best := max(f32)
	bnx, bny: f32
	found := false
	n := len(poly)
	for i in 0 ..< n {
		a := poly[i]
		b := poly[(i + 1) % n]
		dx := b.x - a.x
		dy := b.y - a.y
		len2 := dx * dx + dy * dy
		if !(len2 > 0) {
			continue
		}
		t := clamp(((lx - a.x) * dx + (ly - a.y) * dy) / len2, 0, 1)
		qx := a.x + dx * t
		qy := a.y + dy * t
		ex := lx - qx
		ey := ly - qy
		dist := f32(math.sqrt(f64(ex * ex + ey * ey)))
		if found && dist >= best {
			continue
		}
		inv := 1 / f32(math.sqrt(f64(len2)))
		pnx := dy * inv
		pny := -dx * inv
		step := dist + 1
		if surface_point_in_polygon(poly, lx + pnx * step, ly + pny * step) {
			pnx = -pnx
			pny = -pny
		}
		best = dist
		bnx, bny = pnx, pny
		found = true
	}
	if !found || best > bw {
		return false, 0, 0
	}
	return true, bnx, bny
}

@(private = "package")
surface_store :: proc(pixels: []u8, off: int, c: dagda.Color) {
	pixels[off + 0] = c.r
	pixels[off + 1] = c.g
	pixels[off + 2] = c.b
	pixels[off + 3] = c.a
}

// draw_surface_fill paints surf inside the element shape: colour or
// gradient, then the image (surface_image.odin), then the bevel. True means the
// fill is done, including a clip that covers nothing. False asks the caller
// to paint the flat colour instead. A gradient with no bevel delegates to
// draw_gradient_fill. stops_buf must stay live for that call; this proc
// owns it.
@(private = "package")
draw_surface_fill :: proc(
	h: ^Host,
	el: dagda.Resolved_Element,
	bounds: sdl.FRect,
	surf: dagda.Surface,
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

	stops_buf: [dagda.SURFACE_MAX_STOPS]dagda.Gradient_Stop
	grad: dagda.Gradient
	has_grad := false
	if g, ok := surf.gradient.?; ok {
		grad, has_grad = dagda.gradient_normalize(g, stops_buf[:])
	}
	bev, has_bev := dagda.surface_bevel(surf)
	img := surface_image_lookup(h, surf)
	if !has_grad && !has_bev && !img.ok {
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
	// A sharp, unrotated rectangle keeps the pixel-centre rule, as a flat
	// rectangle fill does. Every other shape gets edge coverage, so it
	// paints every pixel its shape touches (#312 edges).
	hard := surface_raster_hard(el.kind, rx, ry, angle)
	draw_clip := intersect_sdl_rect(clip, hard ? canvas_clip_rect(vis_box) : canvas_outer_rect(vis_box))
	if draw_clip.w <= 0 || draw_clip.h <= 0 {
		return true
	}
	cstyle := el.kind == .Ellipse ? dagda.Corner_Style.Circular : corner_style
	if hard && has_grad && !has_bev && !img.ok {
		return draw_gradient_fill(h, el, bounds, grad, corner_radius, path_pts, sx, sy, angle, opacity, clip, cstyle)
	}
	if img.ok {
		surface_image_prepare(h, &img, b, sx, sy, angle)
	}

	cw, ch := int(draw_clip.w), int(draw_clip.h)
	if cw > 16384 || ch > 16384 || cw <= 0 || ch <= 0 {
		return false
	}

	bx_floor := math.floor(b.x)
	by_floor := math.floor(b.y)
	key := Surface_Cache_Key{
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
		sx_bits      = transmute(u32)sx,
		sy_bits      = transmute(u32)sy,
		content_hash = surface_image_hash(surface_content_hash(surf.color, grad, has_grad, bev, has_bev, path_pts), img),
		corner_style = cstyle,
	}

	h.surface_cache.tick += 1
	dst := sdl.FRect{f32(draw_clip.x), f32(draw_clip.y), f32(draw_clip.w), f32(draw_clip.h)}
	// Partial alpha, from the content or from edge coverage, is composited
	// with the exact readback blend; the cache entry keeps the pixels then.
	// Coverage depends only on fields already in the key.
	on_window := host_is_main_target(h)
	exact_blend := on_window && (surface_has_translucent(surf.color, grad, has_grad, bev, has_bev, opacity) ||
		surface_image_translucent(img, surf, grad, has_grad))
	if entry, cached := &h.surface_cache.entries[key]; cached && entry.edge_count > 0 {
		// Off the window the split entry is painted afresh below.
		entry.last_use = h.surface_cache.tick
		if on_window && entry.texture != nil && len(entry.sw_pixels) == cw * ch * 4 {
			return surface_draw_split(&h.surface_cache, r, entry.texture, draw_clip, entry.sw_pixels, entry.edge_rects[:entry.edge_count])
		}
	} else if cached {
		entry.last_use = h.surface_cache.tick
		if on_window && len(entry.sw_pixels) == cw * ch * 4 {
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

	ras := Surface_Raster{
		kind = el.kind, b = b, rx = rx, ry = ry, poly = poly, surf = surf,
		grad = grad, has_grad = has_grad, bev = bev, has_bev = has_bev, img = img,
		sx = sx, sy = sy, angle = angle, opacity = opacity, corner_style = cstyle,
	}
	edges := surface_raster_pixels(&ras, pixels, draw_clip)

	entry_bytes := i64(cw) * i64(ch) * 4
	can_cache := entry_bytes <= SURFACE_CACHE_MAX_BYTES

	// Opaque content whose only partial pixels are edge coverage: blit the
	// rest as a texture and read back only the edge rectangles.
	if edges && on_window && !exact_blend {
		rects, n := surface_edge_rects(pixels, cw, ch)
		tex := surface_interior_texture(r, pixels, draw_clip)
		if tex != nil {
			drawn := surface_draw_split(&h.surface_cache, r, tex, draw_clip, pixels, rects[:n])
			if !can_cache {
				sdl.DestroyTexture(tex)
				return drawn
			}
			surface_cache_evict_id(&h.surface_cache, el.info.id)
			if _, merr := map_insert(&h.surface_cache.entries, key, Surface_Cache_Entry{
				texture    = tex,
				sw_pixels  = pixels,
				bytes      = 2 * entry_bytes,
				last_use   = h.surface_cache.tick,
				edge_rects = rects,
				edge_count = n,
			}); merr != nil {
				sdl.DestroyTexture(tex)
			} else {
				h.surface_cache.total_bytes += 2 * entry_bytes
				keep_pixels = true
				surface_cache_prune(&h.surface_cache)
			}
			return drawn
		}
		exact_blend = true
	} else if edges && on_window {
		exact_blend = true
	}

	if exact_blend && gradient_blend_exact(r, draw_clip, pixels) {
		if can_cache {
			surface_cache_evict_id(&h.surface_cache, el.info.id)
			if _, merr := map_insert(&h.surface_cache.entries, key, Surface_Cache_Entry{
				sw_pixels       = pixels,
				bytes           = entry_bytes,
				has_translucent = true,
				last_use        = h.surface_cache.tick,
			}); merr == nil {
				h.surface_cache.total_bytes += entry_bytes
				keep_pixels = true
				surface_cache_prune(&h.surface_cache)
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
	surface_cache_evict_id(&h.surface_cache, el.info.id)
	if _, merr := map_insert(&h.surface_cache.entries, key, Surface_Cache_Entry{
		texture  = tex,
		bytes    = entry_bytes,
		last_use = h.surface_cache.tick,
	}); merr != nil {
		sdl.DestroyTexture(tex)
	} else {
		h.surface_cache.total_bytes += entry_bytes
		surface_cache_prune(&h.surface_cache)
	}
	return rendered
}

// Surface_Raster is one surface to rasterize in physical pixels: the shape
// box b and its corner radii (or the polygon of a path), the normalized
// gradient, the bevel and the image, at sx, sy pixels per logical point.
// grad's stops are borrowed from the caller's buffer.
@(private = "package")
Surface_Raster :: struct {
	kind:           dagda.Element_Kind,
	b:              sdl.FRect,
	rx, ry:         f32,
	poly:           []sdl.FPoint,
	surf:           dagda.Surface,
	grad:           dagda.Gradient,
	has_grad:       bool,
	bev:            dagda.Bevel,
	has_bev:        bool,
	img:            Surface_Image_Paint,
	sx, sy:         f32,
	angle, opacity: f32,
	corner_style:   dagda.Corner_Style,
}

// button_interaction matches the press, hover and inert rules button_draw
// uses for colours. A disabled button or a disabled dropdown or colour
// picker trigger is inert, and then neither pressed nor hovered.
@(private = "package")
button_interaction :: proc(h: ^Host, el: dagda.Resolved_Element) -> dagda.Button_Surface_Input {
	disabled := el.disabled
	toggle_state, is_toggle := dagda.toggle_state_of(h.frame, el.info.id)
	dropdown, is_dropdown := dagda.dropdown_of(h.frame, el.info.id)
	picker, is_picker := dagda.color_picker_of(h.frame, el.info.id)
	if is_picker && !is_dropdown {
		is_dropdown = true
		dropdown = {id = picker.id, kind = .List, disabled = picker.disabled, expanded = picker.expanded}
	}
	inert := disabled || (is_dropdown && dropdown.disabled)
	pressed := !inert && ((h.has_pressed && h.pressed_id == el.info.id) ||
		(h.focus.has_space_pending && h.focus.space_pending_id == el.info.id))
	hovered := !inert && h.has_hovered && h.hovered_id == el.info.id
	toggled := !inert && is_toggle && (toggle_state == .On || toggle_state == .Mixed)
	return {disabled = inert, pressed = pressed, hovered = hovered, toggled = toggled}
}

// button_paint_surface paints a gradient or bevelled button face, then the
// border the colour path would have drawn. False means the caller paints the
// flat colour.
@(private = "package")
button_paint_surface :: proc(
	h: ^Host,
	el: dagda.Resolved_Element,
	rect_draw: sdl.FRect,
	surf: dagda.Surface,
	radius, scale_x, scale_y, opacity: f32,
	border: sdl.Color,
	styled: bool,
	corner_style: dagda.Corner_Style = .Circular,
) -> bool {
	r := h.renderer
	if r == nil {
		return false
	}
	clip := canvas_outer_rect(rect_draw) // edge coverage, as the #300 contour
	previous: sdl.Rect
	had_clip := sdl.RenderClipEnabled(r)
	if had_clip {
		sdl.GetRenderClipRect(r, &previous)
		clip = intersect_sdl_rect(clip, previous)
	}
	if clip.w <= 0 || clip.h <= 0 {
		return true
	}
	s := frame_canvas_scale(h.frame, el.zoomed)
	angle := dagda.rotation_of(h.frame, el.info.id)
	if !draw_surface_fill(h, el, rect_draw, surf, radius, nil, s * scale_x, s * scale_y, angle, opacity, clip, corner_style) {
		return false
	}
	if border.a == 0 {
		return true
	}
	if styled {
		g := Graphic{stroke = {border.r, border.g, border.b, border.a}, stroke_width = 1, corner_radius = radius, corner_style = corner_style}
		sdl.SetRenderClipRect(r, &clip)
		old_blend: sdl.BlendMode
		sdl.GetRenderDrawBlendMode(r, &old_blend)
		sdl.SetRenderDrawBlendMode(r, sdl.BLENDMODE_BLEND)
		draw_contour(r, rect_draw, g, false, s * scale_x, s * scale_y, clip)
		sdl.SetRenderDrawBlendMode(r, old_blend)
		text_box_pop_clip(r, previous, had_clip)
	} else {
		face := rect_draw
		sdl.SetRenderDrawColor(r, border.r, border.g, border.b, border.a)
		stroke_rect_snapped(r, face)
	}
	return true
}
