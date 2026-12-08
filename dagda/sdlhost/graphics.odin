package sdlhost

import "core:c"
import "core:math"
import "dagda:dagda"
import sdl "vendor:sdl3"

// An entry styles the element with this ID. Colors are straight-alpha RGBA;
// a zero-alpha color omits that paint. Width and radius are in canvas units.
// For lines, endpoints are fractions of the element's bounds (0..1), so a
// resize moves the endpoints with the box. The stroke supplies the line color.
Graphic :: struct {
	id: dagda.Object_Id,
	fill, stroke: dagda.Color,
	stroke_width, corner_radius: f32,
	start, end: dagda.Point,
	image_id: u64,
	image_fit: enum {Stretch, Fit},
	// Optional dashed stroke (#240), appended after the pre-existing fields
	// so their order is unchanged. In canvas units along the contour (line
	// direction for .Line). Both must be > 0 and finite to dash; any other
	// value (zero, negative, NaN, Inf) keeps the solid stroke. Consumers
	// using positional Graphic literals must append two trailing zero
	// values (or switch to named fields); named literals are unaffected.
	dash_length, dash_gap: f32,
}

// --- Dashed strokes (#240) -------------------------------------------------
//
// The pattern starts at the contour start (top-left of a rectangle, the
// +x point of an ellipse, the start point of a line) and runs clockwise.
// Each phase is at least one device pixel, and the number of intervals per
// contour is capped, so tiny dash+gap values under any zoom or density
// stay bounded and legible instead of degenerating into unbounded work.
// A dash that would run past the end of a closed contour is truncated at
// the seam. When the stroke band collapses (stroke at least half the
// bounds in either dimension, or a zero-length line) the solid stroke is
// drawn, as it is for any invalid pattern.

DASH_MAX_INTERVALS :: 1024
DASH_MIN_PHASE_PX :: f32(1.0)

Dash_Pattern :: struct { dash, gap, period: f32 } // device pixels

dash_pattern :: proc(g: Graphic, sx, sy: f32) -> (Dash_Pattern, bool) {
	if g.stroke.a == 0 || !(g.stroke_width > 0) { return {}, false }
	if !(g.dash_length > 0) || !(g.dash_gap > 0) { return {}, false }
	if math.is_nan(g.dash_length) || math.is_inf(g.dash_length) ||
	   math.is_nan(g.dash_gap) || math.is_inf(g.dash_gap) { return {}, false }
	scale := (sx + sy) / 2
	if !(scale > 0) || math.is_nan(scale) || math.is_inf(scale) { return {}, false }
	// Clamp before summing: two huge-but-finite phases (or their scaled
	// product) must not overflow the period to Inf, which would make the
	// interval count zero and the stroke disappear. A dash clamped this
	// way still covers any real contour, so a huge dash on a short line
	// paints as one interval.
	dash := min(max(g.dash_length * scale, DASH_MIN_PHASE_PX), 1.5e38)
	gap := min(max(g.dash_gap * scale, DASH_MIN_PHASE_PX), 1.5e38)
	return {dash = dash, gap = gap, period = dash + gap}, true
}

// dash_bounded scales a pattern up proportionally when the contour would
// otherwise need more than DASH_MAX_INTERVALS intervals. The count is
// computed and bounded in f64 before any int conversion, and scaled
// phases are clamped finite, so no perimeter/period pair can overflow.
dash_bounded :: proc(p: Dash_Pattern, perimeter: f32) -> Dash_Pattern {
	if !(perimeter > 0) || p.period <= 0 { return p }
	count := dash_interval_count_f(p, perimeter)
	if count <= DASH_MAX_INTERVALS { return p }
	f := count / DASH_MAX_INTERVALS
	return {
		dash = f32(min(f64(p.dash) * f, 1.5e38)),
		gap = f32(min(f64(p.gap) * f, 1.5e38)),
		period = f32(min(f64(p.period) * f, 3e38)),
	}
}

