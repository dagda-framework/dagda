package sdlhost

import "core:c"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Dirty-region tile tracking and partial repaint (#363).
//
// Splits the window output into fixed 64x64 device-pixel tiles, hashes the
// resolved frame and host draw state that overlaps each tile, compares against
// the previous frame's hashes, merges adjacent dirty tiles into disjoint
// rectangles, repaints only those rectangles into a persistent render-target
// texture, and blits the target to the window before SDL_RenderPresent.
//
// Full repaint triggers:
//   - first frame (or newly created / invalidated render target),
//   - output pixel size, logical viewport, or render scale change,
//   - palette, appearance, canvas transform, or font state change (via global hash),
//   - render target / device reset (SDL_EVENT_RENDER_TARGETS_RESET / DEVICE_RESET),
//   - dirty area exceeding 50% of total tiles (above 50%, per-rect setup and
//     repeated element loop passes cost as much as a single full-window draw),
//   - explicit opt-out via App.disable_dirty_regions or DAGDA_FULL_REPAINT=1.
//
// Verification mode: compile with -define:DAGDA_DAMAGE_CHECK=true to also
// render a full reference frame on every partial repaint and compare pixel for
// pixel. Any mismatch prints the offending tile and element ID and exits 1.

DAMAGE_TILE_SIZE :: 64

// When more than 50% of tiles are dirty, a single unclipped full-window draw
// avoids repeated per-rect traversal and clip setup overhead.
DAMAGE_FULL_THRESHOLD_NUM :: 1
DAMAGE_FULL_THRESHOLD_DEN :: 2

DAMAGE_CHECK :: #config(DAGDA_DAMAGE_CHECK, false)
DAMAGE_ENV_FULL_REPAINT :: "DAGDA_FULL_REPAINT"
DAMAGE_ENV_CHECK :: "DAGDA_DAMAGE_CHECK"

@(private = "package")
Damage_Frame_Stats :: struct {
	full_repaint:     bool,
	dirty_tiles:      int,
	total_tiles:      int,
	repainted_pixels: i64,
	total_pixels:     i64,
}

@(private = "package")
Damage_Check_Failure :: struct {
	failed:       bool,
	frame_serial: u64,
	pixel_x:      i32,
	pixel_y:      i32,
	tile_x:       int,
	tile_y:       int,
	partial_rgba: [4]u8,
	full_rgba:    [4]u8,
	has_element:  bool,
	element_id:   dagda.Object_Id,
	role_buf:     [64]u8,
	role_len:     int,
	dirty_tiles:  int,
	total_tiles:  int,
}

@(private = "package")
Damage_State :: struct {
	initialized:       bool,
	disabled:          bool,
	target:            ^sdl.Texture,
	target_w:          c.int,
	target_h:          c.int,
	target_format:     sdl.PixelFormat,
	valid:             bool,

	cols:              int,
	rows:              int,
	prev_hashes:       [dynamic]u64,
	cur_hashes:        [dynamic]u64,
	dirty_mask:        [dynamic]bool,
	consumed:          [dynamic]bool,
	dirty_rects:       [dynamic]sdl.Rect,
	// Indices of the elements that can reach any dirty rect, found once per
	// partial frame so each rect's pass skips the rest of the frame.
	candidates:        [dynamic]int,
	blur_footprints:   [dynamic]sdl.Rect, // expanded blur sampling rects for active live blurred elements (#443)

	has_clip:          bool,
	clip:              sdl.Rect,
	drawing_reference: bool,

	last:              Damage_Frame_Stats,
	last_was_partial:  bool,

	// Verification mode (DAGDA_DAMAGE_CHECK or unit tests).
	check_enabled:       bool,
	check_record_only:   bool,
	check_target:        ^sdl.Texture,
	check_target_w:      c.int,
	check_target_h:      c.int,
	check_target_format: sdl.PixelFormat,
	last_failure:        Damage_Check_Failure,

	// Reusable scratch target for clip-invariant diagonal lines crossing a tile edge.
	line_scratch:        ^sdl.Texture,
	line_scratch_w:      c.int,
	line_scratch_h:      c.int,
	line_scratch_format: sdl.PixelFormat,
}

@(private = "package")
damage_env_bool :: proc(name: string) -> (val: bool, set: bool) {
	buf: [32]u8
	raw, err := os.lookup_env_buf(buf[:], name)
	if err != nil || len(raw) == 0 {
		return false, false
	}
	trimmed := strings.trim_space(raw)
	if strings.equal_fold(trimmed, "1") || strings.equal_fold(trimmed, "true") ||
	   strings.equal_fold(trimmed, "yes") || strings.equal_fold(trimmed, "on") {
		return true, true
	}
	if strings.equal_fold(trimmed, "0") || strings.equal_fold(trimmed, "false") ||
	   strings.equal_fold(trimmed, "no") || strings.equal_fold(trimmed, "off") {
		return false, true
	}
	return false, false
}

@(private = "package")
damage_resolve_disabled :: proc(app_disable, env_val, env_set: bool) -> bool {
	if app_disable {
		return true
	}
	if env_set && env_val {
		return true
	}
	return false
}

@(private = "package")
damage_init :: proc(d: ^Damage_State, app_disable: bool) {
	if d == nil {
		return
	}
	env_val, env_set := damage_env_bool(DAMAGE_ENV_FULL_REPAINT)
	disabled := damage_resolve_disabled(app_disable, env_val, env_set)
	check := DAMAGE_CHECK
	if v, set := damage_env_bool(DAMAGE_ENV_CHECK); set {
		check = v
	}
	d.initialized = true
	d.disabled = disabled
	d.check_enabled = check
}

@(private = "package")
damage_destroy :: proc(d: ^Damage_State) {
	if d == nil {
		return
	}
	if d.target != nil {
		sdl.DestroyTexture(d.target)
		d.target = nil
	}
	if d.check_target != nil {
		sdl.DestroyTexture(d.check_target)
		d.check_target = nil
	}
	if d.line_scratch != nil {
		sdl.DestroyTexture(d.line_scratch)
		d.line_scratch = nil
	}
	delete(d.prev_hashes)
	delete(d.cur_hashes)
	delete(d.dirty_mask)
	delete(d.consumed)
	delete(d.dirty_rects)
	delete(d.candidates)
	delete(d.blur_footprints)
	d^ = {}
}

@(private = "package")
damage_invalidate_all :: proc(d: ^Damage_State) {
	if d == nil {
		return
	}
	d.valid = false
}

@(private = "package")
damage_reset_target :: proc(d: ^Damage_State) {
	if d == nil {
		return
	}
	if d.target != nil {
		sdl.DestroyTexture(d.target)
		d.target = nil
	}
	if d.check_target != nil {
		sdl.DestroyTexture(d.check_target)
		d.check_target = nil
	}
	if d.line_scratch != nil {
		sdl.DestroyTexture(d.line_scratch)
		d.line_scratch = nil
	}
	d.target_w = 0
	d.target_h = 0
	d.target_format = .UNKNOWN
	d.check_target_w = 0
	d.check_target_h = 0
	d.check_target_format = .UNKNOWN
	d.line_scratch_w = 0
	d.line_scratch_h = 0
	d.line_scratch_format = .UNKNOWN
	d.valid = false
}

// host_is_main_target reports whether the renderer is currently drawing to the
// window's main surface (either the default swapchain target nil, or the
// persistent dirty-region backbuffer / damage-check reference target), as
// opposed to a temporary transparent offscreen texture (rotation or group opacity).
@(private = "package")
host_is_main_target :: proc(h: ^Host) -> bool {
	if h == nil || h.renderer == nil {
		return true
	}
	target := sdl.GetRenderTarget(h.renderer)
	return target == nil || target == h.damage.target || target == h.damage.check_target || target == h.backdrop_blur.scene_target
}

// host_clip_rect intersects rect with the active dirty-region clip when a
// partial repaint is in progress.
@(private = "package")
host_clip_rect :: proc(h: ^Host, rect: sdl.Rect) -> sdl.Rect {
	if h != nil && h.damage.has_clip {
		return intersect_sdl_rect(rect, h.damage.clip)
	}
	return rect
}

// host_set_clip sets the SDL render clip rect, always intersecting with the
// active dirty-region clip when a partial repaint is in progress. Passing nil
// resets the clip to the active dirty-region clip (or unclipped on a full draw).
@(private = "package")
host_set_clip :: proc(h: ^Host, rect: Maybe(sdl.Rect)) {
	if h == nil || h.renderer == nil {
		return
	}
	if rc, ok := rect.?; ok {
		eff := host_clip_rect(h, rc)
		_ = sdl.SetRenderClipRect(h.renderer, &eff)
		return
	}
	if h.damage.has_clip {
		eff := h.damage.clip
		_ = sdl.SetRenderClipRect(h.renderer, &eff)
	} else {
		_ = sdl.SetRenderClipRect(h.renderer, nil)
	}
}

@(private = "package")
host_reset_clip :: proc(h: ^Host) {
	host_set_clip(h, nil)
}

@(private = "file")
damage_ensure_line_scratch :: proc(d: ^Damage_State, r: ^sdl.Renderer, w, ht: c.int) -> ^sdl.Texture {
	if w <= 0 || ht <= 0 || w > 2048 || ht > 2048 {
		return nil
	}
	fmt_want := damage_target_format(r)
	if d.line_scratch != nil && d.line_scratch_w >= w && d.line_scratch_h >= ht && d.line_scratch_format == fmt_want {
		return d.line_scratch
	}
	alloc_w := min(max(w, max(d.line_scratch_w, c.int(64))), c.int(2048))
	alloc_h := min(max(ht, max(d.line_scratch_h, c.int(64))), c.int(2048))
	if d.line_scratch != nil {
		sdl.DestroyTexture(d.line_scratch)
		d.line_scratch = nil
		d.line_scratch_w = 0
		d.line_scratch_h = 0
		d.line_scratch_format = .UNKNOWN
	}
	tex := sdl.CreateTexture(r, fmt_want, .TARGET, alloc_w, alloc_h)
	if tex == nil {
		return nil
	}
	_ = sdl.SetTextureBlendMode(tex, sdl.BLENDMODE_BLEND)
	_ = sdl.SetTextureScaleMode(tex, .NEAREST)
	d.line_scratch = tex
	d.line_scratch_w = alloc_w
	d.line_scratch_h = alloc_h
	d.line_scratch_format = fmt_want
	return tex
}

// host_render_line draws a 1-pixel line clip-invariantly across dirty-tile
// boundaries. SDL3's software SDL_RenderLine clips endpoints before Bresenham
// rasterization, which can shift pixels by 1 px when a diagonal line crosses a
// tile clip edge. When drawing directly into h.damage.target with an active
// damage clip and the line straddles the clip edge, we rasterize it unclipped
// into a cached scratch target and blit it clipped. Offscreen label targets
// (rotation / group opacity) use texture-local coordinates and draw directly.
@(private = "package")
host_render_line :: proc(h: ^Host, x0, y0, x1, y1: f32) -> bool {
	if h == nil || h.renderer == nil {
		return false
	}
	r := h.renderer
	if !h.damage.has_clip || sdl.GetRenderTarget(r) != h.damage.target {
		return sdl.RenderLine(r, x0, y0, x1, y1)
	}
	clip := h.damage.clip
	lx0 := i32(math.floor(min(x0, x1))) - 1
	ly0 := i32(math.floor(min(y0, y1))) - 1
	lx1 := i32(math.ceil(max(x0, x1))) + 2
	ly1 := i32(math.ceil(max(y0, y1))) + 2
	lbox := sdl.Rect{lx0, ly0, max(lx1 - lx0, 1), max(ly1 - ly0, 1)}
	if inter := intersect_sdl_rect(lbox, clip); inter.w <= 0 || inter.h <= 0 {
		return true
	}
	if lx0 >= clip.x && ly0 >= clip.y && lx1 <= clip.x + clip.w && ly1 <= clip.y + clip.h {
		return sdl.RenderLine(r, x0, y0, x1, y1)
	}
	// Line crosses the active dirty-rect boundary: rasterize unclipped at the
	// same subpixel coordinates into the cached scratch target, then blit clipped.
	tex := damage_ensure_line_scratch(&h.damage, r, lbox.w, lbox.h)
	if tex == nil {
		return sdl.RenderLine(r, x0, y0, x1, y1)
	}
	col_r, col_g, col_b, col_a: u8
	_ = sdl.GetRenderDrawColor(r, &col_r, &col_g, &col_b, &col_a)
	old_blend: sdl.BlendMode
	_ = sdl.GetRenderDrawBlendMode(r, &old_blend)
	prev_target := sdl.GetRenderTarget(r)
	prev_clip: sdl.Rect
	had_clip := sdl.RenderClipEnabled(r)
	if had_clip {
		_ = sdl.GetRenderClipRect(r, &prev_clip)
	}
	if !sdl.SetRenderTarget(r, tex) {
		return sdl.RenderLine(r, x0, y0, x1, y1)
	}
	_ = sdl.SetRenderClipRect(r, nil)
	_ = sdl.SetRenderDrawBlendMode(r, sdl.BLENDMODE_NONE)
	_ = sdl.SetRenderDrawColor(r, 0, 0, 0, 0)
	clear_rc := sdl.FRect{0, 0, f32(lbox.w), f32(lbox.h)}
	_ = sdl.RenderFillRect(r, &clear_rc)
	_ = sdl.SetRenderDrawColor(r, col_r, col_g, col_b, col_a)
	_ = sdl.RenderLine(r, x0 - f32(lx0), y0 - f32(ly0), x1 - f32(lx0), y1 - f32(ly0))
	_ = sdl.SetRenderTarget(r, prev_target)
	if had_clip {
		_ = sdl.SetRenderClipRect(r, &prev_clip)
	} else {
		_ = sdl.SetRenderClipRect(r, nil)
	}
	_ = sdl.SetRenderDrawBlendMode(r, old_blend)
	_ = sdl.SetRenderDrawColor(r, col_r, col_g, col_b, col_a)
	src := sdl.FRect{0, 0, f32(lbox.w), f32(lbox.h)}
	dst := sdl.FRect{f32(lx0), f32(ly0), f32(lbox.w), f32(lbox.h)}
	return sdl.RenderTexture(r, tex, &src, &dst)
}

@(private = "package")
host_render_lines :: proc(h: ^Host, pts: []sdl.FPoint) -> bool {
	if len(pts) < 2 {
		return true
	}
	if h == nil || h.renderer == nil {
		return false
	}
	r := h.renderer
	if !h.damage.has_clip || sdl.GetRenderTarget(r) != h.damage.target {
		return sdl.RenderLines(r, raw_data(pts), i32(len(pts)))
	}
	min_x, max_x := pts[0].x, pts[0].x
	min_y, max_y := pts[0].y, pts[0].y
	for p in pts[1:] {
		min_x = min(min_x, p.x)
		max_x = max(max_x, p.x)
		min_y = min(min_y, p.y)
		max_y = max(max_y, p.y)
	}
	clip := h.damage.clip
	lx0 := i32(math.floor(min_x)) - 1
	ly0 := i32(math.floor(min_y)) - 1
	lx1 := i32(math.ceil(max_x)) + 2
	ly1 := i32(math.ceil(max_y)) + 2
	lbox := sdl.Rect{lx0, ly0, max(lx1 - lx0, 1), max(ly1 - ly0, 1)}
	if inter := intersect_sdl_rect(lbox, clip); inter.w <= 0 || inter.h <= 0 {
		return true
	}
	if lx0 >= clip.x && ly0 >= clip.y && lx1 <= clip.x + clip.w && ly1 <= clip.y + clip.h {
		return sdl.RenderLines(r, raw_data(pts), i32(len(pts)))
	}
	ok := true
	for i in 0 ..< len(pts) - 1 {
		ok = host_render_line(h, pts[i].x, pts[i].y, pts[i + 1].x, pts[i + 1].y) && ok
	}
	return ok
}

// ---------------------------------------------------------------------------
// FNV-1a 64-bit hashing helpers
// ---------------------------------------------------------------------------

@(private = "file")
DAMAGE_FNV_OFFSET :: u64(14695981039346656037)

@(private = "file")
DAMAGE_FNV_PRIME :: u64(1099511628211)

@(private = "file")
dh_u64 :: proc(h: ^u64, v: u64) {
	h^ = (h^ ~ v) * DAMAGE_FNV_PRIME
}

@(private = "file")
dh_u32 :: proc(h: ^u64, v: u32) {
	dh_u64(h, u64(v))
}

@(private = "file")
dh_int :: proc(h: ^u64, v: int) {
	dh_u64(h, u64(v))
}

@(private = "file")
dh_bool :: proc(h: ^u64, v: bool) {
	dh_u64(h, v ? 1 : 0)
}

@(private = "file")
dh_f32 :: proc(h: ^u64, v: f32) {
	bits := transmute(u32)(v == 0 ? f32(0) : v)
	dh_u64(h, u64(bits))
}

@(private = "file")
dh_bytes :: proc(h: ^u64, data: []u8) {
	dh_int(h, len(data))
	v := h^
	for b in data {
		v = (v ~ u64(b)) * DAMAGE_FNV_PRIME
	}
	h^ = v
}

@(private = "file")
dh_string :: proc(h: ^u64, s: string) {
	dh_bytes(h, transmute([]u8)s)
}

@(private = "file")
dh_color :: proc(h: ^u64, c: dagda.Color) {
	dh_u32(h, u32(c.r) | (u32(c.g) << 8) | (u32(c.b) << 16) | (u32(c.a) << 24))
}

@(private = "file")
dh_sdl_color :: proc(h: ^u64, c: sdl.Color) {
	dh_u32(h, u32(c.r) | (u32(c.g) << 8) | (u32(c.b) << 16) | (u32(c.a) << 24))
}

@(private = "file")
dh_maybe_color :: proc(h: ^u64, mc: Maybe(dagda.Color)) {
	if c, ok := mc.?; ok {
		dh_bool(h, true)
		dh_color(h, c)
	} else {
		dh_bool(h, false)
	}
}

@(private = "file")
dh_maybe_sdl_color :: proc(h: ^u64, mc: Maybe(sdl.Color)) {
	if c, ok := mc.?; ok {
		dh_bool(h, true)
		dh_sdl_color(h, c)
	} else {
		dh_bool(h, false)
	}
}

@(private = "file")
dh_rect :: proc(h: ^u64, r: dagda.Rect) {
	dh_f32(h, r.x)
	dh_f32(h, r.y)
	dh_f32(h, r.width)
	dh_f32(h, r.height)
}

@(private = "file")
dh_sdl_rect :: proc(h: ^u64, r: sdl.Rect) {
	dh_u64(h, u64(u32(r.x)) | (u64(u32(r.y)) << 32))
	dh_u64(h, u64(u32(r.w)) | (u64(u32(r.h)) << 32))
}

@(private = "file")
dh_point :: proc(h: ^u64, p: dagda.Point) {
	dh_f32(h, p.x)
	dh_f32(h, p.y)
}

@(private = "file")
dh_shadow :: proc(h: ^u64, s: dagda.Shadow) {
	dh_color(h, s.color)
	dh_point(h, s.offset)
	dh_f32(h, s.blur)
	dh_f32(h, s.spread)
}

@(private = "file")
dh_backdrop_blur :: proc(h: ^u64, bb: dagda.Backdrop_Blur) {
	dh_f32(h, bb.radius)
	dh_color(h, bb.tint)
	dh_maybe_color(h, bb.fallback)
}

@(private = "file")
dh_maybe_backdrop_blur :: proc(h: ^u64, mbb: Maybe(dagda.Backdrop_Blur)) {
	if bb, ok := mbb.?; ok {
		dh_bool(h, true)
		dh_backdrop_blur(h, bb)
	} else {
		dh_bool(h, false)
	}
}

@(private = "file")
dh_gradient :: proc(h: ^u64, g: dagda.Gradient) {
	dh_int(h, int(g.kind))
	dh_f32(h, g.angle_degrees)
	dh_point(h, g.center)
	dh_f32(h, g.radius)
	dh_int(h, len(g.stops))
	for st in g.stops {
		dh_f32(h, st.position)
		dh_color(h, st.color)
	}
}

@(private = "file")
dh_image_ref :: proc(h: ^Host, hv: ^u64, image_id: u64) {
	dh_u64(hv, image_id)
	if image_id == 0 {
		return
	}
	// Hash declared Image_Source metadata.
	src_async := false
	src_placeholder := dagda.Color{}
	for src in h.app.images {
		if src.id == image_id {
			src_async = src.async
			src_placeholder = src.placeholder
			dh_bool(hv, true)
			dh_int(hv, int(src.format))
			dh_int(hv, src.width)
			dh_int(hv, src.height)
			dh_int(hv, len(src.bytes))
			dh_f32(hv, src.scale)
			dh_int(hv, int(src.sampling))
			dh_bool(hv, src.async)
			dh_color(hv, src.placeholder)
			dh_int(hv, src.max_width)
			dh_int(hv, src.max_height)
			break
		}
	}
	// Hash decoded Cached_Image state for async decode transitions and
	// Cached_Image.frame_revision (hook for #344 animated images). Also mark
	// the cached image as used in this frame so visible images sitting in
	// clean tiles are not evicted by image_cache_enforce_cap (#343, #363).
	// Before an async image enters h.image_cache on its first draw, that frame
	// paints its pending placeholder; defaulting pending = src_async ensures
	// pending -> decoded always invalidates the tile while keeping synchronous
	// images free of a spurious diff on frame 2.
	pending := src_async
	failed := false
	frame_rev := u64(0)
	placeholder := src_async ? src_placeholder : dagda.Color{}
	for &item in h.image_cache {
		if item.id == image_id {
			item.last_use = h.image_async.draw_tick
			pending = item.pending
			failed = item.failed
			frame_rev = item.frame_revision
			if item.pending && len(item.pixels) >= 4 {
				placeholder = {item.pixels[0], item.pixels[1], item.pixels[2], item.pixels[3]}
			} else {
				placeholder = {}
			}
			break
		}
	}
	dh_bool(hv, pending)
	dh_bool(hv, failed)
	dh_u64(hv, frame_rev)
	dh_color(hv, placeholder)
}

@(private = "file")
dh_surface :: proc(h: ^Host, hv: ^u64, s: dagda.Surface) {
	dh_color(hv, s.color)
	if g, ok := s.gradient.?; ok {
		dh_bool(hv, true)
		dh_gradient(hv, g)
	} else {
		dh_bool(hv, false)
	}
	if b, ok := s.bevel.?; ok {
		dh_bool(hv, true)
		dh_color(hv, b.light)
		dh_color(hv, b.dark)
		dh_f32(hv, b.width)
		dh_int(hv, int(b.kind))
	} else {
		dh_bool(hv, false)
	}
	if img, ok := s.image.?; ok {
		dh_bool(hv, true)
		dh_image_ref(h, hv, img.id)
		dh_int(hv, int(img.fit))
		dh_f32(hv, img.slice_left)
		dh_f32(hv, img.slice_top)
		dh_f32(hv, img.slice_right)
		dh_f32(hv, img.slice_bottom)
		dh_bool(hv, img.slice_tile_center)
	} else {
		dh_bool(hv, false)
	}
	if sh, ok := s.shadow.?; ok {
		dh_bool(hv, true)
		dh_shadow(hv, sh)
	} else {
		dh_bool(hv, false)
	}
	dh_maybe_backdrop_blur(hv, s.backdrop_blur)
}

@(private = "file")
dh_maybe_surface :: proc(h: ^Host, hv: ^u64, ms: Maybe(dagda.Surface)) {
	if s, ok := ms.?; ok {
		dh_bool(hv, true)
		dh_surface(h, hv, s)
	} else {
		dh_bool(hv, false)
	}
}

@(private = "file")
dh_label_style :: proc(hv: ^u64, st: dagda.Label_Style) {
	if v, ok := st.box.?; ok { dh_bool(hv, true); dh_int(hv, int(v)) } else { dh_bool(hv, false) }
	dh_maybe_color(hv, st.color)
	if v, ok := st.font_size.?; ok { dh_bool(hv, true); dh_f32(hv, v) } else { dh_bool(hv, false) }
	if v, ok := st.align.?; ok { dh_bool(hv, true); dh_int(hv, int(v)) } else { dh_bool(hv, false) }
	if v, ok := st.valign.?; ok { dh_bool(hv, true); dh_int(hv, int(v)) } else { dh_bool(hv, false) }
	if v, ok := st.inset.?; ok { dh_bool(hv, true); dh_f32(hv, v) } else { dh_bool(hv, false) }
	if v, ok := st.weight.?; ok { dh_bool(hv, true); dh_int(hv, int(v)) } else { dh_bool(hv, false) }
}

@(private = "file")
dh_button_style :: proc(h: ^Host, hv: ^u64, st: dagda.Button_Style) {
	dh_maybe_color(hv, st.fill)
	dh_maybe_color(hv, st.hover)
	dh_maybe_color(hv, st.pressed)
	dh_maybe_color(hv, st.border)
	dh_maybe_color(hv, st.text)
	if v, ok := st.corner_radius.?; ok { dh_bool(hv, true); dh_f32(hv, v) } else { dh_bool(hv, false) }
	if v, ok := st.font_size.?; ok { dh_bool(hv, true); dh_f32(hv, v) } else { dh_bool(hv, false) }
	if v, ok := st.align.?; ok { dh_bool(hv, true); dh_int(hv, int(v)) } else { dh_bool(hv, false) }
	if v, ok := st.inset.?; ok { dh_bool(hv, true); dh_f32(hv, v) } else { dh_bool(hv, false) }
	dh_maybe_color(hv, st.disabled_fill)
	dh_maybe_color(hv, st.disabled_border)
	dh_maybe_color(hv, st.disabled_text)
	dh_maybe_surface(h, hv, st.surface)
	dh_maybe_surface(h, hv, st.hover_surface)
	dh_maybe_surface(h, hv, st.pressed_surface)
	dh_maybe_surface(h, hv, st.disabled_surface)
	if v, ok := st.pressed_offset.?; ok { dh_bool(hv, true); dh_point(hv, v) } else { dh_bool(hv, false) }
	dh_int(hv, int(st.corner_style))
	dh_u64(hv, st.icon_image_id)
	dh_f32(hv, st.icon_size)
	dh_maybe_color(hv, st.icon_tint)
	dh_maybe_color(hv, st.icon_hover_tint)
	dh_maybe_color(hv, st.icon_disabled_tint)
	if v, ok := st.weight.?; ok { dh_bool(hv, true); dh_int(hv, int(v)) } else { dh_bool(hv, false) }
	dh_bool(hv, st.icon_trailing)
}

@(private = "file")
dh_text_style :: proc(hv: ^u64, ts: dagda.Text_Style) {
	if v, ok := ts.bold.?; ok { dh_bool(hv, true); dh_bool(hv, v) } else { dh_bool(hv, false) }
	if v, ok := ts.italic.?; ok { dh_bool(hv, true); dh_bool(hv, v) } else { dh_bool(hv, false) }
	if v, ok := ts.underline.?; ok { dh_bool(hv, true); dh_bool(hv, v) } else { dh_bool(hv, false) }
	if v, ok := ts.font_size.?; ok { dh_bool(hv, true); dh_f32(hv, v) } else { dh_bool(hv, false) }
	dh_maybe_color(hv, ts.color)
	if v, ok := ts.font_family.?; ok { dh_bool(hv, true); dh_string(hv, v) } else { dh_bool(hv, false) }
	dh_maybe_color(hv, ts.background)
	if v, ok := ts.strikethrough.?; ok { dh_bool(hv, true); dh_bool(hv, v) } else { dh_bool(hv, false) }
	if v, ok := ts.background_radius.?; ok { dh_bool(hv, true); dh_f32(hv, v) } else { dh_bool(hv, false) }
	if v, ok := ts.background_padding.?; ok { dh_bool(hv, true); dh_f32(hv, v) } else { dh_bool(hv, false) }
	if v, ok := ts.letter_spacing.?; ok { dh_bool(hv, true); dh_f32(hv, v) } else { dh_bool(hv, false) }
}

@(private = "file")
dh_palette :: proc(h: ^Host, hv: ^u64, p: dagda.Palette) {
	dh_maybe_color(hv, p.background)
	dh_maybe_color(hv, p.letterbox)
	dh_maybe_color(hv, p.sheet)
	dh_maybe_color(hv, p.label_text)
	dh_maybe_color(hv, p.label_fill)
	dh_maybe_color(hv, p.label_border)
	dh_maybe_color(hv, p.button_fill)
	dh_maybe_color(hv, p.button_hover)
	dh_maybe_color(hv, p.button_pressed)
	dh_maybe_color(hv, p.button_border)
	dh_maybe_color(hv, p.button_text)
	dh_maybe_color(hv, p.focus_ring)
	dh_maybe_color(hv, p.field_text)
	dh_maybe_color(hv, p.field_background)
	dh_maybe_color(hv, p.field_caret)
	dh_maybe_color(hv, p.field_selection)
	dh_maybe_color(hv, p.field_focus_border)
	dh_maybe_color(hv, p.chrome_bar)
	dh_maybe_color(hv, p.chrome_surface)
	dh_maybe_color(hv, p.chrome_border)
	dh_maybe_color(hv, p.chrome_text)
	dh_maybe_color(hv, p.chrome_highlight)
	dh_maybe_color(hv, p.chrome_highlight_text)
	dh_maybe_color(hv, p.accent)
	dh_maybe_color(hv, p.button_disabled_fill)
	dh_maybe_color(hv, p.button_disabled_border)
	dh_maybe_color(hv, p.button_disabled_text)
	if sh, ok := p.popup_shadow.?; ok {
		dh_bool(hv, true)
		dh_shadow(hv, sh)
	} else {
		dh_bool(hv, false)
	}
	dh_maybe_surface(h, hv, p.chrome_bar_surface)
	dh_maybe_surface(h, hv, p.chrome_popup_surface)
	dh_maybe_surface(h, hv, p.chrome_highlight_surface)
	dh_maybe_color(hv, p.scrollbar_track)
	dh_maybe_color(hv, p.scrollbar_thumb)
	dh_maybe_color(hv, p.scrollbar_thumb_active)
	// title_bar, title_bar_text and title_bar_border (#449) colour the OS
	// title bar, not window pixels: deliberately not hashed.
}

@(private = "file")
dh_chrome :: proc(hv: ^u64, ch: Chrome) {
	// Chrome contains only sdl.Color ([4]u8) fields and arrays of them, with
	// alignment 1 and zero padding bytes, so hashing its raw representation
	// covers every field automatically even if new fields are added.
	#assert(align_of(Chrome) == 1)
	local := ch
	dh_bytes(hv, ([^]u8)(&local)[:size_of(Chrome)])
}

@(private = "package")
damage_global_hash :: proc(h: ^Host, out_w, out_h: c.int, scale_x, scale_y: f32) -> u64 {
	hv := DAMAGE_FNV_OFFSET
	dh_int(&hv, int(out_w))
	dh_int(&hv, int(out_h))
	dh_f32(&hv, h.viewport.width)
	dh_f32(&hv, h.viewport.height)
	dh_f32(&hv, scale_x)
	dh_f32(&hv, scale_y)

	// Canvas / zoom layout state.
	dh_bool(&hv, h.frame.has_canvas)
	if h.frame.has_canvas {
		t := h.frame.transform
		dh_point(&hv, t.offset)
		dh_f32(&hv, t.canvas.width)
		dh_f32(&hv, t.canvas.height)
		dh_f32(&hv, t.viewport.width)
		dh_f32(&hv, t.viewport.height)
		dh_f32(&hv, t.scale)
	}
	dh_bool(&hv, h.frame.has_zoom)
	if h.frame.has_zoom {
		dh_rect(&hv, h.frame.zoom_clip_window)
		dh_f32(&hv, h.frame.zoom_transform.scale)
		dh_point(&hv, h.frame.zoom_transform.offset)
	}

	// Appearance, palette, chrome, editing colors, fonts.
	ap := h.appearance.current
	dh_int(&hv, int(ap.color_scheme))
	dh_int(&hv, int(ap.contrast))
	dh_f32(&hv, ap.text_scale)
	dh_bool(&hv, ap.has_accent)
	dh_color(&hv, ap.accent)
	dh_string(&hv, ap.ui_font_family)
	dh_f32(&hv, ap.ui_font_size)
	dh_bool(&hv, ap.reduce_transparency)
	dh_int(&hv, int(h.material.active))
	dh_bool(&hv, h.material.regions_active)
	dh_bool(&hv, h.material.transparent)
	if h.material.transparent {
		dh_int(&hv, len(h.material.resolved_regions))
		for reg in h.material.resolved_regions {
			dh_int(&hv, int(reg.material))
			dh_rect(&hv, reg.bounds)
			dh_f32(&hv, reg.corner_radius)
			dh_int(&hv, int(reg.corner_style))
		}
	}
	dh_bool(&hv, h.app.follow_desktop_palette)
	dh_bool(&hv, h.app.follow_desktop_font)
	if h.app.follow_desktop_palette {
		if dp, ok := ap.desktop_palette.?; ok {
			dh_bool(&hv, true)
			dh_color(&hv, dp.window)
			dh_color(&hv, dp.pane)
			dh_color(&hv, dp.hover)
			dh_color(&hv, dp.border)
			dh_color(&hv, dp.text)
			dh_color(&hv, dp.dim_text)
			dh_color(&hv, dp.accent)
			dh_color(&hv, dp.selection)
			dh_color(&hv, dp.danger)
		} else {
			dh_bool(&hv, false)
		}
	}

	pal := host_palette(h)
	dh_palette(h, &hv, pal)
	dh_chrome(&hv, host_chrome(h))

	ec := host_editing_colors(h)
	dh_maybe_sdl_color(&hv, ec.text)
	dh_maybe_sdl_color(&hv, ec.background)
	dh_maybe_sdl_color(&hv, ec.caret)
	dh_maybe_sdl_color(&hv, ec.selection)
	dh_maybe_sdl_color(&hv, ec.preedit_background)
	dh_maybe_sdl_color(&hv, ec.focus_border)
	dh_maybe_sdl_color(&hv, ec.border)

	dh_f32(&hv, h.app.chrome_font.size)
	dh_string(&hv, h.app.chrome_font.family)

	// Font identity (tracks desktop font swaps or registered font family changes).
	dh_u64(&hv, u64(uintptr(h.font.face)))
	dh_bool(&hv, h.font.legacy_text)
	if h.font.lcd_order != .Gray && !h.font.atlas.lcd_unavailable {
		dh_u32(&hv, u32(h.font.lcd_order))
	}
	dh_int(&hv, len(h.app.font_families))
	for ff in h.app.font_families {
		dh_string(&hv, ff.name)
		dh_string(&hv, ff.regular)
		dh_string(&hv, ff.bold)
		dh_string(&hv, ff.italic)
		dh_string(&hv, ff.bold_italic)
	}
	dh_bool(&hv, h.backdrop_blur.force_live_for_test)
	dh_bool(&hv, h.backdrop_blur.force_fallback_for_test)
	return hv
}

// ---------------------------------------------------------------------------
// Conservative pixel bounds and tile scatter
// ---------------------------------------------------------------------------

@(private = "file")
damage_union_rect :: proc(a, b: sdl.Rect) -> sdl.Rect {
	if a.w <= 0 || a.h <= 0 {
		return b
	}
	if b.w <= 0 || b.h <= 0 {
		return a
	}
	x0 := min(a.x, b.x)
	y0 := min(a.y, b.y)
	x1 := max(a.x + a.w, b.x + b.w)
	y1 := max(a.y + a.h, b.y + b.h)
	return {x0, y0, x1 - x0, y1 - y0}
}

@(private = "file")
damage_expand_rect :: proc(r: sdl.Rect, pad: i32) -> sdl.Rect {
	if r.w <= 0 || r.h <= 0 {
		return r
	}
	return {r.x - pad, r.y - pad, r.w + 2 * pad, r.h + 2 * pad}
}

@(private = "file")
damage_frect_to_px :: proc(fr: sdl.FRect, pad: i32 = 2) -> sdl.Rect {
	x0 := i32(math.floor(fr.x)) - pad
	y0 := i32(math.floor(fr.y)) - pad
	x1 := i32(math.ceil(fr.x + fr.w)) + pad
	y1 := i32(math.ceil(fr.y + fr.h)) + pad
	return {x0, y0, max(x1 - x0, 0), max(y1 - y0, 0)}
}

@(private = "file")
damage_scatter :: proc(d: ^Damage_State, rect: sdl.Rect, hv: u64) {
	if rect.w <= 0 || rect.h <= 0 || d.cols <= 0 || d.rows <= 0 {
		return
	}
	tx0 := clamp(int(rect.x) / DAMAGE_TILE_SIZE, 0, d.cols - 1)
	ty0 := clamp(int(rect.y) / DAMAGE_TILE_SIZE, 0, d.rows - 1)
	tx1 := clamp((int(rect.x + rect.w) - 1) / DAMAGE_TILE_SIZE, 0, d.cols - 1)
	ty1 := clamp((int(rect.y + rect.h) - 1) / DAMAGE_TILE_SIZE, 0, d.rows - 1)
	hashes := d.cur_hashes[:]
	cols := d.cols
	for ty in ty0 ..= ty1 {
		row := ty * cols
		for tx in tx0 ..= tx1 {
			hashes[row + tx] = (hashes[row + tx] ~ hv) * DAMAGE_FNV_PRIME
		}
	}
}

@(private = "file")
damage_scatter_all :: proc(d: ^Damage_State, hv: u64) {
	for &tile in d.cur_hashes {
		tile = (tile ~ hv) * DAMAGE_FNV_PRIME
	}
}

@(private = "file")
damage_popup_shadow_rect :: proc(h: ^Host, rect: dagda.Rect, scale_x, scale_y: f32, slot: Shadow_Popup_Slot) -> sdl.Rect {
	b := scale_frect({rect.x, rect.y, rect.width, rect.height}, scale_x, scale_y)
	out := damage_frect_to_px(b, 2)
	s, has := host_palette(h).popup_shadow.?
	if slot != .Spelling {
		if own, paints, overrides := chrome_popup_shadow_override(h); overrides {
			s, has = own, paints
		}
	}
	if has && dagda.shadow_valid(s) && rect.width > 0 && rect.height > 0 {
		x0, y0, x1, y1, valid := dagda.shadow_extent({b.x, b.y, b.w, b.h}, 0, s, scale_x, scale_y)
		if valid {
			out = damage_union_rect(out, {i32(x0) - 2, i32(y0) - 2, i32(x1 - x0) + 4, i32(y1 - y0) + 4})
		}
	}
	return out
}

@(private = "file")
damage_graphic_of :: proc(h: ^Host, id: dagda.Object_Id) -> (Graphic, bool) {
	return host_graphic_of(h, id)
}

@(private = "file")
damage_path_of :: proc(h: ^Host, id: dagda.Object_Id) -> (Element_Path, bool) {
	for p in h.app.paths {
		if p.id == id {
			return p, true
		}
	}
	return {}, false
}

// damage_element_bounds_px computes a conservative device-pixel bounding box
// for el (already intersected with its effective clip), matching or slightly
// exceeding every pixel that host_draw can paint for el.
@(private = "package")
damage_element_bounds_px :: proc(
	h: ^Host,
	el: dagda.Resolved_Element,
	b: dagda.Rect,
	scale_x, scale_y: f32,
	clip: sdl.Rect,
) -> sdl.Rect {
	if clip.w <= 0 || clip.h <= 0 {
		return {}
	}
	box := scale_frect({b.x, b.y, b.width, b.height}, scale_x, scale_y)
	pad := i32(2)
	if focus_ring_visible(&h.focus, el.info.id) {
		pad = max(pad, i32(math.ceil(3 * max(scale_x, scale_y))) + 2)
	}
	paint := damage_frect_to_px(box, pad)

	angle := dagda.rotation_of(h.frame, el.info.id)
	scale := frame_canvas_scale(h.frame, el.zoomed)
	if angle != 0 {
		aabb := dagda.rotated_aabb({box.x, box.y, box.w, box.h}, angle)
		paint = damage_union_rect(paint, damage_frect_to_px({aabb.x, aabb.y, aabb.width, aabb.height}, 2))
	}
	if sh, ok := host_shadow_of(h, el.info.id); ok {
		x0, y0, x1, y1, valid := dagda.shadow_extent({box.x, box.y, box.w, box.h}, angle, sh, scale * scale_x, scale * scale_y)
		if valid {
			paint = damage_union_rect(paint, {i32(x0) - 2, i32(y0) - 2, i32(x1 - x0) + 4, i32(y1 - y0) + 4})
		}
	}

	switch el.kind {
	case .Rectangle, .Ellipse, .Line, .Image, .Path, .Frame:
		if g, ok := damage_graphic_of(h, el.info.id); ok {
			if g.stroke.a > 0 && g.stroke_width > 0 {
				sw := i32(math.ceil(g.stroke_width * scale * max(scale_x, scale_y))) + 3
				paint = damage_expand_rect(paint, sw)
			}
			if el.kind == .Line {
				// Endpoints can sit anywhere relative to bounds (start/end fractions).
				p0 := sdl.FPoint{box.x + g.start.x * box.w, box.y + g.start.y * box.h}
				p1 := sdl.FPoint{box.x + g.end.x * box.w, box.y + g.end.y * box.h}
				sw := max(g.stroke_width * scale * max(scale_x, scale_y), 2) + 4
				lx0 := min(p0.x, p1.x) - sw
				ly0 := min(p0.y, p1.y) - sw
				lx1 := max(p0.x, p1.x) + sw
				ly1 := max(p0.y, p1.y) + sw
				lrect := dagda.Rect{lx0, ly0, lx1 - lx0, ly1 - ly0}
				if angle != 0 {
					lrect = dagda.rotated_aabb(lrect, angle)
				}
				paint = damage_union_rect(paint, damage_frect_to_px({lrect.x, lrect.y, lrect.width, lrect.height}, 2))
			} else if el.kind == .Path {
				if path, has_p := damage_path_of(h, el.info.id); has_p && len(path.points) > 0 {
					min_x, max_x := path.points[0].x, path.points[0].x
					min_y, max_y := path.points[0].y, path.points[0].y
					for pt in path.points[1:] {
						min_x = min(min_x, pt.x)
						max_x = max(max_x, pt.x)
						min_y = min(min_y, pt.y)
						max_y = max(max_y, pt.y)
					}
					pr := sdl.FRect{
						x = box.x + min_x * box.w,
						y = box.y + min_y * box.h,
						w = (max_x - min_x) * box.w,
						h = (max_y - min_y) * box.h,
					}
					sw := i32(math.ceil(max(g.stroke_width, 1) * scale * max(scale_x, scale_y))) + 3
					paint = damage_union_rect(paint, damage_frect_to_px(pr, sw))
				}
			}
		}
	case .Handle, .Custom:
	case .Button:
		face := b
		style, _ := host_button_style_of(h, el.info.id)
		if off, ok := dagda.button_pressed_offset(style, button_interaction(h, el).pressed); ok {
			face.x += off.x * scale
			face.y += off.y * scale
			paint = damage_union_rect(paint, damage_frect_to_px(scale_frect({face.x, face.y, face.width, face.height}, scale_x, scale_y), pad))
		}
		if len(el.text) > 0 {
			font := &h.font
			px := max(18 * frame_text_scale(h.frame, el.zoomed), 11)
			if size, ok := style.font_size.?; ok {
				px = max(px, size * scale)
			}
			// Every loaded face's extent bounds any string's: an O(1) test,
			// tripled to cover combining marks as the label case does.
			far_y := 3 * (font_ink_extent_y_bound(font) * px * scale_y + 4)
			if face.y * scale_y - far_y < f32(clip.y + clip.h) && (face.y + face.height) * scale_y + far_y > f32(clip.y) {
				ext := font_text_ink_extent(font, el.text)
				pad_y := max(ext.y, 1) * px * scale_y + 4
				top := face.y * scale_y - pad_y
				bottom := (face.y + face.height) * scale_y + pad_y
				if has_marks, _ := text_marks(el.text); has_marks {
					top -= pad_y * 2
					bottom += pad_y * 2
				}
				if top < f32(clip.y + clip.h) && bottom > f32(clip.y) {
					layout := button_text_layout(h, el, face, frame_text_scale(h.frame, el.zoomed))
					// The run's own ink past its advance (text_ink_overhang).
					pad_l, pad_r := text_ink_pad_x(font, el.text, layout.px, scale_x, {style = font_weight_style(font, layout.weight)})
					tx0 := min(layout.text.x * scale_x - pad_l, face.x * scale_x)
					tx1 := max((layout.text.x + layout.text.width) * scale_x + pad_r, (face.x + face.width) * scale_x)
					paint = damage_union_rect(paint, damage_frect_to_px({tx0, top, tx1 - tx0, bottom - top}, 2))
				}
			}
		}
	case .Label:
		if path, ok := dagda.text_path_of(h.frame, el.info.id); ok {
			ext := path.extent_window
			paint = damage_union_rect(paint, damage_frect_to_px(scale_frect({ext.x, ext.y, ext.width, ext.height}, scale_x, scale_y), 4))
		} else if len(el.text) > 0 && !label_is_multiline(el.text) &&
		          !text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, el.info.id) &&
		          !dagda.text_selectable(h.frame, el.info.id) {
			_, has_rich := host_styled_text_of(h, el.info.id)
			st := host_label_style_of(h, el.info.id)
			if !has_rich && !dagda.label_style_is_set(st) {
				// Unstyled single-line read-only labels can overflow their box.
				font := &h.font
				px := max(24 * frame_text_scale(h.frame, el.zoomed), el.zoomed ? 6 : 12)
				// Fast vertical band rejection keeps offscreen rows in huge lists
				// O(1): every loaded face's extent, tripled for combining marks,
				// bounds any string's band below.
				far_y := 3 * (font_ink_extent_y_bound(font) * px * scale_y + 4)
				if b.y * scale_y - far_y < f32(clip.y + clip.h) && (b.y + b.height) * scale_y + far_y > f32(clip.y) {
					ext := font_text_ink_extent(font, el.text)
					pad_y := max(ext.y, 1) * px * scale_y + 4
					top := b.y * scale_y - pad_y
					bottom := (b.y + b.height) * scale_y + pad_y
					if has_marks, _ := text_marks(el.text); has_marks {
						top -= pad_y * 2
						bottom += pad_y * 2
					}
					if top < f32(clip.y + clip.h) && bottom > f32(clip.y) {
						tw := font_measure_width(font, el.text, px)
						tx := label_single_line_x(b, tw, {}, 0, false)
						// The run's own ink past its advance (text_ink_overhang).
						pad_l, pad_r := text_ink_pad_x(font, el.text, px, scale_x)
						tx0 := min(tx * scale_x - pad_l, b.x * scale_x)
						tx1 := max((tx + tw) * scale_x + pad_r, (b.x + b.width) * scale_x)
						paint = damage_union_rect(paint, damage_frect_to_px({tx0, top, tx1 - tx0, bottom - top}, 2))
					}
				}
			}
		}
	}

	return intersect_sdl_rect(paint, clip)
}

