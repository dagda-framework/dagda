package sdlhost

import "core:math"
import "core:slice"
import "core:time"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Drop shadows for canvas graphics and host popups (#310).
//
// A shadow is rasterized on the CPU in physical pixels, the way gradients
// are (#264): every pixel centre gets the coverage of the spread shape from
// its signed distance (exact area for an unrotated sharp rectangle), then
// three horizontal and three vertical integer box blurs approximate a
// Gaussian with sigma = blur / 2 (dagda.shadow_blur_radii). The result, in
// the shadow colour with per-pixel alpha, is cached and composited over the
// backbuffer with gradient_blend_exact, so the software renderer and every
// GPU renderer show identical pixels at any scale.
//
// The raster covers the shadow's whole extent (dagda.shadow_extent) or,
// when that is clipped, the visible part plus the blur's reach, so a
// partly visible shadow is still exact where it shows. A resize changes the
// key and redoes the raster; the box blurs keep that linear in the area
// whatever the radius. Shadows are cut off at the parent clip: the fitted
// canvas, a scroll or zoom region, or (for popups) the window.

SHADOW_CACHE_MAX_ENTRIES :: 64
SHADOW_CACHE_MAX_BYTES   :: i64(32 * 1024 * 1024)
SHADOW_MAX_SIDE_PX       :: 8192

// Cache slots for host popups; canvas graphics use their element ID.
Shadow_Popup_Slot :: enum u8 {
	None,
	Menu,
	Submenu,
	Dropdown,
	Color_Picker,
	Spelling,
	Command_Palette,
	Tooltip,
	Popover, // #346
}

@(private = "package")
Shadow_Cache_Key :: struct {
	id:           dagda.Object_Id,
	popup:        Shadow_Popup_Slot,
	level:        i32,
	kind:         dagda.Element_Kind,
	w, h:         i32,
	ox, oy:       i32, // raster origin relative to floor(bounds.x), floor(bounds.y)
	bw_bits:      u32,
	bh_bits:      u32,
	bx_frac_bits: u32,
	by_frac_bits: u32,
	rx_bits:      u32,
	ry_bits:      u32,
	corner_style: dagda.Corner_Style,
	rot_bits:     u32,
	opacity_bits: u32,
	kx_bits:      u32,
	ky_bits:      u32,
	content_hash: u64,
}

@(private = "package")
Shadow_Cache_Entry :: struct {
	pixels:   []u8, // straight-alpha RGBA32, w * h * 4
	bytes:    i64,
	last_use: u64,
	// The pixels uploaded once for a GPU renderer (shadow_composite_gpu),
	// and the renderer that owns the texture.
	texture:          ^sdl.Texture,
	texture_renderer: ^sdl.Renderer,
}

Shadow_Cache :: struct {
	entries:     map[Shadow_Cache_Key]Shadow_Cache_Entry,
	total_bytes: i64,
	tick:        u64,
	rasters:     u64,           // rasterizations so far (tests and benchmarks read it)
	paint_time:  time.Duration, // time spent compositing shadows so far, likewise
	readbacks:   u64,           // backbuffer read-backs so far, likewise
	gpu_blends:  u64,           // shadows the GPU blended (shadow_composite_gpu), likewise
	// DAGDA_SHADOW_GPU_BLEND=0 keeps the exact read-back blend on a GPU
	// renderer too; read on the first shadow.
	gpu_blend_env_read: bool,
	gpu_blend_env_off:  bool,
	// Exact blend tables per source channel value and for alpha (see
	// Blend_Table), the streaming texture composites upload through, and the
	// canvas elements whose shadows an earlier batch drew this frame.
	blend_tables:     map[u8]^Blend_Table,
	alpha_table:      ^Blend_Table,
	texture:          ^sdl.Texture,
	texture_renderer: ^sdl.Renderer,
	texture_w:        int,
	texture_h:        int,
	batch_done:       map[dagda.Object_Id]struct{},
}

shadow_cache_destroy :: proc(c: ^Shadow_Cache) {
	for _, entry in c.entries {
		delete(entry.pixels)
		if entry.texture != nil { sdl.DestroyTexture(entry.texture) }
	}
	delete(c.entries)
	for _, t in c.blend_tables {
		free(t)
	}
	delete(c.blend_tables)
	free(c.alpha_table)
	if c.texture != nil {
		sdl.DestroyTexture(c.texture)
	}
	delete(c.batch_done)
	c^ = {}
}

// shadow_frame_begin starts a frame: no shadow has been batched ahead yet.
shadow_frame_begin :: proc(c: ^Shadow_Cache) {
	if len(c.batch_done) > 0 {
		clear(&c.batch_done)
	}
}

@(private = "file")
shadow_cache_remove :: proc(c: ^Shadow_Cache, key: Shadow_Cache_Key) {
	if entry, ok := c.entries[key]; ok {
		delete(entry.pixels)
		if entry.texture != nil { sdl.DestroyTexture(entry.texture) }
		c.total_bytes = max(c.total_bytes - entry.bytes, 0)
		delete_key(&c.entries, key)
	}
}

// shadow_cache_evict_slot drops every raster of one element or popup, so a
// shadow that changes size each frame (a resize) keeps one entry, not 64.
@(private = "file")
shadow_cache_evict_slot :: proc(c: ^Shadow_Cache, id: dagda.Object_Id, popup: Shadow_Popup_Slot, level: i32) {
	for {
		victim: Shadow_Cache_Key
		found := false
		for k in c.entries {
			if k.id == id && k.popup == popup && k.level == level {
				victim = k
				found = true
				break
			}
		}
		if !found {
			break
		}
		shadow_cache_remove(c, victim)
	}
}

@(private = "file")
shadow_cache_prune :: proc(c: ^Shadow_Cache) {
	for len(c.entries) > SHADOW_CACHE_MAX_ENTRIES || c.total_bytes > SHADOW_CACHE_MAX_BYTES {
		oldest_key: Shadow_Cache_Key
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
		shadow_cache_remove(c, oldest_key)
	}
}

// shadow_kind_paints reports whether a canvas element of this kind can
// carry a Graphic shadow.
shadow_kind_paints :: proc(kind: dagda.Element_Kind) -> bool {
	#partial switch kind {
	case .Rectangle, .Ellipse, .Path, .Image:
		return true
	}
	return false
}

// host_resolve_shadows fills frame.shadows from App.graphics: one entry per
// element whose Graphic (the first one with its ID, the one graphic_draw
// paints) has a valid shadow. Apps without shadows pay one pass over the
// table. Returns false on allocation failure.
@(private = "package")
host_resolve_shadows :: proc(h: ^Host) -> bool {
	h.shadow_gen += 1
	clear(&h.shadows)
	h.canvas_shadow_count = 0
	h.frame.shadows = nil
	for g, i in h.app.graphics {
		sh, ok := graphic_resolved_shadow(g)
		if !ok {
			continue
		}
		first_idx, has_first := host_graphic_index_of(h, g.id)
		if !has_first || first_idx != i {
			continue
		}
		el, found := host_find_element(h, g.id)
		if !found || !shadow_kind_paints(el.kind) {
			continue
		}
		prev := len(h.shadows)
		if n, err := append(&h.shadows, dagda.Element_Shadow{id = g.id, shadow = sh}); err != nil || n != 1 || len(h.shadows) != prev + 1 {
			clear(&h.shadows)
			return false
		}
	}
	h.canvas_shadow_count = len(h.shadows)
	if len(h.shadows) > 0 {
		h.frame.shadows = h.shadows[:]
	}
	return true
}

