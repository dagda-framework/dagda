package dagda

import "core:math"

// Text on a path (#277 part 1): path data, deterministic arc-length
// sampling, and per-glyph placement geometry. Pure geometry — no SDL,
// no shaping: the caller shapes the text (kerning and grapheme clusters
// intact, fallback resolved) and passes the shaped advances in. The app
// text is read-only on this path. Ownership: path data and shaped
// inputs are borrowed; layout placements are caller-owned (see
// path_text_layout_destroy).

Text_Path :: union {
	Path_Arc,
	Path_Cubic,
	Path_Polyline,
}

// Path_Arc is a circular arc or a full ellipse/circle: the point at
// angle theta is center + (radii.x*cos, radii.y*sin) in canvas
// coordinates. sweep is signed (both directions); 360 is a full ellipse.
Path_Arc :: struct {
	center: Point,
	radii:  Point,
	start:  f32, // degrees
	sweep:  f32, // degrees
}

Path_Cubic :: struct {
	p0, p1, p2, p3: Point,
}

// Path_Polyline walks its points in order; closed adds the segment
// from the last point back to the first.
Path_Polyline :: struct {
	points: []Point,
	closed: bool,
}

@(private)
PATH_TABLE_STEPS :: 512

@(private)
path_norm_deg :: proc(d: f32) -> f32 {
	r := math.mod(d, 360)
	if r <= -180 {
		r += 360
	} else if r > 180 {
		r -= 360
	}
	return r
}

@(private)
path_tangent_deg :: proc(dx, dy: f32) -> f32 {
	if dx == 0 && dy == 0 {
		return 0
	}
	return path_norm_deg(math.atan2(dy, dx) * math.DEG_PER_RAD)
}

// path_length returns the arc length of path, or 0 for a degenerate one.
path_length :: proc(path: Text_Path) -> f32 {
	length, pts := path_table(path, context.temp_allocator)
	delete(pts, context.temp_allocator)
	return length
}

// Path_Table is one sampled polyline plus cumulative lengths, built
// once and reused for every lookup (path_point builds one per call;
// path_text_layout builds one per layout, never one per glyph).
@(private)
Path_Table :: struct {
	pts:   []Point,
	cum:   []f32, // cumulative length at each point
	total: f32,
}

@(private)
path_table_build :: proc(path: Text_Path, allocator := context.temp_allocator) -> (table: Path_Table, ok: bool) {
	total, pts := path_table(path, allocator)
	if total <= 0 || len(pts) < 2 {
		delete(pts, allocator)
		return {}, false
	}
	cum := make([]f32, len(pts), allocator)
	if len(cum) != len(pts) {
		delete(pts, allocator)
		return {}, false
	}
	for i in 1 ..< len(pts) {
		dx, dy := pts[i].x - pts[i - 1].x, pts[i].y - pts[i - 1].y
		cum[i] = cum[i - 1] + math.sqrt(dx * dx + dy * dy)
	}
	return {pts = pts, cum = cum, total = total}, true
}

@(private)
path_table_free :: proc(table: ^Path_Table, allocator := context.temp_allocator) {
	delete(table.pts, allocator)
	delete(table.cum, allocator)
	table^ = {}
}