@(private = "file")
damage_hash_element :: proc(
	h: ^Host,
	el: dagda.Resolved_Element,
	el_index: int,
	b: dagda.Rect,
	opacity: f32,
	eff_clip: sdl.Rect,
) -> u64 {
	hv := DAMAGE_FNV_OFFSET
	dh_int(&hv, el_index)
	dh_u64(&hv, u64(el.info.id))
	dh_int(&hv, int(el.kind))
	dh_bool(&hv, el.disabled)
	dh_bool(&hv, el.zoomed)
	dh_bool(&hv, el.window_overlay)
	dh_rect(&hv, b)
	dh_f32(&hv, opacity)
	dh_bool(&hv, el.has_clip)
	if el.has_clip {
		dh_rect(&hv, el.clip_window)
	}
	dh_sdl_rect(&hv, eff_clip)
	dh_string(&hv, el.text)

	// Focus ring.
	has_ring := focus_ring_visible(&h.focus, el.info.id)
	dh_bool(&hv, has_ring)
	// Pointer state: a field's hover edge and parts that follow a control
	// (Graphic.state_of) read it.
	dh_bool(&hv, h.has_hovered && h.hovered_id == el.info.id)
	dh_bool(&hv, h.has_pressed && h.pressed_id == el.info.id)

	// Rotation, shadow, gradient.
	dh_f32(&hv, dagda.rotation_of(h.frame, el.info.id))
	if sh, ok := host_shadow_of(h, el.info.id); ok {
		dh_bool(&hv, true)
		dh_shadow(&hv, sh)
	} else {
		dh_bool(&hv, false)
	}
	if grad, ok := dagda.gradient_of(h.frame, el.info.id); ok {
		dh_bool(&hv, true)
		dh_gradient(&hv, grad)
	} else {
		dh_bool(&hv, false)
	}

	switch el.kind {
	case .Custom:
		if layer := custom_layer_of(h, el.info.id); layer != nil {
			dh_u64(&hv, layer.serial)
			dh_f32(&hv, layer.drawing.corner_radius)
			dh_int(&hv, int(layer.drawing.corner_style))
		}
	case .Rectangle, .Ellipse, .Line, .Image, .Path:
		if g_raw, ok := damage_graphic_of(h, el.info.id); ok {
			g := transition_graphic_of(h, el.info.id, g_raw, opacity)
			dh_bool(&hv, true)
			dh_color(&hv, g.fill)
			dh_color(&hv, g.stroke)
			dh_f32(&hv, g.stroke_width)
			dh_f32(&hv, g.corner_radius)
			dh_int(&hv, int(g.corner_style))
			dh_point(&hv, g.start)
			dh_point(&hv, g.end)
			dh_image_ref(h, &hv, g.image_id)
			dh_int(&hv, int(g.image_fit))
			dh_f32(&hv, g.dash_length)
			dh_f32(&hv, g.dash_gap)
			dh_shadow(&hv, g.shadow)
			dh_f32(&hv, g.slice_left)
			dh_f32(&hv, g.slice_top)
			dh_f32(&hv, g.slice_right)
			dh_f32(&hv, g.slice_bottom)
			dh_bool(&hv, g.slice_tile_center)
			dh_maybe_surface(h, &hv, g.surface)
			dh_maybe_backdrop_blur(&hv, g.backdrop_blur)
		} else {
			dh_bool(&hv, false)
		}
		if el.kind == .Path {
			if p, ok := damage_path_of(h, el.info.id); ok {
				dh_int(&hv, len(p.points))
				for pt in p.points {
					dh_point(&hv, pt)
				}
			}
		}

	case .Frame, .Handle:
		if el.kind == .Frame && graphic_paints_frame(h, el.info.id) {
			if g_raw, ok := damage_graphic_of(h, el.info.id); ok {
				g := transition_graphic_of(h, el.info.id, g_raw, opacity)
				dh_bool(&hv, true)
				dh_color(&hv, g.fill)
				dh_color(&hv, g.stroke)
				dh_f32(&hv, g.stroke_width)
				dh_f32(&hv, g.corner_radius)
				dh_int(&hv, int(g.corner_style))
				dh_f32(&hv, g.dash_length)
				dh_f32(&hv, g.dash_gap)
				dh_maybe_surface(h, &hv, g.surface)
				dh_maybe_backdrop_blur(&hv, g.backdrop_blur)
			}
		} else {
			dh_bool(&hv, false)
			role: Decoration_Color_Role
			for tint in h.app.decoration_colors {
				if tint.id == el.info.id {
					role = tint.role
					break
				}
			}
			dh_int(&hv, int(role))
		}

	case .Label:
		if tp, ok := dagda.text_path_of(h.frame, el.info.id); ok {
			dh_bool(&hv, true)
			dh_int(&hv, int(tp.kind))
			dh_rect(&hv, tp.extent_window)
			dh_f32(&hv, tp.path_length)
			dh_f32(&hv, tp.placed_width)
			dh_f32(&hv, tp.scale)
			dh_bool(&hv, tp.clipped)
			for entry in h.app.text_paths {
				if entry.id == el.info.id {
					dh_f32(&hv, entry.options.start_offset)
					dh_int(&hv, int(entry.options.align))
					dh_int(&hv, int(entry.options.side))
					dh_int(&hv, int(entry.options.overflow))
					dh_f32(&hv, entry.options.line_height)
					switch p in entry.path {
					case dagda.Path_Arc:
						dh_point(&hv, p.center)
						dh_point(&hv, p.radii)
						dh_f32(&hv, p.start)
						dh_f32(&hv, p.sweep)
					case dagda.Path_Cubic:
						dh_point(&hv, p.p0)
						dh_point(&hv, p.p1)
						dh_point(&hv, p.p2)
						dh_point(&hv, p.p3)
					case dagda.Path_Polyline:
						dh_bool(&hv, p.closed)
						dh_int(&hv, len(p.points))
						for pt in p.points {
							dh_point(&hv, pt)
						}
					}
					break
				}
			}
			st := transition_label_style_of(h, el.info.id, host_label_style_of(h, el.info.id), opacity)
			dh_label_style(&hv, st)
			if rich, has_rich := host_styled_text_of(h, el.info.id); has_rich {
				dh_int(&hv, len(rich.spans))
				for sp in rich.spans {
					dh_int(&hv, sp.start)
					dh_int(&hv, sp.end)
					dh_text_style(&hv, sp.style)
				}
			}
			if fam := dagda.text_family_of(h.frame, el.info.id); len(fam) > 0 {
				dh_string(&hv, fam)
			}
			break
		}
		dh_bool(&hv, false)

		dh_bool(&hv, dagda.is_masked_hidden(h.frame, el.info.id))

		// Rich / styled / wrap / family / indents / tabs / links / inline images.
		if rich, has_rich := host_styled_text_of(h, el.info.id); has_rich {
			dh_bool(&hv, true)
			dh_int(&hv, len(rich.spans))
			for sp in rich.spans {
				dh_int(&hv, sp.start)
				dh_int(&hv, sp.end)
				dh_text_style(&hv, sp.style)
			}
			dh_int(&hv, len(rich.paragraph_aligns))
			for pa in rich.paragraph_aligns {
				dh_int(&hv, pa.paragraph)
				dh_int(&hv, int(pa.align))
			}
		} else {
			dh_bool(&hv, false)
		}
		for pi in h.frame.paragraph_indents {
			if pi.id == el.info.id {
				dh_int(&hv, pi.paragraph)
				dh_f32(&hv, pi.left)
				dh_f32(&hv, pi.first_line)
			}
		}
		for ps in h.frame.paragraph_spacings {
			if ps.id == el.info.id {
				dh_int(&hv, ps.paragraph)
				dh_f32(&hv, ps.line_spacing)
				dh_f32(&hv, ps.space_before)
				dh_f32(&hv, ps.space_after)
			}
		}
		for tabs in h.frame.paragraph_tabs {
			if tabs.id == el.info.id {
				dh_int(&hv, tabs.paragraph)
				dh_f32(&hv, tabs.default_interval)
				dh_int(&hv, len(tabs.stops))
				for ts in tabs.stops {
					dh_f32(&hv, ts.position)
					dh_int(&hv, int(ts.align))
				}
			}
		}
		if fam := dagda.text_family_of(h.frame, el.info.id); len(fam) > 0 {
			dh_bool(&hv, true)
			dh_string(&hv, fam)
		}
		dh_bool(&hv, dagda.text_wraps(h.frame, el.info.id))

		links := host_element_text_links(h, el.info.id)
		if len(links) > 0 {
			dh_int(&hv, len(links))
			for lk in links {
				dh_u64(&hv, u64(lk.action_id))
				dh_int(&hv, lk.start)
				dh_int(&hv, lk.end)
				dh_int(&hv, int(lk.kind))
				dh_text_style(&hv, lk.style)
				dh_text_style(&hv, lk.hover_style)
				dh_bool(&hv, h.inline_text.has_hovered && h.inline_text.hovered_action_id == lk.action_id)
				dh_bool(&hv, h.inline_text.press.active && h.inline_text.press.action_id == lk.action_id)
				dh_bool(&hv, h.focus.has_focus && h.focus.focused_id == lk.action_id)
			}
		}
		inline_imgs := host_element_inline_images(h, el.info.id)
		if len(inline_imgs) > 0 {
			dh_int(&hv, len(inline_imgs))
			for im in inline_imgs {
				dh_int(&hv, im.start)
				dh_int(&hv, im.end)
				dh_image_ref(h, &hv, im.image_id)
				dh_f32(&hv, im.width)
				dh_f32(&hv, im.height)
				dh_f32(&hv, im.resolved_width)
				dh_f32(&hv, im.resolved_height)
			}
		}

		is_edit := text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, el.info.id)
		dh_bool(&hv, is_edit)
		if is_edit {
			is_focused := h.text_edit.focused && h.text_edit.active_id == el.info.id
			dh_bool(&hv, is_focused)
			dh_bool(&hv, text_edit_is_multiline(h.app.text_edit, h.app.editable_text_targets, h.app.multiline_text_targets, el.info.id))

			off := h.text_edit.scroll_offsets[el.info.id]
			dh_f32(&hv, off.x)
			dh_f32(&hv, off.y)
			for fc in h.app.field_editing_colors {
				if fc.id == el.info.id {
					dh_maybe_sdl_color(&hv, fc.text)
					dh_maybe_sdl_color(&hv, fc.background)
					dh_maybe_sdl_color(&hv, fc.border)
					break
				}
			}
			if fs, ok := dagda.field_style_of(h.frame, el.info.id); ok {
				dh_bool(&hv, true)
				if sz, has_sz := fs.font_size.?; has_sz {
					dh_bool(&hv, true)
					dh_f32(&hv, sz)
				} else {
					dh_bool(&hv, false)
				}
				if cr, has_cr := fs.corner_radius.?; has_cr {
					dh_bool(&hv, true)
					dh_f32(&hv, cr)
				} else {
					dh_bool(&hv, false)
				}
				if bx, has_bx := fs.box.?; has_bx {
					dh_bool(&hv, true)
					dh_int(&hv, int(bx))
				} else {
					dh_bool(&hv, false)
				}
				dh_int(&hv, int(fs.corner_style))
				if va, has_va := fs.valign.?; has_va {
					dh_bool(&hv, true)
					dh_int(&hv, int(va))
				} else {
					dh_bool(&hv, false)
				}
			} else {
				dh_bool(&hv, false)
			}
			if len(el.text) == 0 {
				for ph in h.app.text_placeholders {
					if ph.id == el.info.id {
						dh_string(&hv, ph.text)
						dh_maybe_sdl_color(&hv, ph.color)
						break
					}
				}
			}
			if dd, is_dd := dagda.dropdown_of(h.frame, el.info.id); is_dd {
				dh_bool(&hv, true)
				dh_bool(&hv, dd.disabled)
				dh_bool(&hv, dd.expanded)
				dh_int(&hv, int(dd.kind))
			}
			if sp, has_sp := dagda.spelling_of(h.frame, el.info.id); has_sp {
				dh_int(&hv, len(sp.words))
				for rg in sp.words {
					dh_int(&hv, rg.start)
					dh_int(&hv, rg.end)
				}
				dh_bool(&hv, h.spell.typed && h.spell.typed_field == el.info.id)
			}
			if is_focused {
				sess := &h.text_edit.session
				dh_int(&hv, sess.anchor)
				dh_int(&hv, sess.caret)
				dh_bool(&hv, dagda.is_composing(sess))
				if dagda.is_composing(sess) {
					dh_string(&hv, sess.preedit)
					dh_int(&hv, sess.preedit_start)
					dh_int(&hv, sess.preedit_length)
					for ts in h.text_edit.typing_styles {
						if ts.id == el.info.id {
							dh_text_style(&hv, ts.style)
							break
						}
					}
				}
				dh_bool(&hv, h.caret_blink.hidden)
				dh_int(&hv, int(h.text_edit.affinity))
				dh_int(&hv, h.text_edit.affinity_at)
			}
		} else {
			st := transition_label_style_of(h, el.info.id, host_label_style_of(h, el.info.id), opacity)
			dh_label_style(&hv, st)
			if dagda.text_selectable(h.frame, el.info.id) {
				sel_s, sel_e, has_sel := label_sel_range_for(h, el.info.id)
				dh_bool(&hv, has_sel)
				if has_sel {
					dh_int(&hv, sel_s)
					dh_int(&hv, sel_e)
				}
			}
		}

	case .Button:
		inter := button_interaction(h, el)
		dh_bool(&hv, inter.disabled)
		dh_bool(&hv, inter.hovered)
		dh_bool(&hv, inter.pressed)
		dh_bool(&hv, inter.toggled)
		if st, has_st := host_button_style_of(h, el.info.id); has_st {
			dh_bool(&hv, true)
			dh_button_style(h, &hv, st)
		} else {
			dh_bool(&hv, false)
		}
		if tstate, is_toggle := dagda.toggle_state_of(h.frame, el.info.id); is_toggle {
			dh_bool(&hv, true)
			dh_int(&hv, int(tstate))
		}
		if dd, is_dd := dagda.dropdown_of(h.frame, el.info.id); is_dd {
			dh_bool(&hv, true)
			dh_bool(&hv, dd.disabled)
			dh_bool(&hv, dd.expanded)
		}
		if cp, is_cp := dagda.color_picker_of(h.frame, el.info.id); is_cp {
			dh_bool(&hv, true)
			dh_maybe_color(&hv, cp.value)
			dh_bool(&hv, cp.disabled)
			dh_bool(&hv, cp.expanded)
		}
		if bc, has_bc := h.overlay_motion.button_colors[el.info.id]; has_bc && bc.active {
			dh_bool(&hv, true)
			dh_color(&hv, bc.fill_cur)
			dh_color(&hv, bc.border_cur)
			dh_color(&hv, bc.text_cur)
		} else {
			dh_bool(&hv, false)
		}
	}

	return hv
}