@(private = "file")
fnv_u32 :: proc(h: u64, v: u32) -> u64 {
	return (h ~ u64(v)) * 1099511628211
}

@(private = "file")
fnv_f32 :: proc(h: u64, v: f32) -> u64 {
	f := v == 0 ? f32(0) : v
	return fnv_u32(h, transmute(u32)f)
}

@(private = "file")
shadow_content_hash :: proc(s: dagda.Shadow, pts: []dagda.Point) -> u64 {
	h: u64 = 14695981039346656037
	h = fnv_f32(h, s.offset.x)
	h = fnv_f32(h, s.offset.y)
	h = fnv_f32(h, s.blur)
	h = fnv_f32(h, s.spread)
	h = fnv_u32(h, u32(s.color.r) | u32(s.color.g) << 8 | u32(s.color.b) << 16 | u32(s.color.a) << 24)
	h = fnv_u32(h, u32(len(pts)))
	for p in pts {
		h = fnv_f32(h, p.x)
		h = fnv_f32(h, p.y)
	}
	return h
}

// Shadow_Shape is the shape a shadow follows, in physical pixels.
Shadow_Shape :: struct {
	kind:         dagda.Element_Kind, // .Rectangle (also images and popups), .Ellipse or .Path
	b:            sdl.FRect,          // unrotated bounds (an ellipse already capped by corner_radius)
	rx, ry:       f32,                // corner radii of a rectangle
	corner_style: dagda.Corner_Style, // #441: .Circular or .Continuous
	pts:          []dagda.Point,      // .Path: closed polygon, normalized to b
	angle:        f32,                // clockwise degrees about b's centre
}

@(private = "file")
Shadow_Geom :: struct {
	kind:         dagda.Element_Kind,
	cx, cy:       f32, // shape centre after offset
	hw, hh:       f32, // spread half extents
	rx, ry:       f32, // spread corner radii (rectangle) or semi-axes (ellipse)
	corner_style: dagda.Corner_Style,
	cs, sn:       f32, // inverse rotation
	rotated:      bool,
	spread:       f32, // .Path: average spread in pixels
	poly:         []sdl.FPoint, // .Path: vertices relative to the centre
}

// ellipse_sd approximates the signed distance from (x, y) to the ellipse
// with semi-axes a, b centred at the origin (negative inside).
@(private = "file")
ellipse_sd :: proc(x, y, a, b: f32) -> f32 {
	if !(a > 0) || !(b > 0) {
		return max(abs(x) - a, abs(y) - b)
	}
	k1 := math.sqrt((x / a) * (x / a) + (y / b) * (y / b))
	k2 := math.sqrt((x / (a * a)) * (x / (a * a)) + (y / (b * b)) * (y / (b * b)))
	if !(k2 > 0) {
		return -min(a, b)
	}
	return k1 * (k1 - 1) / k2
}

// continuous_corner_sd approximates the Euclidean signed distance (in pixels)
// to an n = 4 superellipse corner of semi-axes (sx, sy) for (qx, qy) >= 0 (#441).
@(private = "file")
continuous_corner_sd :: proc(qx, qy, sx, sy: f32) -> f32 {
	if !(sx > 0) || !(sy > 0) {
		return max(qx, qy)
	}
	u := qx / sx
	v := qy / sy
	u2 := u * u
	v2 := v * v
	f := u2 * u2 + v2 * v2
	if f < 1e-12 {
		return -min(sx, sy)
	}
	f_q := math.sqrt(math.sqrt(f))
	gx := (u2 * u) / sx
	gy := (v2 * v) / sy
	gn := math.sqrt(gx * gx + gy * gy)
	if gn < 1e-12 {
		return (f_q - 1) * min(sx, sy)
	}
	return (f_q * f_q * f_q) * (f_q - 1) / gn
}

@(private = "file")
segment_dist2 :: proc(px, py, ax, ay, bx, by: f32) -> f32 {
	dx := bx - ax
	dy := by - ay
	l2 := dx * dx + dy * dy
	t: f32 = 0
	if l2 > 0 {
		t = clamp(((px - ax) * dx + (py - ay) * dy) / l2, 0, 1)
	}
	qx := ax + t * dx - px
	qy := ay + t * dy - py
	return qx * qx + qy * qy
}

// shadow_coverage is the fraction (0..1) of the pixel centred at (px, py)
// that the spread, offset and rotated shape covers.
@(private = "file")
shadow_coverage :: proc(g: ^Shadow_Geom, px, py: f32) -> f32 {
	x := px - g.cx
	y := py - g.cy
	if g.rotated {
		x, y = x * g.cs - y * g.sn, x * g.sn + y * g.cs
	}
	#partial switch g.kind {
	case .Ellipse:
		return clamp(0.5 - ellipse_sd(x, y, g.rx, g.ry), 0, 1)
	case .Path:
		inside := false
		d2 := max(f32)
		n := len(g.poly)
		j := n - 1
		for i in 0 ..< n {
			a := g.poly[j]
			b := g.poly[i]
			if (b.y > y) != (a.y > y) {
				x_int := b.x + (y - b.y) * (a.x - b.x) / (a.y - b.y)
				if x < x_int {
					inside = !inside
				}
			}
			d2 = min(d2, segment_dist2(x, y, a.x, a.y, b.x, b.y))
			j = i
		}
		d := math.sqrt(d2)
		sd := inside ? -d : d
		return clamp(0.5 - (sd - g.spread), 0, 1)
	}
	ax := abs(x)
	ay := abs(y)
	if !(g.rx > 0) || !(g.ry > 0) {
		if !g.rotated {
			// Exact area of a pixel inside an axis-aligned sharp rectangle.
			cov_x := clamp(g.hw - ax + 0.5, 0, 1)
			cov_y := clamp(g.hh - ay + 0.5, 0, 1)
			return cov_x * cov_y
		}
		return clamp(0.5 - max(ax - g.hw, ay - g.hh), 0, 1)
	}
	if g.corner_style == .Continuous {
		sx := min(g.rx * dagda.CONTINUOUS_CORNER_SMOOTHING, g.hw)
		sy := min(g.ry * dagda.CONTINUOUS_CORNER_SMOOTHING, g.hh)
		qx := ax - (g.hw - sx)
		qy := ay - (g.hh - sy)
		sd: f32
		if qx > 0 && qy > 0 {
			sd = continuous_corner_sd(qx, qy, sx, sy)
		} else {
			sd = max(qx - sx, qy - sy)
		}
		return clamp(0.5 - sd, 0, 1)
	}
	qx := ax - (g.hw - g.rx)
	qy := ay - (g.hh - g.ry)
	sd: f32
	if qx > 0 && qy > 0 {
		sd = ellipse_sd(qx, qy, g.rx, g.ry)
	} else {
		sd = max(qx - g.rx, qy - g.ry)
	}
	return clamp(0.5 - sd, 0, 1)
}