dash_interval_count_f :: proc(p: Dash_Pattern, perimeter: f32) -> f64 {
	if !(perimeter > 0) || p.period <= 0 { return 0 }
	return math.ceil(f64(perimeter) / f64(p.period))
}

// dash_interval_count is the number of intervals a renderer will draw:
// at most DASH_MAX_INTERVALS, and zero for a non-finite or empty contour
// (whose stroke falls back to solid). The unbounded count lives in
// dash_interval_count_f and is only used to rescale patterns.
dash_interval_count :: proc(p: Dash_Pattern, perimeter: f32) -> int {
	if math.is_nan(perimeter) || math.is_inf(perimeter) { return 0 }
	count := dash_interval_count_f(p, perimeter)
	if count >= DASH_MAX_INTERVALS { return DASH_MAX_INTERVALS }
	return int(count)
}

@(private = "file")
dash_emit_quad :: proc(r: ^sdl.Renderer, o0, o1, i1, i0: sdl.FPoint, color: sdl.FColor) {
	verts := [?]sdl.Vertex{
		{position = o0, color = color}, {position = o1, color = color},
		{position = i1, color = color}, {position = i0, color = color},
	}
	indices := [?]c.int{0, 1, 2, 0, 2, 3}
	sdl.RenderGeometry(r, nil, raw_data(verts[:]), len(verts), raw_data(indices[:]), len(indices))
}

@(private = "file")
dash_lerp :: proc(a, b: sdl.FPoint, t: f32) -> sdl.FPoint {
	return {a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t}
}

// dash_seg_len is sqrt(dx*dx + dy*dy) computed without squaring overflow;
// the result may still be non-finite for huge coordinates, which callers
// treat as unusable geometry.
@(private = "file")
dash_seg_len :: proc(dx, dy: f32) -> f32 {
	ax, ay := math.abs(dx), math.abs(dy)
	hi := max(ax, ay)
	if hi == 0 { return 0 }
	lo := min(ax, ay) / hi
	return hi * math.sqrt(1 + lo * lo)
}

// dash_band_perimeter returns the closed contour length when it is finite
// and positive and both polylines align; otherwise ok is false and the
// caller draws the solid stroke instead.
dash_band_perimeter :: proc(outer, inner: []sdl.FPoint) -> (perimeter: f32, cum: [256]f32, ok: bool) {
	n := len(outer)
	if n < 2 || len(inner) != n || n + 1 > len(cum) { return 0, cum, false }
	for i in 0 ..< n {
		a, b := outer[i], outer[(i + 1) % n]
		cum[i + 1] = cum[i] + dash_seg_len(b.x - a.x, b.y - a.y)
	}
	perimeter = cum[n]
	if !(perimeter > 0) || math.is_nan(perimeter) || math.is_inf(perimeter) {
		return 0, cum, false
	}
	return perimeter, cum, true
}

// draw_dash_band paints the on-intervals of pattern between aligned outer
// and inner closed polylines. Points are in device coordinates; interval
// boundaries interpolate both polylines at the same arc fraction, so the
// band follows corners without gaps or overlaps. It paints nothing and
// returns false on non-finite or misaligned geometry (callers fall back
// to the solid stroke), and never iterates more than
// DASH_MAX_INTERVALS intervals.
draw_dash_band :: proc(r: ^sdl.Renderer, outer, inner: []sdl.FPoint, pattern: Dash_Pattern, color: sdl.FColor) -> bool {
	perimeter, cum, ok := dash_band_perimeter(outer, inner)
	if !ok { return false }
	n := len(outer)
	p := dash_bounded(pattern, perimeter)
	count := min(dash_interval_count(p, perimeter), DASH_MAX_INTERVALS)
	for k in 0 ..< count {
		s0 := f32(k) * p.period
		s1 := min(s0 + p.dash, perimeter)
		if s1 <= s0 { continue }
		for i in 0 ..< n {
			a0, a1 := cum[i], cum[i + 1]
			if a1 <= s0 || a0 >= s1 || a1 <= a0 { continue }
			lo, hi := max(s0, a0), min(s1, a1)
			t0, t1 := (lo - a0) / (a1 - a0), (hi - a0) / (a1 - a0)
			j := (i + 1) % n
			dash_emit_quad(r,
				dash_lerp(outer[i], outer[j], t0), dash_lerp(outer[i], outer[j], t1),
				dash_lerp(inner[i], inner[j], t1), dash_lerp(inner[i], inner[j], t0), color)
		}
	}
	return true
}