@(private)
path_table :: proc(path: Text_Path, allocator := context.temp_allocator) -> (total: f32, pts: []Point) {
	// Returns the sampled polyline (PATH_TABLE_STEPS+1 points for curved
	// paths, the exact vertices for a polyline) and its total length.
	switch p in path {
	case Path_Arc:
		if !(p.radii.x > 0) || !(p.radii.y > 0) || p.sweep == 0 {
			return 0, nil
		}
		pts = make([]Point, PATH_TABLE_STEPS + 1, allocator)
		if len(pts) != PATH_TABLE_STEPS + 1 {
			return 0, nil // allocation failure
		}
		for i in 0 ..= PATH_TABLE_STEPS {
			t := f32(i) / PATH_TABLE_STEPS
			theta := (p.start + p.sweep * t) * math.RAD_PER_DEG
			pts[i] = {p.center.x + p.radii.x * math.cos(theta), p.center.y + p.radii.y * math.sin(theta)}
		}
	case Path_Cubic:
		pts = make([]Point, PATH_TABLE_STEPS + 1, allocator)
		if len(pts) != PATH_TABLE_STEPS + 1 {
			return 0, nil // allocation failure
		}
		for i in 0 ..= PATH_TABLE_STEPS {
			t := f32(i) / PATH_TABLE_STEPS
			u := 1 - t
			pts[i] = {
				u*u*u * p.p0.x + 3*u*u*t * p.p1.x + 3*u*t*t * p.p2.x + t*t*t * p.p3.x,
				u*u*u * p.p0.y + 3*u*u*t * p.p1.y + 3*u*t*t * p.p2.y + t*t*t * p.p3.y,
			}
		}
	case Path_Polyline:
		n := len(p.points)
		if n < 2 {
			return 0, nil
		}
		count := p.closed ? n + 1 : n
		pts = make([]Point, count, allocator)
		if len(pts) != count {
			return 0, nil // allocation failure
		}
		copy(pts, p.points)
		if p.closed {
			pts[n] = p.points[0]
		}
	}
	for i in 1 ..< len(pts) {
		dx, dy := pts[i].x - pts[i - 1].x, pts[i].y - pts[i - 1].y
		total += math.sqrt(dx * dx + dy * dy)
	}
	if !(total > 0) || math.is_nan(total) || math.is_inf(total) {
		return 0, pts
	}
	return total, pts
}