// box_blur_row blurs line in place with a box of radius r (zero outside),
// using tmp (len >= len(line)) as scratch. Integer sums, rounded halves up.
@(private = "file")
box_blur_row :: proc(line: []u16, r: int, tmp: []u16) {
	n := len(line)
	if r <= 0 || n <= 0 {
		return
	}
	copy(tmp[:n], line)
	w := 2 * r + 1
	half := w / 2
	sum := 0
	for i in 0 ..< min(r, n) {
		sum += int(tmp[i])
	}
	for i in 0 ..< n {
		if add := i + r; add < n {
			sum += int(tmp[add])
		}
		if sub := i - r - 1; sub >= 0 {
			sum -= int(tmp[sub])
		}
		line[i] = u16((sum + half) / w)
	}
}

// blur_rows applies the three box blurs to each of the h rows of w values
// in buf. A row equal to the one before it (the straight middle of a
// rectangle's shadow) copies that row's result instead of blurring again,
// so a large rectangle costs little more than its corners.
@(private = "file")
blur_rows :: proc(buf: []u16, w, h: int, radii: [3]int, tmp, prev: []u16) {
	if radii[0] <= 0 && radii[1] <= 0 && radii[2] <= 0 {
		return
	}
	for row in 0 ..< h {
		line := buf[row * w:(row + 1) * w]
		if row > 0 && slice.simple_equal(line, prev[:w]) {
			copy(line, buf[(row - 1) * w:row * w])
			continue
		}
		copy(prev[:w], line)
		for r in radii {
			box_blur_row(line, r, tmp)
		}
	}
}

// Band is the run [lo, hi) of raster rows (or columns) whose coverage is
// identical; lo < 0 when there is none worth compacting.
@(private = "file")
Band :: struct {
	lo, hi: int,
}

// band_of finds the rows i in [0, n) whose pixel centre o + i + 0.5 lies
// within half of centre c. It is used only when it is longer than the
// 2 * reach + 1 rows the compact mask keeps.
@(private = "file")
band_of :: proc(o, n: int, c, half: f32, reach: int) -> Band {
	if !(half >= 0) {
		return {-1, -1}
	}
	lo := max(int(math.ceil(c - half - 0.5)) - o, 0)
	hi := min(int(math.floor(c + half - 0.5)) - o + 1, n)
	// Guard the float edges: shrink until both ends really are inside.
	for lo < hi && abs(f32(o + lo) + 0.5 - c) > half { lo += 1 }
	for hi > lo && abs(f32(o + hi - 1) + 0.5 - c) > half { hi -= 1 }
	if hi - lo <= 2 * reach + 1 {
		return {-1, -1}
	}
	return {lo, hi}
}

@(private = "file")
band_compact_len :: proc(b: Band, n, reach: int) -> int {
	if b.lo < 0 {
		return n
	}
	return n - (b.hi - b.lo) + 2 * reach + 1
}

// band_compact_index maps a full row to its compact row.
@(private = "file")
band_compact_index :: proc(b: Band, i, reach: int) -> int {
	if b.lo < 0 || i < b.lo {
		return i
	}
	if i >= b.hi {
		return i - (b.hi - b.lo) + 2 * reach + 1
	}
	if d := i - b.lo; d < reach {
		return b.lo + d
	}
	if d := b.hi - 1 - i; d < reach {
		return b.lo + 2 * reach - d
	}
	return b.lo + reach
}

// band_full_index maps a compact row to a full row with the same coverage.
@(private = "file")
band_full_index :: proc(b: Band, ci, n, reach: int) -> int {
	if b.lo < 0 || ci < b.lo {
		return ci
	}
	if ci > b.lo + 2 * reach {
		return ci + (b.hi - b.lo) - (2 * reach + 1)
	}
	return b.lo // every band row has the same coverage
}

// transpose_u16 writes the h x w transpose of src (h rows of w values) to
// dst, in cache-sized tiles.
@(private = "file")
transpose_u16 :: proc(dst, src: []u16, w, h: int) {
	TILE :: 32
	for y0 := 0; y0 < h; y0 += TILE {
		y1 := min(y0 + TILE, h)
		for x0 := 0; x0 < w; x0 += TILE {
			x1 := min(x0 + TILE, w)
			for y in y0 ..< y1 {
				for x in x0 ..< x1 {
					dst[x * h + y] = src[y * w + x]
				}
			}
		}
	}
}