@(private = "file")
damage_record_blur_footprint :: proc(
	h: ^Host,
	bb: dagda.Backdrop_Blur,
	box_px: sdl.FRect,
	scale: f32,
	angle: f32,
	el_clip, output_clip: sdl.Rect,
) {
	if backdrop_blur_should_fallback(h) || !dagda.backdrop_blur_valid(bb) {
		return
	}
	if !(box_px.w > 0 && box_px.h > 0) || el_clip.w <= 0 || el_clip.h <= 0 {
		return
	}
	vis_box := box_px
	if angle != 0 {
		aabb := dagda.rotated_aabb({box_px.x, box_px.y, box_px.w, box_px.h}, angle)
		vis_box = {aabb.x, aabb.y, aabb.width, aabb.height}
	}
	draw_clip := intersect_sdl_rect(intersect_sdl_rect(canvas_outer_rect(vis_box), el_clip), output_clip)
	if draw_clip.w <= 0 || draw_clip.h <= 0 {
		return
	}
	halo := dagda.backdrop_blur_halo_px(bb, scale)
	if halo <= 0 {
		return
	}
	expanded := intersect_sdl_rect(damage_expand_rect(draw_clip, halo), output_clip)
	if expanded.w > 0 && expanded.h > 0 {
		_, _ = append(&h.damage.blur_footprints, expanded)
	}
}

