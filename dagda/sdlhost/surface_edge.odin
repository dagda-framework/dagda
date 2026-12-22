package sdlhost

import "core:math"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Surface edges (#312 review). surface_raster_pixels paints a gradient,
// bevel or image surface on the CPU. Every pixel of the shape's edge gets
// the fraction of its area inside the shape (its coverage); the pixel's
// alpha is scaled by it, and draw_surface_fill composites any partial
// pixel with the exact readback blend, so the software and GPU renderers
// stay bit-identical at every scale. Interior pixels are found with one
// cheap test and painted as before.
//
// Coverage is computed three ways, each the cheapest exact-enough method
// for its shape:
//
//   - An unrotated rounded rectangle or ellipse uses the #300 contour
//     sampling of the flat fill (draw_contour): horizontally exact,
//     CONTOUR_SUBROWS lines per row. A gradient or image surface then has
//     the same edge as the same shape in a flat colour. With a bevel the
//     inner contour is sampled too, so the band's inner boundary is
//     smoothed the same way (the stroke/fill split of #300).
//   - A path, rotated or not, uses the same sampling against the polygon
//     in output pixels (even-odd, as draw_path_solid fills).
//   - A rotated rectangle, rounded rectangle or ellipse supersamples the
//     shape test on a SURFACE_EDGE_GRID square grid, only on pixels whose
//     corners and centre do not all agree (the shapes are convex), and the
//     bevel's inset contour the same way.
//
// An unrotated sharp rectangle keeps the pixel-centre rule, as a flat
// rectangle fill (SDL_RenderFillRect) does, so tiled chrome strips meet
// without seams and integer bounds paint no partial pixel.
//
// An edge pixel whose centre lies outside the shape takes the colour at
// its centre, with the image sampled at the nearest point of the box, and
// the bevel colour of the nearest side. On a path the bevel band (a
// distance from the nearest edge) keeps a pixel-centre inner boundary.

SURFACE_EDGE_SUBROWS :: CONTOUR_SUBROWS
SURFACE_EDGE_GRID :: 8

// surface_raster_hard reports a shape painted with the pixel-centre rule:
// an unrotated rectangle without rounded corners.
@(private = "package")
surface_raster_hard :: proc(kind: dagda.Element_Kind, rx, ry, angle: f32) -> bool {
	return kind != .Path && kind != .Ellipse && angle == 0 && !(rx > 0 && ry > 0)
}

@(private = "file")
Surface_Shade :: struct {
	first_x, first_y, span_x, span_y: f32,
	bev_x, bev_y, bev_path:           f32,
	light, dark:                      dagda.Color,
	cx, cy:                           f32,
	// Rotation from output pixels back into the unrotated shape.
	cs, sn:                           f32,
}

@(private = "file")
surface_shade_setup :: proc(ras: ^Surface_Raster) -> Surface_Shade {
	b := ras.b
	sh: Surface_Shade
	sh.first_x = math.ceil(b.x - 0.5)
	sh.first_y = math.ceil(b.y - 0.5)
	sh.span_x = math.ceil(b.x + b.w - 0.5) - 1 - sh.first_x
	sh.span_y = math.ceil(b.y + b.h - 0.5) - 1 - sh.first_y
	sh.bev_x = ras.bev.width * ras.sx
	sh.bev_y = ras.bev.width * ras.sy
	sh.bev_path = ras.bev.width * (ras.sx + ras.sy) * 0.5
	sh.light = surface_scale_alpha(ras.bev.light, ras.opacity)
	sh.dark = surface_scale_alpha(ras.bev.dark, ras.opacity)
	sh.cx = b.x + b.w * 0.5
	sh.cy = b.y + b.h * 0.5
	sh.cs, sh.sn = 1, 0
	if ras.angle != 0 {
		rad := -ras.angle * (math.PI / 180)
		sh.cs = math.cos(rad)
		sh.sn = math.sin(rad)
	}
	return sh
}

// surface_local maps an output point into the unrotated shape.
@(private = "file")
surface_local :: proc(sh: ^Surface_Shade, px, py: f32) -> (f32, f32) {
	dx := px - sh.cx
	dy := py - sh.cy
	return sh.cx + dx * sh.cs - dy * sh.sn, sh.cy + dx * sh.sn + dy * sh.cs
}

// surface_base is the colour or gradient, then the image, at local point
// (lx, ly). The image is sampled at the nearest point of the box, which is
// (lx, ly) itself for a point inside the shape.
@(private = "file")
surface_base :: proc(ras: ^Surface_Raster, sh: ^Surface_Shade, lx, ly: f32) -> dagda.Color {
	b := ras.b
	u := sh.span_x > 0 ? clamp((lx - 0.5 - sh.first_x) / sh.span_x, 0, 1) : f32(0.5)
	v := sh.span_y > 0 ? clamp((ly - 0.5 - sh.first_y) / sh.span_y, 0, 1) : f32(0.5)
	col := surface_fill_color(ras.surf.color, ras.grad, ras.has_grad, u, v, b.w, b.h, ras.opacity)
	if ras.img.ok {
		ix := clamp(lx - b.x, 0, b.w)
		iy := clamp(ly - b.y, 0, b.h)
		col = surface_image_over(col, surface_image_sample(&ras.img, ix, iy, ras.sx, ras.sy, ras.opacity))
	}
	return col
}

// surface_bevel_over blends the bevel colour for local normal (nx, ny).
@(private = "file")
surface_bevel_over :: proc(ras: ^Surface_Raster, sh: ^Surface_Shade, col: dagda.Color, nx, ny: f32) -> dagda.Color {
	snx, sny := surface_rotate_normal(nx, ny, ras.angle)
	edge := dagda.bevel_is_light(snx, sny, ras.bev.kind) ? sh.light : sh.dark
	return surface_blend(col, edge)
}

// surface_cover scales col's alpha by coverage cov.
@(private = "package")
surface_cover :: proc(col: dagda.Color, cov: f32) -> dagda.Color {
	if cov >= 1 {
		return col
	}
	c := col
	c.a = u8(clamp(math.round(f32(col.a) * max(cov, 0)), 0, 255))
	return c
}

// surface_raster_pixels writes the straight-alpha RGBA of ras for the
// output pixels of area into pixels (area.w * area.h * 4 bytes, zeroed by
// the caller): colour or gradient, then the image, then the bevel, with
// edge coverage in the alpha. Pixels outside the shape are left alone.
// edges is true when edge coverage left some pixel partly transparent.
// draw_surface_fill paints these pixels; surface_text_contrast (#313)
// measures them.
@(private = "package")
surface_raster_pixels :: proc(ras: ^Surface_Raster, pixels: []u8, area: sdl.Rect) -> (edges: bool) {
	if area.w <= 0 || area.h <= 0 || len(pixels) < int(area.w) * int(area.h) * 4 {
		return false
	}
	surface_image_layout(&ras.img, ras.b.w, ras.b.h, ras.sx, ras.sy)
	sh := surface_shade_setup(ras)
	switch {
	case surface_raster_hard(ras.kind, ras.rx, ras.ry, ras.angle):
		surface_raster_centres(ras, &sh, pixels, area)
		return false
	case ras.kind == .Path:
		return surface_raster_polygon(ras, &sh, pixels, area)
	case ras.angle == 0:
		return surface_raster_rows(ras, &sh, pixels, area)
	}
	return surface_raster_grid(ras, &sh, pixels, area)
}

// surface_raster_centres paints an unrotated sharp rectangle by pixel
// centre, exactly as before edge coverage.
@(private = "file")
surface_raster_centres :: proc(ras: ^Surface_Raster, sh: ^Surface_Shade, pixels: []u8, area: sdl.Rect) {
	b := ras.b
	cw, ch := int(area.w), int(area.h)
	for row in 0 ..< ch {
		ly := f32(int(area.y) + row) + 0.5
		row_off := row * cw * 4
		for col_i in 0 ..< cw {
			lx := f32(int(area.x) + col_i) + 0.5
			if !surface_inside_round(lx, ly, b, ras.rx, ras.ry, ras.corner_style) {
				continue
			}
			col := surface_base(ras, sh, lx, ly)
			if ras.has_bev {
				if band, nx, ny := surface_band_normal(lx, ly, b, ras.rx, ras.ry, sh.bev_x, sh.bev_y, ras.corner_style); band {
					col = surface_bevel_over(ras, sh, col, nx, ny)
				}
			}
			surface_store(pixels, row_off + col_i * 4, col)
		}
	}
}

// Surface_Edge_Row is one output row of a rounded contour: its extent on
// each sample line (one line when every line agrees), and the bounds of
// those extents, so most pixels resolve without summing the lines.
@(private = "file")
Surface_Edge_Row :: struct {
	l, r:                   [SURFACE_EDGE_SUBROWS]f32,
	ok:                     [SURFACE_EDGE_SUBROWS]bool,
	n:                      int,
	any, all:               bool,
	lmin, lmax, rmin, rmax: f32,
}

@(private = "file")
surface_edge_row :: proc(row: ^Surface_Edge_Row, y: f32, box: sdl.FRect, rx, ry: f32, corner_style: dagda.Corner_Style = .Circular) {
	row.any, row.all = false, true
	row.lmin, row.rmin = max(f32), max(f32)
	row.lmax, row.rmax = -max(f32), -max(f32)
	reach_y := dagda.corner_style_reach(ry, box.h, corner_style)
	uniform := y - box.y >= reach_y && y + 1 - box.y <= box.h - reach_y
	row.n = uniform ? 1 : SURFACE_EDGE_SUBROWS
	for k in 0 ..< row.n {
		line := uniform ? y + 0.5 : y + (f32(k) + 0.5) / SURFACE_EDGE_SUBROWS
		l, r, ok := contour_extent(line - box.y, box.x, box.w, box.h, rx, ry, corner_style)
		row.l[k], row.r[k], row.ok[k] = l, r, ok
		if ok {
			row.any = true
			row.lmin, row.lmax = min(row.lmin, l), max(row.lmax, l)
			row.rmin, row.rmax = min(row.rmin, r), max(row.rmax, r)
		} else {
			row.all = false
		}
	}
}

// surface_edge_row_cover is the fraction of pixel column [px, px+1) inside
// the row's contour.
@(private = "file")
surface_edge_row_cover :: proc(row: ^Surface_Edge_Row, px: f32) -> f32 {
	if !row.any || px + 1 <= row.lmin || px >= row.rmax {
		return 0
	}
	if row.all && px >= row.lmax && px + 1 <= row.rmin {
		return 1
	}
	sum: f32
	for k in 0 ..< row.n {
		if row.ok[k] {
			sum += max(0, min(row.r[k], px + 1) - max(row.l[k], px))
		}
	}
	return min(sum / f32(row.n), 1)
}

// surface_raster_rows paints an unrotated rounded rectangle or ellipse
// with #300 contour coverage, the bevel band as the area between the
// outer contour and the contour inset by the bevel.
@(private = "file")
surface_raster_rows :: proc(ras: ^Surface_Raster, sh: ^Surface_Shade, pixels: []u8, area: sdl.Rect) -> (edges: bool) {
	b := ras.b
	rx, ry := ras.rx, ras.ry
	ib := sdl.FRect{b.x + sh.bev_x, b.y + sh.bev_y, b.w - 2 * sh.bev_x, b.h - 2 * sh.bev_y}
	irx := max(f32(0), rx - sh.bev_x)
	iry := max(f32(0), ry - sh.bev_y)
	has_inner := ras.has_bev && ib.w > 0 && ib.h > 0
	cw, ch := int(area.w), int(area.h)
	outer, inner: Surface_Edge_Row
	for row in 0 ..< ch {
		iy := int(area.y) + row
		y := f32(iy)
		surface_edge_row(&outer, y, b, rx, ry, ras.corner_style)
		if !outer.any {
			continue
		}
		inner.any = false
		if has_inner {
			surface_edge_row(&inner, y, ib, irx, iry, ras.corner_style)
		}
		x0 := max(int(math.floor(outer.lmin)), int(area.x))
		x1 := min(int(math.ceil(outer.rmax)), int(area.x) + cw)
		row_off := row * cw * 4
		for x in x0 ..< x1 {
			px := f32(x)
			co := surface_edge_row_cover(&outer, px)
			if co <= 0 {
				continue
			}
			lx, ly := px + 0.5, y + 0.5
			base := surface_base(ras, sh, lx, ly)
			col := base
			if !ras.has_bev {
				col = surface_cover(base, co)
			} else {
				ci := surface_edge_row_cover(&inner, px)
				if !(co >= 1 && ci >= 1) {
					nx, ny := surface_outer_normal(lx, ly, b, rx, ry, ras.corner_style)
					band := surface_bevel_over(ras, sh, base, nx, ny)
					if co >= 1 && ci <= 0 {
						col = band
					} else {
						ok: bool
						col, ok = contour_edge_color(co, ci, base, band)
						if !ok {
							continue
						}
					}
				}
			}
			if col.a == 0 {
				continue
			}
			if col.a < 255 {
				edges = true
			}
			surface_store(pixels, row_off + (x - int(area.x)) * 4, col)
		}
	}
	return
}

// surface_scanline_xs collects the sorted crossings of poly with line y,
// using the half-open rule of surface_point_in_polygon.
@(private = "file")
surface_scanline_xs :: proc(poly: []sdl.FPoint, y: f32, xs: ^[dynamic]f32) {
	clear(xs)
	n := len(poly)
	j := n - 1
	for i in 0 ..< n {
		yi, yj := poly[i].y, poly[j].y
		if (yi > y) != (yj > y) {
			xi, xj := poly[i].x, poly[j].x
			_, _ = append(xs, xi + (y - yi) * (xj - xi) / (yj - yi))
		}
		j = i
	}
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

// surface_raster_polygon paints a path, rotated or not, with coverage
// from SURFACE_EDGE_SUBROWS even-odd scanlines per row, each horizontally
// exact.
@(private = "file")
surface_raster_polygon :: proc(ras: ^Surface_Raster, sh: ^Surface_Shade, pixels: []u8, area: sdl.Rect) -> (edges: bool) {
	local := ras.poly
	if len(local) < 3 {
		return false
	}
	dev, derr := make([]sdl.FPoint, len(local))
	if derr != nil || len(dev) != len(local) {
		return false
	}
	defer delete(dev)
	// The inverse of surface_local: rotate by +angle about the centre.
	for p, i in local {
		dx := p.x - sh.cx
		dy := p.y - sh.cy
		dev[i] = {sh.cx + dx * sh.cs + dy * sh.sn, sh.cy - dx * sh.sn + dy * sh.cs}
	}
	cw, ch := int(area.w), int(area.h)
	full, ferr := make([]i32, cw + 1)
	if ferr != nil || len(full) != cw + 1 {
		return false
	}
	defer delete(full)
	part, perr := make([]f32, cw)
	if perr != nil || len(part) != cw {
		return false
	}
	defer delete(part)
	xs := make([dynamic]f32, 0, 16)
	defer delete(xs)
	ax := f32(area.x)
	ax1 := f32(int(area.x) + cw)
	for row in 0 ..< ch {
		iy := int(area.y) + row
		y := f32(iy)
		any := false
		for k in 0 ..< SURFACE_EDGE_SUBROWS {
			surface_scanline_xs(dev, y + (f32(k) + 0.5) / SURFACE_EDGE_SUBROWS, &xs)
			for pair := 0; pair + 1 < len(xs); pair += 2 {
				x0 := clamp(xs[pair], ax, ax1)
				x1 := clamp(xs[pair + 1], ax, ax1)
				if !(x1 > x0) {
					continue
				}
				if !any {
					any = true
					for &v in full { v = 0 }
					for &v in part { v = 0 }
				}
				i0 := int(math.floor(x0))
				i1 := int(math.floor(x1))
				j0 := i0 - int(area.x)
				j1 := i1 - int(area.x)
				if i0 == i1 {
					part[j0] += x1 - x0
					continue
				}
				part[j0] += f32(i0 + 1) - x0
				full[j0 + 1] += 1
				full[j1] -= 1
				if j1 < cw {
					part[j1] += x1 - f32(i1)
				}
			}
		}
		if !any {
			continue
		}
		row_off := row * cw * 4
		count: i32
		for j in 0 ..< cw {
			count += full[j]
			cov := count >= SURFACE_EDGE_SUBROWS ? f32(1) : min((f32(count) + part[j]) / SURFACE_EDGE_SUBROWS, 1)
			if cov <= 0 {
				continue
			}
			lx, ly := surface_local(sh, f32(int(area.x) + j) + 0.5, y + 0.5)
			col := surface_base(ras, sh, lx, ly)
			if ras.has_bev {
				band: bool
				nx, ny: f32
				// Only a valid bevel walks the edges (#312 review). An
				// edge pixel centred outside takes its nearest edge's colour.
				if surface_point_in_polygon(local, lx, ly) {
					band, nx, ny = surface_path_band(local, lx, ly, sh.bev_path)
				} else {
					band, nx, ny = surface_path_band(local, lx, ly, max(f32))
				}
				if band {
					col = surface_bevel_over(ras, sh, col, nx, ny)
				}
			}
			col = surface_cover(col, cov)
			if col.a == 0 {
				continue
			}
			if cov < 1 && col.a < 255 {
				edges = true
			}
			surface_store(pixels, row_off + j * 4, col)
		}
	}
	return
}

// surface_raster_grid paints a rotated rectangle, rounded rectangle or
// ellipse (all convex). A pixel whose four corners and centre are all
// inside is covered and all outside is empty; otherwise
// SURFACE_EDGE_GRID x SURFACE_EDGE_GRID samples count. With a bevel the
// contour inset by the bevel is sampled the same way, so the band's inner
// boundary is smooth too.
@(private = "file")
surface_raster_grid :: proc(ras: ^Surface_Raster, sh: ^Surface_Shade, pixels: []u8, area: sdl.Rect) -> (edges: bool) {
	b := ras.b
	rx, ry := ras.rx, ras.ry
	ib := sdl.FRect{b.x + sh.bev_x, b.y + sh.bev_y, b.w - 2 * sh.bev_x, b.h - 2 * sh.bev_y}
	irx := max(f32(0), rx - sh.bev_x)
	iry := max(f32(0), ry - sh.bev_y)
	has_inner := ras.has_bev && ib.w > 0 && ib.h > 0
	cw, ch := int(area.w), int(area.h)
	// Half-pixel steps along the output axes, in local space.
	hx := [2]f32{0.5 * sh.cs, 0.5 * sh.sn}
	hy := [2]f32{-0.5 * sh.sn, 0.5 * sh.cs}
	GRID :: SURFACE_EDGE_GRID
	probes := [5][2]f32{{0, 0}, {-1, -1}, {1, -1}, {-1, 1}, {1, 1}}
	for row in 0 ..< ch {
		py := f32(int(area.y) + row) + 0.5
		row_off := row * cw * 4
		for col_i in 0 ..< cw {
			px := f32(int(area.x) + col_i) + 0.5
			lx, ly := surface_local(sh, px, py)
			n_out, n_in := 0, 0
			for c in probes {
				qx := lx + c[0] * hx[0] + c[1] * hy[0]
				qy := ly + c[0] * hx[1] + c[1] * hy[1]
				if surface_inside_round(qx, qy, b, rx, ry, ras.corner_style) {
					n_out += 1
					if has_inner && surface_inside_round(qx, qy, ib, irx, iry, ras.corner_style) {
						n_in += 1
					}
				}
			}
			if n_out == 0 {
				continue
			}
			co := f32(1)
			ci := f32(n_in == 5 ? 1 : 0)
			if n_out < 5 || (n_in > 0 && n_in < 5) {
				hits_out, hits_in := 0, 0
				for gy in 0 ..< GRID {
					oy := 2 * ((f32(gy) + 0.5) / GRID - 0.5)
					for gx in 0 ..< GRID {
						ox := 2 * ((f32(gx) + 0.5) / GRID - 0.5)
						qx := lx + ox * hx[0] + oy * hy[0]
						qy := ly + ox * hx[1] + oy * hy[1]
						if surface_inside_round(qx, qy, b, rx, ry, ras.corner_style) {
							hits_out += 1
							if has_inner && surface_inside_round(qx, qy, ib, irx, iry, ras.corner_style) {
								hits_in += 1
							}
						}
					}
				}
				if hits_out == 0 {
					continue
				}
				co = f32(hits_out) / (GRID * GRID)
				ci = f32(hits_in) / (GRID * GRID)
			}
			base := surface_base(ras, sh, lx, ly)
			col := base
			if !ras.has_bev {
				col = surface_cover(base, co)
			} else if !(co >= 1 && ci >= 1) {
				nx, ny := surface_outer_normal(lx, ly, b, rx, ry, ras.corner_style)
				band := surface_bevel_over(ras, sh, base, nx, ny)
				if co >= 1 && ci <= 0 {
					col = band
				} else {
					ok: bool
					col, ok = contour_edge_color(co, ci, base, band)
					if !ok {
						continue
					}
				}
			}
			if col.a == 0 {
				continue
			}
			if col.a < 255 {
				edges = true
			}
			surface_store(pixels, row_off + col_i * 4, col)
		}
	}
	return
}

// surface_edge_rects bounds the partly transparent pixels of a cw x ch
// raster in each quadrant, relative to the raster. For a rounded rectangle
// with whole-pixel bounds they are its four corners.
@(private = "package")
surface_edge_rects :: proc(pixels: []u8, cw, ch: int) -> (rects: [4]sdl.Rect, n: int) {
	lo := [4][2]int{{max(int), max(int)}, {max(int), max(int)}, {max(int), max(int)}, {max(int), max(int)}}
	hi := [4][2]int{{-1, -1}, {-1, -1}, {-1, -1}, {-1, -1}}
	mx, my := cw / 2, ch / 2
	for y in 0 ..< ch {
		row := y * cw * 4
		for x in 0 ..< cw {
			a := pixels[row + x * 4 + 3]
			if a == 0 || a == 255 {
				continue
			}
			q := (x < mx ? 0 : 1) + (y < my ? 0 : 2)
			lo[q] = {min(lo[q][0], x), min(lo[q][1], y)}
			hi[q] = {max(hi[q][0], x), max(hi[q][1], y)}
		}
	}
	for q in 0 ..< 4 {
		if hi[q][0] < 0 {
			continue
		}
		rects[n] = {i32(lo[q][0]), i32(lo[q][1]), i32(hi[q][0] - lo[q][0] + 1), i32(hi[q][1] - lo[q][1] + 1)}
		n += 1
	}
	return
}

// surface_interior_texture uploads pixels with every partly transparent
// pixel cleared, so a blended blit of it is exact on every renderer (only
// alpha 0 and 255 remain).
@(private = "package")
surface_interior_texture :: proc(r: ^sdl.Renderer, pixels: []u8, area: sdl.Rect) -> ^sdl.Texture {
	interior, err := make([]u8, len(pixels))
	if err != nil || len(interior) != len(pixels) {
		return nil
	}
	defer delete(interior)
	copy(interior, pixels)
	for i := 3; i < len(interior); i += 4 {
		if a := interior[i]; a != 0 && a != 255 {
			interior[i - 3], interior[i - 2], interior[i - 1], interior[i] = 0, 0, 0, 0
		}
	}
	tex := sdl.CreateTexture(r, .RGBA32, .STATIC, area.w, area.h)
	if tex == nil {
		return nil
	}
	_ = sdl.SetTextureBlendMode(tex, sdl.BLENDMODE_BLEND)
	_ = sdl.SetTextureScaleMode(tex, .NEAREST)
	if !sdl.UpdateTexture(tex, nil, raw_data(interior), area.w * 4) {
		sdl.DestroyTexture(tex)
		return nil
	}
	return tex
}

// surface_draw_split blits the interior texture over area, then
// composites the edge rectangles of pixels over what is under them with the
// exact readback blend of gradient_blend_exact: one read-back of their
// union, and only their pixels uploaded (through one reused streaming
// texture) and copied back. The cleared edge pixels get their coverage;
// nothing else is written twice.
@(private = "package")
surface_draw_split :: proc(c: ^Surface_Cache, r: ^sdl.Renderer, tex: ^sdl.Texture, area: sdl.Rect, pixels: []u8, rects: []sdl.Rect) -> bool {
	dst := sdl.FRect{f32(area.x), f32(area.y), f32(area.w), f32(area.h)}
	if !sdl.RenderTexture(r, tex, nil, &dst) {
		return false
	}
	if len(rects) == 0 {
		return true
	}
	ux0, uy0 := rects[0].x, rects[0].y
	ux1, uy1 := rects[0].x + rects[0].w, rects[0].y + rects[0].h
	max_px := 0
	for rc in rects {
		ux0, uy0 = min(ux0, rc.x), min(uy0, rc.y)
		ux1, uy1 = max(ux1, rc.x + rc.w), max(uy1, rc.y + rc.h)
		max_px = max(max_px, int(rc.w) * int(rc.h))
	}
	read := sdl.Rect{area.x + ux0, area.y + uy0, ux1 - ux0, uy1 - uy0}
	back := sdl.RenderReadPixels(r, &read)
	if back == nil {
		return true
	}
	defer sdl.DestroySurface(back)
	m := back
	if back.format != .RGBA32 {
		m = sdl.ConvertSurface(back, .RGBA32)
		if m == nil {
			return true
		}
	}
	defer if m != back { sdl.DestroySurface(m) }
	if m.pixels == nil || m.w < read.w || m.h < read.h {
		return true
	}
	up := surface_edge_texture(c, r, int(ux1 - ux0), int(uy1 - uy0))
	if up == nil {
		return true
	}
	if len(c.edge_scratch) < max_px * 4 {
		if err := resize(&c.edge_scratch, max_px * 4); err != nil {
			return true
		}
	}
	under := ([^]u8)(m.pixels)
	pitch := int(m.pitch)
	cw := int(area.w)
	for rc in rects {
		w, h := int(rc.w), int(rc.h)
		out := c.edge_scratch[:w * h * 4]
		for y in 0 ..< h {
			for x in 0 ..< w {
				s := ((int(rc.y) + y) * cw + int(rc.x) + x) * 4
				d := (int(rc.y - uy0) + y) * pitch + (int(rc.x - ux0) + x) * 4
				o := (y * w + x) * 4
				surface_exact_over(out[o:o + 4], pixels[s:s + 4], under[d:d + 4])
			}
		}
		box := sdl.Rect{0, 0, rc.w, rc.h}
		if !sdl.UpdateTexture(up, &box, raw_data(out), rc.w * 4) {
			continue
		}
		src := sdl.FRect{0, 0, f32(rc.w), f32(rc.h)}
		to := sdl.FRect{f32(area.x + rc.x), f32(area.y + rc.y), f32(rc.w), f32(rc.h)}
		_ = sdl.RenderTexture(r, up, &src, &to)
	}
	return true
}

// surface_exact_over is gradient_blend_exact's blend of one straight-alpha
// source pixel over one backbuffer pixel.
@(private = "file")
surface_exact_over :: proc(out, src, dst: []u8) {
	sa := src[3]
	switch sa {
	case 0:
		copy(out, dst[:4])
	case 255:
		out[0], out[1], out[2], out[3] = src[0], src[1], src[2], 255
	case:
		fa := f32(sa) / 255.0
		inv := 1.0 - fa
		out[0] = u8(clamp(math.floor(f32(src[0]) * fa + f32(dst[0]) * inv + 0.5), 0, 255))
		out[1] = u8(clamp(math.floor(f32(src[1]) * fa + f32(dst[1]) * inv + 0.5), 0, 255))
		out[2] = u8(clamp(math.floor(f32(src[2]) * fa + f32(dst[2]) * inv + 0.5), 0, 255))
		out[3] = u8(clamp(math.floor(f32(sa) + f32(dst[3]) * inv + 0.5), 0, 255))
	}
}

// surface_edge_texture returns the cache's streaming upload texture, at
// least w x h, recreated only when it must grow or the renderer changed.
@(private = "file")
surface_edge_texture :: proc(c: ^Surface_Cache, r: ^sdl.Renderer, w, h: int) -> ^sdl.Texture {
	if c.edge_texture != nil && c.edge_renderer == r && c.edge_tw >= w && c.edge_th >= h {
		return c.edge_texture
	}
	if c.edge_texture != nil && c.edge_renderer == r {
		sdl.DestroyTexture(c.edge_texture)
	}
	c.edge_texture = nil
	tw := max(w, c.edge_renderer == r ? c.edge_tw : 0)
	th := max(h, c.edge_renderer == r ? c.edge_th : 0)
	tex := sdl.CreateTexture(r, .RGBA32, .STREAMING, i32(tw), i32(th))
	if tex == nil {
		return nil
	}
	_ = sdl.SetTextureBlendMode(tex, sdl.BLENDMODE_NONE)
	_ = sdl.SetTextureScaleMode(tex, .NEAREST)
	c.edge_texture, c.edge_renderer, c.edge_tw, c.edge_th = tex, r, tw, th
	return tex
}
