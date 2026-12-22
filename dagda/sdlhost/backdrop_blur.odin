package sdlhost

import "core:c"
import "core:math"
import "core:os"
import "core:strings"
import "dagda:dagda"
import sdl "vendor:sdl3"

// In-window backdrop blur (#443).
//
// Blurs pixels already painted behind an element inside the same window, clips
// the blurred result strictly inside the element's shape (including rounded and
// continuous G² corners, ellipses, paths, and rotated shapes), composites tint
// on top, and applies element opacity.
//
// Two rendering paths:
//   1. Live GPU / render-target path:
//      Captures the already-rendered pixels behind the element's expanded blur
//      footprint from the active scene render target (h.damage.target,
//      h.damage.check_target, or a fallback scene_target when dirty regions are
//      disabled) with clamp-to-edge padding, runs a multi-pass Dual Kawase
//      downsample/upsample blur using hardware-accelerated SDL_Renderer render
//      targets with SDL_SCALEMODE_LINEAR (portable across OpenGL, Metal,
//      Direct3D11/12, and Vulkan with zero backend-specific shader code),
//      overlays tint, masks to the element's anti-aliased shape silhouette, and
//      blits with element opacity.
//   2. Deterministic software / --snap fallback path:
//      On the software renderer (used by --snap, --final-frame, headless runs,
//      and render_png), when high contrast is enabled, when radius <= 0, or
//      when fallback is forced, renders a deterministic solid/tinted surface
//      using dagda.backdrop_blur_fallback_color clipped to the exact same
//      anti-aliased shape.

BACKDROP_BLUR_ENV             :: "DAGDA_BACKDROP_BLUR"
BACKDROP_BLUR_POOL_MAX        :: 8
BACKDROP_BLUR_MASK_MAX        :: 64
BACKDROP_BLUR_MASK_MAX_BYTES  :: i64(16 * 1024 * 1024)
BACKDROP_BLUR_MAX_DIM         :: i32(8192)

@(private = "package")
Backdrop_Blur_Pyramid :: struct {
	pad_w, pad_h: c.int,
	dw, dh:       c.int,
	levels:       int,
	format:       sdl.PixelFormat,
	tex:          [dagda.BACKDROP_BLUR_MAX_LEVELS + 1]^sdl.Texture,
	w:            [dagda.BACKDROP_BLUR_MAX_LEVELS + 1]c.int,
	h:            [dagda.BACKDROP_BLUR_MAX_LEVELS + 1]c.int,
	comp_tex:     ^sdl.Texture,
	last_use:     u64,
}

@(private = "package")
Backdrop_Blur_Mask_Key :: struct {
	kind:         dagda.Element_Kind,
	w, h:         i32,
	ox, oy:       i32,
	bw_bits:      u32,
	bh_bits:      u32,
	bx_frac_bits: u32,
	by_frac_bits: u32,
	rx_bits:      u32,
	ry_bits:      u32,
	rot_bits:     u32,
	corner_style: dagda.Corner_Style,
	path_hash:    u64,
}

@(private = "package")
Backdrop_Blur_Mask_Entry :: struct {
	texture:  ^sdl.Texture,
	alpha:    []u8, // w * h coverage bytes (used if custom blend mode is unavailable)
	bytes:    i64,
	last_use: u64,
}

@(private = "package")
Backdrop_Blur_State :: struct {
	pyramids:               [dynamic]Backdrop_Blur_Pyramid,
	masks:                  map[Backdrop_Blur_Mask_Key]Backdrop_Blur_Mask_Entry,
	mask_bytes:             i64,
	tick:                   u64,

	// Active scene render target containing pixels already painted this frame.
	// Borrowed from h.damage.target, h.damage.check_target, or scene_target.
	scene_source:           ^sdl.Texture,
	scene_w:                c.int,
	scene_h:                c.int,

	// Optional scene render target used only when dirty regions are disabled on
	// a live GPU renderer (drawing directly to the swapchain) and the frame
	// contains at least one active live backdrop blur.
	scene_target:           ^sdl.Texture,
	scene_target_w:         c.int,
	scene_target_h:         c.int,
	scene_target_format:    sdl.PixelFormat,

	// Streaming upload texture for the software mask fallback path (used only
	// when custom blend mode is unavailable, e.g. forced-live software tests).
	sw_mask_tex:            ^sdl.Texture,
	sw_mask_w:              c.int,
	sw_mask_h:              c.int,
	sw_mask_scratch:        [dynamic]u8,

	// Test / diagnostic overrides.
	force_live_for_test:     bool,
	force_fallback_for_test: bool,
	live_draws:              u64,
	fallback_draws:          u64,
}

@(private = "package")
Backdrop_Blur_Prepared :: struct {
	active:       bool,
	is_fallback:  bool,
	tex:          ^sdl.Texture,
	draw_clip:    sdl.Rect,
	// Saved shape geometry for fallback painting after shadow_draw_graphic.
	el:           dagda.Resolved_Element,
	bounds:       sdl.FRect,
	bb:           dagda.Backdrop_Blur,
	corner_radius: f32,
	path_pts:     []dagda.Point,
	sx, sy:       f32,
	angle:        f32,
	opacity:      f32,
	clip:         sdl.Rect,
	corner_style: dagda.Corner_Style,
}

@(private = "file")
backdrop_blur_pyramid_destroy :: proc(p: ^Backdrop_Blur_Pyramid) {
	for &t in p.tex {
		if t != nil {
			sdl.DestroyTexture(t)
			t = nil
		}
	}
	if p.comp_tex != nil {
		sdl.DestroyTexture(p.comp_tex)
		p.comp_tex = nil
	}
}

