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
	image_fit: enum {Stretch, Fit, Tile, Nine_Slice, Cover}, // Cover: #343
	// Optional dashed stroke (#240), appended after the pre-existing fields
	// so their order is unchanged. In canvas units along the contour (line
	// direction for .Line). Both must be > 0 and finite to dash; any other
	// value (zero, negative, NaN, Inf) keeps the solid stroke. Consumers
	// using positional Graphic literals must append two trailing zero
	// values and a trailing nil for surface (or switch to named fields);
	// named literals are unaffected.
	dash_length, dash_gap: f32,
	// Optional drop shadow (#310), appended last; see dagda.Shadow. In
	// canvas units, painted beneath the shape (rectangle, rounded
	// rectangle, ellipse, path or image bounds) and turned with its
	// rotation. The zero value (alpha 0) paints no shadow.
	shadow: dagda.Shadow,
	// Tile and nine-slice image fills (#311), appended at the end so the
	// order above is unchanged. slice_* are nine-slice insets in image pixels (see
	// Image_Source.scale); zero insets keep a plain stretch of the centre.
	// slice_tile_center tiles the nine-slice centre at natural size instead
	// of stretching it; edges always stretch along their one axis. Named
	// literals are unaffected; positional literals append five zero values.
	slice_left, slice_top, slice_right, slice_bottom: f32,
	slice_tile_center: bool,
	// Optional surface fill (#312). Nil keeps fill and any element gradient.
	// Lines and images ignore it. A set surface replaces both.
	surface: Maybe(dagda.Surface),
	// Optional monochrome colour override for SVG icons (#344), appended at
	// the end. Zero alpha leaves the SVG's own colours (or Image_Source.tint).
	image_tint: dagda.Color,
	// Corner curve style for rounded rectangles (#441), appended last.
	// .Circular keeps quarter-ellipse arcs; .Continuous draws G² squircle corners.
	corner_style: dagda.Corner_Style,
	// Optional in-window backdrop blur (#443). When surface.backdrop_blur is
	// also set, the surface's backdrop_blur takes precedence.
	backdrop_blur: Maybe(dagda.Backdrop_Blur),
	// Pointer state from another element, appended last. While the element
	// state_of is hovered (or pressed), hover_* (pressed_*) replace fill and
	// stroke; nil keeps the resting colour. This lets the parts of a
	// control (a checkbox's box, a switch's track) answer the pointer over
	// the control's own hit area. state_of 0 follows nothing.
	state_of:                   dagda.Object_Id,
	hover_fill, hover_stroke:     Maybe(dagda.Color),
	pressed_fill, pressed_stroke: Maybe(dagda.Color),
}

