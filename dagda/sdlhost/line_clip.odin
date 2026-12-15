package sdlhost

import "core:math"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Level and upright lines (#320).
//
// graphic_draw clips every shape to its own bounds. A .Line whose bounds
// are zero tall (level) or zero wide (upright) would get an empty clip and
// paint nothing, so line_clip_box grows each zero-extent axis by half the
// stroke width on each side, in device pixels. The clip then holds exactly
// the stroke band across the line. Along the line it stays at the bounds, as
// it does for a sloped line, so the square caps past the endpoints are cut
// off there and a level line paints the same pixels as a filled rectangle
// of the bounds' width and the stroke's height (centred on the line). An
// axis with any non-zero extent is left alone, so lines with non-zero width
// and height paint exactly as before. Sloped lines are drawn with SDL
// geometry, not anti-aliased; unrotated level and upright lines are filled
// as whole-pixel rectangles (draw_axis_line below) with the same
// pixel-centre rule as this clip, so the band and every dash end are the
// same pixels on every renderer. Dashed lines use the same band.
// The result is the unrotated box; graphic_draw takes its rotated
// bounding box when the element is rotated, and the parent clip still
// applies.

// line_draws_at reports whether bounds b can paint a .Line: both sides
// finite and non-negative, so a zero-extent side is allowed.
line_draws_at :: proc(b: sdl.FRect) -> bool {
	return b.w >= 0 && b.h >= 0 && b.w < max(f32) && b.h < max(f32)
}

// line_clip_box returns the box a .Line with stroke g is clipped to, before
// rotation. sx, sy are device pixels per canvas unit (zoom included).
line_clip_box :: proc(b: sdl.FRect, g: Graphic, sx, sy: f32) -> sdl.FRect {
	if b.w > 0 && b.h > 0 { return b }
	if g.stroke.a == 0 || !(g.stroke_width > 0) || g.stroke_width >= max(f32) { return b }
	box := b
	if box.w == 0 {
		half := g.stroke_width * sx * 0.5
		box.x -= half
		box.w = half * 2
	}
	if box.h == 0 {
		half := g.stroke_width * sy * 0.5
		box.y -= half
		box.h = half * 2
	}
	return box
}

// Level and upright lines are filled as whole-pixel rectangles rather than
// triangle geometry. Their stroke edges can sit exactly on pixel centres
// (an odd stroke width at 1x), where renderers' triangle fill rules differ:
// SDL's software rasterizer keeps such a row and OpenGL drops it. Each
// solid stroke or dash is snapped with the clip's pixel-centre rule
// (a pixel is painted when its centre lies in the band, its half-open
// edges rounded the same way canvas_clip_rect rounds them), so every
// renderer covers the same rows and columns and a dash is exactly the
// solid band over its length. Caps and dash phases are as in draw_line.

// line_is_axis reports whether an unrotated .Line in bounds b is drawn by
// draw_axis_line: zero width or zero height.
line_is_axis :: proc(b: sdl.FRect, angle: f32) -> bool {
	return angle == 0 && (b.w == 0 || b.h == 0)
}

// axis_span is the half-open run of device pixels whose centres lie in
// [lo, hi] (either order), rounded like canvas_clip_rect. Ends are clamped
// to +-2^24 pixels first, far past any clip, so a huge but finite line or
// cap converts to int safely.
@(private = "file")
axis_span :: proc(lo, hi: f32) -> (int, int) {
	LIMIT :: f32(1 << 24)
	a := int(math.ceil(clamp(min(lo, hi), -LIMIT, LIMIT) - 0.5))
	b := int(math.ceil(clamp(max(lo, hi), -LIMIT, LIMIT) - 0.5))
	return a, b
}

// axis_fill fills the device pixels whose centres lie in the along span
// [p0, p1] (either order) and the across span [c0, c1].
@(private = "file")
axis_fill :: proc(r: ^sdl.Renderer, level: bool, p0, p1, c0, c1: f32) {
	if math.is_nan(p0) || math.is_nan(p1) || math.is_nan(c0) || math.is_nan(c1) { return }
	a0, a1 := axis_span(p0, p1)
	k0, k1 := axis_span(c0, c1)
	if a1 <= a0 || k1 <= k0 { return }
	rect := level ? sdl.FRect{f32(a0), f32(k0), f32(a1 - a0), f32(k1 - k0)} : sdl.FRect{f32(k0), f32(a0), f32(k1 - k0), f32(a1 - a0)}
	sdl.RenderFillRect(r, &rect)
}

// draw_axis_line draws a level or upright line from a to z (device pixels).
draw_axis_line :: proc(r: ^sdl.Renderer, a, z: sdl.FPoint, g: Graphic, sx, sy: f32) {
	level := a.y == z.y // a point is drawn as a level line, like draw_line_segment
	s_along := level ? sx : sy
	s_across := level ? sy : sx
	start := level ? a.x : a.y
	end := level ? z.x : z.y
	centre := level ? a.y : a.x
	cap := g.stroke_width / 2 * s_along
	across := g.stroke_width / 2 * s_across
	dir: f32 = end >= start ? 1 : -1
	length := math.abs(end - start)
	sdl.SetRenderDrawColor(r, g.stroke.r, g.stroke.g, g.stroke.b, g.stroke.a)
	if pattern, dashed := dash_pattern(g, sx, sy); dashed && length > 0 && length < max(f32) {
		p := dash_bounded(pattern, length)
		count := dash_interval_count(p, length)
		for k in 0 ..< count {
			s0 := f32(k) * p.period
			s1 := min(s0 + p.dash, length)
			if s1 <= s0 { continue }
			e0 := k == 0 ? s0 - cap : s0
			e1 := s1 >= length ? s1 + cap : s1
			axis_fill(r, level, start + dir * e0, start + dir * e1, centre - across, centre + across)
		}
		return
	}
	axis_fill(r, level, start - dir * cap, end + dir * cap, centre - across, centre + across)
}

// host_resolve_line_extents fills frame.line_extents with the logical stroke
// half-width of level (zero-height) and upright (zero-width) .Line elements
// whose first transitioned Graphic paints a visible stroke (#335). For apps
// without such lines it allocates nothing; one pass over elements per rebuild
// when App.graphics is set, leaving frame.line_extents nil. Returns false on
// allocation failure.
@(private = "package")
host_resolve_line_extents :: proc(h: ^Host) -> bool {
	clear(&h.line_extents)
	h.frame.line_extents = nil
	h.driver_frame.line_extents = nil
	if len(h.app.graphics) == 0 {
		return true
	}
	hidden_popover_tail := h.popover.has_tail && !h.popover.shown
	for el, index in h.frame.elements {
		if el.window_overlay || el.kind != .Line {
			continue
		}
		if hidden_popover_tail && index >= h.popover.tail_start && index < h.popover.tail_end {
			continue
		}
		b := el.bounds
		if b.width > 0 && b.height > 0 {
			continue
		}
		if !line_draws_at({b.x, b.y, b.width, b.height}) {
			continue
		}
		el_opacity := transition_opacity_of(h, el.info.id)
		if el_opacity <= 0 {
			continue
		}
		g_raw: Graphic
		found := false
		for candidate in h.app.graphics {
			if candidate.id == el.info.id {
				g_raw = candidate
				found = true
				break
			}
		}
		if !found {
			continue
		}
		g := transition_graphic_of(h, el.info.id, g_raw, el_opacity)
		if g.stroke.a == 0 || !(g.stroke_width > 0) || g.stroke_width >= max(f32) {
			continue
		}
		ls := frame_canvas_scale(h.frame, el.zoomed)
		if !(ls > 0) || ls >= max(f32) {
			continue
		}
		half := g.stroke_width * ls * 0.5
		if !dagda.line_extent_valid(half) {
			continue
		}
		prev := len(h.line_extents)
		if n, err := append(&h.line_extents, dagda.Line_Extent{id = el.info.id, half_across = half}); err != nil || n != 1 || len(h.line_extents) != prev + 1 {
			clear(&h.line_extents)
			return false
		}
	}
	if len(h.line_extents) > 0 {
		h.frame.line_extents = h.line_extents[:]
		if len(h.driver_frame.elements) > 0 {
			h.driver_frame.line_extents = h.frame.line_extents
		}
	}
	return true
}