rounded_rect_points :: proc(b: sdl.FRect, rx, ry: f32, points: ^[192]sdl.FPoint) -> []sdl.FPoint {
	// Fixed sampling for every radius (including a square inner contour
	// under a rounded outer one, e.g. radius 2 with stroke 4): the outer
	// and inner calls always return the same count, so the dash band
	// aligns. Duplicate points on degenerate arcs make zero-length
	// segments, which draw_dash_band skips.
	STEPS :: 8
	n := 0
	append_raw :: proc(points: ^[192]sdl.FPoint, n: ^int, p: sdl.FPoint) {
		if n^ < len(points) { points[n^] = p; n^ += 1 }
	}
	append_raw(points, &n, {b.x + rx, b.y})
	append_raw(points, &n, {b.x + b.w - rx, b.y})
	corners := [4][3]f32{
		{b.x + b.w - rx, b.y + ry, -90},
		{b.x + b.w - rx, b.y + b.h - ry, 0},
		{b.x + rx, b.y + b.h - ry, 90},
		{b.x + rx, b.y + ry, 180},
	}
	edges := [4]sdl.FPoint{
		{b.x + b.w, b.y + b.h - ry}, {b.x + rx, b.y + b.h}, {b.x, b.y + ry}, {b.x + rx, b.y},
	}
	for corner, ci in corners {
		for step in 1 ..= STEPS {
			t := (corner.z + 90 * f32(step) / STEPS) * math.PI / 180
			append_raw(points, &n, {corner.x + rx * math.cos(t), corner.y + ry * math.sin(t)})
		}
		append_raw(points, &n, edges[ci])
	}
	return points[:n]
}

ellipse_points :: proc(b: sdl.FRect, rx, ry: f32, points: ^[192]sdl.FPoint) -> []sdl.FPoint {
	SEGS :: 64
	n := 0
	cx, cy := b.x + b.w / 2, b.y + b.h / 2
	for i in 0 ..< SEGS {
		t := f32(i) * (2 * math.PI / SEGS)
		// No dedup: even a very thin ellipse keeps all SEGS points in both
		// contours, so outer and inner counts always pair.
		if n < len(points) { points[n] = {cx + rx * math.cos(t), cy + ry * math.sin(t)}; n += 1 }
	}
	return points[:n]
}

// Horizontal inset of one side of an elliptical corner at a pixel center.
// A full ellipse is the same contour with radii equal to half the bounds.
corner_inset :: proc(y, height, rx, ry: f32) -> f32 {
	if rx <= 0 || ry <= 0 { return 0 }
	dy := max(0, ry - min(y, height-y)) / ry
	return rx * (1 - math.sqrt(max(0, 1 - dy*dy)))
}

paint_span :: proc(r: ^sdl.Renderer, y, left, right: f32, color: dagda.Color) {
	x0 := math.ceil(left - 0.5)
	x1 := math.ceil(right - 0.5)
	if x1 <= x0 || color.a == 0 { return }
	sdl.SetRenderDrawColor(r, color.r, color.g, color.b, color.a)
	row := sdl.FRect{x0, y, x1-x0, 1}
	sdl.RenderFillRect(r, &row)
}