@(private = "package")
backdrop_blur_reset_targets :: proc(s: ^Backdrop_Blur_State) {
	if s == nil {
		return
	}
	for &p in s.pyramids {
		backdrop_blur_pyramid_destroy(&p)
	}
	clear(&s.pyramids)
	if s.scene_target != nil {
		sdl.DestroyTexture(s.scene_target)
		s.scene_target = nil
	}
	s.scene_target_w = 0
	s.scene_target_h = 0
	s.scene_target_format = .UNKNOWN
	s.scene_source = nil
	s.scene_w = 0
	s.scene_h = 0
	if s.sw_mask_tex != nil {
		sdl.DestroyTexture(s.sw_mask_tex)
		s.sw_mask_tex = nil
	}
	s.sw_mask_w = 0
	s.sw_mask_h = 0
}

@(private = "package")
backdrop_blur_destroy :: proc(s: ^Backdrop_Blur_State) {
	if s == nil {
		return
	}
	backdrop_blur_reset_targets(s)
	delete(s.pyramids)
	for _, entry in s.masks {
		if entry.texture != nil {
			sdl.DestroyTexture(entry.texture)
		}
		delete(entry.alpha)
	}
	delete(s.masks)
	delete(s.sw_mask_scratch)
	s^ = {}
}

@(private = "file")
backdrop_blur_env_override :: proc() -> (force_live: bool, force_fallback: bool) {
	buf: [32]u8
	raw, err := os.lookup_env_buf(buf[:], BACKDROP_BLUR_ENV)
	if err != nil || len(raw) == 0 {
		return false, false
	}
	t := strings.trim_space(raw)
	if strings.equal_fold(t, "1") || strings.equal_fold(t, "true") || strings.equal_fold(t, "on") || strings.equal_fold(t, "force") {
		return true, false
	}
	if strings.equal_fold(t, "0") || strings.equal_fold(t, "false") || strings.equal_fold(t, "off") || strings.equal_fold(t, "fallback") {
		return false, true
	}
	return false, false
}

// backdrop_blur_should_fallback reports whether live backdrop blur should fall
// back to the deterministic solid/tinted surface on this Host.
@(private = "package")
backdrop_blur_should_fallback :: proc(h: ^Host) -> bool {
	if h == nil || h.renderer == nil {
		return true
	}
	if h.backdrop_blur.force_fallback_for_test {
		return true
	}
	if h.backdrop_blur.force_live_for_test {
		return false
	}
	if h.appearance.initialized && h.appearance.current.contrast == .High {
		return true
	}
	env_live, env_fb := backdrop_blur_env_override()
	if env_fb {
		return true
	}
	if env_live {
		return false
	}
	name := string(sdl.GetRendererName(h.renderer))
	return name == "software"
}

@(private = "package")
backdrop_blur_ensure_scene_target :: proc(s: ^Backdrop_Blur_State, r: ^sdl.Renderer, out_w, out_h: c.int) -> ^sdl.Texture {
	if s == nil || r == nil || out_w <= 0 || out_h <= 0 {
		return nil
	}
	fmt_want := backdrop_blur_target_format(r)
	if s.scene_target != nil && s.scene_target_w == out_w && s.scene_target_h == out_h && s.scene_target_format == fmt_want {
		return s.scene_target
	}
	if s.scene_target != nil {
		sdl.DestroyTexture(s.scene_target)
		s.scene_target = nil
	}
	tex := sdl.CreateTexture(r, fmt_want, .TARGET, out_w, out_h)
	if tex == nil {
		s.scene_target_w = 0
		s.scene_target_h = 0
		s.scene_target_format = .UNKNOWN
		return nil
	}
	_ = sdl.SetTextureBlendMode(tex, sdl.BLENDMODE_NONE)
	_ = sdl.SetTextureScaleMode(tex, .NEAREST)
	s.scene_target = tex
	s.scene_target_w = out_w
	s.scene_target_h = out_h
	s.scene_target_format = fmt_want
	return tex
}

@(private = "file")
backdrop_blur_target_format :: proc(r: ^sdl.Renderer) -> sdl.PixelFormat {
	name := string(sdl.GetRendererName(r))
	if name == "metal" || name == "software" {
		return .BGRA32
	}
	return .RGBA32
}

// backdrop_blur_frame_needs_live reports whether any element or chrome surface
// in the current frame will perform a live backdrop blur. Fast O(1) when the
// app uses no backdrop blur anywhere.
@(private = "package")
backdrop_blur_frame_needs_live :: proc(h: ^Host) -> bool {
	if h == nil || backdrop_blur_should_fallback(h) {
		return false
	}
	for g in h.app.graphics {
		if bb, ok := graphic_resolved_backdrop_blur(g); ok && dagda.backdrop_blur_valid(bb) {
			return true
		}
	}
	for bs in h.button_styles {
		for ms in ([4]Maybe(dagda.Surface){bs.style.surface, bs.style.hover_surface, bs.style.pressed_surface, bs.style.disabled_surface}) {
			if s, ok := ms.?; ok {
				if bb, has_bb := dagda.surface_backdrop_blur(s); has_bb && dagda.backdrop_blur_valid(bb) {
					return true
				}
			}
		}
	}
	pal := host_palette(h)
	for ms in ([3]Maybe(dagda.Surface){pal.chrome_bar_surface, pal.chrome_popup_surface, pal.chrome_highlight_surface}) {
		if s, ok := ms.?; ok {
			if bb, has_bb := dagda.surface_backdrop_blur(s); has_bb && dagda.backdrop_blur_valid(bb) {
				return true
			}
		}
	}
	for id in h.transitions.exiting_order {
		if tr, ok := h.transitions.tracks[id]; ok && tr.exiting && tr.has_snap_graphic {
			if bb, has_bb := graphic_resolved_backdrop_blur(tr.snap_graphic); has_bb && dagda.backdrop_blur_valid(bb) {
				return true
			}
		}
	}
	return false
}

