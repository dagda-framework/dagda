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
}

@(private = "package")
Surface_Cache_Entry :: struct {
	texture:         ^sdl.Texture,
	sw_pixels:       []u8,
	bytes:           i64,
	has_translucent: bool,
	last_use:        u64,
}

@(private = "package")
Surface_Cache :: struct {
	entries:     map[Surface_Cache_Key]Surface_Cache_Entry,
	total_bytes: i64,
	tick:        u64,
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

@(private = "file")
surface_scale_alpha :: proc(col: dagda.Color, opacity: f32) -> dagda.Color {
	if opacity >= 1 {
		return col
	}
	c := col
	c.a = u8(clamp(math.round(f32(col.a) * opacity), 0, 255))
	return c
}

// surface_blend composites src over dst with the gradient readback formula.
@(private = "file")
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

@(private = "file")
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

@(private = "file")
surface_inside_round :: proc(lx, ly: f32, b: sdl.FRect, rx, ry: f32) -> bool {
	local_y := ly - b.y
	if local_y < 0 || local_y > b.h {
		return false
	}
	inset := corner_inset(local_y, b.h, rx, ry)
	return lx >= b.x + inset && lx <= b.x + b.w - inset
}

// surface_band_normal reports whether (lx, ly), already inside the outer
// shape, lies in the bevel band, and the outward normal in local space.
// A sharp rectangle uses the nearest side, so the whole top edge and the
// whole left edge stay one colour. A rounded corner, and a full ellipse
// (its corner centres meet at the ellipse centre), uses the outward normal
// of that curve.
@(private = "file")
surface_band_normal :: proc(lx, ly: f32, b: sdl.FRect, rx, ry, bev_x, bev_y: f32) -> (band: bool, nx, ny: f32) {
	iw := b.w - 2 * bev_x
	ih := b.h - 2 * bev_y
	if iw > 0 && ih > 0 {
		inner := sdl.FRect{b.x + bev_x, b.y + bev_y, iw, ih}
		irx := max(f32(0), rx - bev_x)
		iry := max(f32(0), ry - bev_y)
		if surface_inside_round(lx, ly, inner, irx, iry) {
			return false, 0, 0
		}
	}
	if rx > 0 && ry > 0 {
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
				return true, dx / (rx * rx), dy / (ry * ry)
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
	return true, nx, ny
}

@(private = "file")
surface_rotate_normal :: proc(nx, ny, angle: f32) -> (f32, f32) {
	if angle == 0 {
		return nx, ny
	}
	rad := angle * (math.PI / 180)
	cs := math.cos(rad)
	sn := math.sin(rad)
	return nx * cs - ny * sn, nx * sn + ny * cs
}

@(private = "file")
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
@(private = "file")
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

@(private = "file")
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
	draw_clip := intersect_sdl_rect(clip, canvas_clip_rect(vis_box))
	if draw_clip.w <= 0 || draw_clip.h <= 0 {
		return true
	}
	if has_grad && !has_bev && !img.ok {
		return draw_gradient_fill(h, el, bounds, grad, corner_radius, path_pts, sx, sy, angle, opacity, clip)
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
	}

	h.surface_cache.tick += 1
	dst := sdl.FRect{f32(draw_clip.x), f32(draw_clip.y), f32(draw_clip.w), f32(draw_clip.h)}
	exact_blend := sdl.GetRenderTarget(r) == nil && (surface_has_translucent(surf.color, grad, has_grad, bev, has_bev, opacity) ||
		surface_image_translucent(img, surf, grad, has_grad))
	if entry, cached := &h.surface_cache.entries[key]; cached {
		entry.last_use = h.surface_cache.tick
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
		sx = sx, sy = sy, angle = angle, opacity = opacity,
	}
	surface_raster_pixels(&ras, pixels, draw_clip)

	entry_bytes := i64(cw) * i64(ch) * 4
	can_cache := entry_bytes <= SURFACE_CACHE_MAX_BYTES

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
}

// surface_raster_pixels writes the straight-alpha RGBA of ras for the
// output pixels of area into pixels (area.w * area.h * 4 bytes, zeroed by
// the caller): colour or gradient, then the image, then the bevel. Pixels
// outside the shape are left alone. draw_surface_fill paints these pixels;
// surface_text_contrast (#313) measures them.
@(private = "package")
surface_raster_pixels :: proc(ras: ^Surface_Raster, pixels: []u8, area: sdl.Rect) {
	b := ras.b
	rx, ry := ras.rx, ras.ry
	poly := ras.poly
	surf := ras.surf
	grad, has_grad := ras.grad, ras.has_grad
	bev := ras.bev
	sx, sy := ras.sx, ras.sy
	angle, opacity := ras.angle, ras.opacity
	draw_clip := area
	cw, ch := int(area.w), int(area.h)

	first_x := math.ceil(b.x - 0.5)
	last_x := math.ceil(b.x + b.w - 0.5) - 1
	first_y := math.ceil(b.y - 0.5)
	last_y := math.ceil(b.y + b.h - 0.5) - 1
	span_x := last_x - first_x
	span_y := last_y - first_y

	bev_x := bev.width * sx
	bev_y := bev.width * sy
	bev_path := bev.width * (sx + sy) * 0.5
	light := surface_scale_alpha(bev.light, opacity)
	dark := surface_scale_alpha(bev.dark, opacity)

	surface_image_layout(&ras.img, b.w, b.h, sx, sy)

	unrot_cs, unrot_sn: f32 = 1, 0
	cx := b.x + b.w * 0.5
	cy := b.y + b.h * 0.5
	if angle != 0 {
		rad := -angle * (math.PI / 180)
		unrot_cs = math.cos(rad)
		unrot_sn = math.sin(rad)
	}

	for row in 0 ..< ch {
		py := f32(int(draw_clip.y) + row) + 0.5
		row_off := row * cw * 4
		for col_i in 0 ..< cw {
			px := f32(int(draw_clip.x) + col_i) + 0.5
			lx, ly := px, py
			if angle != 0 {
				dx := px - cx
				dy := py - cy
				lx = cx + dx * unrot_cs - dy * unrot_sn
				ly = cy + dx * unrot_sn + dy * unrot_cs
			}
			inside := false
			band := false
			nx, ny: f32
			if ras.kind == .Path {
				inside = surface_point_in_polygon(poly, lx, ly)
				if inside {
					band, nx, ny = surface_path_band(poly, lx, ly, bev_path)
				}
			} else {
				inside = surface_inside_round(lx, ly, b, rx, ry)
				if inside {
					band, nx, ny = surface_band_normal(lx, ly, b, rx, ry, bev_x, bev_y)
				}
			}
			if !inside {
				continue
			}
			u := span_x > 0 ? clamp((lx - 0.5 - first_x) / span_x, 0, 1) : f32(0.5)
			v := span_y > 0 ? clamp((ly - 0.5 - first_y) / span_y, 0, 1) : f32(0.5)
			col := surface_fill_color(surf.color, grad, has_grad, u, v, b.w, b.h, opacity)
			if ras.img.ok {
				col = surface_image_over(col, surface_image_sample(&ras.img, lx - b.x, ly - b.y, sx, sy, opacity))
			}
			if band {
				snx, sny := surface_rotate_normal(nx, ny, angle)
				edge := dagda.bevel_is_light(snx, sny, bev.kind) ? light : dark
				col = surface_blend(col, edge)
			}
			surface_store(pixels, row_off + col_i * 4, col)
		}
	}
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
) -> bool {
	r := h.renderer
	if r == nil {
		return false
	}
	clip := canvas_clip_rect(rect_draw)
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
	if !draw_surface_fill(h, el, rect_draw, surf, radius, nil, s * scale_x, s * scale_y, angle, opacity, clip) {
		return false
	}
	if border.a == 0 {
		return true
	}
	if styled {
		g := Graphic{stroke = {border.r, border.g, border.b, border.a}, stroke_width = 1, corner_radius = radius}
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
		sdl.RenderRect(r, &face)
	}
	return true
}

// host_refresh_surface_reports rebuilds the borrowed report table from the
// button styles and canvas graphics, using the pointer state button_draw
// paints with. Both frames share the host array. A refresh that appends
// nothing leaves the array nil when it has never grown.
@(private = "package")
host_refresh_surface_reports :: proc(h: ^Host) {
	clear(&h.surface_reports)
	for el in h.frame.elements {
		if el.kind != .Button || el.window_overlay {
			continue
		}
		style, has := dagda.button_style_of(h.frame, el.info.id)
		if !has || !dagda.button_style_uses_surface(style) {
			continue
		}
		inter := button_interaction(h, el)
		state := dagda.button_surface_state(inter)
		active, has_active := dagda.button_surface_for(style, state)
		off, has_off := dagda.button_pressed_offset(style, inter.pressed)
		po: Maybe(dagda.Point) = nil
		if has_off {
			po = off
		}
		_, _ = append(&h.surface_reports, dagda.Surface_Report{
			id             = el.info.id,
			state          = state,
			pressed_offset = po,
			has_surface    = has_active,
			surface        = active,
		})
	}
	for g in h.app.graphics {
		surf, ok := g.surface.?
		if !ok {
			continue
		}
		seen := false
		for rep in h.surface_reports {
			if rep.id == g.id {
				seen = true
				break
			}
		}
		if seen {
			continue
		}
		el, found := dagda.find(h.frame, g.id)
		if !found || el.window_overlay {
			continue
		}
		switch el.kind {
		case .Rectangle, .Ellipse, .Path:
			_, _ = append(&h.surface_reports, dagda.Surface_Report{
				id          = g.id,
				state       = .Normal,
				has_surface = true,
				surface     = surf,
			})
		case .Label, .Button, .Frame, .Handle, .Line, .Image:
		}
	}
	chrome_surface_reports(h) // #313
	h.frame.surface_reports = h.surface_reports[:]
	h.driver_frame.surface_reports = h.surface_reports[:]
	host_refresh_button_shadows(h)
}