draw_contour :: proc(r: ^sdl.Renderer, bounds: sdl.FRect, g: Graphic, ellipse: bool, sx, sy: f32, clip: sdl.Rect) {
	b := bounds
	rows := clip
	if g.stroke.a == 0 && g.fill.a == 0 { return }
	if !ellipse && !(g.corner_radius > 0) && (g.stroke.a == 0 || !(g.stroke_width > 0)) {
		sdl.SetRenderDrawColor(r, g.fill.r, g.fill.g, g.fill.b, g.fill.a)
		sdl.RenderFillRect(r, &b)
		return
	}
	if ellipse && g.corner_radius > 0 {
		// A positive radius caps the minor semi-axis, keeping the aspect ratio.
		factor := min(1, 2*g.corner_radius / min(b.w/sx, b.h/sy))
		b.w *= factor
		b.h *= factor
		b.x += (bounds.w-b.w)/2
		b.y += (bounds.h-b.h)/2
		rows = intersect_sdl_rect(rows, canvas_clip_rect(b))
	}
	rx := clamp(g.corner_radius*sx, 0, b.w/2)
	ry := clamp(g.corner_radius*sy, 0, b.h/2)
	if ellipse { rx, ry = b.w/2, b.h/2 }
	stroke := g.stroke.a > 0 ? max(0, g.stroke_width) : 0
	dx, dy := min(b.w/2, stroke*sx), min(b.h/2, stroke*sy)
	if pattern, dashed := dash_pattern(g, sx, sy); dashed && dx < b.w/2 && dy < b.h/2 {
		// Strokes thinner than one device pixel still paint: the dashed
		// band is at least one device pixel thick (the solid scanline
		// stroke likewise paints whole pixels for sub-pixel widths).
		bx := dx < 1 ? min(1, b.w/2) : dx
		by := dy < 1 ? min(1, b.h/2) : dy
		outer_buf, inner_buf: [192]sdl.FPoint
		outer, inner: []sdl.FPoint
		if ellipse {
			outer = ellipse_points(b, b.w/2, b.h/2, &outer_buf)
			inner = ellipse_points(b, max(0, b.w/2-bx), max(0, b.h/2-by), &inner_buf)
		} else {
			outer = rounded_rect_points(b, rx, ry, &outer_buf)
			inner = rounded_rect_points({b.x + bx, b.y + by, b.w - 2*bx, b.h - 2*by}, max(0, rx-bx), max(0, ry-by), &inner_buf)
		}
		if _, _, viable := dash_band_perimeter(outer, inner); viable {
			// Paint the full filled contour under the dashed stroke, as
			// the rotated geometry path does, so an off dash on any
			// border (top included) shows the fill — and a transparent
			// fill (paint_span with a=0) still reveals the backdrop.
			if g.fill.a > 0 {
				for iy in rows.y ..< rows.y + rows.h {
					y := f32(iy)
					local_y := y + 0.5 - b.y
					inset := corner_inset(local_y, b.h, rx, ry)
					paint_span(r, y, b.x + inset, b.x + b.w - inset, g.fill)
				}
			}
			draw_dash_band(r, outer, inner, pattern, to_fcolor(g.stroke))
			return
		}
		// Non-finite or mismatched contour geometry falls through to the
		// solid stroke.
	}
	for iy in rows.y ..< rows.y + rows.h {
		y := f32(iy)
		local_y := y + 0.5 - b.y
		inset := corner_inset(local_y, b.h, rx, ry)
		left, right := b.x + inset, b.x + b.w - inset
		if dx >= b.w/2 || local_y < dy || local_y >= b.h-dy {
			paint_span(r, y, left, right, g.stroke)
			continue
		}
		inner := dx + corner_inset(local_y-dy, b.h-2*dy, max(0,rx-dx), max(0,ry-dy))
		inner_left, inner_right := b.x + inner, b.x + b.w - inner
		paint_span(r, y, left, inner_left, g.stroke)
		paint_span(r, y, inner_left, inner_right, g.fill)
		paint_span(r, y, inner_right, right, g.stroke)
	}
}