// ---------------------------------------------------------------------------
// Pyramid texture pool
// ---------------------------------------------------------------------------

@(private = "file")
backdrop_blur_get_pyramid :: proc(
	s: ^Backdrop_Blur_State,
	r: ^sdl.Renderer,
	pad_w, pad_h, dw, dh: c.int,
	levels: int,
) -> ^Backdrop_Blur_Pyramid {
	if pad_w <= 0 || pad_h <= 0 || dw <= 0 || dh <= 0 || levels < 1 || levels > dagda.BACKDROP_BLUR_MAX_LEVELS {
		return nil
	}
	fmt_want := backdrop_blur_target_format(r)
	s.tick += 1
	for &p in s.pyramids {
		if p.pad_w == pad_w && p.pad_h == pad_h && p.dw == dw && p.dh == dh && p.levels == levels && p.format == fmt_want {
			p.last_use = s.tick
			return &p
		}
	}

	p := Backdrop_Blur_Pyramid{
		pad_w    = pad_w,
		pad_h    = pad_h,
		dw       = dw,
		dh       = dh,
		levels   = levels,
		format   = fmt_want,
		last_use = s.tick,
	}
	cur_w, cur_h := pad_w, pad_h
	for k in 0 ..= levels {
		tex := sdl.CreateTexture(r, fmt_want, .TARGET, cur_w, cur_h)
		if tex == nil {
			backdrop_blur_pyramid_destroy(&p)
			return nil
		}
		_ = sdl.SetTextureScaleMode(tex, .LINEAR)
		_ = sdl.SetTextureBlendMode(tex, sdl.BLENDMODE_NONE)
		p.tex[k] = tex
		p.w[k] = cur_w
		p.h[k] = cur_h
		cur_w = max((cur_w + 1) / 2, 1)
		cur_h = max((cur_h + 1) / 2, 1)
	}
	comp := sdl.CreateTexture(r, fmt_want, .TARGET, dw, dh)
	if comp == nil {
		backdrop_blur_pyramid_destroy(&p)
		return nil
	}
	_ = sdl.SetTextureScaleMode(comp, .NEAREST)
	_ = sdl.SetTextureBlendMode(comp, sdl.BLENDMODE_BLEND)
	p.comp_tex = comp

	if len(s.pyramids) >= BACKDROP_BLUR_POOL_MAX {
		oldest := 0
		for i in 1 ..< len(s.pyramids) {
			if s.pyramids[i].last_use < s.pyramids[oldest].last_use {
				oldest = i
			}
		}
		backdrop_blur_pyramid_destroy(&s.pyramids[oldest])
		s.pyramids[oldest] = p
		return &s.pyramids[oldest]
	}
	if _, err := append(&s.pyramids, p); err != nil {
		backdrop_blur_pyramid_destroy(&p)
		return nil
	}
	return &s.pyramids[len(s.pyramids) - 1]
}

// ---------------------------------------------------------------------------
// Shape alpha mask cache (anti-aliased circular & continuous corners, etc.)
// ---------------------------------------------------------------------------

@(private = "file")
backdrop_blur_path_hash :: proc(pts: []dagda.Point) -> u64 {
	if len(pts) == 0 {
		return 0
	}
	h := u64(14695981039346656037)
	h = (h ~ u64(len(pts))) * 1099511628211
	for p in pts {
		fx := p.x == 0 ? f32(0) : p.x
		fy := p.y == 0 ? f32(0) : p.y
		h = (h ~ u64(transmute(u32)fx)) * 1099511628211
		h = (h ~ u64(transmute(u32)fy)) * 1099511628211
	}
	return h
}

@(private = "file")
backdrop_blur_mask_prune :: proc(s: ^Backdrop_Blur_State) {
	for len(s.masks) > BACKDROP_BLUR_MASK_MAX || s.mask_bytes > BACKDROP_BLUR_MASK_MAX_BYTES {
		oldest_key: Backdrop_Blur_Mask_Key
		oldest_tick := max(u64)
		found := false
		for k, v in s.masks {
			if !found || v.last_use < oldest_tick {
				oldest_key = k
				oldest_tick = v.last_use
				found = true
			}
		}
		if !found {
			break
		}
		if entry, ok := s.masks[oldest_key]; ok {
			if entry.texture != nil {
				sdl.DestroyTexture(entry.texture)
			}
			delete(entry.alpha)
			s.mask_bytes = max(s.mask_bytes - entry.bytes, 0)
			delete_key(&s.masks, oldest_key)
		}
	}
}