@(private = "file")
damage_record_chrome_blur :: proc(
	h: ^Host,
	slot: dagda.Chrome_Surface_Slot,
	rect: dagda.Rect,
	scale_x, scale_y: f32,
	output_clip: sdl.Rect,
) {
	if backdrop_blur_should_fallback(h) {
		return
	}
	if surf, ok := chrome_surface(h, slot); ok {
		if bb, has_bb := dagda.surface_backdrop_blur(surf); has_bb {
			px := scale_frect({rect.x, rect.y, rect.width, rect.height}, scale_x, scale_y)
			damage_record_blur_footprint(h, bb, px, (scale_x + scale_y) * 0.5, 0, output_clip, output_clip)
		}
	}
}

@(private = "file")
damage_hash_overlays :: proc(h: ^Host, output_clip: sdl.Rect, scale_x, scale_y: f32) {
	d := &h.damage

	// 1. Scrollbars.
	overlay_mode := h.appearance.current.scrollbar_style == .Overlay
	for sc in h.frame.scroll_containers {
		ov_alpha: f32 = 1
		ov_expand: f32 = 0
		over_x, over_y: f32 = 0, 0
		if e := scroll_find_entry(&h.scroll, sc.id); e != nil {
			if overlay_mode {
				ov_alpha = e.overlay.alpha
				ov_expand = e.overlay.hover_expand
			}
			over_x = f32(e.physics.x.overscroll)
			over_y = f32(e.physics.y.overscroll)
		}
		if track, thumb, ok := scroll_vbar_rects(sc); ok {
			hv := DAMAGE_FNV_OFFSET
			dh_u64(&hv, 0x5C80_0001)
			dh_u64(&hv, u64(sc.id))
			dh_rect(&hv, track)
			dh_rect(&hv, thumb)
			dh_bool(&hv, h.scroll.dragging && h.scroll.drag_id == sc.id && !h.scroll.drag_horizontal)
			dh_bool(&hv, overlay_mode)
			dh_f32(&hv, ov_alpha)
			dh_f32(&hv, ov_expand)
			dh_f32(&hv, over_y)
			r_px := intersect_sdl_rect(damage_frect_to_px(scale_frect({track.x - 4, track.y, track.width + 6, track.height}, scale_x, scale_y), 2), output_clip)
			damage_scatter(d, r_px, hv)
		}
		if track, thumb, ok := scroll_hbar_rects(sc); ok {
			hv := DAMAGE_FNV_OFFSET
			dh_u64(&hv, 0x5C80_0002)
			dh_u64(&hv, u64(sc.id))
			dh_rect(&hv, track)
			dh_rect(&hv, thumb)
			dh_bool(&hv, h.scroll.dragging && h.scroll.drag_id == sc.id && h.scroll.drag_horizontal)
			dh_bool(&hv, overlay_mode)
			dh_f32(&hv, ov_alpha)
			dh_f32(&hv, ov_expand)
			dh_f32(&hv, over_x)
			r_px := intersect_sdl_rect(damage_frect_to_px(scale_frect({track.x, track.y - 4, track.width, track.height + 6}, scale_x, scale_y), 2), output_clip)
			damage_scatter(d, r_px, hv)
		}
	}

	// 2. Context menu target outline.
	if h.menu.kind == .Context {
		if el, ok := dagda.find(h.frame, h.menu.context_id); ok {
			hv := DAMAGE_FNV_OFFSET
			dh_u64(&hv, 0xC07E_0001)
			dh_u64(&hv, u64(el.info.id))
			dh_rect(&hv, el.bounds)
			pad := i32(math.ceil(3 * max(scale_x, scale_y))) + 2
			r_px := intersect_sdl_rect(damage_frect_to_px(scale_frect({el.bounds.x, el.bounds.y, el.bounds.width, el.bounds.height}, scale_x, scale_y), pad), output_clip)
			damage_scatter(d, r_px, hv)
		}
	}

	// 3. Menu bar and open menus / submenus.
	if menu_bar_visible(h) {
		m := menu_metrics(h)
		hv := DAMAGE_FNV_OFFSET
		dh_u64(&hv, 0x4E40_0001)
		n := menu_bar_count(h)
		dh_int(&hv, n)
		dh_int(&hv, int(h.menu.kind))
		dh_int(&hv, h.menu.menu_index)
		dh_bool(&hv, h.keytips.active)
		dh_int(&hv, h.keytips.bar_focus)
		for menu in h.app.menus[:n] {
			dh_string(&hv, menu.text)
		}
		for ak in h.frame.menu_access_keys {
			dh_u64(&hv, u64(ak.id))
			dh_u32(&hv, u32(ak.access_key))
		}
		bar_px := intersect_sdl_rect(damage_frect_to_px(scale_frect({0, 0, h.viewport.width, m.bar_h}, scale_x, scale_y), 2), output_clip)
		damage_scatter(d, bar_px, hv)
		damage_record_chrome_blur(h, .Bar, {0, 0, h.viewport.width, m.bar_h}, scale_x, scale_y, output_clip)
	}
	if menu_is_open(&h.menu) {
		for level in 0 ..= h.menu.depth {
			popup := menu_level_rect(h, level)
			items := menu_level_items(h, level)
			hv := DAMAGE_FNV_OFFSET
			dh_u64(&hv, 0x4E40_0002)
			dh_int(&hv, level)
			dh_rect(&hv, popup)
			dh_int(&hv, h.menu.depth)
			dh_bool(&hv, h.menu.opened_by_keyboard)
			if level == 0 {
				dh_bool(&hv, h.menu.has_highlighted)
				dh_int(&hv, h.menu.highlighted)
			} else if level - 1 < len(h.menu.sub) {
				sub := h.menu.sub[level - 1]
				dh_bool(&hv, sub.has_highlighted)
				dh_int(&hv, sub.highlighted)
				dh_u64(&hv, u64(sub.parent_id))
			}
			dh_bool(&hv, h.keytips.active)
			dh_int(&hv, len(items))
			for item in items {
				dh_u64(&hv, u64(item.info.id))
				dh_string(&hv, item.text)
				dh_bool(&hv, item.enabled)
				dh_int(&hv, int(menu_item_icon(h, item.info.id)))
				// Hash what the painter reads (h.app.menu_checks via
				// menu_item_checked); h.frame carries no menu checks, so a
				// check toggled while the menu stays open went unseen.
				if chk, ok := menu_item_checked(h, item.info.id); ok {
					dh_bool(&hv, true)
					dh_bool(&hv, chk)
				} else {
					dh_bool(&hv, false)
				}
				dh_bool(&hv, menu_item_is_submenu(h, item.info.id))
				if sc_label := menu_item_shortcut_label(h, item.info.id); len(sc_label) > 0 {
					dh_string(&hv, sc_label)
				}
				if ak, ok := dagda.menu_access_key_of(h.frame, item.info.id); ok {
					dh_u32(&hv, u32(ak))
				}
			}
			slot: Shadow_Popup_Slot = level == 0 ? .Menu : .Submenu
			r_px := intersect_sdl_rect(damage_popup_shadow_rect(h, popup, scale_x, scale_y, slot), output_clip)
			damage_scatter(d, r_px, hv)
			damage_record_chrome_blur(h, .Popup, popup, scale_x, scale_y, output_clip)
		}
	}

	// 4. KeyTips (rare, temporary overlay: hash conservatively across window).
	if h.keytips.active {
		hv := DAMAGE_FNV_OFFSET
		dh_u64(&hv, 0x4E77_0001)
		dh_bool(&hv, h.keytips.active)
		dh_string(&hv, string(h.keytips.prefix[:h.keytips.prefix_len]))
		dh_int(&hv, h.keytips.bar_focus)
		dh_int(&hv, len(h.app.key_tips))
		for kt in h.app.key_tips {
			dh_u64(&hv, u64(kt.id))
			dh_string(&hv, kt.keys)
			dh_string(&hv, kt.action)
			dh_int(&hv, kt.level)
			dh_int(&hv, kt.opens)
		}
		damage_scatter_all(d, hv)
	}

	// 5. Control popups (dropdown, color picker, spelling menu).
	if h.popup.kind == .Dropdown {
		if e, ok_e := dropdown_open_entry(h); ok_e {
			popup, _ := dropdown_popup_rect(h)
			if popup.width > 0 && popup.height > 0 {
				hv := DAMAGE_FNV_OFFSET
				dh_u64(&hv, 0xD809_0001)
				dh_u64(&hv, u64(e.id))
				dh_rect(&hv, popup)
				dh_int(&hv, h.popup.first_row)
				dh_bool(&hv, h.popup.has_highlighted)
				dh_int(&hv, h.popup.highlighted)
				if sel, has_sel := e.selected.?; has_sel {
					dh_bool(&hv, true)
					dh_u64(&hv, u64(sel))
				} else {
					dh_bool(&hv, false)
				}
				dh_int(&hv, len(e.options))
				for o in e.options {
					dh_u64(&hv, u64(o.info.id))
					dh_string(&hv, o.text)
					dh_bool(&hv, o.disabled)
				}
				r_px := intersect_sdl_rect(damage_popup_shadow_rect(h, popup, scale_x, scale_y, .Dropdown), output_clip)
				damage_scatter(d, r_px, hv)
				damage_record_chrome_blur(h, .Popup, popup, scale_x, scale_y, output_clip)
			}
		}
	} else if h.popup.kind == .Color {
		if e, ok_e := color_open_entry(h); ok_e {
			popup := color_popup_rect(h)
			if popup.width > 0 && popup.height > 0 {
				hv := DAMAGE_FNV_OFFSET
				dh_u64(&hv, 0xC010_0001)
				dh_u64(&hv, u64(e.id))
				dh_rect(&hv, popup)
				dh_maybe_color(&hv, e.value)
				dh_color(&hv, h.color_popup.draft)
				dh_int(&hv, int(h.color_popup.highlight))
				dh_bool(&hv, h.popup.has_highlighted)
				dh_int(&hv, h.popup.highlighted)
				dh_u64(&hv, u64(h.popup.highlighted_id))
				dh_int(&hv, int(h.color_popup.field))
				dh_bool(&hv, h.color_popup.custom)
				dh_string(&hv, string(h.color_popup.hex[:h.color_popup.hex_len]))
				dh_int(&hv, h.color_popup.typed)
				dh_int(&hv, len(e.swatches))
				for sw in e.swatches {
					dh_color(&hv, sw.color)
					dh_string(&hv, sw.name)
				}
				r_px := intersect_sdl_rect(damage_popup_shadow_rect(h, popup, scale_x, scale_y, .Color_Picker), output_clip)
				damage_scatter(d, r_px, hv)
				damage_record_chrome_blur(h, .Popup, popup, scale_x, scale_y, output_clip)
			}
		}
	} else if h.popup.kind == .Spelling {
		popup := spell_menu_rect(h)
		if popup.width > 0 && popup.height > 0 {
			hv := DAMAGE_FNV_OFFSET
			dh_u64(&hv, 0x59E1_0001)
			dh_rect(&hv, popup)
			dh_bool(&hv, h.popup.has_highlighted)
			dh_int(&hv, h.popup.highlighted)
			dh_int(&hv, len(h.spell.menu.rows))
			for row in h.spell.menu.rows {
				dh_int(&hv, int(row.kind))
				dh_string(&hv, row.text)
			}
			r_px := intersect_sdl_rect(damage_popup_shadow_rect(h, popup, scale_x, scale_y, .Spelling), output_clip)
			damage_scatter(d, r_px, hv)
		}
	}

	// 6. Tooltips.
	for e, idx in h.tooltips {
		if !e.visible {
			continue
		}
		hv := DAMAGE_FNV_OFFSET
		dh_u64(&hv, 0x7001_0001)
		dh_int(&hv, idx)
		dh_u64(&hv, u64(e.id))
		dh_rect(&hv, e.bounds)
		dh_string(&hv, e.text)
		dh_string(&hv, e.shortcut)
		r_px := intersect_sdl_rect(damage_popup_shadow_rect(h, e.bounds, scale_x, scale_y, .Tooltip), output_clip)
		damage_scatter(d, r_px, hv)
		damage_record_chrome_blur(h, .Popup, e.bounds, scale_x, scale_y, output_clip)
	}

	// 7. Command palette / shortcut sheet (dims full window with a scrim).
	if h.cmd_palette.surface != .Closed {
		p := &h.cmd_palette
		hv := DAMAGE_FNV_OFFSET
		dh_u64(&hv, 0x9A1E_0001)
		dh_int(&hv, int(p.surface))
		dh_string(&hv, string(p.query[:p.query_len]))
		dh_string(&hv, string(p.preedit[:p.preedit_len]))
		dh_int(&hv, p.highlighted)
		dh_int(&hv, p.first_row)
		dh_int(&hv, p.mode)
		dh_int(&hv, len(p.entries))
		for ent in p.entries {
			dh_int(&hv, int(ent.kind))
			dh_string(&hv, ent.label)
			dh_string(&hv, ent.keys)
			dh_string(&hv, ent.detail)
			dh_bool(&hv, ent.enabled)
		}
		damage_scatter_all(d, hv)
	}

	// 8. Live inspector overlay (compiled in only when DAGDA_INSPECTOR=true).
	when INSPECTOR_ENABLED {
		if h.inspector.open {
			hv := DAMAGE_FNV_OFFSET
			dh_u64(&hv, 0x159E_0001)
			dh_bool(&hv, h.inspector.has_hover)
			dh_u64(&hv, u64(h.inspector.hover_id))
			dh_bool(&hv, h.inspector.has_selected)
			dh_u64(&hv, u64(h.inspector.selected_id))
			dh_u64(&hv, h.frame_serial)
			damage_scatter_all(d, hv)
		}
	}

	// 9. Built-in overlay enter/exit fades (#438).
	if h.overlay_motion.active_count > 0 {
		hash_slot :: proc(d: ^Damage_State, output_clip: sdl.Rect, tag: u64, slot: ^Overlay_Fade_Slot, bounds_opt: dagda.Rect, scale_x, scale_y: f32) {
			if !slot.active { return }
			hv := DAMAGE_FNV_OFFSET
			dh_u64(&hv, tag)
			dh_bool(&hv, slot.exiting)
			dh_f32(&hv, slot.alpha)
			if slot.exiting && slot.exit_rect.w > 0 && slot.exit_rect.h > 0 {
				r := intersect_sdl_rect({
					i32(math.floor(slot.exit_rect.x)), i32(math.floor(slot.exit_rect.y)),
					i32(math.ceil(slot.exit_rect.w)), i32(math.ceil(slot.exit_rect.h)),
				}, output_clip)
				damage_scatter(d, r, hv)
			} else if bounds_opt.width > 0 && bounds_opt.height > 0 {
				pad := OVERLAY_SHADOW_PAD
				px := scale_frect({bounds_opt.x - pad, bounds_opt.y - pad, bounds_opt.width + pad * 2, bounds_opt.height + pad * 2}, scale_x, scale_y)
				r := intersect_sdl_rect(damage_frect_to_px(px, 2), output_clip)
				damage_scatter(d, r, hv)
			} else {
				damage_scatter_all(d, hv)
			}
		}
		for &s, lvl in h.overlay_motion.menus {
			b := menu_is_open(&h.menu) && lvl <= h.menu.depth ? menu_level_rect(h, lvl) : dagda.Rect{}
			hash_slot(d, output_clip, 0x0FE0_0001 + u64(lvl), &s, b, scale_x, scale_y)
		}
		pop_b := popover_entry(h) != nil ? popover_entry(h).bounds : dagda.Rect{}
		hash_slot(d, output_clip, 0x0FE0_0100, &h.overlay_motion.popover, pop_b, scale_x, scale_y)
		tt_b, _ := overlay_tooltip_visible_bounds(h)
		hash_slot(d, output_clip, 0x0FE0_0200, &h.overlay_motion.tooltip, tt_b, scale_x, scale_y)
		dd_b, _ := overlay_control_popup_bounds(h)
		hash_slot(d, output_clip, 0x0FE0_0300, &h.overlay_motion.dropdown, dd_b, scale_x, scale_y)
	}
}

