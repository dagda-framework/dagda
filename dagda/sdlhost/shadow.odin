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
}

Shadow_Cache :: struct {
	entries:     map[Shadow_Cache_Key]Shadow_Cache_Entry,
	total_bytes: i64,
	tick:        u64,
	rasters:     u64,           // rasterizations so far (tests and benchmarks read it)
	paint_time:  time.Duration, // time spent in shadow_paint so far, likewise
}

shadow_cache_destroy :: proc(c: ^Shadow_Cache) {
	for _, entry in c.entries {
		delete(entry.pixels)
	}
	delete(c.entries)
	c^ = {}
}

@(private = "file")
shadow_cache_remove :: proc(c: ^Shadow_Cache, key: Shadow_Cache_Key) {
	if entry, ok := c.entries[key]; ok {
		delete(entry.pixels)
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
	clear(&h.shadows)
	h.frame.shadows = nil
	for g, i in h.app.graphics {
		if !dagda.shadow_valid(g.shadow) {
			continue
		}
		first := true
		for earlier in h.app.graphics[:i] {
			if earlier.id == g.id {
				first = false
				break
			}
		}
		if !first {
			continue
		}
		el, found := dagda.find(h.frame, g.id)
		if !found || !shadow_kind_paints(el.kind) {
			continue
		}
		prev := len(h.shadows)
		if n, err := append(&h.shadows, dagda.Element_Shadow{id = g.id, shadow = g.shadow}); err != nil || n != 1 || len(h.shadows) != prev + 1 {
			clear(&h.shadows)
			return false
		}
	}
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
	kind:   dagda.Element_Kind, // .Rectangle (also images and popups), .Ellipse or .Path
	b:      sdl.FRect,          // unrotated bounds (an ellipse already capped by corner_radius)
	rx, ry: f32,                // corner radii of a rectangle
	pts:    []dagda.Point,      // .Path: closed polygon, normalized to b
	angle:  f32,                // clockwise degrees about b's centre
}

@(private = "file")
Shadow_Geom :: struct {
	kind:     dagda.Element_Kind,
	cx, cy:   f32, // shape centre after offset
	hw, hh:   f32, // spread half extents
	rx, ry:   f32, // spread corner radii (rectangle) or semi-axes (ellipse)
	cs, sn:   f32, // inverse rotation
	rotated:  bool,
	spread:   f32, // .Path: average spread in pixels
	poly:     []sdl.FPoint, // .Path: vertices relative to the centre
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
		row_band = band_of(ry0, h, g.cy, g.hh - g.ry - 1, reach_y)
		col_band = band_of(rx0, w, g.cx, g.hw - g.rx - 1, reach_x)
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
	r := h.renderer
	if r == nil || opacity <= 0 || !dagda.shadow_valid(s) || !(shape.b.w > 0) || !(shape.b.h > 0) {
		return false
	}
	// The readback below would run the queued drawing anyway; do it first
	// so paint_time counts the shadow's own work.
	_ = sdl.FlushRenderer(r)
	started := time.tick_now()
	defer h.shadow_cache.paint_time += time.tick_since(started)
	b := shape.b
	x0, y0, x1, y1, ok := dagda.shadow_extent({b.x, b.y, b.w, b.h}, shape.angle, s, kx, ky)
	if !ok {
		return false
	}
	radii_x := dagda.shadow_blur_radii(s.blur * kx)
	radii_y := dagda.shadow_blur_radii(s.blur * ky)
	reach_x := radii_x[0] + radii_x[1] + radii_x[2]
	reach_y := radii_y[0] + radii_y[1] + radii_y[2]

	// What shows, and what must be rasterized for it to be exact.
	bx0 := max(x0, int(clip.x))
	by0 := max(y0, int(clip.y))
	bx1 := min(x1, int(clip.x) + int(clip.w))
	by1 := min(y1, int(clip.y) + int(clip.h))
	if bx1 <= bx0 || by1 <= by0 {
		return false
	}
	rx0 := max(x0, bx0 - reach_x)
	ry0 := max(y0, by0 - reach_y)
	rx1 := min(x1, bx1 + reach_x)
	ry1 := min(y1, by1 + reach_y)
	w := rx1 - rx0
	ht := ry1 - ry0
	if w <= 0 || ht <= 0 || w > SHADOW_MAX_SIDE_PX || ht > SHADOW_MAX_SIDE_PX {
		return false
	}

	fx := math.floor(b.x)
	fy := math.floor(b.y)
	key := Shadow_Cache_Key{
		id           = id,
		popup        = popup,
		level        = level,
		kind         = shape.kind,
		w            = i32(w),
		h            = i32(ht),
		ox           = i32(rx0 - int(fx)),
		oy           = i32(ry0 - int(fy)),
		bw_bits      = transmute(u32)b.w,
		bh_bits      = transmute(u32)b.h,
		bx_frac_bits = transmute(u32)(b.x - fx),
		by_frac_bits = transmute(u32)(b.y - fy),
		rx_bits      = transmute(u32)shape.rx,
		ry_bits      = transmute(u32)shape.ry,
		rot_bits     = transmute(u32)(shape.angle == 0 ? f32(0) : shape.angle),
		opacity_bits = transmute(u32)clamp(opacity, 0, 1),
		kx_bits      = transmute(u32)kx,
		ky_bits      = transmute(u32)ky,
		content_hash = shadow_content_hash(s, shape.kind == .Path ? shape.pts : nil),
	}

	c := &h.shadow_cache
	c.tick += 1
	pixels: []u8
	owned := false
	defer if owned { delete(pixels) }
	if entry, cached := &c.entries[key]; cached {
		entry.last_use = c.tick
		pixels = entry.pixels
	} else {
		raster, rok := shadow_rasterize(shape, s, kx, ky, opacity, rx0, ry0, w, ht, radii_x, radii_y)
		if !rok {
			return false
		}
		c.rasters += 1
		bytes := i64(len(raster))
		shadow_cache_evict_slot(c, id, popup, level)
		if bytes <= SHADOW_CACHE_MAX_BYTES {
			if _, merr := map_insert(&c.entries, key, Shadow_Cache_Entry{pixels = raster, bytes = bytes, last_use = c.tick}); merr == nil {
				c.total_bytes += bytes
				shadow_cache_prune(c)
				if entry, still := c.entries[key]; still {
					pixels = entry.pixels
				} else {
					return false // pruned at once: the entry alone exceeds the budget
				}
			} else {
				pixels, owned = raster, true
			}
		} else {
			pixels, owned = raster, true
		}
	}

	// Composite what shows, less the occluder: up to four strips around it.
	prev_clip: sdl.Rect
	had_clip := sdl.RenderClipEnabled(r)
	if had_clip {
		sdl.GetRenderClipRect(r, &prev_clip)
	}
	defer text_box_pop_clip(r, prev_clip, had_clip)
	ox0, oy0, ox1, oy1 := bx0, by0, bx0, by0 // empty
	if shadow_occlusion && occluder.w > 0 && occluder.h > 0 {
		ox0 = clamp(int(occluder.x), bx0, bx1)
		oy0 = clamp(int(occluder.y), by0, by1)
		ox1 = clamp(int(occluder.x) + int(occluder.w), ox0, bx1)
		oy1 = clamp(int(occluder.y) + int(occluder.h), oy0, by1)
	}
	if ox1 <= ox0 || oy1 <= oy0 {
		return shadow_composite(r, pixels, w, rx0, ry0, {i32(bx0), i32(by0), i32(bx1 - bx0), i32(by1 - by0)})
	}
	pieces := [4]sdl.Rect{
		{i32(bx0), i32(by0), i32(bx1 - bx0), i32(oy0 - by0)}, // above
		{i32(bx0), i32(oy1), i32(bx1 - bx0), i32(by1 - oy1)}, // below
		{i32(bx0), i32(oy0), i32(ox0 - bx0), i32(oy1 - oy0)}, // left
		{i32(ox1), i32(oy0), i32(bx1 - ox1), i32(oy1 - oy0)}, // right
	}
	done := true
	for piece in pieces {
		if piece.w > 0 && piece.h > 0 {
			done = shadow_composite(r, pixels, w, rx0, ry0, piece) && done
		}
	}
	return done
}

// shadow_occlusion lets tests turn the occluder off to prove it changes no
// pixel.
@(private = "package")
shadow_occlusion := true

// shadow_composite blends the part draw (output pixels) of a raster whose
// top-left pixel is (rx0, ry0) and rows are w pixels wide.
@(private = "file")
shadow_composite :: proc(r: ^sdl.Renderer, pixels: []u8, w, rx0, ry0: int, draw: sdl.Rect) -> bool {
	dw := int(draw.w)
	dh := int(draw.h)
	src := pixels
	sub: []u8
	defer delete(sub)
	if dw != w || int(draw.x) != rx0 || int(draw.y) != ry0 || len(pixels) != dw * dh * 4 {
		buf, err := make([]u8, dw * dh * 4)
		if err != nil || len(buf) != dw * dh * 4 {
			return false
		}
		sub = buf
		for row in 0 ..< dh {
			from := ((int(draw.y) - ry0 + row) * w + (int(draw.x) - rx0)) * 4
			copy(sub[row * dw * 4:(row + 1) * dw * 4], pixels[from:from + dw * 4])
		}
		src = sub
	}
	clip := draw
	sdl.SetRenderClipRect(r, &clip)
	if sdl.GetRenderTarget(r) == nil && gradient_blend_exact(r, draw, src) {
		return true
	}
	// An offscreen target (or a failed readback): blend with the renderer.
	tex := sdl.CreateTexture(r, .RGBA32, .STATIC, draw.w, draw.h)
	if tex == nil {
		return false
	}
	defer sdl.DestroyTexture(tex)
	_ = sdl.SetTextureBlendMode(tex, sdl.BLENDMODE_BLEND)
	_ = sdl.SetTextureScaleMode(tex, .NEAREST)
	if !sdl.UpdateTexture(tex, nil, raw_data(src), draw.w * 4) {
		return false
	}
	dst := sdl.FRect{f32(draw.x), f32(draw.y), f32(draw.w), f32(draw.h)}
	return sdl.RenderTexture(r, tex, nil, &dst)
}

// shadow_draw_graphic paints the Graphic shadow of a canvas element beneath
// it, inside the clip the element is painted under (not its own bounds).
// b is the element's bounds in output pixels, sx, sy the display scale.
@(private = "package")
shadow_draw_graphic :: proc(h: ^Host, el: dagda.Resolved_Element, b: sdl.FRect, g: Graphic, sx, sy, angle, opacity: f32) {
	if !shadow_kind_paints(el.kind) || !dagda.shadow_valid(g.shadow) {
		return
	}
	r := h.renderer
	scale := frame_canvas_scale(h.frame, el.zoomed)
	kx := scale * sx
	ky := scale * sy
	shape := Shadow_Shape{kind = el.kind, b = b, angle = angle}
	#partial switch el.kind {
	case .Path:
		pts, ok := path_points_for(h, el.info.id)
		if !ok {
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
	// there, so those pixels need no compositing.
	occluder: sdl.Rect
	if _, has_grad := dagda.gradient_of(h.frame, el.info.id); !has_grad && angle == 0 && g.fill.a == 255 &&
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
	_ = shadow_paint(h, shape, g.shadow, kx, ky, opacity, clip, el.info.id, occluder = occluder)
}

// popup_shadow_draw paints Palette.popup_shadow beneath a host popup whose
// rectangle is rect (logical points), cut off at the window edge (win_clip).
@(private = "package")
popup_shadow_draw :: proc(h: ^Host, rect: dagda.Rect, win_clip: sdl.Rect, scale_x, scale_y: f32, slot: Shadow_Popup_Slot, level: int = 0) {
	s, has := host_palette(h).popup_shadow.?
	if !has || !dagda.shadow_valid(s) || rect.width <= 0 || rect.height <= 0 {
		return
	}
	b := scale_frect({rect.x, rect.y, rect.width, rect.height}, scale_x, scale_y)
	_ = shadow_paint(h, {kind = .Rectangle, b = b}, s, scale_x, scale_y, 1, win_clip, 0, slot, i32(level))
}