@(private = "file")
backdrop_blur_get_mask :: proc(
	s: ^Backdrop_Blur_State,
	r: ^sdl.Renderer,
	kind: dagda.Element_Kind,
	b: sdl.FRect,
	rx, ry: f32,
	path_pts: []dagda.Point,
	angle: f32,
	corner_style: dagda.Corner_Style,
	draw_clip: sdl.Rect,
) -> (entry: ^Backdrop_Blur_Mask_Entry, ok: bool) {
	cw, ch := int(draw_clip.w), int(draw_clip.h)
	if cw <= 0 || ch <= 0 || cw > int(BACKDROP_BLUR_MAX_DIM) || ch > int(BACKDROP_BLUR_MAX_DIM) {
		return nil, false
	}
	bx_floor := math.floor(b.x)
	by_floor := math.floor(b.y)
	key := Backdrop_Blur_Mask_Key{
		kind         = kind,
		w            = draw_clip.w,
		h            = draw_clip.h,
		ox           = draw_clip.x - i32(bx_floor),
		oy           = draw_clip.y - i32(by_floor),
		bw_bits      = transmute(u32)b.w,
		bh_bits      = transmute(u32)b.h,
		bx_frac_bits = transmute(u32)(b.x - bx_floor),
		by_frac_bits = transmute(u32)(b.y - by_floor),
		rx_bits      = transmute(u32)rx,
		ry_bits      = transmute(u32)ry,
		rot_bits     = transmute(u32)(angle == 0 ? f32(0) : angle),
		corner_style = corner_style,
		path_hash    = backdrop_blur_path_hash(path_pts),
	}
	s.tick += 1
	if cached, found := &s.masks[key]; found {
		cached.last_use = s.tick
		return cached, true
	}

	pixels, perr := make([]u8, cw * ch * 4)
	if perr != nil || len(pixels) != cw * ch * 4 {
		return nil, false
	}
	defer delete(pixels)

	poly_stack: [64]sdl.FPoint
	poly_heap: []sdl.FPoint
	defer delete(poly_heap)
	poly: []sdl.FPoint
	if kind == .Path {
		if len(path_pts) < 3 {
			return nil, false
		}
		if len(path_pts) <= len(poly_stack) {
			poly = poly_stack[:len(path_pts)]
		} else {
			buf, err := make([]sdl.FPoint, len(path_pts))
			if err != nil || len(buf) != len(path_pts) {
				return nil, false
			}
			poly_heap = buf
			poly = poly_heap
		}
		for pt, i in path_pts {
			poly[i] = {b.x + pt.x * b.w, b.y + pt.y * b.h}
		}
	}

	ras := Surface_Raster{
		kind         = kind,
		b            = b,
		rx           = rx,
		ry           = ry,
		poly         = poly,
		surf         = dagda.Surface{color = {255, 255, 255, 255}},
		sx           = 1,
		sy           = 1,
		angle        = angle,
		opacity      = 1,
		corner_style = corner_style,
	}
	_ = surface_raster_pixels(&ras, pixels, draw_clip)

	alpha, aerr := make([]u8, cw * ch)
	if aerr != nil || len(alpha) != cw * ch {
		return nil, false
	}
	for i in 0 ..< cw * ch {
		alpha[i] = pixels[i * 4 + 3]
	}

	tex := sdl.CreateTexture(r, .RGBA32, .STATIC, draw_clip.w, draw_clip.h)
	if tex == nil {
		delete(alpha)
		return nil, false
	}
	_ = sdl.SetTextureScaleMode(tex, .NEAREST)
	if !sdl.UpdateTexture(tex, nil, raw_data(pixels), draw_clip.w * 4) {
		sdl.DestroyTexture(tex)
		delete(alpha)
		return nil, false
	}

	entry_bytes := i64(cw) * i64(ch) * 5
	inserted, merr := map_insert(&s.masks, key, Backdrop_Blur_Mask_Entry{
		texture  = tex,
		alpha    = alpha,
		bytes    = entry_bytes,
		last_use = s.tick,
	})
	if merr != nil {
		sdl.DestroyTexture(tex)
		delete(alpha)
		return nil, false
	}
	s.mask_bytes += entry_bytes
	backdrop_blur_mask_prune(s)
	// Re-fetch pointer after prune in case map storage stayed valid; key was just used so never evicted.
	if res, still := &s.masks[key]; still {
		return res, true
	}
	return inserted, true
}

// ---------------------------------------------------------------------------
// Dual Kawase multi-pass blur + clamp-to-edge capture
// ---------------------------------------------------------------------------