@(private = "file")
rotate_fpoint :: proc(p, center: sdl.FPoint, cs, sn: f32) -> sdl.FPoint {
	dx := p.x - center.x
	dy := p.y - center.y
	return {center.x + dx * cs - dy * sn, center.y + dx * sn + dy * cs}
}

@(private = "file")
to_fcolor :: proc(col: dagda.Color) -> sdl.FColor {
	return {f32(col.r) / 255, f32(col.g) / 255, f32(col.b) / 255, f32(col.a) / 255}
}

draw_rotated_rect :: proc(r: ^sdl.Renderer, b: sdl.FRect, g: Graphic, sx, sy, angle: f32) {
	rad := angle * (math.PI / 180.0)
	cs := math.cos(rad)
	sn := math.sin(rad)
	center := sdl.FPoint{b.x + b.w * 0.5, b.y + b.h * 0.5}
	outer := [4]sdl.FPoint{
		rotate_fpoint({b.x, b.y}, center, cs, sn),
		rotate_fpoint({b.x + b.w, b.y}, center, cs, sn),
		rotate_fpoint({b.x + b.w, b.y + b.h}, center, cs, sn),
		rotate_fpoint({b.x, b.y + b.h}, center, cs, sn),
	}
	if g.fill.a > 0 {
		fc := to_fcolor(g.fill)
		verts := [4]sdl.Vertex{
			{position = outer[0], color = fc},
			{position = outer[1], color = fc},
			{position = outer[2], color = fc},
			{position = outer[3], color = fc},
		}
		indices := [6]c.int{0, 1, 2, 0, 2, 3}
		sdl.RenderGeometry(r, nil, raw_data(verts[:]), len(verts), raw_data(indices[:]), len(indices))
	}
	if g.stroke.a > 0 && g.stroke_width > 0 {
		dx := min(b.w * 0.5, g.stroke_width * sx)
		dy := min(b.h * 0.5, g.stroke_width * sy)
		inner := [4]sdl.FPoint{
			rotate_fpoint({b.x + dx, b.y + dy}, center, cs, sn),
			rotate_fpoint({b.x + b.w - dx, b.y + dy}, center, cs, sn),
			rotate_fpoint({b.x + b.w - dx, b.y + b.h - dy}, center, cs, sn),
			rotate_fpoint({b.x + dx, b.y + b.h - dy}, center, cs, sn),
		}
		sc := to_fcolor(g.stroke)
		if pattern, dashed := dash_pattern(g, sx, sy); dashed && dx < b.w * 0.5 && dy < b.h * 0.5 {
			bx := dx < 1 ? min(1, b.w * 0.5) : dx
			by := dy < 1 ? min(1, b.h * 0.5) : dy
			band_inner := [4]sdl.FPoint{
				rotate_fpoint({b.x + bx, b.y + by}, center, cs, sn),
				rotate_fpoint({b.x + b.w - bx, b.y + by}, center, cs, sn),
				rotate_fpoint({b.x + b.w - bx, b.y + b.h - by}, center, cs, sn),
				rotate_fpoint({b.x + bx, b.y + b.h - by}, center, cs, sn),
			}
			if draw_dash_band(r, outer[:], band_inner[:], pattern, sc) {
				return
			}
		}
		verts := [8]sdl.Vertex{
			{position = outer[0], color = sc}, {position = outer[1], color = sc},
			{position = outer[2], color = sc}, {position = outer[3], color = sc},
			{position = inner[0], color = sc}, {position = inner[1], color = sc},
			{position = inner[2], color = sc}, {position = inner[3], color = sc},
		}
		indices := [24]c.int{
			0, 1, 5, 0, 5, 4,
			1, 2, 6, 1, 6, 5,
			2, 3, 7, 2, 7, 6,
			3, 0, 4, 3, 4, 7,
		}
		sdl.RenderGeometry(r, nil, raw_data(verts[:]), len(verts), raw_data(indices[:]), len(indices))
	}
}