// graphic_apply_state swaps in g's hover or pressed colours while the element
// it follows (g.state_of) is hovered or pressed.
@(private = "package")
graphic_apply_state :: proc(h: ^Host, g: Graphic) -> Graphic {
	if g.state_of == 0 {
		return g
	}
	out := g
	pressed := (h.has_pressed && h.pressed_id == g.state_of) ||
	           (h.focus.has_space_pending && h.focus.space_pending_id == g.state_of)
	hovered := h.has_hovered && h.hovered_id == g.state_of
	if pressed {
		if c, ok := g.pressed_fill.?; ok { out.fill = c } else if c, ok := g.hover_fill.?; ok { out.fill = c }
		if c, ok := g.pressed_stroke.?; ok { out.stroke = c } else if c, ok := g.hover_stroke.?; ok { out.stroke = c }
	} else if hovered {
		if c, ok := g.hover_fill.?; ok { out.fill = c }
		if c, ok := g.hover_stroke.?; ok { out.stroke = c }
	}
	return out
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


rounded_rect_points :: proc(b: sdl.FRect, rx, ry: f32, points: ^[192]sdl.FPoint, corner_style: dagda.Corner_Style = .Circular) -> []sdl.FPoint {
	// Fixed sampling per corner style for every radius (including a square
	// inner contour under a rounded outer one): outer and inner calls share a
	// corner style so counts always match for draw_dash_band. Circular keeps
	// the original 8 steps so default dashed strokes stay byte-identical;
	// Continuous uses 12 steps for smooth superellipse bends.
	steps := corner_style == .Continuous ? 12 : 8
	n := 0
	append_raw :: proc(points: ^[192]sdl.FPoint, n: ^int, p: sdl.FPoint) {
		if n^ < len(points) { points[n^] = p; n^ += 1 }
	}
	sx := dagda.corner_style_reach(rx, b.w, corner_style)
	sy := dagda.corner_style_reach(ry, b.h, corner_style)
	append_raw(points, &n, {b.x + sx, b.y})
	append_raw(points, &n, {b.x + b.w - sx, b.y})
	corners := [4][3]f32{
		{b.x + b.w - sx, b.y + sy, -90},
		{b.x + b.w - sx, b.y + b.h - sy, 0},
		{b.x + sx, b.y + b.h - sy, 90},
		{b.x + sx, b.y + sy, 180},
	}
	edges := [4]sdl.FPoint{
		{b.x + b.w, b.y + b.h - sy}, {b.x + sx, b.y + b.h}, {b.x, b.y + sy}, {b.x + sx, b.y},
	}
	for corner, ci in corners {
		for step in 1 ..= steps {
			t := (corner.z + 90 * f32(step) / f32(steps)) * math.PI / 180
			ct := math.cos(t)
			st := math.sin(t)
			if corner_style == .Continuous {
				// Exact n = 4 superellipse: |x|^4 + |y|^4 = 1 via radial
				// projection (ct, st) / (ct^4 + st^4)^(1/4), which distributes
				// vertices evenly around the corner bend and tangent joins.
				c2 := ct * ct
				s2 := st * st
				inv := 1 / math.sqrt(math.sqrt(c2 * c2 + s2 * s2))
				ct *= inv
				st *= inv
			}
			append_raw(points, &n, {corner.x + sx * ct, corner.y + sy * st})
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

// Horizontal inset of one side of a rounded corner at a pixel center.
// A full ellipse is the same contour with radii equal to half the bounds.
// When corner_style is .Continuous, uses a G² curvature-continuous n = 4
// superellipse with tangent reach scaled by CONTINUOUS_CORNER_SMOOTHING (#441).
corner_inset :: proc(y, height, rx, ry: f32, width: f32 = 0, corner_style: dagda.Corner_Style = .Circular) -> f32 {
	if rx <= 0 || ry <= 0 { return 0 }
	if corner_style == .Continuous {
		sx := width > 0 ? dagda.corner_style_reach(rx, width, .Continuous) : rx * dagda.CONTINUOUS_CORNER_SMOOTHING
		sy := dagda.corner_style_reach(ry, height, .Continuous)
		if sx <= 0 || sy <= 0 { return 0 }
		dy := max(0, sy - min(y, height - y)) / sy
		if dy <= 0 { return 0 }
		dy2 := dy * dy
		return sx * (1 - math.sqrt(math.sqrt(max(0, 1 - dy2 * dy2))))
	}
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

// --- Anti-aliased contour rows (#300) ---------------------------------------
//
// draw_contour fills a rounded rectangle or ellipse one device row at a
// time. Every pixel gets the fraction of its area inside the outer contour
// (co) and inside the inner, stroke-free contour (ci): horizontally exact,
// vertically sampled at CONTOUR_SUBROWS lines per row. Pixels covered on
// every sample line are painted as solid spans in exactly the fill or stroke
// colour; the rest (the edge pixels) blend stroke over (co-ci) of the pixel
// and fill over ci of it with the background, so a curved or fractional edge
// shades smoothly instead of stepping between whole pixels.

CONTOUR_SUBROWS :: 16
CONTOUR_FRACTION :: 1024

// canvas_outer_rect is every device pixel that b touches at all, where
// canvas_clip_rect keeps only pixels whose centres lie inside b. Anti-aliased
// contours clip to it so that an edge pixel less than half covered still
// gets its share.
canvas_outer_rect :: proc(b: sdl.FRect) -> sdl.Rect {
	x0 := c.int(math.floor(b.x))
	y0 := c.int(math.floor(b.y))
	x1 := c.int(math.ceil(b.x + b.w))
	y1 := c.int(math.ceil(b.y + b.h))
	return {x = x0, y = y0, w = max(x1 - x0, 0), h = max(y1 - y0, 0)}
}

// Horizontal extent of a rounded contour (corner radii rx, ry) on the line
// local_y below its top; ok is false when the line misses the contour.
contour_extent :: proc(local_y, x, w, h, rx, ry: f32, corner_style: dagda.Corner_Style = .Circular) -> (left, right: f32, ok: bool) {
	if !(w > 0) || !(h > 0) || local_y < 0 || local_y >= h { return 0, 0, false }
	inset := corner_inset(local_y, h, rx, ry, w, corner_style)
	if inset * 2 >= w { return 0, 0, false }
	return x + inset, x + w - inset, true
}

// Area of the device pixel column [px, px+1) covered by [left, right) on one
// sample line.
@(private = "file")
span_overlap :: proc(left, right, px: f32) -> f32 {
	return max(0, min(right, px + 1) - max(left, px))
}

Contour_Row :: struct {
	outer_l, outer_r, inner_l, inner_r: [CONTOUR_SUBROWS]f32,
	outer_ok, inner_ok:                 [CONTOUR_SUBROWS]bool,
	// Every sample line has the same extents, so only line 0 is filled in
	// (a row on the straight sides of a rounded rectangle).
	uniform:                            bool,
}

// contour_row_coverage reports the fraction of pixel px inside the outer
// contour and inside the inner contour for one sampled row.
contour_row_coverage :: proc(row: ^Contour_Row, px: f32) -> (co, ci: f32) {
	if row.uniform {
		if row.outer_ok[0] { co = span_overlap(row.outer_l[0], row.outer_r[0], px) }
		if row.inner_ok[0] { ci = span_overlap(row.inner_l[0], row.inner_r[0], px) }
		return
	}
	for k in 0 ..< CONTOUR_SUBROWS {
		if row.outer_ok[k] { co += span_overlap(row.outer_l[k], row.outer_r[k], px) }
		if row.inner_ok[k] { ci += span_overlap(row.inner_l[k], row.inner_r[k], px) }
	}
	return co / CONTOUR_SUBROWS, ci / CONTOUR_SUBROWS
}

// contour_edge_color is what one partially covered pixel paints: stroke over
// (co - ci) of the pixel and fill over ci, as a colour and an alpha that a
// blended draw composites over the background.
contour_edge_color :: proc(co, ci: f32, fill, stroke: dagda.Color) -> (dagda.Color, bool) {
	ws := max(0, co - ci) * f32(stroke.a) / 255
	wf := max(0, ci) * f32(fill.a) / 255
	alpha := ws + wf
	if alpha <= 0 { return {}, false }
	mix :: proc(s, f: u8, ws, wf, alpha: f32) -> u8 {
		return u8(clamp(math.round((f32(s) * ws + f32(f) * wf) / alpha), 0, 255))
	}
	a := u8(clamp(math.round(min(alpha, 1) * 255), 0, 255))
	if a == 0 { return {}, false }
	return {mix(stroke.r, fill.r, ws, wf, alpha), mix(stroke.g, fill.g, ws, wf, alpha), mix(stroke.b, fill.b, ws, wf, alpha), a}, true
}

// Span_Runs merges spans that repeat row after row (the straight parts of
// a contour: same columns, same colour) into one taller rectangle, so a
// contour costs about one fill call per distinct span rather than per row.
// Pixels of one contour never overlap, so deferring a span is safe; every
// run is painted before paint_contour_rows returns.
SPAN_RUNS_MAX :: 16

@(private = "file")
Span_Run :: struct {
	x0, x1:     int,
	y0, y1:     f32,
	color:      dagda.Color,
	extended:   bool,
}

@(private = "file")
Span_Runs :: struct {
	runs: [SPAN_RUNS_MAX]Span_Run,
	n:    int,
}

@(private = "file")
span_run_paint :: proc(sink: ^Contour_Sink, run: Span_Run) {
	contour_sink_fill(sink, run.x0, int(run.y0), run.x1, int(run.y1), run.color)
}

// paint_pixels paints columns [x0, x1) of row y, extending the run that
// ended on the row above with the same columns and colour if there is one.
@(private = "file")
paint_pixels :: proc(r: ^Contour_Sink, runs: ^Span_Runs, y: f32, x0, x1: int, color: dagda.Color) {
	if x1 <= x0 || color.a == 0 { return }
	for &run in runs.runs[:runs.n] {
		if run.x0 == x0 && run.x1 == x1 && run.y1 == y && run.color == color {
			run.y1 = y + 1
			run.extended = true
			return
		}
	}
	if runs.n == SPAN_RUNS_MAX {
		span_run_paint(r, runs.runs[0])
		copy(runs.runs[:], runs.runs[1:runs.n])
		runs.n -= 1
	}
	runs.runs[runs.n] = {x0 = x0, x1 = x1, y0 = y, y1 = y + 1, color = color, extended = true}
	runs.n += 1
}

// span_runs_end_row paints and drops every run the row just finished did
// not extend; they cannot continue past a gap.
@(private = "file")
span_runs_end_row :: proc(r: ^Contour_Sink, runs: ^Span_Runs) {
	kept := 0
	for i in 0 ..< runs.n {
		run := runs.runs[i]
		if run.extended {
			run.extended = false
			runs.runs[kept] = run
			kept += 1
		} else {
			span_run_paint(r, run)
		}
	}
	runs.n = kept
}

@(private = "file")
span_runs_flush :: proc(r: ^Contour_Sink, runs: ^Span_Runs) {
	for run in runs.runs[:runs.n] { span_run_paint(r, run) }
	runs.n = 0
}

// paint_contour_rows fills the contour b (corner radii rx, ry) on every
// device row of rows, with a stroke band dx, dy device pixels wide. The
// inner contour is b inset by the band; with no band it equals the outer
// contour and the whole shape is fill. Columns outside clip are skipped.
//
// The coverage is worked out relative to the whole device pixel at b's
// top-left corner, so a shape paints the same pixels wherever it lies, and
// the fills for one shape are kept and replayed while it is drawn again
// with the same size, fraction, radii, band and colours (contour_cache.odin).
paint_contour_rows :: proc(r: ^sdl.Renderer, b: sdl.FRect, rx, ry, dx, dy: f32, fill, stroke: dagda.Color, rows: sdl.Rect, corner_style: dagda.Corner_Style = .Circular) {
	// The offset within the pixel is rounded to 1/CONTOUR_FRACTION px: far
	// below what coverage can show, and it keeps one fraction for a shape
	// whose position gains a whole number of pixels (12.3 and 49.3 have
	// different fractions as f32), so a scrolled shape is still the same shape.
	ox, oy := math.floor(b.x), math.floor(b.y)
	fx := math.round((b.x - ox) * CONTOUR_FRACTION) / CONTOUR_FRACTION
	fy := math.round((b.y - oy) * CONTOUR_FRACTION) / CONTOUR_FRACTION
	if fx >= 1 { ox, fx = ox + 1, 0 }
	if fy >= 1 { oy, fy = oy + 1, 0 }
	local := sdl.FRect{fx, fy, b.w, b.h}
	origin := [2]int{int(ox), int(oy)}
	local_rows := sdl.Rect{rows.x - c.int(origin.x), rows.y - c.int(origin.y), rows.w, rows.h}
	if contour_cache_paint(r, local, rx, ry, dx, dy, fill, stroke, local_rows, origin, corner_style) { return }
	sink := Contour_Sink{renderer = r, origin = origin}
	contour_rows_emit(&sink, local, rx, ry, dx, dy, fill, stroke, local_rows, corner_style)
}

// contour_rows_emit sends the fills of the contour b, in coordinates relative
// to the sink's origin, to the sink.
contour_rows_emit :: proc(r: ^Contour_Sink, b: sdl.FRect, rx, ry, dx, dy: f32, fill, stroke: dagda.Color, rows: sdl.Rect, corner_style: dagda.Corner_Style) {
	ib := sdl.FRect{b.x + dx, b.y + dy, b.w - 2*dx, b.h - 2*dy}
	irx, iry := max(0, rx-dx), max(0, ry-dy)
	if dx <= 0 && dy <= 0 { ib, irx, iry = b, rx, ry }
	outer_reach_y := dagda.corner_style_reach(ry, b.h, corner_style)
	inner_reach_y := dagda.corner_style_reach(iry, ib.h, corner_style)
	clip_x0, clip_x1 := int(rows.x), int(rows.x + rows.w)
	runs: Span_Runs
	defer span_runs_flush(r, &runs)
	for iy in rows.y ..< rows.y + rows.h {
		defer span_runs_end_row(r, &runs)
		y := f32(iy)
		row: Contour_Row
		any_outer, all_outer, any_inner, all_inner := false, true, false, true
		o_lmin, o_lmax, o_rmin, o_rmax := f32(math.F32_MAX), f32(-math.F32_MAX), f32(math.F32_MAX), f32(-math.F32_MAX)
		i_lmin, i_lmax, i_rmin, i_rmax := f32(math.F32_MAX), f32(-math.F32_MAX), f32(math.F32_MAX), f32(-math.F32_MAX)
		// A row wholly on the straight sides of both contours (or wholly
		// clear of the inner one) has the same extents on every sample
		// line: one sample is exact.
		straight :: proc(y0, top, h, reach_y: f32) -> bool {
			return y0 - top >= reach_y && y0 + 1 - top <= h - reach_y
		}
		clear_of :: proc(y0, top, h: f32) -> bool {
			return y0 + 1 <= top || y0 >= top + h || !(h > 0)
		}
		row.uniform = straight(y, b.y, b.h, outer_reach_y) && (straight(y, ib.y, ib.h, inner_reach_y) || clear_of(y, ib.y, ib.h))
		lines := row.uniform ? 1 : CONTOUR_SUBROWS
		for k in 0 ..< lines {
			sy := y + (f32(k) + 0.5) / CONTOUR_SUBROWS
			if row.uniform { sy = y + 0.5 }
			l, rr, ok := contour_extent(sy - b.y, b.x, b.w, b.h, rx, ry, corner_style)
			row.outer_l[k], row.outer_r[k], row.outer_ok[k] = l, rr, ok
			if ok {
				any_outer = true
				o_lmin, o_lmax, o_rmin, o_rmax = min(o_lmin, l), max(o_lmax, l), min(o_rmin, rr), max(o_rmax, rr)
			} else {
				all_outer = false
			}
			il, ir, iok := contour_extent(sy - ib.y, ib.x, ib.w, ib.h, irx, iry, corner_style)
			row.inner_l[k], row.inner_r[k], row.inner_ok[k] = il, ir, iok
			if iok {
				any_inner = true
				i_lmin, i_lmax, i_rmin, i_rmax = min(i_lmin, il), max(i_lmax, il), min(i_rmin, ir), max(i_rmax, ir)
			} else {
				all_inner = false
			}
		}
		if !any_outer { continue }

		// Columns whose coverage can vary within the row; elsewhere every
		// sample line agrees, so a single solid span is exact. A row that
		// some sample lines miss entirely (the top and bottom edge rows)
		// is all edge.
		edges: [4][2]int
		n_edges := 0
		add_edge :: proc(edges: ^[4][2]int, n: ^int, lo, hi: f32) {
			edges[n^] = {int(math.floor(lo)), int(math.ceil(hi))}
			n^ += 1
		}
		if !all_outer {
			add_edge(&edges, &n_edges, o_lmin, o_rmax)
		} else {
			add_edge(&edges, &n_edges, o_lmin, o_lmax)
			add_edge(&edges, &n_edges, o_rmin, o_rmax)
		}
		if any_inner {
			if !all_inner {
				add_edge(&edges, &n_edges, i_lmin, i_rmax)
			} else {
				add_edge(&edges, &n_edges, i_lmin, i_lmax)
				add_edge(&edges, &n_edges, i_rmin, i_rmax)
			}
		}

		x0 := max(int(math.floor(o_lmin)), clip_x0)
		x1 := min(int(math.ceil(o_rmax)), clip_x1)
		x := x0
		for x < x1 {
			in_edge := false
			next_edge := x1
			for e in edges[:n_edges] {
				if x >= e[0] && x < e[1] { in_edge = true }
				if e[0] > x && e[0] < next_edge { next_edge = e[0] }
			}
			if in_edge {
				// Edge pixels, with runs of one colour (common on the
				// wide top and bottom rows) merged into one span.
				run_x, run_color, run_ok := x, dagda.Color{}, false
				for x < x1 {
					still_edge := false
					for e in edges[:n_edges] {
						if x >= e[0] && x < e[1] { still_edge = true; break }
					}
					if !still_edge { break }
					co, ci := contour_row_coverage(&row, f32(x))
					color, ok := dagda.Color{}, false
					if co >= 1 && ci >= 1 {
						color, ok = fill, true
					} else if co >= 1 && ci <= 0 {
						color, ok = stroke, true
					} else {
						color, ok = contour_edge_color(co, ci, fill, stroke)
					}
					if !run_ok || !ok || color != run_color {
						if run_ok { paint_pixels(r, &runs, y, run_x, x, run_color) }
						run_x, run_color, run_ok = x, color, ok
					}
					x += 1
				}
				if run_ok { paint_pixels(r, &runs, y, run_x, x, run_color) }
				continue
			}
			co, ci := contour_row_coverage(&row, f32(x))
			// A run of interior columns, solid in one colour.
			if ci >= 1 {
				paint_pixels(r, &runs, y, x, next_edge, fill)
			} else if co >= 1 {
				paint_pixels(r, &runs, y, x, next_edge, stroke)
			}
			x = next_edge
		}
	}
}

// draw_contour paints a rounded rectangle or ellipse. Edge pixels carry
// partial alpha, so callers set BLENDMODE_BLEND (graphic_draw and the
// toggle-button border both do) and clip to canvas_outer_rect of the bounds.
draw_contour :: proc(r: ^sdl.Renderer, bounds: sdl.FRect, g: Graphic, ellipse: bool, sx, sy: f32, clip: sdl.Rect) {
	b := bounds
	rows := clip
	if g.stroke.a == 0 && g.fill.a == 0 { return }
	if !ellipse && !(g.corner_radius > 0) && (g.stroke.a == 0 || !(g.stroke_width > 0)) {
		if g.fill.a == 0 { return }
		sdl.SetRenderDrawColor(r, g.fill.r, g.fill.g, g.fill.b, g.fill.a)
		fill_rect_snapped(r, b)
		return
	}
	if ellipse && g.corner_radius > 0 {
		// A positive radius caps the minor semi-axis, keeping the aspect ratio.
		factor := min(1, 2*g.corner_radius / min(b.w/sx, b.h/sy))
		b.w *= factor
		b.h *= factor
		b.x += (bounds.w-b.w)/2
		b.y += (bounds.h-b.h)/2
		rows = intersect_sdl_rect(rows, canvas_outer_rect(b))
	}
	cstyle := ellipse ? dagda.Corner_Style.Circular : g.corner_style
	rx := clamp(g.corner_radius*sx, 0, b.w/2)
	ry := clamp(g.corner_radius*sy, 0, b.h/2)
	if ellipse { rx, ry = b.w/2, b.h/2 }
	stroke := g.stroke.a > 0 ? max(0, g.stroke_width) : 0
	dx, dy := min(b.w/2, stroke*sx), min(b.h/2, stroke*sy)
	if pattern, dashed := dash_pattern(g, sx, sy); dashed && dx < b.w/2 && dy < b.h/2 {
		// Strokes thinner than one device pixel still paint: the dashed
		// band is at least one device pixel thick.
		bx := dx < 1 ? min(1, b.w/2) : dx
		by := dy < 1 ? min(1, b.h/2) : dy
		outer_buf, inner_buf: [192]sdl.FPoint
		outer, inner: []sdl.FPoint
		if ellipse {
			outer = ellipse_points(b, b.w/2, b.h/2, &outer_buf)
			inner = ellipse_points(b, max(0, b.w/2-bx), max(0, b.h/2-by), &inner_buf)
		} else {
			outer = rounded_rect_points(b, rx, ry, &outer_buf, cstyle)
			inner = rounded_rect_points({b.x + bx, b.y + by, b.w - 2*bx, b.h - 2*by}, max(0, rx-bx), max(0, ry-by), &inner_buf, cstyle)
		}
		if _, _, viable := dash_band_perimeter(outer, inner); viable {
			// Paint the full filled contour under the dashed stroke, as
			// the rotated geometry path does, so an off dash on any
			// border (top included) shows the fill — and a transparent
			// fill still reveals the backdrop.
			if g.fill.a > 0 {
				paint_contour_rows(r, b, rx, ry, 0, 0, g.fill, {}, rows, cstyle)
			}
			draw_dash_band(r, outer, inner, pattern, to_fcolor(g.stroke))
			return
		}
		// Non-finite or mismatched contour geometry falls through to the
		// solid stroke.
	}
	paint_contour_rows(r, b, rx, ry, dx, dy, g.fill, g.stroke, rows, cstyle)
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
	if line_is_axis(b, angle) {
		draw_axis_line(r, a, z, g, sx, sy) // #320
		return
	}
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
// graphic_resolved_backdrop_blur returns the active backdrop blur for g:
// surface.backdrop_blur takes precedence over Graphic.backdrop_blur (#443).
graphic_resolved_backdrop_blur :: proc(g: Graphic) -> (dagda.Backdrop_Blur, bool) {
	if s, ok := g.surface.?; ok {
		if bb, has_bb := dagda.surface_backdrop_blur(s); has_bb {
			return bb, true
		}
	}
	if bb, has_bb := g.backdrop_blur.?; has_bb {
		return bb, true
	}
	return {}, false
}

// graphic_stroke_for reports whether the app gave this element a Graphic
// stroke. Host-drawn .Frame decorations use it to opt into graphic
// (dashed) strokes; without one they keep their decoration colours.
graphic_stroke_for :: proc(h: ^Host, id: dagda.Object_Id) -> bool {
	if g, ok := host_graphic_of(h, id); ok {
		return g.stroke.a > 0 && g.stroke_width > 0
	}
	return false
}

// graphic_paints_frame reports whether a .Frame element should paint via
// graphic_draw instead of the default 1px decoration outline.
graphic_paints_frame :: proc(h: ^Host, id: dagda.Object_Id) -> bool {
	if g, ok := host_graphic_of(h, id); ok {
		if g.stroke.a > 0 && g.stroke_width > 0 {
			return true
		}
		if _, has_bb := graphic_resolved_backdrop_blur(g); has_bb {
			return true
		}
	}
	return false
}

graphic_draw :: proc(h: ^Host, el: dagda.Resolved_Element, b: sdl.FRect, sx, sy: f32, opacity: f32 = 1) {
	if (!(b.w > 0 && b.h > 0) && !(el.kind == .Line && line_draws_at(b))) || opacity <= 0 { return }
	angle := transition_rotation_of(h, el.info.id)
	grad, has_grad := dagda.gradient_of(h.frame, el.info.id)
	g_raw, has_graphic := host_graphic_of(h, el.info.id)
	if !has_graphic && !has_grad {
		return
	}
	g := has_graphic ? transition_graphic_of(h, el.info.id, g_raw, opacity) : Graphic{id = el.info.id}
	r := h.renderer

	// Resolve backdrop blur (#443) and prepare it BEFORE shadow_draw_graphic
	// so the blurred glass captures the clean scene without its own shadow.
	bb, has_bb := dagda.Backdrop_Blur{}, false
	if has_graphic && (el.kind == .Rectangle || el.kind == .Ellipse || el.kind == .Path || el.kind == .Frame) {
		bb, has_bb = graphic_resolved_backdrop_blur(g)
	}
	scale := frame_canvas_scale(h.frame, el.zoomed)
	bb_prep: Backdrop_Blur_Prepared
	if has_bb {
		bb_box := b
		if angle != 0 {
			aabb := dagda.rotated_aabb({b.x, b.y, b.w, b.h}, angle)
			bb_box = {aabb.x, aabb.y, aabb.width, aabb.height}
		}
		bb_clip := intersect_sdl_rect(canvas_outer_rect(bb_box), canvas_outer_rect({0, 0, h.viewport.width * sx, h.viewport.height * sy}))
		if sdl.RenderClipEnabled(r) {
			prev_bb: sdl.Rect
			_ = sdl.GetRenderClipRect(r, &prev_bb)
			bb_clip = intersect_sdl_rect(bb_clip, prev_bb)
		}
		path_pts: []dagda.Point
		ok_pts := el.kind != .Path
		if el.kind == .Path {
			path_pts, ok_pts = path_points_for(h, el.info.id)
		}
		if ok_pts && bb_clip.w > 0 && bb_clip.h > 0 {
			bb_prep = backdrop_blur_prepare(h, el, b, bb, g.corner_radius, path_pts, scale * sx, scale * sy, angle, opacity, bb_clip, g.corner_style)
		}
	}

	if has_graphic {
		// A surface shadow replaces Graphic.shadow. A surface with no
		// shadow leaves Graphic.shadow (#312).
		if _, paint_shadow := graphic_resolved_shadow(g); paint_shadow {
			shadow_draw_graphic(h, el, b, g, sx, sy, angle, opacity)
		}
	}
	if el.kind == .Image {
		if has_graphic {
			draw_image(h, g, b, sx, sy, angle, opacity, scale)
		}
		return
	}
	// A flat surface replaces fill and any element gradient before the clip
	// is chosen, so the existing anti-aliased contour still applies. A
	// gradient or bevel is rasterized later and uses the pixel-centre clip.
	surf, has_surf := g.surface.?
	shape_surf := has_surf && (el.kind == .Rectangle || el.kind == .Ellipse || el.kind == .Path)
	surf_raster := shape_surf && surface_needs_raster_on(h, surf)
	if shape_surf && !surf_raster {
		g.fill = transition_scale_color_alpha(surf.color, opacity)
		has_grad = false
	}
	// Bound raster work to visible pixels; expand clip to rotated AABB when rotated.
	clip_box := b
	if el.kind == .Line {
		// A level or upright line clips to its stroke band (#320).
		clip_box = line_clip_box(b, g, scale*sx, scale*sy)
	}
	if angle != 0 {
		aabb := dagda.rotated_aabb({clip_box.x, clip_box.y, clip_box.w, clip_box.h}, angle)
		clip_box = {aabb.x, aabb.y, aabb.width, aabb.height}
	}
	// Unrotated curved or stroked contours are anti-aliased (#300): they clip
	// to every pixel the bounds touch, so a sliver less than half a pixel
	// wide still gets its share. Everything else keeps the pixel-centre
	// rule, and every shape stays inside the parent clip below.
	aa_contour := angle == 0 && !has_grad && !surf_raster && el.kind != .Line && el.kind != .Path &&
		(el.kind == .Ellipse || g.corner_radius > 0 || (g.stroke.a > 0 && g.stroke_width > 0))
	// A rasterized surface carries its own edge coverage (#312 edges).
	clip_of := (aa_contour || surf_raster || bb_prep.active) ? canvas_outer_rect : canvas_clip_rect
	clip := intersect_sdl_rect(clip_of(clip_box), clip_of({0,0,h.viewport.width*sx,h.viewport.height*sy}))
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
	if bb_prep.active {
		backdrop_blur_composite(h, bb_prep)
	}
	if el.kind == .Line {
		if has_graphic {
			// A level or upright line fills whole-pixel rectangles
			// (draw_axis_line, #320 and #336); the clip above is the
			// stroke band and cuts the caps at the bounds.
			draw_line(r, b, g, scale*sx, scale*sy, angle)
		}
		return
	}
	if surf_raster {
		path_pts: []dagda.Point
		ok_pts := el.kind != .Path
		if el.kind == .Path {
			path_pts, ok_pts = path_points_for(h, el.info.id)
		}
		painted := false
		if ok_pts {
			painted = draw_surface_fill(h, el, b, surf, g.corner_radius, path_pts, scale*sx, scale*sy, angle, opacity, clip, g.corner_style)
		}
		if painted {
			if g.stroke.a > 0 && g.stroke_width > 0 {
				g_stroke := g
				g_stroke.fill = {}
				if el.kind == .Path {
					draw_path_stroke(r, b, g_stroke, path_pts, scale*sx, scale*sy, angle)
				} else if angle != 0 {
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
		// The raster could not run. Paint the colour instead.
		g.fill = transition_scale_color_alpha(surf.color, opacity)
		has_grad = false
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
		_ = draw_gradient_fill(h, el, b, grad, g.corner_radius, nil, scale*sx, scale*sy, angle, opacity, clip, g.corner_style)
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