// backdrop_blur_copy_clamped copies [dx-halo, dy-halo, dw+2*halo, dh+2*halo]
// from src (scene_w x scene_h) into dst (pad_w x pad_h), clamping out-of-window
// pixels to the nearest edge pixel so edges never vignette dark.
@(private = "file")
backdrop_blur_copy_clamped :: proc(
	r: ^sdl.Renderer,
	src: ^sdl.Texture,
	scene_w, scene_h: c.int,
	dst: ^sdl.Texture,
	draw_clip: sdl.Rect,
	halo: i32,
) -> bool {
	if !sdl.SetRenderTarget(r, dst) {
		return false
	}
	_ = sdl.SetRenderClipRect(r, nil)
	old_blend: sdl.BlendMode
	old_scale: sdl.ScaleMode
	old_alpha: u8 = 255
	_ = sdl.GetTextureBlendMode(src, &old_blend)
	_ = sdl.GetTextureScaleMode(src, &old_scale)
	_ = sdl.GetTextureAlphaMod(src, &old_alpha)
	defer {
		_ = sdl.SetTextureBlendMode(src, old_blend)
		_ = sdl.SetTextureScaleMode(src, old_scale)
		_ = sdl.SetTextureAlphaMod(src, old_alpha)
	}
	_ = sdl.SetTextureBlendMode(src, sdl.BLENDMODE_NONE)
	_ = sdl.SetTextureScaleMode(src, .NEAREST)
	_ = sdl.SetTextureAlphaMod(src, 255)

	pad_w := draw_clip.w + 2 * halo
	pad_h := draw_clip.h + 2 * halo
	cap_x0 := draw_clip.x - halo
	cap_y0 := draw_clip.y - halo
	cap_x1 := draw_clip.x + draw_clip.w + halo
	cap_y1 := draw_clip.y + draw_clip.h + halo

	sx0 := clamp(cap_x0, 0, scene_w)
	sy0 := clamp(cap_y0, 0, scene_h)
	sx1 := clamp(cap_x1, 0, scene_w)
	sy1 := clamp(cap_y1, 0, scene_h)
	if sx1 <= sx0 || sy1 <= sy0 {
		return false
	}

	ox := sx0 - cap_x0
	oy := sy0 - cap_y0
	vw := sx1 - sx0
	vh := sy1 - sy0

	// Center valid scene region.
	s_rc := sdl.FRect{f32(sx0), f32(sy0), f32(vw), f32(vh)}
	d_rc := sdl.FRect{f32(ox), f32(oy), f32(vw), f32(vh)}
	if !sdl.RenderTexture(r, src, &s_rc, &d_rc) {
		return false
	}

	left_pad := ox
	right_pad := pad_w - (ox + vw)
	top_pad := oy
	bot_pad := pad_h - (oy + vh)

	// Clamp-to-edge border strips when the capture halo extends past window edges.
	if left_pad > 0 {
		es := sdl.FRect{f32(sx0), f32(sy0), 1, f32(vh)}
		ed := sdl.FRect{0, f32(oy), f32(left_pad), f32(vh)}
		_ = sdl.RenderTexture(r, src, &es, &ed)
	}
	if right_pad > 0 {
		es := sdl.FRect{f32(sx1 - 1), f32(sy0), 1, f32(vh)}
		ed := sdl.FRect{f32(ox + vw), f32(oy), f32(right_pad), f32(vh)}
		_ = sdl.RenderTexture(r, src, &es, &ed)
	}
	if top_pad > 0 {
		es := sdl.FRect{f32(sx0), f32(sy0), f32(vw), 1}
		ed := sdl.FRect{f32(ox), 0, f32(vw), f32(top_pad)}
		_ = sdl.RenderTexture(r, src, &es, &ed)
	}
	if bot_pad > 0 {
		es := sdl.FRect{f32(sx0), f32(sy1 - 1), f32(vw), 1}
		ed := sdl.FRect{f32(ox), f32(oy + vh), f32(vw), f32(bot_pad)}
		_ = sdl.RenderTexture(r, src, &es, &ed)
	}
	if left_pad > 0 && top_pad > 0 {
		es := sdl.FRect{f32(sx0), f32(sy0), 1, 1}
		ed := sdl.FRect{0, 0, f32(left_pad), f32(top_pad)}
		_ = sdl.RenderTexture(r, src, &es, &ed)
	}
	if right_pad > 0 && top_pad > 0 {
		es := sdl.FRect{f32(sx1 - 1), f32(sy0), 1, 1}
		ed := sdl.FRect{f32(ox + vw), 0, f32(right_pad), f32(top_pad)}
		_ = sdl.RenderTexture(r, src, &es, &ed)
	}
	if left_pad > 0 && bot_pad > 0 {
		es := sdl.FRect{f32(sx0), f32(sy1 - 1), 1, 1}
		ed := sdl.FRect{0, f32(oy + vh), f32(left_pad), f32(bot_pad)}
		_ = sdl.RenderTexture(r, src, &es, &ed)
	}
	if right_pad > 0 && bot_pad > 0 {
		es := sdl.FRect{f32(sx1 - 1), f32(sy1 - 1), 1, 1}
		ed := sdl.FRect{f32(ox + vw), f32(oy + vh), f32(right_pad), f32(bot_pad)}
		_ = sdl.RenderTexture(r, src, &es, &ed)
	}
	return true
}

// backdrop_blur_kawase_pass renders a 5-tap Dual Kawase average (center + 4
// diagonal offsets) from src (sw x sh) onto dst (dw x dh) using
// SDL_RenderTexture with SDL_SCALEMODE_LINEAR and sequential exact alpha
// weights (1, 1/2, 1/3, 1/4, 1/5). Uniform colours are preserved with zero
// drift, and SDL_RenderTexture honours bilinear filtering across OpenGL, Metal,
// Direct3D11/12, Vulkan, and Software renderers.
@(private = "file")
backdrop_blur_kawase_pass :: proc(
	r: ^sdl.Renderer,
	src: ^sdl.Texture,
	sw, sh: c.int,
	dst: ^sdl.Texture,
	dw, dh: c.int,
	offset: f32,
) -> bool {
	if !sdl.SetRenderTarget(r, dst) {
		return false
	}
	_ = sdl.SetRenderClipRect(r, nil)
	_ = sdl.SetTextureScaleMode(src, .LINEAR)

	fw := f32(dw)
	fh := f32(dh)
	sx := offset * fw / f32(max(sw, 1))
	sy := offset * fh / f32(max(sh, 1))

	Tap :: struct {
		dx, dy: f32,
		alpha:  u8,
	}
	taps := [5]Tap{
		{0,   0,   255}, // 1/1 -> fills 100% of dst cleanly
		{-sx, -sy, 128}, // 1/2
		{+sx, -sy, 85},  // 1/3
		{-sx, +sy, 64},  // 1/4
		{+sx, +sy, 51},  // 1/5
	}
	for tap, i in taps {
		_ = sdl.SetTextureBlendMode(src, i == 0 ? sdl.BLENDMODE_NONE : sdl.BLENDMODE_BLEND)
		_ = sdl.SetTextureAlphaMod(src, tap.alpha)
		d_rc := sdl.FRect{tap.dx, tap.dy, fw, fh}
		if !sdl.RenderTexture(r, src, nil, &d_rc) {
			return false
		}
	}
	_ = sdl.SetTextureAlphaMod(src, 255)
	return true
}