// shadow_rasterize fills an RGBA32 buffer for the raster region
// [rx0, rx0 + w) x [ry0, ry0 + h) in output pixels.
@(private = "file")
shadow_rasterize :: proc(shape: Shadow_Shape, s: dagda.Shadow, kx, ky, opacity: f32, rx0, ry0, w, h: int, radii_x, radii_y: [3]int) -> ([]u8, bool) {
	g: Shadow_Geom
	g.kind = shape.kind
	if g.kind != .Ellipse && g.kind != .Path {
		g.kind = .Rectangle
	}
	b := shape.b
	g.cx = b.x + b.w * 0.5 + s.offset.x * kx
	g.cy = b.y + b.h * 0.5 + s.offset.y * ky
	spread_x := s.spread * kx
	spread_y := s.spread * ky
	g.hw = b.w * 0.5 + spread_x
	g.hh = b.h * 0.5 + spread_y
	if !(g.hw > 0) || !(g.hh > 0) {
		return nil, false
	}
	#partial switch g.kind {
	case .Ellipse:
		g.rx, g.ry = g.hw, g.hh
	case .Path:
		g.spread = (spread_x + spread_y) * 0.5
	case:
		if shape.rx > 0 && shape.ry > 0 {
			g.rx = clamp(shape.rx + spread_x, 0, g.hw)
			g.ry = clamp(shape.ry + spread_y, 0, g.hh)
			g.corner_style = shape.corner_style
		}
	}
	if shape.angle != 0 {
		rad := -shape.angle * (math.PI / 180.0)
		g.cs = math.cos(rad)
		g.sn = math.sin(rad)
		g.rotated = true
	}
	poly_stack: [64]sdl.FPoint
	poly_heap: []sdl.FPoint
	defer delete(poly_heap)
	if g.kind == .Path {
		if len(shape.pts) < 3 {
			return nil, false
		}
		if len(shape.pts) <= len(poly_stack) {
			g.poly = poly_stack[:len(shape.pts)]
		} else {
			buf, err := make([]sdl.FPoint, len(shape.pts))
			if err != nil || len(buf) != len(shape.pts) {
				return nil, false
			}
			poly_heap = buf
			g.poly = poly_heap
		}
		for p, i in shape.pts {
			g.poly[i] = {(p.x - 0.5) * b.w, (p.y - 0.5) * b.h}
		}
	}

	// The straight middle of an unrotated rectangle: rows (and columns)
	// whose coverage is the same as their neighbours'. Every pixel's blur
	// depends only on the rows and columns within the blur's reach, so the
	// raster keeps 2 * reach + 1 of them (a compact "nine-slice" mask),
	// blurs that, and stretches the middle back out. A resized panel costs
	// its corners and edges, not its area. Other shapes use the full grid.
	reach_x := radii_x[0] + radii_x[1] + radii_x[2]
	reach_y := radii_y[0] + radii_y[1] + radii_y[2]
	row_band := Band{-1, -1}
	col_band := Band{-1, -1}
	if g.kind == .Rectangle && !g.rotated {
		eff_rx := g.corner_style == .Continuous ? min(g.rx * dagda.CONTINUOUS_CORNER_SMOOTHING, g.hw) : g.rx
		eff_ry := g.corner_style == .Continuous ? min(g.ry * dagda.CONTINUOUS_CORNER_SMOOTHING, g.hh) : g.ry
		row_band = band_of(ry0, h, g.cy, g.hh - eff_ry - 1, reach_y)
		col_band = band_of(rx0, w, g.cx, g.hw - eff_rx - 1, reach_x)
	}
	cw := band_compact_len(col_band, w, reach_x)
	ch := band_compact_len(row_band, h, reach_y)

	n := cw * ch
	work, merr := make([]u16, 2 * n + 2 * max(cw, ch))
	if merr != nil || len(work) != 2 * n + 2 * max(cw, ch) {
		return nil, false
	}
	defer delete(work)
	mask := work[:n]
	cols := work[n:2 * n]
	tmp := work[2 * n:2 * n + max(cw, ch)]
	prev := work[2 * n + max(cw, ch):]

	// Coverage at each compact row and column's full position.
	for crow in 0 ..< ch {
		py := f32(ry0 + band_full_index(row_band, crow, h, reach_y)) + 0.5
		line := mask[crow * cw:(crow + 1) * cw]
		for ccol in 0 ..< cw {
			px := f32(rx0 + band_full_index(col_band, ccol, w, reach_x)) + 0.5
			line[ccol] = u16(math.round(shadow_coverage(&g, px, py) * 65535))
		}
	}

	// Horizontal blurs on rows, then the vertical ones on the transposed
	// buffer, so both run along contiguous memory.
	blur_rows(mask, cw, ch, radii_x, tmp, prev)
	transpose_u16(cols, mask, cw, ch)
	blur_rows(cols, ch, cw, radii_y, tmp, prev)
	transpose_u16(mask, cols, ch, cw)

	pixels, perr := make([]u8, w * h * 4)
	if perr != nil || len(pixels) != w * h * 4 {
		return nil, false
	}
	colmap, cerr := make([]int, w)
	if cerr != nil || len(colmap) != w {
		delete(pixels)
		return nil, false
	}
	defer delete(colmap)
	for x in 0 ..< w {
		colmap[x] = band_compact_index(col_band, x, reach_x)
	}
	alpha := u32(clamp(math.round(f32(s.color.a) * clamp(opacity, 0, 1)), 0, 255))
	last := -1
	for y in 0 ..< h {
		crow := band_compact_index(row_band, y, reach_y)
		out := pixels[y * w * 4:(y + 1) * w * 4]
		if crow == last {
			copy(out, pixels[(y - 1) * w * 4:y * w * 4])
			continue
		}
		last = crow
		line := mask[crow * cw:(crow + 1) * cw]
		for x in 0 ..< w {
			a := (alpha * u32(line[colmap[x]]) + 32767) / 65535
			if a == 0 {
				continue
			}
			out[x * 4 + 0] = s.color.r
			out[x * 4 + 1] = s.color.g
			out[x * 4 + 2] = s.color.b
			out[x * 4 + 3] = u8(a)
		}
	}
	return pixels, true
}

// Shadow_Region is where a shadow shows ([bx0, bx1) x [by0, by1), output
// pixels) and the raster region that makes it exact there.
@(private = "package")
Shadow_Region :: struct {
	bx0, by0, bx1, by1: int,
	rx0, ry0, w, ht:    int,
	radii_x, radii_y:   [3]int,
	key:                Shadow_Cache_Key,
}

// shadow_region computes where shadow s of shape shows inside clip, with
// no raster work.
@(private = "package")
shadow_region :: proc(
	shape: Shadow_Shape,
	s: dagda.Shadow,
	kx, ky, opacity: f32,
	clip: sdl.Rect,
	id: dagda.Object_Id,
	popup: Shadow_Popup_Slot = .None,
	level: i32 = 0,
) -> (reg: Shadow_Region, ok: bool) {
	if opacity <= 0 || !dagda.shadow_valid(s) || !(shape.b.w > 0) || !(shape.b.h > 0) {
		return
	}
	b := shape.b
	x0, y0, x1, y1, eok := dagda.shadow_extent({b.x, b.y, b.w, b.h}, shape.angle, s, kx, ky)
	if !eok {
		return
	}
	reg.radii_x = dagda.shadow_blur_radii(s.blur * kx)
	reg.radii_y = dagda.shadow_blur_radii(s.blur * ky)
	reach_x := reg.radii_x[0] + reg.radii_x[1] + reg.radii_x[2]
	reach_y := reg.radii_y[0] + reg.radii_y[1] + reg.radii_y[2]

	// What shows, and what must be rasterized for it to be exact.
	reg.bx0 = max(x0, int(clip.x))
	reg.by0 = max(y0, int(clip.y))
	reg.bx1 = min(x1, int(clip.x) + int(clip.w))
	reg.by1 = min(y1, int(clip.y) + int(clip.h))
	if reg.bx1 <= reg.bx0 || reg.by1 <= reg.by0 {
		return
	}
	reg.rx0 = max(x0, reg.bx0 - reach_x)
	reg.ry0 = max(y0, reg.by0 - reach_y)
	rx1 := min(x1, reg.bx1 + reach_x)
	ry1 := min(y1, reg.by1 + reach_y)
	reg.w = rx1 - reg.rx0
	reg.ht = ry1 - reg.ry0
	if reg.w <= 0 || reg.ht <= 0 || reg.w > SHADOW_MAX_SIDE_PX || reg.ht > SHADOW_MAX_SIDE_PX {
		return
	}

	fx := math.floor(b.x)
	fy := math.floor(b.y)
	reg.key = Shadow_Cache_Key{
		id           = id,
		popup        = popup,
		level        = level,
		kind         = shape.kind,
		w            = i32(reg.w),
		h            = i32(reg.ht),
		ox           = i32(reg.rx0 - int(fx)),
		oy           = i32(reg.ry0 - int(fy)),
		bw_bits      = transmute(u32)b.w,
		bh_bits      = transmute(u32)b.h,
		bx_frac_bits = transmute(u32)(b.x - fx),
		by_frac_bits = transmute(u32)(b.y - fy),
		rx_bits      = transmute(u32)shape.rx,
		ry_bits      = transmute(u32)shape.ry,
		corner_style = shape.corner_style,
		rot_bits     = transmute(u32)(shape.angle == 0 ? f32(0) : shape.angle),
		opacity_bits = transmute(u32)clamp(opacity, 0, 1),
		kx_bits      = transmute(u32)kx,
		ky_bits      = transmute(u32)ky,
		content_hash = shadow_content_hash(s, shape.kind == .Path ? shape.pts : nil),
	}
	return reg, true
}