@(private = "package")
damage_compute_hashes :: proc(
	h: ^Host,
	out_w, out_h: c.int,
	scale_x, scale_y: f32,
	canvas_clip_px, zoom_clip_px: sdl.Rect,
) {
	d := &h.damage
	cols := max((int(out_w) + DAMAGE_TILE_SIZE - 1) / DAMAGE_TILE_SIZE, 1)
	rows := max((int(out_h) + DAMAGE_TILE_SIZE - 1) / DAMAGE_TILE_SIZE, 1)
	total := cols * rows
	if cols != d.cols || rows != d.rows {
		d.cols = cols
		d.rows = rows
		d.valid = false
	}
	if len(d.cur_hashes) != total {
		resize(&d.cur_hashes, total)
	}
	if len(d.prev_hashes) != total {
		resize(&d.prev_hashes, total)
		d.valid = false
	}

	// Initialize every tile with the global hash (size, scale, palette, theme, canvas).
	clear(&d.blur_footprints)
	gh := damage_global_hash(h, out_w, out_h, scale_x, scale_y)
	for i in 0 ..< total {
		d.cur_hashes[i] = gh
	}

	output_clip := sdl.Rect{0, 0, out_w, out_h}
	blur_live := !backdrop_blur_should_fallback(h)

	// Popover panel bounds and clip (if shown).
	pop_shown := false
	pop_panel_clip: sdl.Rect
	if popover_tail_valid(h) {
		if pe := popover_entry(h); pe != nil {
			pop_shown = true
			panel_px := scale_frect({pe.bounds.x, pe.bounds.y, pe.bounds.width, pe.bounds.height}, scale_x, scale_y)
			px0 := max(i32(math.floor(panel_px.x)), output_clip.x)
			py0 := max(i32(math.floor(panel_px.y)), output_clip.y)
			px1 := min(i32(math.ceil(panel_px.x + panel_px.w)), output_clip.x + output_clip.w)
			py1 := min(i32(math.ceil(panel_px.y + panel_px.h)), output_clip.y + output_clip.h)
			pop_panel_clip = {px0, py0, max(px1 - px0, 0), max(py1 - py0, 0)}
		}
	}

	cull := paint_cull_begin(h, scale_x, scale_y)
	// Rows the paint index leaves out are ones the cull below would reject,
	// so they add nothing to any tile (#506).
	visits, indexed := paint_index_visits(h, &cull, output_clip)
	visit_n := indexed ? len(visits) : len(h.frame.elements)
	for visit in 0 ..< visit_n {
		el_index := indexed ? visits[visit] : visit
		el := h.frame.elements[el_index]
		in_pop := h.popover.has_tail && el_index >= h.popover.tail_start && el_index < h.popover.tail_end
		if in_pop {
			if !pop_shown {
				continue
			}
			if el_index == h.popover.tail_start {
				pe := popover_entry(h)
				if pe != nil {
					hv := DAMAGE_FNV_OFFSET
					dh_u64(&hv, 0x9090_0001)
					dh_u64(&hv, u64(pe.info.id))
					dh_rect(&hv, pe.bounds)
					dh_bool(&hv, pe.has_highlighted)
					if pe.has_highlighted {
						dh_u64(&hv, u64(pe.highlighted))
						if hel, ok := dagda.find(h.frame, pe.highlighted); ok {
							dh_rect(&hv, hel.bounds)
						}
					}
					pop_r := intersect_sdl_rect(damage_popup_shadow_rect(h, pe.bounds, scale_x, scale_y, .Popover), output_clip)
					damage_scatter(d, pop_r, hv)
					damage_record_chrome_blur(h, .Popup, pe.bounds, scale_x, scale_y, output_clip)
				}
				continue
			}
		}

		el_opacity := transition_opacity_of(h, el.info.id)
		if el_opacity <= 0 {
			continue
		}

		// Determine effective clip rect matching prepare_element_paint.
		clip := output_clip
		if in_pop {
			clip = pop_panel_clip
		} else {
			if h.frame.has_canvas {
				clip = intersect_sdl_rect(clip, h.frame.has_zoom && el.zoomed ? zoom_clip_px : canvas_clip_px)
			}
			if el.has_clip {
				clip = paint_cull_clip(&cull, el, clip)
			}
		}
		if clip.w <= 0 || clip.h <= 0 {
			continue
		}

		el_bounds := transition_bounds_of(h, el.info.id, el.bounds)
		if !in_pop && paint_cull_far_outside(&cull, el, el_bounds, clip) {
			continue
		}
		paint_px := damage_element_bounds_px(h, el, el_bounds, scale_x, scale_y, clip)
		if paint_px.w <= 0 || paint_px.h <= 0 {
			continue
		}

		hv := damage_hash_element(h, el, el_index, el_bounds, el_opacity, clip)
		damage_scatter(d, paint_px, hv)

		// Record expanded blur footprint for live backdrop-blurred elements (#443).
		if blur_live {
			el_scale := frame_canvas_scale(h.frame, el.zoomed)
			s_px := el_scale * (scale_x + scale_y) * 0.5
			box_px := scale_frect({el_bounds.x, el_bounds.y, el_bounds.width, el_bounds.height}, scale_x, scale_y)
			#partial switch el.kind {
			case .Rectangle, .Ellipse, .Path, .Frame:
				if g, ok_g := damage_graphic_of(h, el.info.id); ok_g {
					if bb, has_bb := graphic_resolved_backdrop_blur(g); has_bb {
						damage_record_blur_footprint(h, bb, box_px, s_px, transition_rotation_of(h, el.info.id), clip, output_clip)
					}
				}
			case .Button:
				if st, ok_st := host_button_style_of(h, el.info.id); ok_st {
					inter := button_interaction(h, el)
					if active, has_active := dagda.button_surface_for(st, dagda.button_surface_state(inter)); has_active {
						if bb, has_bb := dagda.surface_backdrop_blur(active); has_bb {
							b_box := box_px
							if off, has_off := dagda.button_pressed_offset(st, inter.pressed); has_off {
								b_box.x += off.x * el_scale * scale_x
								b_box.y += off.y * el_scale * scale_y
							}
							damage_record_blur_footprint(h, bb, b_box, s_px, 0, clip, output_clip)
						}
					}
				}
			}
		}
	}
	// Scatter exiting elements (#438) so dirty-region partial repaints track
	// each exit frame and clear its tiles once it settles.
	if len(h.transitions.exiting_order) > 0 {
		for id in h.transitions.exiting_order {
			tr, ok := h.transitions.tracks[id]
			if !ok || !tr.exiting || tr.opacity_cur <= 0 {
				continue
			}
			el := tr.snap_el
			el.text = tr.snap_text
			el.bounds = tr.geom_cur
			clip := output_clip
			if h.frame.has_canvas {
				clip = intersect_sdl_rect(clip, h.frame.has_zoom && el.zoomed ? zoom_clip_px : canvas_clip_px)
			}
			if el.has_clip {
				cr := el.clip_window
				clip = intersect_sdl_rect(clip, canvas_clip_rect(scale_frect({cr.x, cr.y, cr.width, cr.height}, scale_x, scale_y)))
			}
			if clip.w <= 0 || clip.h <= 0 {
				continue
			}
			paint_px := damage_element_bounds_px(h, el, el.bounds, scale_x, scale_y, clip)
			// Exiting elements are absent from h.frame, so include their
			// snapshotted rotation, shadow (from h.frame or snap_graphic), and
			// stroke width directly in the damage rect (#438).
			box := scale_frect({el.bounds.x, el.bounds.y, el.bounds.width, el.bounds.height}, scale_x, scale_y)
			el_scale := frame_canvas_scale(h.frame, el.zoomed)
			if tr.snap_rotation != 0 {
				aabb := dagda.rotated_aabb({box.x, box.y, box.w, box.h}, tr.snap_rotation)
				paint_px = damage_union_rect(paint_px, intersect_sdl_rect(damage_frect_to_px({aabb.x, aabb.y, aabb.width, aabb.height}, 2), clip))
			}
			ex_sh, has_ex_sh := tr.snap_shadow, tr.has_snap_shadow
			if !has_ex_sh && tr.has_snap_graphic && dagda.shadow_valid(tr.snap_graphic.shadow) {
				ex_sh, has_ex_sh = tr.snap_graphic.shadow, true
			}
			if has_ex_sh {
				sx0, sy0, sx1, sy1, valid := dagda.shadow_extent({box.x, box.y, box.w, box.h}, tr.snap_rotation, ex_sh, el_scale * scale_x, el_scale * scale_y)
				if valid {
					sh_px := intersect_sdl_rect({i32(sx0) - 2, i32(sy0) - 2, i32(sx1 - sx0) + 4, i32(sy1 - sy0) + 4}, clip)
					paint_px = damage_union_rect(paint_px, sh_px)
				}
			}
			if tr.has_snap_graphic && tr.snap_graphic.stroke.a > 0 && tr.snap_graphic.stroke_width > 0 {
				sw := i32(math.ceil(tr.snap_graphic.stroke_width * el_scale * max(scale_x, scale_y))) + 3
				paint_px = intersect_sdl_rect(damage_expand_rect(paint_px, sw), clip)
			}
			if paint_px.w <= 0 || paint_px.h <= 0 {
				continue
			}
			hv := DAMAGE_FNV_OFFSET
			dh_u64(&hv, 0xE717_0001)
			dh_u64(&hv, u64(id))
			if has_ex_sh {
				dh_shadow(&hv, ex_sh)
			}
			dh_rect(&hv, el.bounds)
			dh_f32(&hv, tr.opacity_cur)
			dh_string(&hv, tr.snap_text)
			damage_scatter(d, paint_px, hv)
			if blur_live {
				if tr.has_snap_graphic {
					if bb, has_bb := graphic_resolved_backdrop_blur(tr.snap_graphic); has_bb {
						damage_record_blur_footprint(h, bb, box, el_scale * (scale_x + scale_y) * 0.5, tr.snap_rotation, clip, output_clip)
					}
				}
				if el.kind == .Button && tr.has_snap_button_style {
					inter := button_interaction(h, el)
					if active, has_active := dagda.button_surface_for(tr.snap_button_style, dagda.button_surface_state(inter)); has_active {
						if bb, has_bb := dagda.surface_backdrop_blur(active); has_bb {
							b_box := box
							if off, has_off := dagda.button_pressed_offset(tr.snap_button_style, inter.pressed); has_off {
								b_box.x += off.x * el_scale * scale_x
								b_box.y += off.y * el_scale * scale_y
							}
							damage_record_blur_footprint(h, bb, b_box, el_scale * (scale_x + scale_y) * 0.5, 0, clip, output_clip)
						}
					}
				}
			}
		}
	}

	damage_hash_overlays(h, output_clip, scale_x, scale_y)
}