@(private = "file")
backdrop_blur_ensure_sw_mask_tex :: proc(s: ^Backdrop_Blur_State, r: ^sdl.Renderer, w, h: c.int) -> ^sdl.Texture {
	if s.sw_mask_tex != nil && s.sw_mask_w >= w && s.sw_mask_h >= h {
		return s.sw_mask_tex
	}
	if s.sw_mask_tex != nil {
		sdl.DestroyTexture(s.sw_mask_tex)
		s.sw_mask_tex = nil
	}
	tw := max(w, s.sw_mask_w)
	th := max(h, s.sw_mask_h)
	tex := sdl.CreateTexture(r, .RGBA32, .STREAMING, tw, th)
	if tex == nil {
		return nil
	}
	_ = sdl.SetTextureBlendMode(tex, sdl.BLENDMODE_BLEND)
	_ = sdl.SetTextureScaleMode(tex, .NEAREST)
	s.sw_mask_tex = tex
	s.sw_mask_w = tw
	s.sw_mask_h = th
	return tex
}

// backdrop_blur_apply_mask_sw applies alpha mask bytes onto comp_tex via
// RenderReadPixels when SDL_ComposeCustomBlendMode is unsupported (e.g. SDL's
// software renderer in forced-live unit tests).
@(private = "file")
backdrop_blur_apply_mask_sw :: proc(
	s: ^Backdrop_Blur_State,
	r: ^sdl.Renderer,
	comp_tex: ^sdl.Texture,
	mask_alpha: []u8,
	dw, dh: c.int,
) -> bool {
	if !sdl.SetRenderTarget(r, comp_tex) {
		return false
	}
	_ = sdl.SetRenderClipRect(r, nil)
	surf := sdl.RenderReadPixels(r, nil)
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

	w, h := int(dw), int(dh)
	if int(m.w) < w || int(m.h) < h || len(mask_alpha) < w * h {
		return false
	}
	need := w * h * 4
	if len(s.sw_mask_scratch) < need {
		if resize(&s.sw_mask_scratch, need) != nil {
			return false
		}
	}
	out := s.sw_mask_scratch[:need]
	src_bytes := ([^]u8)(m.pixels)
	pitch := int(m.pitch)
	for y in 0 ..< h {
		srow := src_bytes[y * pitch:]
		drow := out[y * w * 4:]
		mrow := mask_alpha[y * w:]
		for x in 0 ..< w {
			o := x * 4
			drow[o + 0] = srow[o + 0]
			drow[o + 1] = srow[o + 1]
			drow[o + 2] = srow[o + 2]
			drow[o + 3] = mrow[x]
		}
	}

	up := backdrop_blur_ensure_sw_mask_tex(s, r, dw, dh)
	if up == nil {
		return false
	}
	box := sdl.Rect{0, 0, dw, dh}
	if !sdl.UpdateTexture(up, &box, raw_data(out), dw * 4) {
		return false
	}
	_ = sdl.SetTextureBlendMode(up, sdl.BLENDMODE_NONE)
	_ = sdl.SetTextureAlphaMod(up, 255)
	src_f := sdl.FRect{0, 0, f32(dw), f32(dh)}
	dst_f := sdl.FRect{0, 0, f32(dw), f32(dh)}
	ok := sdl.RenderTexture(r, up, &src_f, &dst_f)
	_ = sdl.SetTextureBlendMode(up, sdl.BLENDMODE_BLEND)
	return ok
}

// ---------------------------------------------------------------------------
// Public host-internal entry points: prepare + composite (or draw)
// ---------------------------------------------------------------------------