// shadow_pixels returns the raster for reg, from the cache or rasterized
// now. owned is true when the caller must delete the pixels.
@(private = "file")
shadow_pixels :: proc(h: ^Host, job: ^Shadow_Job, reg: ^Shadow_Region) -> (pixels: []u8, owned: bool, ok: bool) {
	c := &h.shadow_cache
	c.tick += 1
	key := reg.key
	if entry, cached := &c.entries[key]; cached {
		entry.last_use = c.tick
		return entry.pixels, false, true
	}
	raster, rok := shadow_rasterize(job.shape, job.s, job.kx, job.ky, job.opacity, reg.rx0, reg.ry0, reg.w, reg.ht, reg.radii_x, reg.radii_y)
	if !rok {
		return nil, false, false
	}
	c.rasters += 1
	bytes := i64(len(raster))
	shadow_cache_evict_slot(c, key.id, key.popup, key.level)
	if bytes <= SHADOW_CACHE_MAX_BYTES {
		if _, merr := map_insert(&c.entries, key, Shadow_Cache_Entry{pixels = raster, bytes = bytes, last_use = c.tick}); merr == nil {
			c.total_bytes += bytes
			shadow_cache_prune(c)
			if entry, still := c.entries[key]; still {
				return entry.pixels, false, true
			}
			return nil, false, false // pruned at once: the entry alone exceeds the budget
		}
	}
	return raster, true, true
}

// Shadow_Job is one shadow to composite: its shape and parameters, where
// it may show (clip), the pixels its element paints opaquely right after
// (occluder, output pixels; empty for none) and its cache slot.
@(private = "package")
Shadow_Job :: struct {
	shape:    Shadow_Shape,
	s:        dagda.Shadow,
	kx, ky:   f32,
	opacity:  f32,
	clip:     sdl.Rect,
	occluder: sdl.Rect,
	id:       dagda.Object_Id,
	popup:    Shadow_Popup_Slot,
	level:    i32,
}

// shadow_paint draws shadow s of shape, its lengths scaled by kx, ky
// (shadow units to output pixels), inside clip. id, popup and level name
// the cache slot.
@(private = "package")
shadow_paint :: proc(
	h: ^Host,
	shape: Shadow_Shape,
	s: dagda.Shadow,
	kx, ky, opacity: f32,
	clip: sdl.Rect,
	id: dagda.Object_Id,
	popup: Shadow_Popup_Slot = .None,
	level: i32 = 0,
	occluder: sdl.Rect = {}, // output pixels the caller paints opaquely right after
) -> bool {
	job := Shadow_Job{shape = shape, s = s, kx = kx, ky = ky, opacity = opacity, clip = clip, occluder = occluder, id = id, popup = popup, level = level}
	reg, ok := shadow_region(shape, s, kx, ky, opacity, clip, id, popup, level)
	if !ok || h.renderer == nil {
		return false
	}
	items := [1]Shadow_Item{{job, reg}}
	return shadow_composite(h, items[:])
}

// shadow_occlusion lets tests turn the occluder off to prove it changes no
// pixel.
@(private = "package")
shadow_occlusion := true

// shadow_batching lets tests and the benchmark turn batching (one read-back
// for a run of sibling shadows) off to prove it changes no pixel.
@(private = "package")
shadow_batching := true

SHADOW_BATCH_MAX :: 128

@(private = "package")
Shadow_Item :: struct {
	job: Shadow_Job,
	reg: Shadow_Region,
}

// Blend tables: gradient_blend_exact's arithmetic for one source channel
// value v at every source alpha sa and destination value d, indexed
// [sa << 8 | d]. The same f32 expression, evaluated once per entry, so the
// table gives bit-identical results; the shadow colour is constant across
// a raster, so a lookup replaces the float maths per pixel.
@(private = "package")
Blend_Table :: [65536]u8

@(private = "file")
SHADOW_BLEND_TABLES_MAX :: 32

@(private = "file")
shadow_channel_table :: proc(c: ^Shadow_Cache, v: u8) -> ^Blend_Table {
	if t, ok := c.blend_tables[v]; ok {
		return t
	}
	if len(c.blend_tables) >= SHADOW_BLEND_TABLES_MAX {
		for _, t in c.blend_tables { free(t) }
		clear(&c.blend_tables)
	}
	t := new(Blend_Table)
	if t == nil {
		return nil
	}
	for sa in 0 ..< 256 {
		for d in 0 ..< 256 {
			i := sa << 8 | d
			switch sa {
			case 0:
				t[i] = u8(d)
			case 255:
				t[i] = v
			case:
				fa := f32(sa) / 255.0
				inv := 1.0 - fa
				t[i] = u8(clamp(math.floor(f32(v) * fa + f32(d) * inv + 0.5), 0, 255))
			}
		}
	}
	c.blend_tables[v] = t
	return t
}

@(private = "file")
shadow_alpha_table :: proc(c: ^Shadow_Cache) -> ^Blend_Table {
	if c.alpha_table != nil {
		return c.alpha_table
	}
	t := new(Blend_Table)
	if t == nil {
		return nil
	}
	for sa in 0 ..< 256 {
		for d in 0 ..< 256 {
			i := sa << 8 | d
			switch sa {
			case 0:
				t[i] = u8(d)
			case 255:
				t[i] = 255
			case:
				fa := f32(sa) / 255.0
				inv := 1.0 - fa
				t[i] = u8(clamp(math.floor(f32(sa) + f32(d) * inv + 0.5), 0, 255))
			}
		}
	}
	c.alpha_table = t
	return t
}

// shadow_upload_texture returns the cache's streaming texture, at least
// w x h, recreated only when it must grow or the renderer changed.
@(private = "file")
shadow_upload_texture :: proc(c: ^Shadow_Cache, r: ^sdl.Renderer, w, h: int) -> ^sdl.Texture {
	if c.texture != nil && c.texture_renderer == r && c.texture_w >= w && c.texture_h >= h {
		return c.texture
	}
	if c.texture != nil && c.texture_renderer == r {
		sdl.DestroyTexture(c.texture)
	}
	c.texture = nil
	tw := max(w, c.texture_renderer == r ? c.texture_w : 0)
	th := max(h, c.texture_renderer == r ? c.texture_h : 0)
	tex := sdl.CreateTexture(r, .RGBA32, .STREAMING, i32(tw), i32(th))
	if tex == nil {
		return nil
	}
	_ = sdl.SetTextureBlendMode(tex, sdl.BLENDMODE_NONE)
	_ = sdl.SetTextureScaleMode(tex, .NEAREST)
	c.texture, c.texture_renderer, c.texture_w, c.texture_h = tex, r, tw, th
	return tex
}