draw_rotated_ellipse :: proc(r: ^sdl.Renderer, b: sdl.FRect, g: Graphic, sx, sy, angle: f32) {
	SEGS :: 48
	rad := angle * (math.PI / 180.0)
	cs := math.cos(rad)
	sn := math.sin(rad)
	center := sdl.FPoint{b.x + b.w * 0.5, b.y + b.h * 0.5}
	rx := b.w * 0.5
	ry := b.h * 0.5
	outer: [SEGS]sdl.FPoint
	for i in 0 ..< SEGS {
		t := f32(i) * (2.0 * math.PI / f32(SEGS))
		p := sdl.FPoint{center.x + rx * math.cos(t), center.y + ry * math.sin(t)}
		outer[i] = rotate_fpoint(p, center, cs, sn)
	}
	if g.fill.a > 0 {
		fc := to_fcolor(g.fill)
		verts: [SEGS + 1]sdl.Vertex
		verts[0] = {position = center, color = fc}
		for i in 0 ..< SEGS {
			verts[i + 1] = {position = outer[i], color = fc}
		}
		indices: [SEGS * 3]c.int
		for i in 0 ..< SEGS {
			next := (i + 1) % SEGS
			indices[i * 3 + 0] = 0
			indices[i * 3 + 1] = c.int(i + 1)
			indices[i * 3 + 2] = c.int(next + 1)
		}
		sdl.RenderGeometry(r, nil, raw_data(verts[:]), len(verts), raw_data(indices[:]), len(indices))
	}
	if g.stroke.a > 0 && g.stroke_width > 0 {
		dx := min(rx, g.stroke_width * sx)
		dy := min(ry, g.stroke_width * sy)
		irx := max(f32(0), rx - dx)
		iry := max(f32(0), ry - dy)
		sc := to_fcolor(g.stroke)
		if pattern, dashed := dash_pattern(g, sx, sy); dashed && irx > 0 && iry > 0 {
			bx := dx < 1 ? min(1, rx) : dx
			by := dy < 1 ? min(1, ry) : dy
			inner_pts: [SEGS]sdl.FPoint
			for i in 0 ..< SEGS {
				t := f32(i) * (2.0 * math.PI / f32(SEGS))
				inner_pts[i] = rotate_fpoint({center.x + max(0, rx-bx) * math.cos(t), center.y + max(0, ry-by) * math.sin(t)}, center, cs, sn)
			}
			if draw_dash_band(r, outer[:], inner_pts[:], pattern, sc) {
				return
			}
		}
		verts: [SEGS * 2]sdl.Vertex
		for i in 0 ..< SEGS {
			t := f32(i) * (2.0 * math.PI / f32(SEGS))
			ip := rotate_fpoint({center.x + irx * math.cos(t), center.y + iry * math.sin(t)}, center, cs, sn)
			verts[i] = {position = outer[i], color = sc}
			verts[SEGS + i] = {position = ip, color = sc}
		}
		indices: [SEGS * 6]c.int
		for i in 0 ..< SEGS {
			next := (i + 1) % SEGS
			o0, o1 := c.int(i), c.int(next)
			i0, i1 := c.int(SEGS + i), c.int(SEGS + next)
			indices[i * 6 + 0] = o0
			indices[i * 6 + 1] = o1
			indices[i * 6 + 2] = i1
			indices[i * 6 + 3] = o0
			indices[i * 6 + 4] = i1
			indices[i * 6 + 5] = i0
		}
		sdl.RenderGeometry(r, nil, raw_data(verts[:]), len(verts), raw_data(indices[:]), len(indices))
	}
}