// damage_merge_dirty_rects diffs cur_hashes against prev_hashes, counts dirty
// tiles and pixels, and merges adjacent dirty tiles into pairwise-disjoint
// rectangles covering the exact union of dirty tiles.
@(private = "package")
damage_merge_dirty_rects :: proc(d: ^Damage_State, out_w, out_h: c.int) -> (dirty_tiles: int, repainted_pixels: i64) {
	total := d.cols * d.rows
	if len(d.dirty_mask) != total {
		resize(&d.dirty_mask, total)
	}
	if len(d.consumed) != total {
		resize(&d.consumed, total)
	}
	clear(&d.dirty_rects)

	for i in 0 ..< total {
		dirty := d.cur_hashes[i] != d.prev_hashes[i]
		d.dirty_mask[i] = dirty
		d.consumed[i] = false
	}

	// Backdrop blur dirty-region propagation (#443): whenever ANY tile
	// overlapping a live blurred element's expanded blur footprint is dirty,
	// every tile in that footprint must be marked dirty so the blurred panel
	// repaints from fresh background pixels. Fixed-point handles stacked blurs.
	cols, rows := d.cols, d.rows
	if len(d.blur_footprints) > 0 && cols > 0 && rows > 0 {
		changed := true
		for changed {
			changed = false
			for fp in d.blur_footprints {
				if fp.w <= 0 || fp.h <= 0 {
					continue
				}
				tx0 := clamp(int(fp.x) / DAMAGE_TILE_SIZE, 0, cols - 1)
				ty0 := clamp(int(fp.y) / DAMAGE_TILE_SIZE, 0, rows - 1)
				tx1 := clamp((int(fp.x + fp.w) - 1) / DAMAGE_TILE_SIZE, 0, cols - 1)
				ty1 := clamp((int(fp.y + fp.h) - 1) / DAMAGE_TILE_SIZE, 0, rows - 1)
				any_dirty := false
				check_fp: for ty in ty0 ..= ty1 {
					base := ty * cols
					for tx in tx0 ..= tx1 {
						if d.dirty_mask[base + tx] {
							any_dirty = true
							break check_fp
						}
					}
				}
				if any_dirty {
					for ty in ty0 ..= ty1 {
						base := ty * cols
						for tx in tx0 ..= tx1 {
							if !d.dirty_mask[base + tx] {
								d.dirty_mask[base + tx] = true
								changed = true
							}
						}
					}
				}
			}
		}
	}

	for i in 0 ..< total {
		if d.dirty_mask[i] {
			dirty_tiles += 1
		}
	}
	if dirty_tiles == 0 {
		return 0, 0
	}

	for ty in 0 ..< rows {
		for tx in 0 ..< cols {
			idx := ty * cols + tx
			if !d.dirty_mask[idx] || d.consumed[idx] {
				continue
			}
			// Extend right along this row.
			tx_end := tx + 1
			for tx_end < cols && d.dirty_mask[ty * cols + tx_end] && !d.consumed[ty * cols + tx_end] {
				tx_end += 1
			}
			// Extend down while the full horizontal span [tx ..< tx_end] is dirty and unconsumed.
			ty_end := ty + 1
			row_loop: for ty_end < rows {
				base := ty_end * cols
				for x in tx ..< tx_end {
					if !d.dirty_mask[base + x] || d.consumed[base + x] {
						break row_loop
					}
				}
				ty_end += 1
			}
			for y in ty ..< ty_end {
				base := y * cols
				for x in tx ..< tx_end {
					d.consumed[base + x] = true
				}
			}
			x0 := c.int(tx * DAMAGE_TILE_SIZE)
			y0 := c.int(ty * DAMAGE_TILE_SIZE)
			x1 := min(c.int(tx_end * DAMAGE_TILE_SIZE), out_w)
			y1 := min(c.int(ty_end * DAMAGE_TILE_SIZE), out_h)
			if x1 > x0 && y1 > y0 {
				rc := sdl.Rect{x0, y0, x1 - x0, y1 - y0}
				append(&d.dirty_rects, rc)
				repainted_pixels += i64(rc.w) * i64(rc.h)
			}
		}
	}

	// Ensure no dirty backdrop-blur footprint is split across multiple
	// dirty_rects (which would sample already-blurred/tinted pixels across the
	// seam) and keep all dirty_rects pairwise disjoint (#443).
	if len(d.blur_footprints) > 0 && len(d.dirty_rects) > 0 {
		merged := true
		for merged {
			merged = false
			for fp in d.blur_footprints {
				if fp.w <= 0 || fp.h <= 0 {
					continue
				}
				tx0 := clamp(int(fp.x) / DAMAGE_TILE_SIZE, 0, cols - 1)
				ty0 := clamp(int(fp.y) / DAMAGE_TILE_SIZE, 0, rows - 1)
				tx1 := clamp((int(fp.x + fp.w) - 1) / DAMAGE_TILE_SIZE, 0, cols - 1)
				ty1 := clamp((int(fp.y + fp.h) - 1) / DAMAGE_TILE_SIZE, 0, rows - 1)
				fx0 := c.int(tx0 * DAMAGE_TILE_SIZE)
				fy0 := c.int(ty0 * DAMAGE_TILE_SIZE)
				fx1 := min(c.int((tx1 + 1) * DAMAGE_TILE_SIZE), out_w)
				fy1 := min(c.int((ty1 + 1) * DAMAGE_TILE_SIZE), out_h)
				fp_tiles := sdl.Rect{fx0, fy0, max(fx1 - fx0, 0), max(fy1 - fy0, 0)}
				if fp_tiles.w <= 0 || fp_tiles.h <= 0 {
					continue
				}
				first := -1
				for i := 0; i < len(d.dirty_rects); {
					inter := intersect_sdl_rect(d.dirty_rects[i], fp_tiles)
					if inter.w > 0 && inter.h > 0 {
						if first < 0 {
							u := damage_union_rect(d.dirty_rects[i], fp_tiles)
							if u != d.dirty_rects[i] {
								d.dirty_rects[i] = u
								merged = true
							}
							first = i
							i += 1
						} else {
							d.dirty_rects[first] = damage_union_rect(d.dirty_rects[first], d.dirty_rects[i])
							ordered_remove(&d.dirty_rects, i)
							merged = true
						}
					} else {
						i += 1
					}
				}
			}
			for i := 0; i < len(d.dirty_rects); i += 1 {
				for j := i + 1; j < len(d.dirty_rects); {
					inter := intersect_sdl_rect(d.dirty_rects[i], d.dirty_rects[j])
					if inter.w > 0 && inter.h > 0 {
						d.dirty_rects[i] = damage_union_rect(d.dirty_rects[i], d.dirty_rects[j])
						ordered_remove(&d.dirty_rects, j)
						merged = true
					} else {
						j += 1
					}
				}
			}
		}
		repainted_pixels = 0
		dirty_tiles = 0
		for i in 0 ..< total {
			d.dirty_mask[i] = false
		}
		for rc in d.dirty_rects {
			repainted_pixels += i64(rc.w) * i64(rc.h)
			tx0 := clamp(int(rc.x) / DAMAGE_TILE_SIZE, 0, cols - 1)
			ty0 := clamp(int(rc.y) / DAMAGE_TILE_SIZE, 0, rows - 1)
			tx1 := clamp((int(rc.x + rc.w) - 1) / DAMAGE_TILE_SIZE, 0, cols - 1)
			ty1 := clamp((int(rc.y + rc.h) - 1) / DAMAGE_TILE_SIZE, 0, rows - 1)
			for ty in ty0 ..= ty1 {
				base := ty * cols
				for tx in tx0 ..= tx1 {
					if !d.dirty_mask[base + tx] {
						d.dirty_mask[base + tx] = true
						dirty_tiles += 1
					}
				}
			}
		}
	}
	return dirty_tiles, repainted_pixels
}

