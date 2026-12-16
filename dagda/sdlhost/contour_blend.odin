package sdlhost

import "base:runtime"
import "core:c"
import "core:math"
import "core:mem"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Renderer pixel parity for plain rectangle fills (#329) and anti-aliased
// contour edges and translucent fills (#319).
//
// Plain rectangle fills snap to whole device pixels under the pixel-centre
// rule [ceil(x - 0.5), ceil(x + w - 0.5)), matching canvas_clip_rect,
// draw_axis_line, gradient fills, surface rasters, and GPU top-left
// rasterization. Whole-pixel rectangles are unchanged; sub-pixel slivers
// covering no pixel centre paint nothing.
//
// Exact SDL3 software SDL_BLENDMODE_BLEND integer compositing:
//   rgb = (src * a) / 255 + (dst * (255 - a)) / 255
//   a   = a + (dst_a * (255 - a)) / 255
// Execution paths by renderer:
//   - Software: native SDL_RenderFillRect already executes this exact formula
//     (zero overhead, zero allocations).
//   - Metal (Apple Silicon): tile-memory programmable blending via
//     contour_blend.metal ([[color(0)]]) inside SDL's active command encoder
//     (zero GPU readbacks, zero stalls, zero per-shape allocations).
//   - OpenGL: deferred disjoint-batch coalescing across host_draw_region +
//     GPU-side glCopyTexSubImage2D into a reused backdrop texture and
//     contour_blend.frag (zero CPU readbacks, 1-2 GPU copies per frame).
//   - Other GPU / fallback: deferred disjoint-batch coalescing + one
//     SDL_RenderReadPixels per flush using one reused .STREAMING texture and
//     one reused scratch buffer.

@(private = "package")
Contour_Span :: struct {
	dst:   sdl.Rect,
	color: dagda.Color,
}

@(private = "package")
Contour_Backend :: enum {
	Software,
	Metal,
	OpenGL,
	Fallback,
}

@(private = "file")
CONTOUR_OCC_SHIFT :: 3 // 8x8 pixel occupancy tiles

@(private = "package")
Contour_GPU_State :: struct {
	allocator:        mem.Allocator,
	backend:          Contour_Backend,
	metal:            Contour_Metal_State,
	gl:               Contour_GL_State,
	upload_tex:       ^sdl.Texture,
	upload_w:         i32,
	upload_h:         i32,
	scratch:          [dynamic]u8,
	explicit_release: bool,

	// Frame-level deferred disjoint batch (used on OpenGL and CPU fallback).
	deferred_active:  bool,
	active_target:    ^sdl.Texture,
	out_w, out_h:     i32,
	spans:            [dynamic]Contour_Span,
	union_rect:       sdl.Rect,
	has_deferred:     bool,
	occ_cols:         i32,
	occ_rows:         i32,
	occ_bits:         [dynamic]u64,

	// Diagnostic counters populated only under -define:DAGDA_RENDERER_BENCH=true.
	trace_metal_draws: int,
	trace_gl_copies:   int,
	trace_readbacks:   int,
}

@(private = "file")
CONTOUR_GPU_PROP :: cstring("dagda.contour_gpu_state")

// Fast host-thread active-renderer cache (set during host_draw_region).
@(private = "file")
g_active_contour_r: ^sdl.Renderer
@(private = "file")
g_active_contour_st: ^Contour_GPU_State

@(private = "package")
is_software_renderer :: proc(r: ^sdl.Renderer) -> bool {
	return r != nil && string(sdl.GetRendererName(r)) == "software"
}

@(private = "file")
contour_gpu_cleanup :: proc "c" (userdata: rawptr, value: rawptr) {
	if value == nil {
		return
	}
	st := (^Contour_GPU_State)(value)
	context = runtime.default_context()
	context.allocator = st.allocator
	if g_active_contour_st == st {
		g_active_contour_r = nil
		g_active_contour_st = nil
	}
	contour_metal_release(&st.metal)
	if st.explicit_release {
		contour_gl_release(&st.gl)
		if st.upload_tex != nil {
			sdl.DestroyTexture(st.upload_tex)
			st.upload_tex = nil
		}
	} else {
		// Called from SDL_DestroyRenderer after SDL freed renderer textures
		// and destroyed the GL context.
		st.gl = {}
		st.upload_tex = nil
	}
	delete(st.spans)
	delete(st.occ_bits)
	delete(st.scratch)
	free(st)
}

@(private = "package")
contour_gpu_release_renderer :: proc(r: ^sdl.Renderer) {
	if r == nil {
		return
	}
	if r == g_active_contour_r {
		g_active_contour_r = nil
		g_active_contour_st = nil
	}
	props := sdl.GetRendererProperties(r)
	if props == 0 {
		return
	}
	ptr := sdl.GetPointerProperty(props, CONTOUR_GPU_PROP, nil)
	if ptr == nil {
		return
	}
	st := (^Contour_GPU_State)(ptr)
	st.explicit_release = true
	_ = sdl.ClearProperty(props, CONTOUR_GPU_PROP)
}

@(private = "package")
contour_gpu_state_for :: proc(r: ^sdl.Renderer) -> ^Contour_GPU_State {
	if r == nil {
		return nil
	}
	name := string(sdl.GetRendererName(r))
	if name == "software" {
		return nil
	}
	props := sdl.GetRendererProperties(r)
	if props == 0 {
		return nil
	}
	if ptr := sdl.GetPointerProperty(props, CONTOUR_GPU_PROP, nil); ptr != nil {
		return (^Contour_GPU_State)(ptr)
	}
	st, err := new(Contour_GPU_State)
	if err != nil || st == nil {
		return nil
	}
	st.allocator = context.allocator
	switch name {
	case "metal":  st.backend = .Metal
	case "opengl": st.backend = .OpenGL
	case:          st.backend = .Fallback
	}
	if !sdl.SetPointerPropertyWithCleanup(props, CONTOUR_GPU_PROP, st, contour_gpu_cleanup, nil) {
		free(st)
		return nil
	}
	return st
}

@(private = "file")
contour_state_fast :: proc(r: ^sdl.Renderer) -> ^Contour_GPU_State {
	if r == nil {
		return nil
	}
	if r == g_active_contour_r {
		return g_active_contour_st
	}
	return contour_gpu_state_for(r)
}

// --- 8x8 tile occupancy bitset for deferred disjoint batching --------------

@(private = "file")
contour_occ_ensure :: proc(st: ^Contour_GPU_State, w, h: i32) -> bool {
	if w <= 0 || h <= 0 {
		return false
	}
	cols := (w + (1 << CONTOUR_OCC_SHIFT) - 1) >> CONTOUR_OCC_SHIFT
	rows := (h + (1 << CONTOUR_OCC_SHIFT) - 1) >> CONTOUR_OCC_SHIFT
	words := int((i64(cols) * i64(rows) + 63) / 64)
	if cols != st.occ_cols || rows != st.occ_rows || len(st.occ_bits) < words {
		context.allocator = st.allocator
		if err := resize(&st.occ_bits, words); err != nil {
			return false
		}
		mem.zero_slice(st.occ_bits[:])
		st.occ_cols = cols
		st.occ_rows = rows
	}
	return true
}

@(private = "file")
contour_occ_overlaps :: proc(st: ^Contour_GPU_State, rc: sdl.Rect) -> bool {
	if !st.has_deferred || rc.w <= 0 || rc.h <= 0 {
		return false
	}
	if !sdl.HasRectIntersection(rc, st.union_rect) {
		return false
	}
	if st.backend == .Metal && !st.metal.failed {
		// Metal batches don't maintain occ_bits; union_rect intersection is
		// fast and exact enough to trigger a cheap zero-readback flush.
		return true
	}
	if st.occ_cols <= 0 || st.occ_rows <= 0 {
		return true
	}
	tx0 := max(rc.x >> CONTOUR_OCC_SHIFT, 0)
	ty0 := max(rc.y >> CONTOUR_OCC_SHIFT, 0)
	tx1 := min((rc.x + rc.w - 1) >> CONTOUR_OCC_SHIFT, st.occ_cols - 1)
	ty1 := min((rc.y + rc.h - 1) >> CONTOUR_OCC_SHIFT, st.occ_rows - 1)
	cols := st.occ_cols
	for ty in ty0 ..= ty1 {
		row_base := i64(ty) * i64(cols)
		for tx in tx0 ..= tx1 {
			bit := row_base + i64(tx)
			if (st.occ_bits[bit >> 6] & (u64(1) << u64(bit & 63))) != 0 {
				return true
			}
		}
	}
	return false
}

@(private = "file")
contour_occ_mark :: proc(st: ^Contour_GPU_State, rc: sdl.Rect) {
	if rc.w <= 0 || rc.h <= 0 || st.occ_cols <= 0 || st.occ_rows <= 0 {
		return
	}
	tx0 := max(rc.x >> CONTOUR_OCC_SHIFT, 0)
	ty0 := max(rc.y >> CONTOUR_OCC_SHIFT, 0)
	tx1 := min((rc.x + rc.w - 1) >> CONTOUR_OCC_SHIFT, st.occ_cols - 1)
	ty1 := min((rc.y + rc.h - 1) >> CONTOUR_OCC_SHIFT, st.occ_rows - 1)
	cols := st.occ_cols
	for ty in ty0 ..= ty1 {
		row_base := i64(ty) * i64(cols)
		for tx in tx0 ..= tx1 {
			bit := row_base + i64(tx)
			st.occ_bits[bit >> 6] |= u64(1) << u64(bit & 63)
		}
	}
}

@(private = "file")
contour_occ_clear_union :: proc(st: ^Contour_GPU_State) {
	if !st.has_deferred || st.occ_cols <= 0 || st.occ_rows <= 0 {
		return
	}
	rc := st.union_rect
	tx0 := max(rc.x >> CONTOUR_OCC_SHIFT, 0)
	ty0 := max(rc.y >> CONTOUR_OCC_SHIFT, 0)
	tx1 := min((rc.x + rc.w - 1) >> CONTOUR_OCC_SHIFT, st.occ_cols - 1)
	ty1 := min((rc.y + rc.h - 1) >> CONTOUR_OCC_SHIFT, st.occ_rows - 1)
	cols := st.occ_cols
	for ty in ty0 ..= ty1 {
		row_base := i64(ty) * i64(cols)
		for tx in tx0 ..= tx1 {
			bit := row_base + i64(tx)
			st.occ_bits[bit >> 6] &~= u64(1) << u64(bit & 63)
		}
	}
}

// --- Frame-level deferred batch lifecycle ----------------------------------

@(private = "package")
Contour_Deferred_Scope :: struct {
	prev_r:       ^sdl.Renderer,
	prev_st:      ^Contour_GPU_State,
	prev_active:  bool,
	prev_target:  ^sdl.Texture,
}

@(private = "package")
contour_deferred_begin :: proc(r: ^sdl.Renderer) -> Contour_Deferred_Scope {
	scope := Contour_Deferred_Scope{
		prev_r  = g_active_contour_r,
		prev_st = g_active_contour_st,
	}
	st := contour_gpu_state_for(r)
	g_active_contour_r = r
	g_active_contour_st = st
	if st == nil {
		return scope
	}
	scope.prev_active = st.deferred_active
	scope.prev_target = st.active_target
	if st.has_deferred {
		contour_deferred_flush(r, st)
	}
	st.deferred_active = true
	st.active_target = sdl.GetRenderTarget(r).? or_else nil
	_ = sdl.GetCurrentRenderOutputSize(r, &st.out_w, &st.out_h)
	return scope
}

@(private = "package")
contour_deferred_end :: proc(r: ^sdl.Renderer, scope: Contour_Deferred_Scope) {
	if st := g_active_contour_st; st != nil {
		if st.has_deferred {
			contour_deferred_flush(r, st)
		}
		st.deferred_active = scope.prev_active
		st.active_target = scope.prev_target
	}
	g_active_contour_r = scope.prev_r
	g_active_contour_st = scope.prev_st
}

@(private = "package")
contour_deferred_flush_all :: proc(r: ^sdl.Renderer) {
	st := contour_state_fast(r)
	if st == nil || !st.has_deferred {
		return
	}
	contour_deferred_flush(r, st)
}

@(private = "package")
contour_deferred_flush_if_overlaps :: proc(r: ^sdl.Renderer, rc: sdl.Rect) {
	st := contour_state_fast(r)
	if st == nil || !st.has_deferred {
		return
	}
	if (sdl.GetRenderTarget(r).? or_else nil) != st.active_target {
		return
	}
	if contour_occ_overlaps(st, rc) {
		contour_deferred_flush(r, st)
	}
}

@(private = "package")
contour_deferred_flush_if_overlaps_frect :: proc(r: ^sdl.Renderer, b: sdl.FRect) {
	st := contour_state_fast(r)
	if st == nil || !st.has_deferred {
		return
	}
	if (sdl.GetRenderTarget(r).? or_else nil) != st.active_target {
		return
	}
	rc := sdl.Rect{
		x = i32(math.floor(b.x)),
		y = i32(math.floor(b.y)),
		w = i32(math.ceil(b.x + b.w)) - i32(math.floor(b.x)),
		h = i32(math.ceil(b.y + b.h)) - i32(math.floor(b.y)),
	}
	if contour_occ_overlaps(st, rc) {
		contour_deferred_flush(r, st)
	}
}

@(private = "file")
contour_deferred_flush :: proc(r: ^sdl.Renderer, st: ^Contour_GPU_State) {
	if !st.has_deferred || len(st.spans) == 0 {
		st.has_deferred = false
		clear(&st.spans)
		return
	}
	union_rc := st.union_rect
	if !(st.backend == .Metal && !st.metal.failed) {
		contour_occ_clear_union(st)
	}
	st.has_deferred = false
	contour_flush_spans_immediate(r, st, st.spans[:], union_rc)
	clear(&st.spans)
}

// --- Snapping and exact pixel blend math -----------------------------------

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

// --- Span submission & CPU streaming fallback ------------------------------

@(private = "file")
contour_spans_sdl_fallback :: proc(r: ^sdl.Renderer, spans: []Contour_Span) {
	for sp in spans {
		sdl.SetRenderDrawColor(r, sp.color.r, sp.color.g, sp.color.b, sp.color.a)
		rc := sdl.FRect{f32(sp.dst.x), f32(sp.dst.y), f32(sp.dst.w), f32(sp.dst.h)}
		sdl.RenderFillRect(r, &rc)
	}
}

@(private = "file")
contour_ensure_upload_tex :: proc(st: ^Contour_GPU_State, r: ^sdl.Renderer, w, h: i32) -> ^sdl.Texture {
	if st.upload_tex != nil && st.upload_w >= w && st.upload_h >= h {
		return st.upload_tex
	}
	new_w := max(w, st.upload_w)
	new_h := max(h, st.upload_h)
	tex := sdl.CreateTexture(r, .RGBA32, .STREAMING, new_w, new_h)
	if tex == nil {
		return nil
	}
	_ = sdl.SetTextureBlendMode(tex, sdl.BLENDMODE_NONE)
	_ = sdl.SetTextureScaleMode(tex, .NEAREST)
	if st.upload_tex != nil {
		sdl.DestroyTexture(st.upload_tex)
	}
	st.upload_tex = tex
	st.upload_w = new_w
	st.upload_h = new_h
	return tex
}

@(private = "file")
contour_cpu_readback_spans :: proc(r: ^sdl.Renderer, st: ^Contour_GPU_State, spans: []Contour_Span, union_rc: sdl.Rect) -> bool {
	out_w, out_h: c.int
	if !sdl.GetCurrentRenderOutputSize(r, &out_w, &out_h) || out_w <= 0 || out_h <= 0 {
		return false
	}
	read_rc := intersect_sdl_rect(union_rc, {0, 0, out_w, out_h})
	if read_rc.w <= 0 || read_rc.h <= 0 {
		return true
	}
	area := read_rc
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
	if m.pixels == nil || m.w < read_rc.w || m.h < read_rc.h {
		return false
	}

	pitch := int(m.pitch)
	bytes := ([^]u8)(m.pixels)
	rx0, ry0 := read_rc.x, read_rc.y
	rx1, ry1 := read_rc.x + read_rc.w, read_rc.y + read_rc.h

	for sp in spans {
		x0 := max(sp.dst.x, rx0)
		y0 := max(sp.dst.y, ry0)
		x1 := min(sp.dst.x + sp.dst.w, rx1)
		y1 := min(sp.dst.y + sp.dst.h, ry1)
		if x1 <= x0 || y1 <= y0 {
			continue
		}
		for y in y0 ..< y1 {
			row := bytes[int(y - ry0) * pitch:]
			for x in x0 ..< x1 {
				contour_blend_pixel((^[4]u8)(&row[int(x - rx0) * 4]), sp.color)
			}
		}
	}

	tex := contour_ensure_upload_tex(st, r, read_rc.w, read_rc.h)
	if tex == nil {
		return false
	}

	sub := sdl.Rect{0, 0, read_rc.w, read_rc.h}
	row_bytes := int(read_rc.w) * 4
	if pitch == row_bytes {
		if !sdl.UpdateTexture(tex, &sub, bytes, i32(row_bytes)) {
			return false
		}
	} else {
		need := row_bytes * int(read_rc.h)
		if len(st.scratch) < need {
			context.allocator = st.allocator
			if err := resize(&st.scratch, need); err != nil {
				return false
			}
		}
		for y in 0 ..< int(read_rc.h) {
			dst_off := y * row_bytes
			src_off := y * pitch
			copy(st.scratch[dst_off : dst_off + row_bytes], bytes[src_off : src_off + row_bytes])
		}
		if !sdl.UpdateTexture(tex, &sub, raw_data(st.scratch), i32(row_bytes)) {
			return false
		}
	}

	prev_clip: sdl.Rect
	had_clip := sdl.RenderClipEnabled(r)
	if had_clip {
		_ = sdl.GetRenderClipRect(r, &prev_clip)
	}
	_ = sdl.SetRenderClipRect(r, &read_rc)
	defer {
		if had_clip {
			_ = sdl.SetRenderClipRect(r, &prev_clip)
		} else {
			_ = sdl.SetRenderClipRect(r, nil)
		}
	}
	src := sdl.FRect{0, 0, f32(read_rc.w), f32(read_rc.h)}
	dst := sdl.FRect{f32(read_rc.x), f32(read_rc.y), f32(read_rc.w), f32(read_rc.h)}
	return sdl.RenderTexture(r, tex, &src, &dst)
}

@(private = "file")
contour_flush_spans_immediate :: proc(r: ^sdl.Renderer, st: ^Contour_GPU_State, spans: []Contour_Span, union_rc: sdl.Rect) {
	if len(spans) == 0 || union_rc.w <= 0 || union_rc.h <= 0 {
		return
	}
	if st.backend == .Metal && !st.metal.failed && contour_metal_draw_spans(&st.metal, r, spans, union_rc) {
		when #config(DAGDA_RENDERER_BENCH, false) { st.trace_metal_draws += 1 }
		return
	}
	if st.backend == .OpenGL && contour_gl_draw_spans(&st.gl, r, spans, union_rc) {
		when #config(DAGDA_RENDERER_BENCH, false) { st.trace_gl_copies += 1 }
		return
	}
	if contour_cpu_readback_spans(r, st, spans, union_rc) {
		when #config(DAGDA_RENDERER_BENCH, false) { st.trace_readbacks += 1 }
		return
	}
	contour_spans_sdl_fallback(r, spans)
}

@(private = "file")
contour_submit_spans :: proc(r: ^sdl.Renderer, st: ^Contour_GPU_State, spans: []Contour_Span, union_rc: sdl.Rect) {
	if len(spans) == 0 || union_rc.w <= 0 || union_rc.h <= 0 {
		return
	}
	if st == nil {
		contour_spans_sdl_fallback(r, spans)
		return
	}
	if st.deferred_active && (sdl.GetRenderTarget(r).? or_else nil) == st.active_target {
		if st.backend == .Metal && !st.metal.failed {
			// Metal programmable blending serializes overlapping fragments in
			// submission order, so consecutive contours and translucent fills
			// coalesce into a single command-encoder submission without
			// flushing on overlap.
			context.allocator = st.allocator
			if _, err := append(&st.spans, ..spans); err == nil {
				if !st.has_deferred {
					st.union_rect = union_rc
					st.has_deferred = true
				} else {
					_ = sdl.GetRectUnion(st.union_rect, union_rc, &st.union_rect)
				}
				return
			}
		} else if contour_occ_ensure(st, st.out_w, st.out_h) {
			if st.has_deferred && contour_occ_overlaps(st, union_rc) {
				contour_deferred_flush(r, st)
			}
			context.allocator = st.allocator
			if _, err := append(&st.spans, ..spans); err == nil {
				for sp in spans {
					contour_occ_mark(st, sp.dst)
				}
				if !st.has_deferred {
					st.union_rect = union_rc
					st.has_deferred = true
				} else {
					_ = sdl.GetRectUnion(st.union_rect, union_rc, &st.union_rect)
				}
				return
			}
		}
	}
	contour_flush_spans_immediate(r, st, spans, union_rc)
}

// --- Plain rectangle fill and border helpers (#329, #319) ------------------

// fill_rect_exact snaps b to whole device pixels and fills it with color.
// Opaque fills and software fills go straight to SDL_RenderFillRect with zero
// readbacks. Translucent fills on GPU with BLENDMODE_BLEND composite using
// exact software integer arithmetic.
@(private = "package")
fill_rect_exact :: proc(r: ^sdl.Renderer, b: sdl.FRect, color: dagda.Color) {
	if color.a == 0 {
		return
	}
	snapped, ok := snap_fill_rect(b)
	if !ok {
		return
	}
	st := contour_state_fast(r)
	if color.a == 255 || st == nil {
		if st != nil && st.has_deferred {
			contour_deferred_flush_if_overlaps(r, {i32(snapped.x), i32(snapped.y), i32(snapped.w), i32(snapped.h)})
		}
		sdl.SetRenderDrawColor(r, color.r, color.g, color.b, color.a)
		sdl.RenderFillRect(r, &snapped)
		return
	}
	blend: sdl.BlendMode
	if !sdl.GetRenderDrawBlendMode(r, &blend) || blend != sdl.BLENDMODE_BLEND {
		if st.has_deferred {
			contour_deferred_flush_if_overlaps(r, {i32(snapped.x), i32(snapped.y), i32(snapped.w), i32(snapped.h)})
		}
		sdl.SetRenderDrawColor(r, color.r, color.g, color.b, color.a)
		sdl.RenderFillRect(r, &snapped)
		return
	}
	rc := contour_clip_target_rect(r, {i32(snapped.x), i32(snapped.y), i32(snapped.w), i32(snapped.h)})
	if rc.w <= 0 || rc.h <= 0 {
		return
	}
	span := [1]Contour_Span{{dst = rc, color = color}}
	contour_submit_spans(r, st, span[:], rc)
}

// fill_rect_snapped snaps b to whole device pixels and fills it with the
// renderer's current draw colour. Opaque and software fills go straight to
// SDL_RenderFillRect with zero readbacks.
@(private = "package")
fill_rect_snapped :: proc(r: ^sdl.Renderer, b: sdl.FRect) {
	snapped, ok := snap_fill_rect(b)
	if !ok {
		return
	}
	st := contour_state_fast(r)
	if st == nil {
		sdl.RenderFillRect(r, &snapped)
		return
	}
	cr, cg, cb, ca: u8
	blend: sdl.BlendMode
	if sdl.GetRenderDrawBlendMode(r, &blend) && blend == sdl.BLENDMODE_BLEND &&
	   sdl.GetRenderDrawColor(r, &cr, &cg, &cb, &ca) {
		if ca == 0 {
			return
		}
		if ca < 255 {
			rc := contour_clip_target_rect(r, {i32(snapped.x), i32(snapped.y), i32(snapped.w), i32(snapped.h)})
			if rc.w <= 0 || rc.h <= 0 {
				return
			}
			span := [1]Contour_Span{{dst = rc, color = {cr, cg, cb, ca}}}
			contour_submit_spans(r, st, span[:], rc)
			return
		}
	}
	if st.has_deferred {
		contour_deferred_flush_if_overlaps(r, {i32(snapped.x), i32(snapped.y), i32(snapped.w), i32(snapped.h)})
	}
	sdl.RenderFillRect(r, &snapped)
}

// stroke_rect_snapped snaps b to whole device pixels under the same rule as
// snap_fill_rect and paints its 1-pixel border, keeping borders aligned with
// their snapped fills (#329).
@(private = "package")
stroke_rect_snapped :: proc(r: ^sdl.Renderer, b: sdl.FRect) {
	snapped, ok := snap_fill_rect(b)
	if !ok {
		return
	}
	st := contour_state_fast(r)
	if st == nil {
		sdl.RenderRect(r, &snapped)
		return
	}
	cr, cg, cb, ca: u8
	blend: sdl.BlendMode
	if sdl.GetRenderDrawBlendMode(r, &blend) && blend == sdl.BLENDMODE_BLEND &&
	   sdl.GetRenderDrawColor(r, &cr, &cg, &cb, &ca) {
		if ca == 0 {
			return
		}
		if ca < 255 {
			x0, y0 := i32(snapped.x), i32(snapped.y)
			w, h := i32(snapped.w), i32(snapped.h)
			col := dagda.Color{cr, cg, cb, ca}
			spans: [4]Contour_Span
			n := 0
			union_rc: sdl.Rect
			push_edge :: proc(r: ^sdl.Renderer, spans: ^[4]Contour_Span, n: ^int, union_rc: ^sdl.Rect, raw: sdl.Rect, col: dagda.Color) {
				c := contour_clip_target_rect(r, raw)
				if c.w <= 0 || c.h <= 0 {
					return
				}
				spans[n^] = {dst = c, color = col}
				if n^ == 0 {
					union_rc^ = c
				} else {
					_ = sdl.GetRectUnion(union_rc^, c, union_rc)
				}
				n^ += 1
			}
			// Top edge
			push_edge(r, &spans, &n, &union_rc, {x0, y0, w, 1}, col)
			// Bottom edge
			if h > 1 {
				push_edge(r, &spans, &n, &union_rc, {x0, y0 + h - 1, w, 1}, col)
			}
			// Left and right interior edges (no corner double-blend)
			if h > 2 {
				push_edge(r, &spans, &n, &union_rc, {x0, y0 + 1, 1, h - 2}, col)
				if w > 1 {
					push_edge(r, &spans, &n, &union_rc, {x0 + w - 1, y0 + 1, 1, h - 2}, col)
				}
			}
			if n > 0 {
				contour_submit_spans(r, st, spans[:n], union_rc)
			}
			return
		}
	}
	if st.has_deferred {
		contour_deferred_flush_if_overlaps(r, {i32(snapped.x), i32(snapped.y), i32(snapped.w), i32(snapped.h)})
	}
	sdl.RenderRect(r, &snapped)
}

// --- Batched exact edge blending for paint_contour_rows (#319) -------------

CONTOUR_EDGE_STACK :: 256

@(private = "package")
Contour_Edge_Batch :: struct {
	st:                         ^Contour_GPU_State,
	enabled:                    bool,
	all_metal:                  bool, // true on Metal: solid runs also submit via the Metal shader
	has_any:                    bool,
	n_stack:                    int,
	stack:                      [CONTOUR_EDGE_STACK]Contour_Span,
	heap:                       [dynamic]Contour_Span,
	clip:                       sdl.Rect,
	min_x, min_y, max_x, max_y: i32,
}

@(private = "package")
contour_edge_batch_init :: proc(r: ^sdl.Renderer, rows: sdl.Rect) -> Contour_Edge_Batch {
	st := contour_state_fast(r)
	if st == nil {
		return {}
	}
	blend: sdl.BlendMode
	if !sdl.GetRenderDrawBlendMode(r, &blend) || blend != sdl.BLENDMODE_BLEND {
		return {}
	}
	clip := contour_clip_target_rect(r, rows)
	if clip.w <= 0 || clip.h <= 0 {
		return {}
	}
	// On OpenGL / CPU fallback, ensure any overlapping deferred spans from
	// earlier elements are flushed before solid interior runs paint.
	// On Metal (all_metal == true), solid interior runs also go into the same
	// ordered Metal batch, so no flush is needed!
	all_metal := st.backend == .Metal && !st.metal.failed
	if !all_metal && st.has_deferred && contour_occ_overlaps(st, clip) {
		contour_deferred_flush(r, st)
	}
	return {
		st        = st,
		enabled   = true,
		all_metal = all_metal,
		clip      = clip,
	}
}

@(private = "package")
contour_edge_batch_push_rect :: proc(b: ^Contour_Edge_Batch, x0, y0, w, h: i32, color: dagda.Color) {
	if w <= 0 || h <= 0 || color.a == 0 {
		return
	}
	rc := intersect_sdl_rect({x0, y0, w, h}, b.clip)
	if rc.w <= 0 || rc.h <= 0 {
		return
	}
	span := Contour_Span{dst = rc, color = color}
	if b.n_stack < CONTOUR_EDGE_STACK {
		b.stack[b.n_stack] = span
		b.n_stack += 1
	} else {
		_, _ = append(&b.heap, span)
	}
	rx1 := rc.x + rc.w
	ry1 := rc.y + rc.h
	if !b.has_any {
		b.min_x, b.min_y, b.max_x, b.max_y = rc.x, rc.y, rx1, ry1
		b.has_any = true
	} else {
		b.min_x = min(b.min_x, rc.x)
		b.min_y = min(b.min_y, rc.y)
		b.max_x = max(b.max_x, rx1)
		b.max_y = max(b.max_y, ry1)
	}
}

@(private = "package")
contour_edge_batch_push :: proc(b: ^Contour_Edge_Batch, y, x0, x1: i32, color: dagda.Color) {
	contour_edge_batch_push_rect(b, x0, y, x1 - x0, 1, color)
}

@(private = "package")
contour_edge_batch_flush :: proc(r: ^sdl.Renderer, b: ^Contour_Edge_Batch) {
	defer delete(b.heap)
	if !b.has_any {
		return
	}
	union_rc := sdl.Rect{b.min_x, b.min_y, b.max_x - b.min_x, b.max_y - b.min_y}
	if union_rc.w <= 0 || union_rc.h <= 0 {
		return
	}
	// If all spans fit on the stack, submit directly without copying.
	if len(b.heap) == 0 {
		contour_submit_spans(r, b.st, b.stack[:b.n_stack], union_rc)
		return
	}
	// Rare large contour (> 256 spans): combine stack + heap in one slice.
	total := b.n_stack + len(b.heap)
	if combined, err := make([]Contour_Span, total, context.temp_allocator); err == nil {
		copy(combined[:b.n_stack], b.stack[:b.n_stack])
		copy(combined[b.n_stack:], b.heap[:])
		contour_submit_spans(r, b.st, combined, union_rc)
		return
	}
	contour_submit_spans(r, b.st, b.stack[:b.n_stack], union_rc)
	contour_submit_spans(r, b.st, b.heap[:], union_rc)
}