// backdrop_blur_prepare captures and blurs the background behind bounds BEFORE
// the element's own shadow is painted, so the blurred glass never absorbs its
// own drop shadow. Call backdrop_blur_composite right after shadow painting.
//
// In fallback mode (software renderer / --snap / high contrast / radius <= 0),
// prepare records the fallback parameters with zero GPU work, and composite
// paints the deterministic fallback fill inside the element's shape.
@(private = "package")
backdrop_blur_prepare :: proc(
	h: ^Host,
	el: dagda.Resolved_Element,
	bounds: sdl.FRect,
	bb: dagda.Backdrop_Blur,
	corner_radius: f32,
	path_pts: []dagda.Point,
	sx, sy: f32,
	angle: f32,
	opacity: f32,
	clip: sdl.Rect,
	corner_style: dagda.Corner_Style = .Circular,
) -> Backdrop_Blur_Prepared {
	if h == nil || h.renderer == nil || !(bounds.w > 0 && bounds.h > 0) || opacity <= 0 {
		return {}
	}
	if clip.w <= 0 || clip.h <= 0 {
		return {}
	}
	if el.kind == .Path && len(path_pts) < 3 {
		return {}
	}

	prep := Backdrop_Blur_Prepared{
		active        = true,
		el            = el,
		bounds        = bounds,
		bb            = bb,
		corner_radius = corner_radius,
		path_pts      = path_pts,
		sx            = sx,
		sy            = sy,
		angle         = angle,
		opacity       = clamp(opacity, 0, 1),
		clip          = clip,
		corner_style  = corner_style,
	}

	scale := (sx + sy) * 0.5
	r_px := dagda.backdrop_blur_clamped_radius(bb) * scale
	if !(r_px > 0) || backdrop_blur_should_fallback(h) || h.backdrop_blur.scene_source == nil ||
	   h.backdrop_blur.scene_w <= 0 || h.backdrop_blur.scene_h <= 0 {
		prep.is_fallback = true
		return prep
	}

	b := bounds
	if el.kind == .Ellipse && corner_radius > 0 && sx > 0 && sy > 0 {
		factor := min(1, 2 * corner_radius / min(b.w / sx, b.h / sy))
		b.w *= factor
		b.h *= factor
		b.x += (bounds.w - b.w) / 2
		b.y += (bounds.h - b.h) / 2
	}
	rx, ry: f32
	if el.kind == .Ellipse {
		rx, ry = b.w * 0.5, b.h * 0.5
	} else if el.kind != .Path && corner_radius > 0 {
		rx = clamp(corner_radius * sx, 0, b.w * 0.5)
		ry = clamp(corner_radius * sy, 0, b.h * 0.5)
	}
	cstyle := el.kind == .Ellipse ? dagda.Corner_Style.Circular : corner_style

	vis_box := b
	if angle != 0 {
		aabb := dagda.rotated_aabb({b.x, b.y, b.w, b.h}, angle)
		vis_box = {aabb.x, aabb.y, aabb.width, aabb.height}
	}
	hard := surface_raster_hard(el.kind, rx, ry, angle)
	shape_rect := hard ? canvas_clip_rect(vis_box) : canvas_outer_rect(vis_box)
	scene_bounds := sdl.Rect{0, 0, h.backdrop_blur.scene_w, h.backdrop_blur.scene_h}
	draw_clip := intersect_sdl_rect(intersect_sdl_rect(clip, shape_rect), scene_bounds)
	if draw_clip.w <= 0 || draw_clip.h <= 0 {
		return {}
	}

	levels, offset, halo := dagda.backdrop_blur_params(r_px)
	pad_w := draw_clip.w + 2 * halo
	pad_h := draw_clip.h + 2 * halo
	if pad_w > BACKDROP_BLUR_MAX_DIM || pad_h > BACKDROP_BLUR_MAX_DIM {
		prep.is_fallback = true
		return prep
	}

	r := h.renderer
	pyr := backdrop_blur_get_pyramid(&h.backdrop_blur, r, pad_w, pad_h, draw_clip.w, draw_clip.h, levels)
	if pyr == nil {
		prep.is_fallback = true
		return prep
	}

	// Save full renderer state so switching targets is invisible to callers.
	prev_target := sdl.GetRenderTarget(r)
	prev_clip: sdl.Rect
	had_clip := sdl.RenderClipEnabled(r)
	if had_clip {
		_ = sdl.GetRenderClipRect(r, &prev_clip)
	}
	prev_blend: sdl.BlendMode
	_ = sdl.GetRenderDrawBlendMode(r, &prev_blend)
	prev_r, prev_g, prev_b, prev_a: u8
	_ = sdl.GetRenderDrawColor(r, &prev_r, &prev_g, &prev_b, &prev_a)
	defer {
		_ = sdl.SetRenderTarget(r, prev_target)
		if had_clip {
			_ = sdl.SetRenderClipRect(r, &prev_clip)
		} else {
			_ = sdl.SetRenderClipRect(r, nil)
		}
		_ = sdl.SetRenderDrawBlendMode(r, prev_blend)
		_ = sdl.SetRenderDrawColor(r, prev_r, prev_g, prev_b, prev_a)
	}

	// 1. Capture expanded scene region into pyr.tex[0] with clamp-to-edge.
	if !backdrop_blur_copy_clamped(r, h.backdrop_blur.scene_source, h.backdrop_blur.scene_w, h.backdrop_blur.scene_h, pyr.tex[0], draw_clip, halo) {
		prep.is_fallback = true
		return prep
	}

	// 2. Dual Kawase downsample pass: 0 -> 1 -> ... -> levels.
	for k in 1 ..= levels {
		if !backdrop_blur_kawase_pass(r, pyr.tex[k - 1], pyr.w[k - 1], pyr.h[k - 1], pyr.tex[k], pyr.w[k], pyr.h[k], offset) {
			prep.is_fallback = true
			return prep
		}
	}

	// 3. Dual Kawase upsample pass: levels -> ... -> 1 -> 0.
	for k := levels - 1; k >= 0; k -= 1 {
		if !backdrop_blur_kawase_pass(r, pyr.tex[k + 1], pyr.w[k + 1], pyr.h[k + 1], pyr.tex[k], pyr.w[k], pyr.h[k], offset) {
			prep.is_fallback = true
			return prep
		}
	}

	// 4. Copy unpadded blurred interior into comp_tex, then overlay tint.
	if !sdl.SetRenderTarget(r, pyr.comp_tex) {
		prep.is_fallback = true
		return prep
	}
	_ = sdl.SetRenderClipRect(r, nil)
	_ = sdl.SetTextureBlendMode(pyr.tex[0], sdl.BLENDMODE_NONE)
	_ = sdl.SetTextureScaleMode(pyr.tex[0], .NEAREST)
	_ = sdl.SetTextureAlphaMod(pyr.tex[0], 255)
	src_crop := sdl.FRect{f32(halo), f32(halo), f32(draw_clip.w), f32(draw_clip.h)}
	dst_full := sdl.FRect{0, 0, f32(draw_clip.w), f32(draw_clip.h)}
	if !sdl.RenderTexture(r, pyr.tex[0], &src_crop, &dst_full) {
		prep.is_fallback = true
		return prep
	}
	_ = sdl.SetTextureScaleMode(pyr.tex[0], .LINEAR)

	if bb.tint.a > 0 {
		_ = sdl.SetRenderDrawBlendMode(r, sdl.BLENDMODE_BLEND)
		_ = sdl.SetRenderDrawColor(r, bb.tint.r, bb.tint.g, bb.tint.b, bb.tint.a)
		_ = sdl.RenderFillRect(r, &dst_full)
	}

	// 5. Mask comp_tex alpha strictly inside the anti-aliased shape silhouette
	//    (skipped for unrotated sharp rectangles where coverage is 1 everywhere).
	if !hard {
		mask_entry, has_mask := backdrop_blur_get_mask(&h.backdrop_blur, r, el.kind, b, rx, ry, path_pts, angle, cstyle, draw_clip)
		if !has_mask || mask_entry == nil || mask_entry.texture == nil {
			prep.is_fallback = true
			return prep
		}
		mask_blend := sdl.ComposeCustomBlendMode(
			.ZERO, .ONE, .ADD,
			.ZERO, .SRC_ALPHA, .ADD,
		)
		if sdl.SetTextureBlendMode(mask_entry.texture, mask_blend) {
			_ = sdl.SetTextureAlphaMod(mask_entry.texture, 255)
			if !sdl.RenderTexture(r, mask_entry.texture, nil, &dst_full) {
				if !backdrop_blur_apply_mask_sw(&h.backdrop_blur, r, pyr.comp_tex, mask_entry.alpha, draw_clip.w, draw_clip.h) {
					prep.is_fallback = true
					return prep
				}
			}
		} else {
			if !backdrop_blur_apply_mask_sw(&h.backdrop_blur, r, pyr.comp_tex, mask_entry.alpha, draw_clip.w, draw_clip.h) {
				prep.is_fallback = true
				return prep
			}
		}
	}

	prep.tex = pyr.comp_tex
	prep.draw_clip = draw_clip
	return prep
}