// ---------------------------------------------------------------------------
// Persistent render-target management
// ---------------------------------------------------------------------------

@(private = "file")
damage_target_format :: proc(r: ^sdl.Renderer) -> sdl.PixelFormat {
	name := string(sdl.GetRendererName(r))
	if name == "metal" || name == "software" {
		return .BGRA32
	}
	return .RGBA32
}

@(private = "file")
damage_ensure_target :: proc(d: ^Damage_State, r: ^sdl.Renderer, out_w, out_h: c.int) -> bool {
	if out_w <= 0 || out_h <= 0 {
		return false
	}
	fmt_want := damage_target_format(r)
	if d.target != nil && d.target_w == out_w && d.target_h == out_h && d.target_format == fmt_want {
		return true
	}
	if d.target != nil {
		sdl.DestroyTexture(d.target)
		d.target = nil
	}
	tex := sdl.CreateTexture(r, fmt_want, .TARGET, out_w, out_h)
	if tex == nil {
		d.target_w = 0
		d.target_h = 0
		d.valid = false
		return false
	}
	_ = sdl.SetTextureBlendMode(tex, sdl.BLENDMODE_NONE)
	_ = sdl.SetTextureScaleMode(tex, .NEAREST)
	d.target = tex
	d.target_w = out_w
	d.target_h = out_h
	d.target_format = fmt_want
	d.valid = false
	return true
}

@(private = "file")
damage_ensure_check_target :: proc(d: ^Damage_State, r: ^sdl.Renderer, out_w, out_h: c.int) -> bool {
	if out_w <= 0 || out_h <= 0 {
		return false
	}
	fmt_want := damage_target_format(r)
	if d.check_target != nil && d.check_target_w == out_w && d.check_target_h == out_h && d.check_target_format == fmt_want {
		return true
	}
	if d.check_target != nil {
		sdl.DestroyTexture(d.check_target)
		d.check_target = nil
	}
	tex := sdl.CreateTexture(r, fmt_want, .TARGET, out_w, out_h)
	if tex == nil {
		d.check_target_w = 0
		d.check_target_h = 0
		d.check_target_format = .UNKNOWN
		return false
	}
	_ = sdl.SetTextureBlendMode(tex, sdl.BLENDMODE_NONE)
	_ = sdl.SetTextureScaleMode(tex, .NEAREST)
	d.check_target = tex
	d.check_target_w = out_w
	d.check_target_h = out_h
	d.check_target_format = fmt_want
	return true
}

// ---------------------------------------------------------------------------
// DAGDA_DAMAGE_CHECK: pixel-for-pixel verification against a full repaint
// ---------------------------------------------------------------------------

@(private = "file")
damage_find_element_at_pixel :: proc(
	h: ^Host,
	px, py: i32,
	out_w, out_h: c.int,
	scale_x, scale_y: f32,
	canvas_clip_px, zoom_clip_px: sdl.Rect,
) -> (id: dagda.Object_Id, role: string, found: bool) {
	output_clip := sdl.Rect{0, 0, out_w, out_h}
	// Pass 1: exact element bounds (reverse painter order) so the direct owner wins.
	for i := len(h.frame.elements) - 1; i >= 0; i -= 1 {
		el := h.frame.elements[i]
		b := transition_bounds_of(h, el.info.id, el.bounds)
		box := damage_frect_to_px(scale_frect({b.x, b.y, b.width, b.height}, scale_x, scale_y), 1)
		if px >= box.x && px < box.x + box.w && py >= box.y && py < box.y + box.h {
			return el.info.id, el.info.role, true
		}
	}
	// Pass 2: conservative painted bounds (shadows, focus rings, overflowing text).
	for i := len(h.frame.elements) - 1; i >= 0; i -= 1 {
		el := h.frame.elements[i]
		clip := output_clip
		if h.frame.has_canvas {
			clip = intersect_sdl_rect(clip, h.frame.has_zoom && el.zoomed ? zoom_clip_px : canvas_clip_px)
		}
		if el.has_clip {
			cr := el.clip_window
			clip = intersect_sdl_rect(clip, canvas_clip_rect(scale_frect({cr.x, cr.y, cr.width, cr.height}, scale_x, scale_y)))
		}
		el_bounds := transition_bounds_of(h, el.info.id, el.bounds)
		paint_px := damage_element_bounds_px(h, el, el_bounds, scale_x, scale_y, clip)
		if px >= paint_px.x && px < paint_px.x + paint_px.w &&
		   py >= paint_px.y && py < paint_px.y + paint_px.h {
			return el.info.id, el.info.role, true
		}
	}
	return 0, "", false
}

@(private = "package")
damage_read_target_rgba :: proc(r: ^sdl.Renderer, target: ^sdl.Texture) -> ^sdl.Surface {
	if !sdl.SetRenderTarget(r, target) {
		return nil
	}
	_ = sdl.SetRenderClipRect(r, nil)
	surf := sdl.RenderReadPixels(r, nil)
	if surf == nil {
		return nil
	}
	if surf.format == .RGBA32 {
		return surf
	}
	conv := sdl.ConvertSurface(surf, .RGBA32)
	sdl.DestroySurface(surf)
	return conv
}