// path_table_point looks up one distance in a built table.
@(private)
path_table_point :: proc(table: Path_Table, path: Text_Path, distance: f32) -> (pos: Point, tangent_deg: f32, ok: bool) {
	pts := table.pts
	d := clamp(distance, 0, table.total)
	// Lower-bound search: the first segment whose cumulative end reaches d.
	lo, hi := 1, len(pts) - 1
	for lo < hi {
		mid := (lo + hi) / 2
		if table.cum[mid] < d {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	i := lo
	for i < len(pts) - 1 && table.cum[i] - table.cum[i - 1] == 0 {
		i += 1
	}
	{
		seg := table.cum[i] - table.cum[i - 1]
		if seg > 0 {
			t := clamp((d - table.cum[i - 1]) / seg, 0, 1)
			dx, dy := pts[i].x - pts[i - 1].x, pts[i].y - pts[i - 1].y
			if arc, is_arc := path.(Path_Arc); is_arc {
				frac := (f32(i - 1) + t) / PATH_TABLE_STEPS
				theta := (arc.start + arc.sweep * frac) * math.RAD_PER_DEG
				pos = {arc.center.x + arc.radii.x * math.cos(theta), arc.center.y + arc.radii.y * math.sin(theta)}
				// Signed direction of travel: a negative sweep runs
				// the derivative backwards.
				sign: f32 = arc.sweep < 0 ? -1 : 1
				tangent_deg = path_tangent_deg(sign * -arc.radii.x * math.sin(theta), sign * arc.radii.y * math.cos(theta))
				return pos, tangent_deg, true
			}
			pos = {pts[i - 1].x + dx * t, pts[i - 1].y + dy * t}
			return pos, path_tangent_deg(dx, dy), true
		}
	}
	last := pts[len(pts) - 1]
	prev := pts[len(pts) - 2]
	return last, path_tangent_deg(last.x - prev.x, last.y - prev.y), true
}

// path_point returns the point at arc distance along path (clamped to
// the path) and the tangent angle there in degrees (signed by the
// direction of travel, so a negative sweep reports the reversed
// tangent). ok=false when the path is degenerate (zero length). It
// builds a fresh sampling table per call; hot paths should use
// path_text_layout, which builds one table per layout.
path_point :: proc(path: Text_Path, distance: f32) -> (pos: Point, tangent_deg: f32, ok: bool) {
	table, built := path_table_build(path, context.temp_allocator)
	if !built {
		switch p in path {
		case Path_Arc:
			theta := p.start * math.RAD_PER_DEG
			return {p.center.x + p.radii.x * math.cos(theta), p.center.y + p.radii.y * math.sin(theta)}, 0, false
		case Path_Cubic:
			return p.p0, 0, false
		case Path_Polyline:
			if len(p.points) > 0 {
				return p.points[0], 0, false
			}
		}
		return {}, 0, false
	}
	defer path_table_free(&table, context.temp_allocator)
	return path_table_point(table, path, distance)
}

// --- Text layout -------------------------------------------------------------

Path_Cluster :: struct {
	start, end: int, // byte range in the source text
	x0, x1:     f32, // shaped extent (advance incl. kerning), line coords
}

Path_Glyph :: struct {
	cluster: int, // index into the clusters passed to path_text_layout
	x, y:    f32, // pen offset in line coords; y is the GPOS offset, up positive
	ink:     Rect, // ink box relative to the glyph pen (canvas-down y); {} = advance box
}

Path_Text_Align :: enum {
	Start,
	Center,
	End,
}

// Path_Text_Side: .Outside rotates glyphs with the tangent (they stand
// on the side the baseline travels toward); .Inside adds 180 degrees.
Path_Text_Side :: enum {
	Outside,
	Inside,
}

Path_Text_Overflow :: enum {
	Clip,   // drop clusters whose centre falls outside the path
	Squeeze, // scale advances so the run fits the path exactly
}

Path_Text_Options :: struct {
	align:        Path_Text_Align,
	start_offset: f32, // start of the alignment window; clamped to [0, path_length]
	side:         Path_Text_Side,
	overflow:     Path_Text_Overflow,
	line_height:  f32, // fallback ink height when a glyph's ink is empty
}

Path_Glyph_Placement :: struct {
	glyph:   int, // index into the input glyphs
	cluster: int,
	pos:     Point, // glyph pen position (canvas coords)
	angle:   f32, // degrees
	ink:     Rect, // measured rotated ink extent of this glyph
}

Path_Text_Layout :: struct {
	placements:   []Path_Glyph_Placement,
	placed_width: f32,
	path_length:  f32,
	scale:        f32,
	clipped:      bool,
	ink:          Rect, // union of the per-glyph rotated ink extents
}

path_text_layout_destroy :: proc(layout: ^Path_Text_Layout, allocator := context.allocator) {
	delete(layout.placements, allocator)
	layout^ = {}
}

// path_text_layout places glyphs along path. clusters and glyphs are
// borrowed shaped data (text_width is their total shaped advance);
// placements are allocated with allocator and freed by
// path_text_layout_destroy with the same allocator.
path_text_layout :: proc(
	path: Text_Path,
	clusters: []Path_Cluster,
	glyphs: []Path_Glyph,
	text_width: f32,
	opts: Path_Text_Options,
	allocator := context.allocator,
) -> (layout: Path_Text_Layout, ok: bool) {
	// One sampling table for the whole layout (never one per glyph),
	// owned with the caller's allocator and released on every path.
	table, built := path_table_build(path, allocator)
	if !built {
		return {}, false
	}
	defer path_table_free(&table, allocator)
	total := table.total
	if text_width < 0 || math.is_nan(text_width) || math.is_nan(opts.start_offset) || math.is_inf(opts.start_offset) {
		return {}, false
	}
	layout.path_length = total
	// The alignment window starts at the (clamped) start offset and
	// ends at the path end. Squeeze fits into that window, and
	// Center/End distribute only the window's remaining length, so an
	// offset run can never be pushed back before the offset or past
	// the path end.
	window_start := clamp(opts.start_offset, 0, total)
	capacity := total - window_start
	if opts.overflow == .Squeeze && text_width > 0 && !(capacity > 0) {
		// No room to place positive-width text: refuse instead of
		// scaling to zero and piling every glyph at the endpoint.
		return {}, false
	}
	layout.scale = 1
	if opts.overflow == .Squeeze && text_width > capacity && text_width > 0 {
		layout.scale = capacity / text_width
	}
	placed := text_width * layout.scale
	layout.placed_width = placed
	free := max(capacity - placed, 0)
	offset := window_start
	switch opts.align {
	case .Start:
	case .Center:
		offset += free / 2
	case .End:
		offset += free
	}
	out := make([dynamic]Path_Glyph_Placement, 0, len(glyphs), allocator)
	ink_union: Rect
	have_ink := false
	for glyph, gi in glyphs {
		if glyph.cluster < 0 || glyph.cluster >= len(clusters) {
			continue
		}
		c := clusters[glyph.cluster]
		center := (c.x0 + c.x1) / 2 * layout.scale
		s := offset + center
		if opts.overflow == .Clip && (s < window_start || s > total) {
			layout.clipped = true
			continue
		}
		anchor, tangent, pok := path_table_point(table, path, clamp(s, 0, total))
		if !pok {
			continue
		}
		angle := tangent + (opts.side == .Inside ? 180 : 0)
		angle = path_norm_deg(angle)
		rad := angle * math.RAD_PER_DEG
		cos_t, sin_t := math.cos(rad), math.sin(rad)
		// Local offset of the glyph pen from its cluster centre: the
		// shaped pen advance along the baseline, GPOS up becomes down.
		lx := glyph.x * layout.scale - center
		ly := -glyph.y
		pos := Point{
			anchor.x + lx * cos_t - ly * sin_t,
			anchor.y + lx * sin_t + ly * cos_t,
		}
		// Rotated ink: the glyph's ink box (or its advance box)
		// corners rotated by angle around the glyph pen.
		ink := glyph.ink
		if !(ink.width > 0) || !(ink.height > 0) {
			// Advance box: from the glyph pen, one line height up.
			ink = {x = 0, y = -opts.line_height, width = (c.x1 - c.x0) * layout.scale, height = opts.line_height}
		}
		corners := [4]Point{
			{ink.x, ink.y}, {ink.x + ink.width, ink.y},
			{ink.x + ink.width, ink.y + ink.height}, {ink.x, ink.y + ink.height},
		}
		min_x, min_y := max(f32), max(f32)
		max_x, max_y := -max(f32), -max(f32)
		for corner in corners {
			// Ink boxes are glyph-pen-relative (see Path_Glyph.ink).
			rx := pos.x + corner.x * cos_t - corner.y * sin_t
			ry := pos.y + corner.x * sin_t + corner.y * cos_t
			min_x, min_y = min(min_x, rx), min(min_y, ry)
			max_x, max_y = max(max_x, rx), max(max_y, ry)
		}
		glyph_ink := Rect{x = min_x, y = min_y, width = max_x - min_x, height = max_y - min_y}
		if !have_ink {
			ink_union = glyph_ink
			have_ink = true
		} else {
			ux := min(ink_union.x, glyph_ink.x)
			uy := min(ink_union.y, glyph_ink.y)
			ux2 := max(ink_union.x + ink_union.width, glyph_ink.x + glyph_ink.width)
			uy2 := max(ink_union.y + ink_union.height, glyph_ink.y + glyph_ink.height)
			ink_union = {x = ux, y = uy, width = ux2 - ux, height = uy2 - uy}
		}
		if _, append_err := append(&out, Path_Glyph_Placement{glyph = gi, cluster = glyph.cluster, pos = pos, angle = angle, ink = glyph_ink}); append_err != nil {
			delete(out)
			return {}, false
		}
	}
	layout.placements = out[:]
	layout.ink = ink_union
	return layout, true
}
