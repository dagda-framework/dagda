package sdlhost

import "core:c"
import "core:math"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Renderer pixel parity for non-raster rectangle fills (#329) and anti-aliased
// contour edges (#319).
//
// Plain rectangle fills snap to device pixels using the pixel-centre rule
// (ceil(v - 0.5)), matching canvas_clip_rect, draw_axis_line, gradient fills,
// surface rasters, and GPU top-left rasterization. Rectangles already on whole
// device pixels are unchanged.
//
// Anti-aliased contour edge pixels (0 < a < 255) on GPU renderers are
// composited over the current render target using SDL3 software's exact
// integer blend formula:
//   rgb = (src * a) / 255 + (dst * (255 - a)) / 255
//   a   = a + (dst_a * (255 - a)) / 255
// Software renderers already execute this exact formula in SDL_RenderFillRect,
// so they take zero readbacks and produce byte-identical output.

@(private = "package")
is_software_renderer :: proc(r: ^sdl.Renderer) -> bool {
	return r != nil && string(sdl.GetRendererName(r)) == "software"
}

// snap_fill_rect snaps a device-pixel rectangle to whole device pixels under
// the pixel-centre rule [ceil(x - 0.5), ceil(x + w - 0.5)). Returns ok=false
// when the rectangle is non-finite, empty, or contains no pixel centres.
@(private = "package")
snap_fill_rect :: proc(b: sdl.FRect) -> (rect: sdl.FRect, ok: bool) {
	if math.is_nan(b.x) || math.is_nan(b.y) || math.is_nan(b.w) || math.is_nan(b.h) ||
	   math.is_inf(b.x) || math.is_inf(b.y) || math.is_inf(b.w) || math.is_inf(b.h) {
		return {}, false
	}
	if !(b.w > 0) || !(b.h > 0) {
		return {}, false
	}
	LIMIT :: f32(1 << 23)
	x0 := math.ceil(clamp(b.x, -LIMIT, LIMIT) - 0.5)
	y0 := math.ceil(clamp(b.y, -LIMIT, LIMIT) - 0.5)
	x1 := math.ceil(clamp(b.x + b.w, -LIMIT, LIMIT) - 0.5)
	y1 := math.ceil(clamp(b.y + b.h, -LIMIT, LIMIT) - 0.5)
	if x1 <= x0 || y1 <= y0 {
		return {}, false
	}
	return {x = x0, y = y0, w = x1 - x0, h = y1 - y0}, true
}

// contour_blend_pixel composites straight-alpha src over RGBA32 dst using
// SDL3 software's exact SDL_BLENDMODE_BLEND integer arithmetic.
@(private = "package")
contour_blend_pixel :: proc(dst: ^[4]u8, src: dagda.Color) {
	a := int(src.a)
	if a == 0 {
		return
	}
	if a == 255 {
		dst[0], dst[1], dst[2], dst[3] = src.r, src.g, src.b, 255
		return
	}
	inv := 255 - a
	dst[0] = u8((int(src.r) * a) / 255 + (int(dst[0]) * inv) / 255)
	dst[1] = u8((int(src.g) * a) / 255 + (int(dst[1]) * inv) / 255)
	dst[2] = u8((int(src.b) * a) / 255 + (int(dst[2]) * inv) / 255)
	dst[3] = u8(a + (int(dst[3]) * inv) / 255)
}

@(private = "file")
contour_clip_target_rect :: proc(r: ^sdl.Renderer, area: sdl.Rect) -> sdl.Rect {
	out_w, out_h: c.int
	if !sdl.GetCurrentRenderOutputSize(r, &out_w, &out_h) || out_w <= 0 || out_h <= 0 {
		return {}
	}
	rc := intersect_sdl_rect(area, {0, 0, out_w, out_h})
	if rc.w <= 0 || rc.h <= 0 {
		return {}
	}
	if sdl.RenderClipEnabled(r) {
		clip: sdl.Rect
		if sdl.GetRenderClipRect(r, &clip) {
			rc = intersect_sdl_rect(rc, clip)
		}
	}
	return rc
}

@(private = "file")
contour_upload_subrect :: proc(
	r: ^sdl.Renderer,
	tex: ^sdl.Texture,
	pixels: [^]u8,
	pitch: int,
	base_x, base_y: i32,
	rc: sdl.Rect,
	scratch: ^[dynamic]u8,
) -> bool {
	w, h := int(rc.w), int(rc.h)
	if w <= 0 || h <= 0 {
		return true
	}
	row_bytes := w * 4
	ox := int(rc.x - base_x)
	oy := int(rc.y - base_y)
	src_ptr := pixels[oy * pitch + ox * 4:]
	sub := sdl.Rect{0, 0, rc.w, rc.h}
	if ox == 0 && oy == 0 && pitch == row_bytes {
		if !sdl.UpdateTexture(tex, &sub, src_ptr, i32(row_bytes)) {
			return false
		}
	} else {
		need := row_bytes * h
		if len(scratch^) < need {
			if err := resize(scratch, need); err != nil {
				return false
			}
		}
		for y in 0 ..< h {
			dst_off := y * row_bytes
			src_off := (oy + y) * pitch + ox * 4
			copy(scratch^[dst_off : dst_off + row_bytes], pixels[src_off : src_off + row_bytes])
		}
		if !sdl.UpdateTexture(tex, &sub, raw_data(scratch^), i32(row_bytes)) {
			return false
		}
	}
	src := sdl.FRect{0, 0, f32(rc.w), f32(rc.h)}
	dst := sdl.FRect{f32(rc.x), f32(rc.y), f32(rc.w), f32(rc.h)}
	return sdl.RenderTexture(r, tex, &src, &dst)
}

@(private = "file")
contour_blend_rect_on_gpu :: proc(r: ^sdl.Renderer, rc: sdl.Rect, color: dagda.Color) -> bool {
	area := rc
	surf := sdl.RenderReadPixels(r, &area)
	if surf == nil {
		return false
	}
	defer sdl.DestroySurface(surf)

	m := surf
	if surf.format != .RGBA32 {
		m = sdl.ConvertSurface(surf, .RGBA32)
		if m == nil {
			return false
		}
	}
	defer if m != surf { sdl.DestroySurface(m) }
	if m.pixels == nil || m.w < rc.w || m.h < rc.h {
		return false
	}

	cw, ch := int(rc.w), int(rc.h)
	pitch := int(m.pitch)
	bytes := ([^]u8)(m.pixels)
	for y in 0 ..< ch {
		row := bytes[y * pitch:]
		for x in 0 ..< cw {
			contour_blend_pixel((^[4]u8)(&row[x * 4]), color)
		}
	}

	tex := sdl.CreateTexture(r, .RGBA32, .STATIC, rc.w, rc.h)
	if tex == nil {
		return false
	}
	defer sdl.DestroyTexture(tex)
	_ = sdl.SetTextureBlendMode(tex, sdl.BLENDMODE_NONE)
	_ = sdl.SetTextureScaleMode(tex, .NEAREST)

	scratch: [dynamic]u8
	defer delete(scratch)
	return contour_upload_subrect(r, tex, bytes, pitch, rc.x, rc.y, rc, &scratch)
}

// fill_rect_exact snaps b to whole device pixels and fills it with color.
// On GPU renderers with BLENDMODE_BLEND and partial alpha (0 < a < 255), it
// composites with contour_blend_pixel so output matches SDL3 software exactly.
@(private = "package")
fill_rect_exact :: proc(r: ^sdl.Renderer, b: sdl.FRect, color: dagda.Color) {
	if color.a == 0 {
		return
	}
	snapped, ok := snap_fill_rect(b)
	if !ok {
		return
	}
	if color.a == 255 || is_software_renderer(r) {
		sdl.SetRenderDrawColor(r, color.r, color.g, color.b, color.a)
		sdl.RenderFillRect(r, &snapped)
		return
	}
	blend: sdl.BlendMode
	if !sdl.GetRenderDrawBlendMode(r, &blend) || blend != sdl.BLENDMODE_BLEND {
		sdl.SetRenderDrawColor(r, color.r, color.g, color.b, color.a)
		sdl.RenderFillRect(r, &snapped)
		return
	}
	rc := contour_clip_target_rect(r, {i32(snapped.x), i32(snapped.y), i32(snapped.w), i32(snapped.h)})
	if rc.w <= 0 || rc.h <= 0 {
		return
	}
	if !contour_blend_rect_on_gpu(r, rc, color) {
		sdl.SetRenderDrawColor(r, color.r, color.g, color.b, color.a)
		sdl.RenderFillRect(r, &snapped)
	}
}

// fill_rect_snapped snaps b to whole device pixels and fills it with the
// renderer's current draw colour (and exact blend on GPU when translucent).
@(private = "package")
fill_rect_snapped :: proc(r: ^sdl.Renderer, b: sdl.FRect) {
	snapped, ok := snap_fill_rect(b)
	if !ok {
		return
	}
	if is_software_renderer(r) {
		sdl.RenderFillRect(r, &snapped)
		return
	}
	cr, cg, cb, ca: u8
	blend: sdl.BlendMode
	if sdl.GetRenderDrawColor(r, &cr, &cg, &cb, &ca) &&
	   ca > 0 && ca < 255 &&
	   sdl.GetRenderDrawBlendMode(r, &blend) && blend == sdl.BLENDMODE_BLEND {
		rc := contour_clip_target_rect(r, {i32(snapped.x), i32(snapped.y), i32(snapped.w), i32(snapped.h)})
		if rc.w <= 0 || rc.h <= 0 {
			return
		}
		if contour_blend_rect_on_gpu(r, rc, {cr, cg, cb, ca}) {
			return
		}
	}
	sdl.RenderFillRect(r, &snapped)
}

// --- Batched exact edge blending for paint_contour_rows (#319) -------------

CONTOUR_EDGE_STACK :: 256

@(private = "package")
Contour_Edge_Span :: struct {
	x0, x1, y: i32,
	color:     dagda.Color,
}

@(private = "package")
Contour_Edge_Batch :: struct {
	enabled:                  bool,
	has_any:                  bool,
	n_stack:                  int,
	stack:                    [CONTOUR_EDGE_STACK]Contour_Edge_Span,
	heap:                     [dynamic]Contour_Edge_Span,
	min_x, min_y, max_x, max_y: i32,
}

@(private = "package")
contour_edge_batch_init :: proc(r: ^sdl.Renderer) -> Contour_Edge_Batch {
	if is_software_renderer(r) {
		return {}
	}
	blend: sdl.BlendMode
	if !sdl.GetRenderDrawBlendMode(r, &blend) || blend != sdl.BLENDMODE_BLEND {
		return {}
	}
	return {enabled = true}
}

@(private = "package")
contour_edge_batch_push :: proc(b: ^Contour_Edge_Batch, y, x0, x1: i32, color: dagda.Color) {
	if x1 <= x0 || color.a == 0 {
		return
	}
	span := Contour_Edge_Span{x0 = x0, x1 = x1, y = y, color = color}
	if b.n_stack < CONTOUR_EDGE_STACK {
		b.stack[b.n_stack] = span
		b.n_stack += 1
	} else {
		_, _ = append(&b.heap, span)
	}
	if !b.has_any {
		b.min_x, b.min_y, b.max_x, b.max_y = x0, y, x1, y + 1
		b.has_any = true
	} else {
		b.min_x = min(b.min_x, x0)
		b.min_y = min(b.min_y, y)
		b.max_x = max(b.max_x, x1)
		b.max_y = max(b.max_y, y + 1)
	}
}

@(private = "file")
contour_edge_batch_fallback :: proc(r: ^sdl.Renderer, b: ^Contour_Edge_Batch) {
	paint :: proc(r: ^sdl.Renderer, s: Contour_Edge_Span) {
		sdl.SetRenderDrawColor(r, s.color.r, s.color.g, s.color.b, s.color.a)
		rc := sdl.FRect{f32(s.x0), f32(s.y), f32(s.x1 - s.x0), 1}
		sdl.RenderFillRect(r, &rc)
	}
	for s in b.stack[:b.n_stack] {
		paint(r, s)
	}
	for s in b.heap {
		paint(r, s)
	}
}

@(private = "package")
contour_edge_batch_flush :: proc(r: ^sdl.Renderer, b: ^Contour_Edge_Batch) {
	defer delete(b.heap)
	if !b.has_any {
		return
	}
	read_rc := contour_clip_target_rect(r, {b.min_x, b.min_y, b.max_x - b.min_x, b.max_y - b.min_y})
	if read_rc.w <= 0 || read_rc.h <= 0 {
		return
	}
	area := read_rc
	surf := sdl.RenderReadPixels(r, &area)
	if surf == nil {
		contour_edge_batch_fallback(r, b)
		return
	}
	defer sdl.DestroySurface(surf)

	m := surf
	if surf.format != .RGBA32 {
		m = sdl.ConvertSurface(surf, .RGBA32)
		if m == nil {
			contour_edge_batch_fallback(r, b)
			return
		}
	}
	defer if m != surf { sdl.DestroySurface(m) }
	if m.pixels == nil || m.w < read_rc.w || m.h < read_rc.h {
		contour_edge_batch_fallback(r, b)
		return
	}

	pitch := int(m.pitch)
	bytes := ([^]u8)(m.pixels)
	rx0, ry0 := read_rc.x, read_rc.y
	rx1, ry1 := read_rc.x + read_rc.w, read_rc.y + read_rc.h
	mx := rx0 + read_rc.w / 2
	my := ry0 + read_rc.h / 2

	q_has := [4]bool{}
	q_x0, q_y0, q_x1, q_y1: [4]i32

	apply_span :: proc(
		bytes: [^]u8, pitch: int,
		rx0, ry0, rx1, ry1, mx, my: i32,
		q_has: ^[4]bool, q_x0, q_y0, q_x1, q_y1: ^[4]i32,
		s: Contour_Edge_Span,
	) {
		if s.y < ry0 || s.y >= ry1 {
			return
		}
		x0 := max(s.x0, rx0)
		x1 := min(s.x1, rx1)
		if x1 <= x0 {
			return
		}
		row := bytes[int(s.y - ry0) * pitch:]
		for x in x0 ..< x1 {
			contour_blend_pixel((^[4]u8)(&row[int(x - rx0) * 4]), s.color)
		}
		qy := s.y < my ? 0 : 2
		record_quad :: proc(q_has: ^[4]bool, q_x0, q_y0, q_x1, q_y1: ^[4]i32, q: int, ax0, ax1, ay: i32) {
			if !q_has[q] {
				q_has[q] = true
				q_x0[q], q_y0[q], q_x1[q], q_y1[q] = ax0, ay, ax1, ay + 1
			} else {
				q_x0[q] = min(q_x0[q], ax0)
				q_y0[q] = min(q_y0[q], ay)
				q_x1[q] = max(q_x1[q], ax1)
				q_y1[q] = max(q_y1[q], ay + 1)
			}
		}
		if x0 < mx {
			record_quad(q_has, q_x0, q_y0, q_x1, q_y1, qy + 0, x0, min(x1, mx), s.y)
		}
		if x1 > mx {
			record_quad(q_has, q_x0, q_y0, q_x1, q_y1, qy + 1, max(x0, mx), x1, s.y)
		}
	}

	for s in b.stack[:b.n_stack] {
		apply_span(bytes, pitch, rx0, ry0, rx1, ry1, mx, my, &q_has, &q_x0, &q_y0, &q_x1, &q_y1, s)
	}
	for s in b.heap {
		apply_span(bytes, pitch, rx0, ry0, rx1, ry1, mx, my, &q_has, &q_x0, &q_y0, &q_x1, &q_y1, s)
	}

	q_rects: [4]sdl.Rect
	q_count := 0
	q_area := i64(0)
	sum_qw, max_qh: i32
	for q in 0 ..< 4 {
		if !q_has[q] {
			continue
		}
		rc := sdl.Rect{q_x0[q], q_y0[q], q_x1[q] - q_x0[q], q_y1[q] - q_y0[q]}
		q_rects[q_count] = rc
		q_count += 1
		q_area += i64(rc.w) * i64(rc.h)
		sum_qw += rc.w
		max_qh = max(max_qh, rc.h)
	}
	if q_count == 0 {
		return
	}

	scratch: [dynamic]u8
	defer delete(scratch)

	full_area := i64(read_rc.w) * i64(read_rc.h)
	packed_area := i64(sum_qw) * i64(max_qh)
	if q_count > 1 && packed_area * 2 < full_area && sum_qw <= 16384 && max_qh <= 16384 {
		atlas_row := int(sum_qw) * 4
		need := atlas_row * int(max_qh)
		if err := resize(&scratch, need); err == nil {
			tex := sdl.CreateTexture(r, .RGBA32, .STATIC, sum_qw, max_qh)
			if tex != nil {
				defer sdl.DestroyTexture(tex)
				_ = sdl.SetTextureBlendMode(tex, sdl.BLENDMODE_NONE)
				_ = sdl.SetTextureScaleMode(tex, .NEAREST)
				x_cursor := 0
				for rc in q_rects[:q_count] {
					rw := int(rc.w) * 4
					ox := int(rc.x - rx0) * 4
					oy := int(rc.y - ry0)
					for y in 0 ..< int(rc.h) {
						dst_off := y * atlas_row + x_cursor * 4
						src_off := (oy + y) * pitch + ox
						copy(scratch[dst_off : dst_off + rw], bytes[src_off : src_off + rw])
					}
					x_cursor += int(rc.w)
				}
				if sdl.UpdateTexture(tex, nil, raw_data(scratch), i32(atlas_row)) {
					ok := true
					x_cursor = 0
					for rc in q_rects[:q_count] {
						src := sdl.FRect{f32(x_cursor), 0, f32(rc.w), f32(rc.h)}
						dst := sdl.FRect{f32(rc.x), f32(rc.y), f32(rc.w), f32(rc.h)}
						if !sdl.RenderTexture(r, tex, &src, &dst) {
							ok = false
							break
						}
						x_cursor += int(rc.w)
					}
					if ok {
						return
					}
				}
			}
		}
	}

	tex := sdl.CreateTexture(r, .RGBA32, .STATIC, read_rc.w, read_rc.h)
	if tex == nil {
		contour_edge_batch_fallback(r, b)
		return
	}
	defer sdl.DestroyTexture(tex)
	_ = sdl.SetTextureBlendMode(tex, sdl.BLENDMODE_NONE)
	_ = sdl.SetTextureScaleMode(tex, .NEAREST)
	if !contour_upload_subrect(r, tex, bytes, pitch, rx0, ry0, read_rc, &scratch) {
		contour_edge_batch_fallback(r, b)
	}
}
