package sdlhost

import "core:math"
import sdl "vendor:sdl3"

// Pixel-centre rectangle snapping (#329).
//
// Plain rectangle fills and snapped 1-pixel borders snap to whole device
// pixels under the pixel-centre rule [ceil(x - 0.5), ceil(x + w - 0.5)),
// matching canvas_clip_rect, draw_axis_line, gradient fills, surface rasters,
// and GPU top-left rasterization. Whole-pixel rectangles are unchanged,
// adjacent fractional rectangles meet without gaps or overlaps, and a
// sub-pixel sliver that covers no pixel centre paints nothing.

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

// fill_rect_snapped snaps b to whole device pixels and fills it with the
// renderer's current draw colour and blend mode.
@(private = "package")
fill_rect_snapped :: proc(r: ^sdl.Renderer, b: sdl.FRect) {
	snapped, ok := snap_fill_rect(b)
	if !ok {
		return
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
	sdl.RenderRect(r, &snapped)
}