// backdrop_blur_composite paints the prepared blurred backdrop (or deterministic
// fallback surface) onto the current render target.
@(private = "package")
backdrop_blur_composite :: proc(h: ^Host, prep: Backdrop_Blur_Prepared) {
	if !prep.active || h == nil || h.renderer == nil || prep.opacity <= 0 {
		return
	}
	r := h.renderer
	if prep.is_fallback || prep.tex == nil {
		if !h.damage.drawing_reference {
			h.backdrop_blur.fallback_draws += 1
		}
		backdrop_blur_paint_fallback(h, prep)
		return
	}
	if !h.damage.drawing_reference {
		h.backdrop_blur.live_draws += 1
	}
	alpha_u8 := u8(clamp(math.round(prep.opacity * 255.0), 0, 255))
	if alpha_u8 == 0 {
		return
	}
	_ = sdl.SetTextureBlendMode(prep.tex, sdl.BLENDMODE_BLEND)
	_ = sdl.SetTextureScaleMode(prep.tex, .NEAREST)
	_ = sdl.SetTextureAlphaMod(prep.tex, alpha_u8)
	dst := sdl.FRect{f32(prep.draw_clip.x), f32(prep.draw_clip.y), f32(prep.draw_clip.w), f32(prep.draw_clip.h)}
	_ = sdl.RenderTexture(r, prep.tex, nil, &dst)
}

@(private = "file")
backdrop_blur_paint_fallback :: proc(h: ^Host, prep: Backdrop_Blur_Prepared) {
	col := dagda.backdrop_blur_fallback_color(prep.bb)
	col = transition_scale_color_alpha(col, prep.opacity)
	if col.a == 0 {
		return
	}
	r := h.renderer
	previous: sdl.Rect
	had_clip := sdl.RenderClipEnabled(r)
	if had_clip {
		_ = sdl.GetRenderClipRect(r, &previous)
	}
	eff_clip := had_clip ? intersect_sdl_rect(prep.clip, previous) : prep.clip
	if eff_clip.w <= 0 || eff_clip.h <= 0 {
		return
	}
	_ = sdl.SetRenderClipRect(r, &eff_clip)
	defer text_box_pop_clip(r, previous, had_clip)

	old_blend: sdl.BlendMode
	_ = sdl.GetRenderDrawBlendMode(r, &old_blend)
	_ = sdl.SetRenderDrawBlendMode(r, sdl.BLENDMODE_BLEND)
	defer _ = sdl.SetRenderDrawBlendMode(r, old_blend)

	g := Graphic{
		id            = prep.el.info.id,
		fill          = col,
		corner_radius = prep.corner_radius,
		corner_style  = prep.corner_style,
	}
	if prep.el.kind == .Path {
		draw_path_solid(r, prep.bounds, col, prep.path_pts, prep.angle, eff_clip)
		return
	}
	if prep.angle != 0 {
		if prep.el.kind == .Ellipse {
			draw_rotated_ellipse(r, prep.bounds, g, prep.sx, prep.sy, prep.angle)
		} else {
			draw_rotated_rect(r, prep.bounds, g, prep.sx, prep.sy, prep.angle)
		}
		return
	}
	draw_contour(r, prep.bounds, g, prep.el.kind == .Ellipse, prep.sx, prep.sy, eff_clip)
}

// backdrop_blur_draw is a convenience wrapper when no element shadow sits
// between capture and composite.
@(private = "package")
backdrop_blur_draw :: proc(
	h: ^Host,
	el: dagda.Resolved_Element,
	bounds: sdl.FRect,
	bb: dagda.Backdrop_Blur,
	corner_radius: f32,
	path_pts: []dagda.Point,
	sx, sy: f32,
	angle: f32,
	opacity: f32,
	clip: sdl.Rect,
	corner_style: dagda.Corner_Style = .Circular,
) {
	prep := backdrop_blur_prepare(h, el, bounds, bb, corner_radius, path_pts, sx, sy, angle, opacity, clip, corner_style)
	backdrop_blur_composite(h, prep)
}