@(private = "file")
draw_line_segment :: proc(r: ^sdl.Renderer, a0, z0: sdl.FPoint, g: Graphic, sx, sy: f32, extend_start, extend_end: bool) {
	a, z := a0, z0
	vx, vy := (z.x - a.x) / sx, (z.y - a.y) / sy
	length := math.sqrt(vx * vx + vy * vy)
	// Square caps include the endpoints, including a zero-length segment.
	ux, uy: f32 = 1, 0
	if length > 0 { ux, uy = vx / length, vy / length }
	half := g.stroke_width / 2
	nx, ny := -uy * half * sx, ux * half * sy
	if extend_start { a.x -= ux * half * sx; a.y -= uy * half * sy }
	if extend_end { z.x += ux * half * sx; z.y += uy * half * sy }
	color := sdl.FColor{f32(g.stroke.r) / 255, f32(g.stroke.g) / 255, f32(g.stroke.b) / 255, f32(g.stroke.a) / 255}
	verts := [?]sdl.Vertex{
		{position = {a.x + nx, a.y + ny}, color = color}, {position = {z.x + nx, z.y + ny}, color = color},
		{position = {z.x - nx, z.y - ny}, color = color}, {position = {a.x - nx, a.y - ny}, color = color},
	}
	indices := [?]c.int{0, 1, 2, 0, 2, 3}
	sdl.RenderGeometry(r, nil, raw_data(verts[:]), len(verts), raw_data(indices[:]), len(indices))
}

@(private = "package")
draw_line_segment_pub :: proc(r: ^sdl.Renderer, a0, z0: sdl.FPoint, g: Graphic, sx, sy: f32, extend_start, extend_end: bool) {
	draw_line_segment(r, a0, z0, g, sx, sy, extend_start, extend_end)
}

draw_line :: proc(r: ^sdl.Renderer, b: sdl.FRect, g: Graphic, sx, sy: f32, angle: f32 = 0) {
	if g.stroke.a == 0 || !(g.stroke_width > 0) { return }
	a := sdl.FPoint{b.x + b.w * g.start.x, b.y + b.h * g.start.y}
	z := sdl.FPoint{b.x + b.w * g.end.x, b.y + b.h * g.end.y}
	if angle != 0 {
		rad := angle * (math.PI / 180.0)
		cs := math.cos(rad)
		sn := math.sin(rad)
		center := sdl.FPoint{b.x + b.w * 0.5, b.y + b.h * 0.5}
		a = rotate_fpoint(a, center, cs, sn)
		z = rotate_fpoint(z, center, cs, sn)
	}
	if pattern, dashed := dash_pattern(g, sx, sy); dashed {
		dx, dy := z.x - a.x, z.y - a.y
		length := dash_seg_len(dx, dy)
		if length > 0 && !math.is_nan(length) && !math.is_inf(length) {
			// On-intervals along the line; the first and last dashes keep
			// the solid line's square endpoint caps, interior dashes are
			// butt-capped so the gap stays a gap.
			p := dash_bounded(pattern, length)
			count := dash_interval_count(p, length)
			ux, uy := dx / length, dy / length
			for k in 0 ..< count {
				s0 := f32(k) * p.period
				s1 := min(s0 + p.dash, length)
				if s1 <= s0 { continue }
				draw_line_segment(r,
					{a.x + ux * s0, a.y + uy * s0}, {a.x + ux * s1, a.y + uy * s1},
					g, sx, sy, k == 0, s1 >= length)
			}
			return
		}
		// A zero-length line falls through to the solid square-cap dot.
	}
	draw_line_segment(r, a, z, g, sx, sy, true, true)
}
// graphic_stroke_for reports whether the app gave this element a Graphic
// stroke. Host-drawn .Frame decorations use it to opt into graphic
// (dashed) strokes; without one they keep their decoration colours.
graphic_stroke_for :: proc(h: ^Host, id: dagda.Object_Id) -> bool {
	for g in h.app.graphics {
		if g.id == id && g.stroke.a > 0 && g.stroke_width > 0 { return true }
	}
	return false
}