// shadow_composite blends the shadows of items, in order, over the
// backbuffer: one read-back of the union of their visible regions, an exact
// table-driven blend on the CPU that skips each shadow's occluder, one
// upload, and one copy back per region. Pixels outside every region are not
// written. Later items must not overlap anything drawn after the first item
// and before them (shadow_batch_paint checks this).
@(private = "package")
shadow_composite :: proc(h: ^Host, items: []Shadow_Item) -> bool {
	r := h.renderer
	c := &h.shadow_cache
	if len(items) == 0 {
		return false
	}
	if !c.gpu_blend_env_read {
		val, set := damage_env_bool(SHADOW_ENV_GPU_BLEND)
		c.gpu_blend_env_read, c.gpu_blend_env_off = true, set && !val
	}
	if shadow_gpu_blend && !c.gpu_blend_env_off && host_is_main_target(h) && !renderer_is_software(r) {
		started := time.tick_now()
		defer c.paint_time += time.tick_since(started)
		done := true
		for &it in items {
			done = shadow_composite_gpu(h, &it) && done
		}
		return done
	}
	// The read-back below runs the queued drawing anyway; do it first so
	// paint_time counts the shadows' own work.
	_ = sdl.FlushRenderer(r)
	started := time.tick_now()
	defer c.paint_time += time.tick_since(started)

	if !host_is_main_target(h) {
		// An offscreen target: blend each shadow with the renderer.
		done := true
		for &it in items {
			done = shadow_composite_texture(h, &it) && done
		}
		return done
	}

	ux0, uy0, ux1, uy1 := items[0].reg.bx0, items[0].reg.by0, items[0].reg.bx1, items[0].reg.by1
	for it in items[1:] {
		ux0 = min(ux0, it.reg.bx0)
		uy0 = min(uy0, it.reg.by0)
		ux1 = max(ux1, it.reg.bx1)
		uy1 = max(uy1, it.reg.by1)
	}
	uw := ux1 - ux0
	uh := uy1 - uy0
	area := sdl.Rect{i32(ux0), i32(uy0), i32(uw), i32(uh)}
	prev_clip: sdl.Rect
	had_clip := sdl.RenderClipEnabled(r)
	if had_clip {
		sdl.GetRenderClipRect(r, &prev_clip)
	}
	defer text_box_pop_clip(r, prev_clip, had_clip)
	sdl.SetRenderClipRect(r, &area)
	surf := sdl.RenderReadPixels(r, &area)
	if surf == nil {
		return false
	}
	c.readbacks += 1
	defer sdl.DestroySurface(surf)
	m := surf
	if surf.format != .RGBA32 {
		m = sdl.ConvertSurface(surf, .RGBA32)
		if m == nil {
			return false
		}
	}
	defer if m != surf { sdl.DestroySurface(m) }
	if m.pixels == nil || int(m.w) < uw || int(m.h) < uh {
		return false
	}
	pitch := int(m.pitch)
	dst := ([^]u8)(m.pixels)
	alpha := shadow_alpha_table(c)
	if alpha == nil {
		return false
	}

	blended: [SHADOW_BATCH_MAX]bool
	for &it, n in items {
		pixels, owned, pok := shadow_pixels(h, &it.job, &it.reg)
		if !pok {
			continue
		}
		defer if owned { delete(pixels) }
		rg := it.reg
		col := it.job.s.color
		tr := shadow_channel_table(c, col.r)
		tg := shadow_channel_table(c, col.g)
		tb := shadow_channel_table(c, col.b)
		if tr == nil || tg == nil || tb == nil {
			continue
		}
		occ := it.job.occluder
		ox0, ox1 := rg.bx1, rg.bx1
		oy0, oy1 := 0, 0
		if shadow_occlusion && occ.w > 0 && occ.h > 0 {
			ox0 = clamp(int(occ.x), rg.bx0, rg.bx1)
			ox1 = clamp(int(occ.x) + int(occ.w), ox0, rg.bx1)
			oy0 = int(occ.y)
			oy1 = int(occ.y) + int(occ.h)
		}
		for y in rg.by0 ..< rg.by1 {
			src := pixels[((y - rg.ry0) * rg.w + (rg.bx0 - rg.rx0)) * 4:]
			out := dst[(y - uy0) * pitch + (rg.bx0 - ux0) * 4:]
			skip0, skip1 := rg.bx1, rg.bx1
			if y >= oy0 && y < oy1 && ox1 > ox0 {
				skip0, skip1 = ox0, ox1
			}
			for x := rg.bx0; x < rg.bx1; x += 1 {
				if x == skip0 {
					x = skip1 - 1
					continue
				}
				i := (x - rg.bx0) * 4
				sa := int(src[i + 3])
				if sa == 0 {
					continue
				}
				k := sa << 8
				out[i + 0] = tr[k | int(out[i + 0])]
				out[i + 1] = tg[k | int(out[i + 1])]
				out[i + 2] = tb[k | int(out[i + 2])]
				out[i + 3] = alpha[k | int(out[i + 3])]
			}
		}
		blended[n] = true
	}

	tex := shadow_upload_texture(c, r, uw, uh)
	if tex == nil {
		return false
	}
	up := sdl.Rect{0, 0, i32(uw), i32(uh)}
	if !sdl.UpdateTexture(tex, &up, m.pixels, m.pitch) {
		return false
	}
	done := true
	for it, n in items {
		if !blended[n] {
			done = false
			continue
		}
		rg := it.reg
		src := sdl.FRect{f32(rg.bx0 - ux0), f32(rg.by0 - uy0), f32(rg.bx1 - rg.bx0), f32(rg.by1 - rg.by0)}
		dr := sdl.FRect{f32(rg.bx0), f32(rg.by0), f32(rg.bx1 - rg.bx0), f32(rg.by1 - rg.by0)}
		done = sdl.RenderTexture(r, tex, &src, &dr) && done
	}
	return done
}

// shadow_gpu_blend lets a GPU renderer blend shadows itself
// (shadow_composite_gpu) instead of reading the backbuffer back for the
// exact CPU blend. The software renderer always takes the exact blend.
// Tests turn it off to compare the two.
@(private = "package")
shadow_gpu_blend := true

SHADOW_ENV_GPU_BLEND :: "DAGDA_SHADOW_GPU_BLEND"

@(private = "package")
renderer_is_software :: proc(r: ^sdl.Renderer) -> bool {
	return r != nil && string(sdl.GetRendererName(r)) == "software"
}

// shadow_composite_gpu blends one shadow over the backbuffer with the
// renderer's own blend, from a texture of its cached raster that is
// uploaded once. Reading the backbuffer back waits for the GPU to finish
// everything drawn so far, a stall of a millisecond or more per shadow;
// the GPU blend can differ from the exact table blend by one level in a
// channel. A raster too large to cache goes through a one-off texture.
@(private = "file")
shadow_composite_gpu :: proc(h: ^Host, it: ^Shadow_Item) -> bool {
	r := h.renderer
	c := &h.shadow_cache
	pixels, owned, pok := shadow_pixels(h, &it.job, &it.reg)
	if !pok {
		return false
	}
	if owned {
		delete(pixels)
		return shadow_composite_texture(h, it)
	}
	entry, found := &c.entries[it.reg.key]
	if !found {
		return shadow_composite_texture(h, it)
	}
	rg := it.reg
	if entry.texture == nil || entry.texture_renderer != r {
		if entry.texture != nil && entry.texture_renderer == r {
			sdl.DestroyTexture(entry.texture)
		}
		entry.texture = nil
		tex := sdl.CreateTexture(r, .RGBA32, .STATIC, i32(rg.w), i32(rg.ht))
		if tex == nil {
			return false
		}
		_ = sdl.SetTextureBlendMode(tex, sdl.BLENDMODE_BLEND)
		_ = sdl.SetTextureScaleMode(tex, .NEAREST)
		if !sdl.UpdateTexture(tex, nil, raw_data(entry.pixels), i32(rg.w * 4)) {
			sdl.DestroyTexture(tex)
			return false
		}
		entry.texture, entry.texture_renderer = tex, r
	}
	bw := rg.bx1 - rg.bx0
	bh := rg.by1 - rg.by0
	if bw <= 0 || bh <= 0 {
		return true
	}
	// Only the region's pixels change, as with the read-back blend.
	area := sdl.Rect{i32(rg.bx0), i32(rg.by0), i32(bw), i32(bh)}
	prev_clip: sdl.Rect
	had_clip := sdl.RenderClipEnabled(r)
	if had_clip {
		sdl.GetRenderClipRect(r, &prev_clip)
	}
	defer text_box_pop_clip(r, prev_clip, had_clip)
	sdl.SetRenderClipRect(r, &area)
	src := sdl.FRect{f32(rg.bx0 - rg.rx0), f32(rg.by0 - rg.ry0), f32(bw), f32(bh)}
	dst := sdl.FRect{f32(rg.bx0), f32(rg.by0), f32(bw), f32(bh)}
	c.gpu_blends += 1
	return sdl.RenderTexture(r, entry.texture, &src, &dst)
}

