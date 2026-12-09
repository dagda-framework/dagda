package dagda

import "core:math"

// Drop shadows for canvas graphics and host popups (#310).
//
// A Shadow is painted beneath a shape: the shape, grown by spread, moved by
// offset, blurred by blur, in one colour. Values are in the same units as
// the shape they belong to: canvas units for a canvas Graphic (scaled with
// the canvas and its zoom, like corner_radius) and logical points for the
// palette's popup shadow. A shadow never changes an element's bounds, its
// hit-testing or its layout.
//
// Rendering is deterministic: the host rasterizes the shadow on the CPU in
// physical pixels (signed-distance coverage, then three box-blur passes
// approximating a Gaussian with sigma = blur / 2), caches the result and
// blends it exactly, so captures are bit-identical across the software
// renderer and GPU renderers at any display scale.
Shadow :: struct {
	offset: Point, // x right, y down; not rotated with the element
	blur:   f32,   // blur radius (>= 0); 0 paints a hard-edged shadow
	spread: f32,   // grows (> 0) or shrinks (< 0) the shape before blurring
	color:  Color, // straight-alpha RGBA; alpha 0 means no shadow
}

// Element_Shadow binds a resolved shadow to a stable element ID. Hosts fill
// Frame.shadows with one entry per element that paints a shadow.
Element_Shadow :: struct {
	id:     Object_Id,
	shadow: Shadow,
}

@(private = "file")
finite :: proc(v: f32) -> bool {
	return !math.is_nan(v) && !math.is_inf(v)
}

// shadow_valid reports whether s paints anything: a visible colour and
// finite geometry with a non-negative blur.
shadow_valid :: proc(s: Shadow) -> bool {
	return s.color.a > 0 && finite(s.offset.x) && finite(s.offset.y) &&
		finite(s.blur) && s.blur >= 0 && finite(s.spread)
}

// shadow_of returns the resolved shadow bound to id in frame, if any.
shadow_of :: proc(frame: Frame, id: Object_Id) -> (Shadow, bool) {
	for entry in frame.shadows {
		if entry.id == id && shadow_valid(entry.shadow) {
			return entry.shadow, true
		}
	}
	return {}, false
}

// SHADOW_MAX_BLUR_PX bounds the blur, in output pixels, so an absurd radius
// (or an extreme zoom) cannot make one shadow cost unbounded work.
SHADOW_MAX_BLUR_PX :: f32(512)

// shadow_blur_radii returns the radii (in output pixels) of the three box
// blurs that together approximate a Gaussian with sigma = blur_px / 2
// ("boxes for Gauss"). A blur under one pixel returns zeros (a hard edge).
shadow_blur_radii :: proc(blur_px: f32) -> (radii: [3]int) {
	if !finite(blur_px) || blur_px < 1 {
		return
	}
	b := f64(min(blur_px, SHADOW_MAX_BLUR_PX))
	sigma := b / 2
	n :: 3.0
	w_ideal := math.sqrt(12 * sigma * sigma / n + 1)
	wl := int(math.floor(w_ideal))
	if wl % 2 == 0 {
		wl -= 1
	}
	wl = max(wl, 1)
	wu := wl + 2
	fwl := f64(wl)
	m_ideal := (12 * sigma * sigma - n * fwl * fwl - 4 * n * fwl - 3 * n) / (-4 * fwl - 4)
	m := int(math.round(m_ideal))
	for i in 0 ..< 3 {
		w := i < m ? wl : wu
		radii[i] = (w - 1) / 2
	}
	return
}

// shadow_margin_px is how far, in output pixels, a blurred shadow reaches
// beyond its spread shape: the summed box radii plus one anti-aliased edge
// pixel.
shadow_margin_px :: proc(blur_px: f32) -> int {
	r := shadow_blur_radii(blur_px)
	return r[0] + r[1] + r[2] + 1
}

// shadow_extent returns the output-pixel box [x0, x1) x [y0, y1) every
// shadow pixel lies in, for a shape whose bounds are bounds_px (output
// pixels) rotated clockwise by angle_degrees about their centre, with the
// shadow's lengths multiplied by kx, ky (canvas or logical units to output
// pixels). ok is false when the shadow paints nothing.
shadow_extent :: proc(bounds_px: Rect, angle_degrees: f32, s: Shadow, kx, ky: f32) -> (x0, y0, x1, y1: int, ok: bool) {
	if !shadow_valid(s) || !(kx > 0) || !(ky > 0) {
		return
	}
	grown := Rect{
		x      = bounds_px.x - s.spread * kx,
		y      = bounds_px.y - s.spread * ky,
		width  = bounds_px.width + 2 * s.spread * kx,
		height = bounds_px.height + 2 * s.spread * ky,
	}
	if !(grown.width > 0) || !(grown.height > 0) || !finite(grown.width) || !finite(grown.height) {
		return
	}
	box := rotated_aabb(grown, angle_degrees)
	box.x += s.offset.x * kx
	box.y += s.offset.y * ky
	mx := shadow_margin_px(s.blur * kx)
	my := shadow_margin_px(s.blur * ky)
	fx0 := math.floor(box.x)
	fy0 := math.floor(box.y)
	fx1 := math.ceil(box.x + box.width)
	fy1 := math.ceil(box.y + box.height)
	if !finite(fx0) || !finite(fy0) || !finite(fx1) || !finite(fy1) ||
	   abs(fx0) > 1e8 || abs(fy0) > 1e8 || abs(fx1) > 1e8 || abs(fy1) > 1e8 {
		return
	}
	return int(fx0) - mx, int(fy0) - my, int(fx1) + mx, int(fy1) + my, true
}