graphic_draw :: proc(h: ^Host, el: dagda.Resolved_Element, b: sdl.FRect, sx, sy: f32, opacity: f32 = 1) {
	if !(b.w > 0 && b.h > 0) || opacity <= 0 { return }
	angle := dagda.rotation_of(h.frame, el.info.id)
	grad, has_grad := dagda.gradient_of(h.frame, el.info.id)
	g_raw: Graphic
	has_graphic := false
	for candidate in h.app.graphics {
		if candidate.id == el.info.id {
			g_raw = candidate
			has_graphic = true
			break
		}
	}
	if !has_graphic && !has_grad {
		return
	}
	g := has_graphic ? transition_graphic_of(h, el.info.id, g_raw, opacity) : Graphic{id = el.info.id}
	r := h.renderer
	if el.kind == .Image {
		if has_graphic {
			draw_image(h, g, b, sx, sy, angle, opacity)
		}
		return
	}
	// Bound raster work to visible pixels; expand clip to rotated AABB when rotated.
	clip_box := b
	if angle != 0 {
		aabb := dagda.rotated_aabb({b.x, b.y, b.w, b.h}, angle)
		clip_box = {aabb.x, aabb.y, aabb.width, aabb.height}
	}
	clip := intersect_sdl_rect(canvas_clip_rect(clip_box), canvas_clip_rect({0,0,h.viewport.width*sx,h.viewport.height*sy}))
	previous: sdl.Rect
	had_clip := sdl.RenderClipEnabled(r)
	if had_clip {
		sdl.GetRenderClipRect(r, &previous)
		clip = intersect_sdl_rect(clip, previous)
	}
	if clip.w <= 0 || clip.h <= 0 { return }
	sdl.SetRenderClipRect(r, &clip)
	defer text_box_pop_clip(r, previous, had_clip)
	old_blend: sdl.BlendMode
	sdl.GetRenderDrawBlendMode(r, &old_blend)
	sdl.SetRenderDrawBlendMode(r, sdl.BLENDMODE_BLEND)
	defer sdl.SetRenderDrawBlendMode(r, old_blend)
	scale := frame_canvas_scale(h.frame, el.zoomed)
	if el.kind == .Line {
		if has_graphic {
			draw_line(r, b, g, scale*sx, scale*sy, angle)
		}
		return
	}
	if el.kind == .Path {
		path_pts, has_pts := path_points_for(h, el.info.id)
		if !has_pts {
			return
		}
		if has_grad {
			_ = draw_gradient_fill(h, el, b, grad, 0, path_pts, scale*sx, scale*sy, angle, opacity, clip)
		} else if g.fill.a > 0 {
			draw_path_solid(r, b, g.fill, path_pts, angle, clip)
		}
		if g.stroke.a > 0 && g.stroke_width > 0 {
			draw_path_stroke(r, b, g, path_pts, scale*sx, scale*sy, angle)
		}
		return
	}
	if has_grad {
		_ = draw_gradient_fill(h, el, b, grad, g.corner_radius, nil, scale*sx, scale*sy, angle, opacity, clip)
		if g.stroke.a > 0 && g.stroke_width > 0 {
			g_stroke := g
			g_stroke.fill = {}
			if angle != 0 {
				if el.kind == .Ellipse {
					draw_rotated_ellipse(r, b, g_stroke, scale*sx, scale*sy, angle)
				} else {
					draw_rotated_rect(r, b, g_stroke, scale*sx, scale*sy, angle)
				}
			} else {
				draw_contour(r, b, g_stroke, el.kind == .Ellipse, scale*sx, scale*sy, clip)
			}
		}
		return
	}
	if angle != 0 {
		if el.kind == .Ellipse {
			draw_rotated_ellipse(r, b, g, scale*sx, scale*sy, angle)
		} else {
			draw_rotated_rect(r, b, g, scale*sx, scale*sy, angle)
		}
	} else {
		draw_contour(r, b, g, el.kind == .Ellipse, scale*sx, scale*sy, clip)
	}
}