@(private = "file")
damage_verify_frame :: proc(
	h: ^Host,
	out_w, out_h: c.int,
	scale_x, scale_y: f32,
	canvas_clip_px, zoom_clip_px: sdl.Rect,
) {
	d := &h.damage
	r := h.renderer
	d.last_failure = {}
	if !damage_ensure_check_target(d, r, out_w, out_h) {
		return
	}

	// Read back the partially-repainted persistent target.
	partial_surf := damage_read_target_rgba(r, d.target)
	if partial_surf == nil {
		return
	}
	defer sdl.DestroySurface(partial_surf)

	// Render a full reference frame into check_target without damage clipping.
	prev_has_clip := d.has_clip
	prev_clip := d.clip
	prev_notes_len := len(h.chrome_text_notes)
	d.has_clip = false
	d.clip = {}
	d.drawing_reference = true
	defer {
		d.has_clip = prev_has_clip
		d.clip = prev_clip
		d.drawing_reference = false
		resize(&h.chrome_text_notes, prev_notes_len)
	}

	if !sdl.SetRenderTarget(r, d.check_target) {
		return
	}
	_ = sdl.SetRenderClipRect(r, nil)
	prev_bb_src := h.backdrop_blur.scene_source
	prev_bb_w := h.backdrop_blur.scene_w
	prev_bb_h := h.backdrop_blur.scene_h
	h.backdrop_blur.scene_source = d.check_target
	h.backdrop_blur.scene_w = out_w
	h.backdrop_blur.scene_h = out_h
	defer {
		h.backdrop_blur.scene_source = prev_bb_src
		h.backdrop_blur.scene_w = prev_bb_w
		h.backdrop_blur.scene_h = prev_bb_h
	}
	shadow_frame_begin(&h.shadow_cache)
	host_draw_region(h, {0, 0, out_w, out_h}, false, scale_x, scale_y, canvas_clip_px, zoom_clip_px)

	full_surf := damage_read_target_rgba(r, d.check_target)
	if full_surf == nil {
		return
	}
	defer sdl.DestroySurface(full_surf)

	w := min(int(partial_surf.w), int(full_surf.w))
	ht := min(int(partial_surf.h), int(full_surf.h))
	p_bytes := ([^]u8)(partial_surf.pixels)
	f_bytes := ([^]u8)(full_surf.pixels)
	p_pitch := int(partial_surf.pitch)
	f_pitch := int(full_surf.pitch)

	for y in 0 ..< ht {
		p_row := p_bytes[y * p_pitch:]
		f_row := f_bytes[y * f_pitch:]
		for x in 0 ..< w {
			off := x * 4
			if p_row[off + 0] != f_row[off + 0] ||
			   p_row[off + 1] != f_row[off + 1] ||
			   p_row[off + 2] != f_row[off + 2] ||
			   p_row[off + 3] != f_row[off + 3] {
				tx := x / DAMAGE_TILE_SIZE
				ty := y / DAMAGE_TILE_SIZE
				el_id, el_role, has_el := damage_find_element_at_pixel(
					h, i32(x), i32(y), out_w, out_h, scale_x, scale_y, canvas_clip_px, zoom_clip_px,
				)
				fail := Damage_Check_Failure{
					failed       = true,
					frame_serial = h.frame_serial,
					pixel_x      = i32(x),
					pixel_y      = i32(y),
					tile_x       = tx,
					tile_y       = ty,
					partial_rgba = {p_row[off + 0], p_row[off + 1], p_row[off + 2], p_row[off + 3]},
					full_rgba    = {f_row[off + 0], f_row[off + 1], f_row[off + 2], f_row[off + 3]},
					has_element  = has_el,
					element_id   = el_id,
					dirty_tiles  = d.last.dirty_tiles,
					total_tiles  = d.last.total_tiles,
				}
				fail.role_len = copy(fail.role_buf[:], el_role)
				d.last_failure = fail

				if has_el {
					fmt.eprintf(
						"DAGDA_DAMAGE_CHECK FAILED: frame=%d tile=(%d,%d) pixel=(%d,%d) element_id=%d role=%q partial=(%d,%d,%d,%d) full=(%d,%d,%d,%d) dirty_tiles=%d/%d\n",
						fail.frame_serial, fail.tile_x, fail.tile_y, fail.pixel_x, fail.pixel_y,
						u64(fail.element_id), string(fail.role_buf[:fail.role_len]),
						fail.partial_rgba[0], fail.partial_rgba[1], fail.partial_rgba[2], fail.partial_rgba[3],
						fail.full_rgba[0], fail.full_rgba[1], fail.full_rgba[2], fail.full_rgba[3],
						fail.dirty_tiles, fail.total_tiles,
					)
				} else {
					fmt.eprintf(
						"DAGDA_DAMAGE_CHECK FAILED: frame=%d tile=(%d,%d) pixel=(%d,%d) element_id=none partial=(%d,%d,%d,%d) full=(%d,%d,%d,%d) dirty_tiles=%d/%d\n",
						fail.frame_serial, fail.tile_x, fail.tile_y, fail.pixel_x, fail.pixel_y,
						fail.partial_rgba[0], fail.partial_rgba[1], fail.partial_rgba[2], fail.partial_rgba[3],
						fail.full_rgba[0], fail.full_rgba[1], fail.full_rgba[2], fail.full_rgba[3],
						fail.dirty_tiles, fail.total_tiles,
					)
				}
				if !d.check_record_only {
					os.exit(1)
				}
				return
			}
		}
	}
}

// ---------------------------------------------------------------------------
// Top-level frame draw orchestrator (called by host_draw)
// ---------------------------------------------------------------------------

@(private = "package")
damage_draw_frame :: proc(h: ^Host) {
	r := h.renderer
	d := &h.damage
	memo := paint_memo_begin(h)
	defer paint_memo_end(h, memo)

	// Frame-scoped glyph atlas lifetime: spans ALL dirty rects in this frame so
	// a later tile/rect repaint cannot evict or recycle a page still referenced
	// by quads submitted in an earlier rect of the same frame (#345, #363).
	a := &h.font.atlas
	a.frame_start, a.in_frame = a.clock, true
	when #config(DAGDA_ATLAS_TRACE, false) {
		a.trace_created, a.trace_evicted = 0, 0
		a.trace_quads, a.trace_reads = 0, 0
	}
	defer {
		when #config(DAGDA_ATLAS_TRACE, false) {
			fmt.printf("atlas_frame %s quads=%d reads=%d menu=%v editing=%t pages=%d created=%d evicted=%d attempts=%d\n", sdl.GetRendererName(r),
				h.font.atlas.trace_quads, h.font.atlas.trace_reads, h.menu.kind, h.text_edit.focused, len(a.pages), a.trace_created, a.trace_evicted, a.shader_attempts)
		}
	}
	defer atlas_frame_end(&h.font)

	shadow_frame_begin(&h.shadow_cache) // #310
	backdrop_blur_frame_begin(h)        // #443: resolve live/fallback once per frame & age pyramids
	defer backdrop_blur_frame_end(h)
	image_frame_begin(h)                // #343
	popover_follow_anchor(h)            // #346: update caret popover bounds before hashing
	overlay_motion_prepare_buttons(h)   // #438: reconcile button color targets before hashing
	clear(&h.chrome_text_notes)         // #313: never accumulate across partial frames

	scale_x, scale_y := host_render_scale(h)
	// Keep SDL's render scale at (1, 1) and scale geometry explicitly into
	// physical output pixels so SDL_SetRenderClipRect / SDL_GetRenderClipRect
	// preserve exact physical pixel edges (including odd rows/columns at 2x).
	_ = sdl.SetRenderScale(r, 1, 1)

	out_w, out_h: c.int
	_ = sdl.GetCurrentRenderOutputSize(r, &out_w, &out_h)
	full_rect := sdl.Rect{0, 0, out_w, out_h}
	total_pixels := i64(max(out_w, 0)) * i64(max(out_h, 0))

	canvas_clip_px: sdl.Rect
	zoom_clip_px: sdl.Rect
	if h.frame.has_canvas {
		t := h.frame.transform
		fitted_px := sdl.FRect{
			x = t.offset.x * scale_x,
			y = t.offset.y * scale_y,
			w = t.canvas.width * t.scale * scale_x,
			h = t.canvas.height * t.scale * scale_y,
		}
		canvas_clip_px = canvas_clip_rect(fitted_px)
		if h.frame.has_zoom {
			zr := h.frame.zoom_clip_window
			zoom_px := sdl.FRect{
				x = zr.x * scale_x,
				y = zr.y * scale_y,
				w = zr.width * scale_x,
				h = zr.height * scale_y,
			}
			zoom_clip_px = intersect_sdl_rect(canvas_clip_rect(zoom_px), canvas_clip_px)
		}
	}

	cols := max((int(out_w) + DAMAGE_TILE_SIZE - 1) / DAMAGE_TILE_SIZE, 1)
	rows := max((int(out_h) + DAMAGE_TILE_SIZE - 1) / DAMAGE_TILE_SIZE, 1)
	total_tiles := cols * rows

	// On the CPU software renderer, copying a persistent full-window render
	// target to the swapchain each frame (required because SDL3 does not
	// guarantee the window surface survives SDL_RenderPresent) costs more than
	// a direct full repaint for sparse and medium windows. Default software to
	// direct full repaints unless DAGDA_DAMAGE_CHECK verification is enabled.
	software_default_full := string(sdl.GetRendererName(r)) == "software" && !d.check_enabled

	// Opt-out path, software default, uninitialized test Host, or degenerate output: draw directly.
	// If the frame uses live backdrop blur, route through a scene render target
	// so the blur can sample already-painted pixels without GPU->CPU readback (#443).
	if !d.initialized || d.disabled || software_default_full || out_w <= 0 || out_h <= 0 || !damage_ensure_target(d, r, out_w, out_h) {
		d.has_clip = false
		d.clip = {}
		if out_w > 0 && out_h > 0 && backdrop_blur_frame_needs_live(h) {
			if scene := backdrop_blur_ensure_scene_target(&h.backdrop_blur, r, out_w, out_h); scene != nil && sdl.SetRenderTarget(r, scene) {
				_ = sdl.SetRenderScale(r, 1, 1)
				_ = sdl.SetRenderClipRect(r, nil)
				h.backdrop_blur.scene_source = scene
				h.backdrop_blur.scene_w = out_w
				h.backdrop_blur.scene_h = out_h
				host_draw_region(h, full_rect, false, scale_x, scale_y, canvas_clip_px, zoom_clip_px)
				h.backdrop_blur.scene_source = nil
				h.backdrop_blur.scene_w = 0
				h.backdrop_blur.scene_h = 0
				_ = sdl.SetRenderTarget(r, nil)
				_ = sdl.SetRenderScale(r, 1, 1)
				_ = sdl.SetRenderClipRect(r, nil)
				_ = sdl.RenderTexture(r, scene, nil, nil)
				d.last = {
					full_repaint     = true,
					dirty_tiles      = total_tiles,
					total_tiles      = total_tiles,
					repainted_pixels = total_pixels,
					total_pixels     = total_pixels,
				}
				d.last_was_partial = false
				return
			}
		}
		h.backdrop_blur.scene_source = nil
		h.backdrop_blur.scene_w = 0
		h.backdrop_blur.scene_h = 0
		host_draw_region(h, full_rect, false, scale_x, scale_y, canvas_clip_px, zoom_clip_px)
		d.last = {
			full_repaint     = true,
			dirty_tiles      = total_tiles,
			total_tiles      = total_tiles,
			repainted_pixels = total_pixels,
			total_pixels     = total_pixels,
		}
		d.last_was_partial = false
		return
	}

	// Compute current tile hashes and diff against the previous frame.
	was_valid := d.valid
	damage_compute_hashes(h, out_w, out_h, scale_x, scale_y, canvas_clip_px, zoom_clip_px)

	do_full := !was_valid || !d.valid
	dirty_tiles := total_tiles
	repainted_pixels := total_pixels

	if !do_full {
		dirty_tiles, repainted_pixels = damage_merge_dirty_rects(d, out_w, out_h)
		if dirty_tiles * DAMAGE_FULL_THRESHOLD_DEN > total_tiles * DAMAGE_FULL_THRESHOLD_NUM {
			do_full = true
			dirty_tiles = total_tiles
			repainted_pixels = total_pixels
		}
	}

	// Render into the persistent render-target texture.
	if !sdl.SetRenderTarget(r, d.target) {
		// Fallback to direct full repaint if SetRenderTarget fails.
		d.has_clip = false
		d.clip = {}
		d.valid = false
		h.backdrop_blur.scene_source = nil
		h.backdrop_blur.scene_w = 0
		h.backdrop_blur.scene_h = 0
		host_draw_region(h, full_rect, false, scale_x, scale_y, canvas_clip_px, zoom_clip_px)
		d.last = {
			full_repaint     = true,
			dirty_tiles      = total_tiles,
			total_tiles      = total_tiles,
			repainted_pixels = total_pixels,
			total_pixels     = total_pixels,
		}
		d.last_was_partial = false
		return
	}
	_ = sdl.SetRenderScale(r, 1, 1)
	h.backdrop_blur.scene_source = d.target
	h.backdrop_blur.scene_w = out_w
	h.backdrop_blur.scene_h = out_h
	defer {
		h.backdrop_blur.scene_source = nil
		h.backdrop_blur.scene_w = 0
		h.backdrop_blur.scene_h = 0
	}

	if do_full {
		d.has_clip = false
		d.clip = {}
		_ = sdl.SetRenderClipRect(r, nil)
		host_draw_region(h, full_rect, false, scale_x, scale_y, canvas_clip_px, zoom_clip_px)
		d.last = {
			full_repaint     = true,
			dirty_tiles      = total_tiles,
			total_tiles      = total_tiles,
			repainted_pixels = total_pixels,
			total_pixels     = total_pixels,
		}
		d.last_was_partial = false
	} else {
		defer {
			d.has_clip = false
			d.clip = {}
		}
		// With several dirty rects, find the elements that can reach any of
		// them once, so each rect's pass does not walk the whole frame again.
		only: []int
		if len(d.dirty_rects) > 1 {
			span := d.dirty_rects[0]
			for rc in d.dirty_rects[1:] {
				span = damage_union_rect(span, rc)
			}
			only = damage_collect_candidates(h, span, scale_x, scale_y)
		}
		for &rc in d.dirty_rects {
			d.has_clip = true
			d.clip = rc
			_ = sdl.SetRenderClipRect(r, &rc)
			shadow_frame_begin(&h.shadow_cache)
			host_draw_region(h, rc, true, scale_x, scale_y, canvas_clip_px, zoom_clip_px, only)
		}
		d.has_clip = false
		d.clip = {}
		_ = sdl.SetRenderClipRect(r, nil)
		d.last = {
			full_repaint     = false,
			dirty_tiles      = dirty_tiles,
			total_tiles      = total_tiles,
			repainted_pixels = repainted_pixels,
			total_pixels     = total_pixels,
		}
		d.last_was_partial = true
	}

	// Commit hashes for the next frame.
	d.prev_hashes, d.cur_hashes = d.cur_hashes, d.prev_hashes
	d.valid = true

	// Verification mode: render a full reference frame and compare pixel-for-pixel.
	if d.check_enabled && !do_full {
		damage_verify_frame(h, out_w, out_h, scale_x, scale_y, canvas_clip_px, zoom_clip_px)
	}

	// Blit the persistent render-target backbuffer to the window swapchain.
	_ = sdl.SetRenderTarget(r, nil)
	_ = sdl.SetRenderScale(r, 1, 1)
	_ = sdl.SetRenderClipRect(r, nil)
	_ = sdl.RenderTexture(r, d.target, nil, nil)
}

// damage_collect_candidates lists, in paint order, the elements that may
// paint inside span: everything except what paint_cull_far_outside rules out.
// Popover tail members always stay, since the tail's first member paints the
// panel. The slice is valid until the next call.
@(private = "package")
damage_collect_candidates :: proc(h: ^Host, span: sdl.Rect, scale_x, scale_y: f32) -> []int {
	d := &h.damage
	clear(&d.candidates)
	cull := paint_cull_begin(h, scale_x, scale_y)
	visits, indexed := paint_index_visits(h, &cull, span)
	visit_n := indexed ? len(visits) : len(h.frame.elements)
	for visit in 0 ..< visit_n {
		el_index := indexed ? visits[visit] : visit
		el := h.frame.elements[el_index]
		in_pop := h.popover.has_tail && el_index >= h.popover.tail_start && el_index < h.popover.tail_end
		if !in_pop && paint_cull_far_outside(&cull, el, transition_bounds_of(h, el.info.id, el.bounds), paint_cull_clip(&cull, el, span)) {
			continue
		}
		append(&d.candidates, el_index)
	}
	return d.candidates[:]
}