// shadow_composite_texture blends one shadow with the renderer's own blend
// (an offscreen render target, where there is no backbuffer to read).
@(private = "file")
shadow_composite_texture :: proc(h: ^Host, it: ^Shadow_Item) -> bool {
	r := h.renderer
	pixels, owned, pok := shadow_pixels(h, &it.job, &it.reg)
	if !pok {
		return false
	}
	defer if owned { delete(pixels) }
	rg := it.reg
	bw := rg.bx1 - rg.bx0
	bh := rg.by1 - rg.by0
	sub, err := make([]u8, bw * bh * 4)
	if err != nil || len(sub) != bw * bh * 4 {
		return false
	}
	defer delete(sub)
	for row in 0 ..< bh {
		from := ((rg.by0 - rg.ry0 + row) * rg.w + (rg.bx0 - rg.rx0)) * 4
		copy(sub[row * bw * 4:(row + 1) * bw * 4], pixels[from:from + bw * 4])
	}
	tex := sdl.CreateTexture(r, .RGBA32, .STATIC, i32(bw), i32(bh))
	if tex == nil {
		return false
	}
	defer sdl.DestroyTexture(tex)
	_ = sdl.SetTextureBlendMode(tex, sdl.BLENDMODE_BLEND)
	_ = sdl.SetTextureScaleMode(tex, .NEAREST)
	if !sdl.UpdateTexture(tex, nil, raw_data(sub), i32(bw * 4)) {
		return false
	}
	dst := sdl.FRect{f32(rg.bx0), f32(rg.by0), f32(bw), f32(bh)}
	return sdl.RenderTexture(r, tex, nil, &dst)
}

// shadow_graphic_job describes the Graphic shadow of a canvas element: b
// is its bounds in output pixels, sx, sy the display scale. The clip is
// the one the element is painted under (not its own bounds).
@(private = "file")
shadow_graphic_job :: proc(h: ^Host, el: dagda.Resolved_Element, b: sdl.FRect, g: Graphic, sx, sy, angle, opacity: f32) -> (job: Shadow_Job, ok: bool) {
	sh, has_sh := graphic_resolved_shadow(g)
	if !shadow_kind_paints(el.kind) || !has_sh {
		return
	}
	r := h.renderer
	scale := frame_canvas_scale(h.frame, el.zoomed)
	kx := scale * sx
	ky := scale * sy
	shape := Shadow_Shape{kind = el.kind, b = b, angle = angle}
	#partial switch el.kind {
	case .Path:
		pts, pok := path_points_for(h, el.info.id)
		if !pok {
			return
		}
		shape.pts = pts
	case .Ellipse:
		if g.corner_radius > 0 && kx > 0 && ky > 0 {
			// As draw_contour: a positive radius caps the minor semi-axis.
			factor := min(1, 2 * g.corner_radius / min(b.w / kx, b.h / ky))
			shape.b.w = b.w * factor
			shape.b.h = b.h * factor
			shape.b.x = b.x + (b.w - shape.b.w) / 2
			shape.b.y = b.y + (b.h - shape.b.h) / 2
		}
	case .Rectangle:
		if g.corner_radius > 0 {
			shape.rx = clamp(g.corner_radius * kx, 0, b.w * 0.5)
			shape.ry = clamp(g.corner_radius * ky, 0, b.h * 0.5)
			shape.corner_style = g.corner_style
		}
	case:
		shape.kind = .Rectangle
	}
	clip := canvas_clip_rect({0, 0, h.viewport.width * sx, h.viewport.height * sy})
	if sdl.RenderClipEnabled(r) {
		prev: sdl.Rect
		sdl.GetRenderClipRect(r, &prev)
		clip = intersect_sdl_rect(clip, prev)
	}
	if clip.w <= 0 || clip.h <= 0 {
		return
	}
	// The pixels the element itself paints opaquely next: an unrotated
	// rectangle or ellipse with an opaque solid fill hides the shadow
	// there, so those pixels need no compositing. A surface replaces the
	// fill and any element gradient; a gradient or bevel is not solid.
	fill_a := g.fill.a
	_, has_grad := dagda.gradient_of(h.frame, el.info.id)
	if surf, has_surf := g.surface.?; has_surf && (el.kind == .Rectangle || el.kind == .Ellipse || el.kind == .Path) {
		has_grad = dagda.surface_needs_raster(surf)
		fill_a = surf.color.a
	}
	occluder: sdl.Rect
	if !has_grad && angle == 0 && fill_a == 255 &&
	   (el.kind == .Rectangle || el.kind == .Ellipse) {
		inset: f32 = 1
		if g.stroke.a > 0 && g.stroke_width > 0 {
			inset += g.stroke_width * max(kx, ky)
		}
		ix, iy: f32
		if el.kind == .Ellipse {
			ix = shape.b.w * 0.5 * (1 - math.SQRT_TWO * 0.5)
			iy = shape.b.h * 0.5 * (1 - math.SQRT_TWO * 0.5)
		} else {
			iy = shape.ry
		}
		ob := shape.b
		x0 := math.ceil(ob.x + ix + inset)
		y0 := math.ceil(ob.y + iy + inset)
		x1 := math.floor(ob.x + ob.w - ix - inset)
		y1 := math.floor(ob.y + ob.h - iy - inset)
		if x1 > x0 && y1 > y0 {
			occluder = {i32(x0), i32(y0), i32(x1 - x0), i32(y1 - y0)}
		}
	}
	return {shape = shape, s = sh, kx = kx, ky = ky, opacity = opacity, clip = clip, occluder = occluder, id = el.info.id}, true
}

// shadow_draw_graphic paints the Graphic shadow of a canvas element beneath
// it. b is the element's bounds in output pixels, sx, sy the display scale.
//
// Batching: the first shadow of a run of sibling canvas graphics also
// composites the shadows of the following siblings that may join (see
// shadow_batch_scan), with the same single read-back; those siblings then
// skip their own. The pixels are exactly those of compositing each shadow
// just before its element.
@(private = "package")
shadow_draw_graphic :: proc(h: ^Host, el: dagda.Resolved_Element, b: sdl.FRect, g: Graphic, sx, sy, angle, opacity: f32) {
	c := &h.shadow_cache
	if el.info.id in c.batch_done {
		return // composited by an earlier shadow's batch this frame
	}
	job, ok := shadow_graphic_job(h, el, b, g, sx, sy, angle, opacity)
	if !ok || h.renderer == nil {
		return
	}
	reg, rok := shadow_region(job.shape, job.s, job.kx, job.ky, job.opacity, job.clip, job.id)
	if !rok {
		return
	}
	items: [SHADOW_BATCH_MAX]Shadow_Item
	items[0] = {job, reg}
	n := 1
	if shadow_batching {
		n = shadow_batch_scan(h, el, sx, sy, items[:])
	}
	_ = shadow_composite(h, items[:n])
	if n > 1 {
		for it in items[1:n] {
			c.batch_done[it.job.id] = {}
		}
	}
}

@(private = "file")
rect_overlaps :: proc(a: sdl.Rect, x0, y0, x1, y1: int) -> bool {
	return int(a.x) < x1 && x0 < int(a.x) + int(a.w) && int(a.y) < y1 && y0 < int(a.y) + int(a.h)
}

// painted_px is a conservative rectangle of the output pixels element e
// may paint: its bounds (rotated box) rounded out and grown by its stroke
// and two pixels.
@(private = "file")
painted_px :: proc(h: ^Host, e: dagda.Resolved_Element, g: Graphic, has_graphic: bool, sx, sy: f32) -> sdl.Rect {
	b := scale_frect({e.bounds.x, e.bounds.y, e.bounds.width, e.bounds.height}, sx, sy)
	grow: f32 = 2
	if has_graphic && g.stroke.a > 0 && g.stroke_width > 0 {
		grow += g.stroke_width * frame_canvas_scale(h.frame, e.zoomed) * max(sx, sy)
	}
	if angle := dagda.rotation_of(h.frame, e.info.id); angle != 0 {
		aabb := dagda.rotated_aabb({b.x, b.y, b.w, b.h}, angle)
		b = {aabb.x, aabb.y, aabb.width, aabb.height}
	}
	return canvas_outer_rect({b.x - grow, b.y - grow, b.w + 2 * grow, b.h + 2 * grow})
}

// shadow_batch_scan fills items[1:] with the shadows of the canvas
// graphics after el that can be composited now, with el's (items[0]), and
// returns how many items there are. A sibling's shadow joins only if its
// region overlaps nothing painted from el up to it (conservatively, each
// element's painted rectangle), so compositing it early leaves exactly the
// pixels that compositing it just before its element would. The scan stops
// at anything it cannot bound: other element kinds, clipped, zoomed or
// overlay elements, transitions, scroll containers, zoom, and offscreen
// targets.
@(private = "file")
shadow_batch_scan :: proc(h: ^Host, el: dagda.Resolved_Element, sx, sy: f32, items: []Shadow_Item) -> int {
	r := h.renderer
	if !host_is_main_target(h) || h.damage.has_clip || h.frame.has_zoom || len(h.frame.scroll_containers) > 0 ||
	   len(h.transitions.tracks) > 0 || el.has_clip || el.zoomed || el.window_overlay {
		return 1
	}
	idx := -1
	for e, i in h.frame.elements {
		if e.info.id == el.info.id {
			idx = i
			break
		}
	}
	if idx < 0 {
		return 1
	}
	graphic_of :: proc(h: ^Host, id: dagda.Object_Id) -> (Graphic, bool) {
		for g in h.app.graphics {
			if g.id == id {
				return g, true
			}
		}
		return {}, false
	}
	painted: [SHADOW_BATCH_MAX * 4]sdl.Rect
	np := 0
	g0, has0 := graphic_of(h, el.info.id)
	painted[np] = painted_px(h, el, g0, has0, sx, sy)
	np += 1
	n := 1
	scan: for j in idx + 1 ..< len(h.frame.elements) {
		if n >= len(items) || np >= len(painted) {
			break
		}
		e := h.frame.elements[j]
		#partial switch e.kind {
		case .Rectangle, .Ellipse, .Line, .Image, .Path:
		case:
			break scan // other kinds paint text, focus rings or chrome
		}
		if e.has_clip || e.zoomed || e.window_overlay {
			break
		}
		g, has := graphic_of(h, e.info.id)
		if _, sok := graphic_resolved_shadow(g); has && sok && shadow_kind_paints(e.kind) {
			b := scale_frect({e.bounds.x, e.bounds.y, e.bounds.width, e.bounds.height}, sx, sy)
			if b.w > 0 && b.h > 0 {
				job, jok := shadow_graphic_job(h, e, b, g, sx, sy, dagda.rotation_of(h.frame, e.info.id), 1)
				if !jok {
					break
				}
				if reg, rok := shadow_region(job.shape, job.s, job.kx, job.ky, job.opacity, job.clip, job.id); rok {
					for p in painted[:np] {
						if rect_overlaps(p, reg.bx0, reg.by0, reg.bx1, reg.by1) {
							break scan
						}
					}
					items[n] = {job, reg}
					n += 1
				}
			}
		}
		painted[np] = painted_px(h, e, g, has, sx, sy)
		np += 1
	}
	return n
}

// popup_shadow_draw paints Palette.popup_shadow beneath a host popup whose
// rectangle is rect (logical points), cut off at the window edge (win_clip).
// A chrome popup surface that sets its own shadow replaces it (#313).
@(private = "package")
popup_shadow_draw :: proc(h: ^Host, rect: dagda.Rect, win_clip: sdl.Rect, scale_x, scale_y: f32, slot: Shadow_Popup_Slot, level: int = 0) {
	s, has := host_palette(h).popup_shadow.?
	if slot != .Spelling {
		// #313: the popup surface's own shadow (the spelling menu keeps its flat look).
		if own, paints, overrides := chrome_popup_shadow_override(h); overrides {
			s, has = own, paints
		}
	}
	if !has || !dagda.shadow_valid(s) || rect.width <= 0 || rect.height <= 0 {
		return
	}
	b := scale_frect({rect.x, rect.y, rect.width, rect.height}, scale_x, scale_y)
	_ = shadow_paint(h, {kind = .Rectangle, b = b}, s, scale_x, scale_y, 1, win_clip, 0, slot, i32(level))
}

// host_shadow_of is dagda.shadow_of over h.frame.shadows through an id
// index once the table is long: button surface shadows add one entry per
// button, and painting looks a shadow up for every element it draws (#506).
@(private = "package")
host_shadow_of :: proc(h: ^Host, id: dagda.Object_Id) -> (dagda.Shadow, bool) {
	shadows := h.frame.shadows
	if len(shadows) <= HOST_TABLE_LINEAR_THRESHOLD {
		return dagda.shadow_of(h.frame, id)
	}
	if h.shadow_index_gen != h.shadow_gen || h.shadow_index_data != raw_data(shadows) || h.shadow_index_len != len(shadows) {
		clear(&h.shadow_index)
		for entry, i in shadows {
			if !dagda.shadow_valid(entry.shadow) {
				continue
			}
			if _, seen := h.shadow_index[entry.id]; !seen {
				h.shadow_index[entry.id] = i
			}
		}
		h.shadow_index_gen, h.shadow_index_data, h.shadow_index_len = h.shadow_gen, raw_data(shadows), len(shadows)
	}
	i, found := h.shadow_index[id]
	if !found {
		return {}, false
	}
	return shadows[i].shadow, true
}
