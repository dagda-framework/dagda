package sdlhost

import "core:c"
import "core:math"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Curved text along a path (#277 part 2): host integration, styled shaping
// and fallback reuse, deterministic rotated-glyph rasterization, caching, and
// driver-visible measured extent.
//
// Core path geometry and placement live in dagda/path_text.odin (part 1).
// This file adapts Shaped_Line runs (preserving kerning, per-run styles from
// App.styled_texts, label styles, font families, and FreeType fallback glyphs
// such as Hangul) into Path_Cluster/Path_Glyph, calls dagda.path_text_layout,
// and samples each placed glyph (bilinear alpha masks or nearest colour
// pixels) into a cached RGBA32 pixel buffer composited via
// gradient_blend_exact for bit-identical software, hardware OpenGL, and Mesa
// llvmpipe output.

// Text_Path_Entry binds a curved Text_Path and placement options to a
// read-only .Label element on a Canvas. Borrowed in App.text_paths, refreshed
// on the host thread like App.graphics, App.gradients, and App.styled_texts.
Text_Path_Entry :: struct {
	id:      dagda.Object_Id,
	path:    dagda.Text_Path,
	options: dagda.Path_Text_Options,
}

TEXT_PATH_CACHE_MAX_ENTRIES :: 64
TEXT_PATH_CACHE_MAX_BYTES   :: i64(32 * 1024 * 1024)

@(private = "package")
Text_Path_Cache_Key :: struct {
	id:           dagda.Object_Id,
	w, h:         i32,
	x, y:         i32,
	sx_bits:      u32,
	sy_bits:      u32,
	opacity_bits: u32,
	content_hash: u64,
}

@(private = "package")
Text_Path_Cache_Entry :: struct {
	pixels:   []u8,
	bytes:    i64,
	last_use: u64,
}

@(private = "package")
Text_Path_Cache :: struct {
	entries:     map[Text_Path_Cache_Key]Text_Path_Cache_Entry,
	total_bytes: i64,
	tick:        u64,
}

@(private = "package")
text_path_cache_destroy :: proc(c: ^Text_Path_Cache) {
	for _, entry in c.entries {
		delete(entry.pixels)
	}
	delete(c.entries)
	c^ = {}
}

@(private = "file")
text_path_cache_remove :: proc(c: ^Text_Path_Cache, key: Text_Path_Cache_Key) {
	if entry, ok := c.entries[key]; ok {
		delete(entry.pixels)
		c.total_bytes = max(c.total_bytes - entry.bytes, 0)
		delete_key(&c.entries, key)
	}
}

@(private = "file")
text_path_cache_evict_id :: proc(c: ^Text_Path_Cache, id: dagda.Object_Id) {
	for {
		victim: Text_Path_Cache_Key
		found := false
		for k in c.entries {
			if k.id == id {
				victim = k
				found = true
				break
			}
		}
		if !found {
			break
		}
		text_path_cache_remove(c, victim)
	}
}

@(private = "file")
text_path_cache_prune :: proc(c: ^Text_Path_Cache) {
	for len(c.entries) > TEXT_PATH_CACHE_MAX_ENTRIES || c.total_bytes > TEXT_PATH_CACHE_MAX_BYTES {
		oldest_key: Text_Path_Cache_Key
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
		text_path_cache_remove(c, oldest_key)
	}
}

@(private = "file")
Shaped_Path_Glyph_Ref :: struct {
	face:     ^Shape_Face,
	glyph_id: u16,
	px:       u32,
	color:    sdl.Color,
}

@(private = "file")
tp_fnv_u32 :: proc(h: u64, v: u32) -> u64 {
	return (h ~ u64(v)) * 1099511628211
}

@(private = "file")
tp_fnv_f32 :: proc(h: u64, v: f32) -> u64 {
	f := v == 0 ? f32(0) : v
	return tp_fnv_u32(h, transmute(u32)f)
}

@(private = "file")
tp_fnv_bytes :: proc(h: u64, s: string) -> u64 {
	res := h
	for i in 0 ..< len(s) {
		res = (res ~ u64(s[i])) * 1099511628211
	}
	return res
}

@(private = "file")
text_path_content_hash :: proc(el: dagda.Resolved_Element, entry: Text_Path_Entry, style: dagda.Label_Style, base_color: sdl.Color, base_family: u8, spans: []dagda.Text_Style_Span, canvas_t: dagda.Canvas_Transform) -> u64 {
	h: u64 = 14695981039346656037
	h = tp_fnv_bytes(h, el.text)
	h = tp_fnv_u32(h, u32(base_color.r) | (u32(base_color.g) << 8) | (u32(base_color.b) << 16) | (u32(base_color.a) << 24))
	h = tp_fnv_u32(h, u32(base_family))
	if fs, ok := dagda.label_style_font_size(style); ok {
		h = tp_fnv_f32(h, fs)
	}
	h = tp_fnv_f32(h, canvas_t.scale)
	h = tp_fnv_f32(h, canvas_t.offset.x)
	h = tp_fnv_f32(h, canvas_t.offset.y)
	switch p in entry.path {
	case dagda.Path_Arc:
		h = tp_fnv_u32(h, 1)
		h = tp_fnv_f32(h, p.center.x)
		h = tp_fnv_f32(h, p.center.y)
		h = tp_fnv_f32(h, p.radii.x)
		h = tp_fnv_f32(h, p.radii.y)
		h = tp_fnv_f32(h, p.start)
		h = tp_fnv_f32(h, p.sweep)
	case dagda.Path_Cubic:
		h = tp_fnv_u32(h, 2)
		h = tp_fnv_f32(h, p.p0.x); h = tp_fnv_f32(h, p.p0.y)
		h = tp_fnv_f32(h, p.p1.x); h = tp_fnv_f32(h, p.p1.y)
		h = tp_fnv_f32(h, p.p2.x); h = tp_fnv_f32(h, p.p2.y)
		h = tp_fnv_f32(h, p.p3.x); h = tp_fnv_f32(h, p.p3.y)
	case dagda.Path_Polyline:
		h = tp_fnv_u32(h, p.closed ? 4 : 3)
		h = tp_fnv_u32(h, u32(len(p.points)))
		for pt in p.points {
			h = tp_fnv_f32(h, pt.x)
			h = tp_fnv_f32(h, pt.y)
		}
	}
	h = tp_fnv_u32(h, u32(entry.options.align))
	h = tp_fnv_f32(h, entry.options.start_offset)
	h = tp_fnv_u32(h, u32(entry.options.side))
	h = tp_fnv_u32(h, u32(entry.options.overflow))
	h = tp_fnv_f32(h, entry.options.line_height)
	// Background-only spans (#291) are not painted on curved text and do
	// not change its glyphs, so they do not invalidate the cached raster.
	glyph_spans: u32 = 0
	for sp in spans {
		if !dagda.text_style_only_background(sp.style) { glyph_spans += 1 }
	}
	h = tp_fnv_u32(h, glyph_spans)
	for sp in spans {
		if dagda.text_style_only_background(sp.style) {
			continue
		}
		h = tp_fnv_u32(h, u32(sp.start))
		h = tp_fnv_u32(h, u32(sp.end))
		flags: u32 = 0
		if b, has := sp.style.bold.?; has { flags |= b ? 1 : 2 }
		if it, has := sp.style.italic.?; has { flags |= it ? 4 : 8 }
		if ul, has := sp.style.underline.?; has { flags |= ul ? 16 : 32 }
		h = tp_fnv_u32(h, flags)
		if fs, has := sp.style.font_size.?; has {
			h = tp_fnv_f32(h, fs)
		}
		if fam, has := sp.style.font_family.?; has {
			h = tp_fnv_bytes(h, fam)
		}
		if c, has := sp.style.color.?; has {
			h = tp_fnv_u32(h, 1)
			h = tp_fnv_u32(h, u32(c.r) | (u32(c.g) << 8) | (u32(c.b) << 16) | (u32(c.a) << 24))
		}
	}
	return h
}

@(private = "file")
text_path_entry_for :: proc(h: ^Host, id: dagda.Object_Id) -> (Text_Path_Entry, bool) {
	for entry in h.app.text_paths {
		if entry.id == id {
			return entry, true
		}
	}
	return {}, false
}

@(private = "file")
text_path_element_transform :: proc(frame: dagda.Frame, el: dagda.Resolved_Element) -> dagda.Canvas_Transform {
	if frame.has_zoom && el.zoomed {
		return frame.zoom_transform
	}
	return frame.transform
}

// Derive curved-text glyph ink bounds from the unhinted outline control box so
// measured extents and --tree bounds do not depend on the FreeType hinting mode.
// Non-outline and colour glyphs fall back to their rasterized bitmap bounds.
@(private = "file")
text_path_glyph_ink :: proc(font: ^Font, s: ^Shaper, face: ^Shape_Face, id: u16, px: u32, inv_s: f32) -> dagda.Rect {
	ft, src := shaped_face_ft(font, face)
	if ft != nil && !font_is_color(ft) {
		if src != nil {
			if src.current_px != px {
				_ = FT_Set_Pixel_Sizes(ft, 0, px)
				src.current_px = px
			}
		} else {
			font_set_size(font, px)
		}
		if FT_Load_Glyph(ft, u32(id), FT_LOAD_NO_HINTING | FT_LOAD_NO_BITMAP) == 0 &&
		   ft.glyph != nil && ft.glyph.format == FT_GLYPH_FORMAT_OUTLINE {
			cbox: FT_BBox
			FT_Outline_Get_CBox(&ft.glyph.outline, &cbox)
			if cbox.xMax > cbox.xMin && cbox.yMax > cbox.yMin {
				scale := inv_s / 64.0
				return {
					x      = f32(cbox.xMin) * scale,
					y      = -f32(cbox.yMax) * scale,
					width  = f32(cbox.xMax - cbox.xMin) * scale,
					height = f32(cbox.yMax - cbox.yMin) * scale,
				}
			}
			return {}
		}
	}
	cg := shaped_glyph_get(font, s, face, id, px, 0, .Raw)
	if cg.width > 0 && cg.height > 0 {
		return {
			x      = f32(cg.bearing_x) * inv_s,
			y      = -f32(cg.bearing_y) * inv_s,
			width  = f32(cg.width) * inv_s,
			height = f32(cg.height) * inv_s,
		}
	}
	return {}
}

// text_path_build_layout shapes el's text (reusing App.styled_texts,
// App.label_styles, App.text_families, OpenType kerning, and FreeType fallback
// faces such as Hangul) at physical pixel height and places every glyph along
// entry.path using dagda.path_text_layout.
// Caller owns layout (free with dagda.path_text_layout_destroy) and refs
// (free with delete).
@(private = "package")
text_path_build_layout :: proc(
	h: ^Host,
	el: dagda.Resolved_Element,
	entry: Text_Path_Entry,
	phys_scale: f32,
) -> (layout: dagda.Path_Text_Layout, refs: []Shaped_Path_Glyph_Ref, ok: bool) {
	s := shaper_get(&h.font)
	if s == nil || len(el.text) == 0 {
		return {}, nil, false
	}

	el_t := text_path_element_transform(h.frame, el)
	canvas_scale := el_t.scale > 0 ? el_t.scale : f32(1)
	shape_scale := max(canvas_scale * max(phys_scale, 1), 0.25)
	inv_s := 1.0 / shape_scale

	pal := host_palette(h)
	style := dagda.label_style_of(h.frame, el.info.id)
	base_color := LABEL_TEXT_COLOR
	if c, has := pal.label_text.?; has {
		base_color = {c.r, c.g, c.b, c.a}
	}
	if c, has := style.color.?; has {
		base_color = {c.r, c.g, c.b, c.a}
	}
	base_size_canvas: f32 = 20
	if fs, has_fs := dagda.label_style_font_size(style); has_fs {
		base_size_canvas = fs
	}
	base_px := max(base_size_canvas * shape_scale, 1)
	base_family := font_family_index(&h.font, dagda.text_family_of(h.frame, el.info.id))
	spans: []dagda.Text_Style_Span
	if rich, has_rich := dagda.styled_text_of(h.frame, el.info.id); has_rich {
		spans = rich.spans
	}

	clusters := make([dynamic]dagda.Path_Cluster, 0, len(el.text))
	defer delete(clusters)
	glyphs := make([dynamic]dagda.Path_Glyph, 0, len(el.text))
	defer delete(glyphs)
	ref_list := make([dynamic]Shaped_Path_Glyph_Ref, 0, len(el.text))
	keep_refs := false
	defer if !keep_refs { delete(ref_list) }

	cursor_canvas: f32 = 0
	max_line_h: f32 = base_size_canvas

	offset := 0
	for offset < len(el.text) {
		res, next_change := styled_resolve_byte_style(spans, offset, base_px, shape_scale, base_color, &h.font, base_family)
		end := min(next_change, len(el.text))
		if end <= offset {
			end = len(el.text)
		}
		run_text := el.text[offset:end]
		run_px := max(res.px, 1)
		max_line_h = max(max_line_h, run_px * inv_s)
		line := shape_line(&h.font, run_text, run_px, res.style)
		if line != nil {
			cluster_base := len(clusters)
			for c in line.clusters {
				if _, aerr := append(&clusters, dagda.Path_Cluster{
					start = offset + c.start,
					end   = offset + c.end,
					x0    = cursor_canvas + c.x0 * inv_s,
					x1    = cursor_canvas + c.x1 * inv_s,
				}); aerr != nil {
					return {}, nil, false
				}
			}
			for sg in line.glyphs {
				if sg.face == nil {
					continue
				}
				ink := text_path_glyph_ink(&h.font, s, sg.face, sg.id, line.px, inv_s)
				if _, aerr := append(&glyphs, dagda.Path_Glyph{
					cluster = cluster_base + int(sg.cluster),
					x       = cursor_canvas + sg.x * inv_s,
					y       = sg.y * inv_s,
					ink     = ink,
				}); aerr != nil {
					return {}, nil, false
				}
				if _, aerr := append(&ref_list, Shaped_Path_Glyph_Ref{
					face     = sg.face,
					glyph_id = sg.id,
					px       = line.px,
					color    = res.color,
				}); aerr != nil {
					return {}, nil, false
				}
			}
			cursor_canvas += line.width * inv_s
		}
		offset = end
	}

	opts := entry.options
	if !(opts.line_height > 0) {
		opts.line_height = max_line_h
	}
	placed_layout, lok := dagda.path_text_layout(entry.path, clusters[:], glyphs[:], cursor_canvas, opts)
	if !lok {
		return {}, nil, false
	}
	keep_refs = true
	return placed_layout, ref_list[:], true
}

// host_resolve_text_paths resolves App.text_paths for read-only canvas .Label
// elements into h.frame.text_paths, computing the measured extent for driver
// inspect and hit-testing. Returns false on allocation failure.
@(private = "package")
host_resolve_text_paths :: proc(h: ^Host) -> bool {
	clear(&h.text_paths)
	h.frame.text_paths = nil
	if len(h.app.text_paths) == 0 || !h.frame.has_canvas {
		return true
	}
	scale_x, scale_y := host_render_scale(h)
	phys_scale := max(scale_x, scale_y)

	outer: for entry in h.app.text_paths {
		for seen in h.text_paths {
			if seen.id == entry.id {
				continue outer
			}
		}
		el_idx := -1
		for el, i in h.frame.elements {
			if el.info.id == entry.id {
				el_idx = i
				break
			}
		}
		if el_idx < 0 {
			continue
		}
		el := h.frame.elements[el_idx]
		if el.window_overlay || el.kind != .Label {
			continue
		}
		if text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, entry.id) {
			continue
		}
		plen := dagda.path_length(entry.path)
		if !(plen > 0) {
			continue
		}

		el_t := text_path_element_transform(h.frame, el)
		resolved := dagda.Resolved_Text_Path{
			id          = entry.id,
			kind        = dagda.text_path_kind_of(entry.path),
			path_length = plen,
			scale       = 1,
		}
		if layout, refs, lok := text_path_build_layout(h, el, entry, phys_scale); lok {
			defer dagda.path_text_layout_destroy(&layout)
			defer delete(refs)
			resolved.path_length = layout.path_length
			resolved.placed_width = layout.placed_width
			resolved.scale = layout.scale
			resolved.clipped = layout.clipped
			resolved.extent_canvas = layout.ink
			if layout.ink.width > 0 && layout.ink.height > 0 {
				resolved.extent_window = dagda.canvas_rect_to_window(el_t, layout.ink)
				// Populate empty declared bounds with the measured curved-text extent
				// so inspect/tree/hit-test work without requiring a manual bounding box.
				if !(el.canvas_bounds.width > 0 && el.canvas_bounds.height > 0) {
					h.frame.elements[el_idx].canvas_bounds = layout.ink
					h.frame.elements[el_idx].bounds = resolved.extent_window
				}
			}
		}
		prev := len(h.text_paths)
		if n, err := append(&h.text_paths, resolved); err != nil || n != 1 || len(h.text_paths) != prev + 1 {
			clear(&h.text_paths)
			return false
		}
	}
	h.frame.text_paths = h.text_paths[:]
	return true
}

@(private = "file")
sample_alpha_bilinear :: proc(alpha: []u8, w, h: int, x, y: f32) -> f32 {
	if x <= -1 || y <= -1 || x >= f32(w) || y >= f32(h) {
		return 0
	}
	x0 := int(math.floor(x))
	y0 := int(math.floor(y))
	fx := x - f32(x0)
	fy := y - f32(y0)

	at :: proc(alpha: []u8, w, h, ix, iy: int) -> f32 {
		if ix < 0 || iy < 0 || ix >= w || iy >= h {
			return 0
		}
		return f32(alpha[iy * w + ix]) / 255.0
	}
	a00 := at(alpha, w, h, x0, y0)
	a10 := at(alpha, w, h, x0 + 1, y0)
	a01 := at(alpha, w, h, x0, y0 + 1)
	a11 := at(alpha, w, h, x0 + 1, y0 + 1)
	top := a00 + (a10 - a00) * fx
	bot := a01 + (a11 - a01) * fx
	return clamp(top + (bot - top) * fy, 0, 1)
}

// draw_text_path paints a curved-text .Label element onto the current renderer
// using deterministic physical-pixel rotated glyph resampling and exact
// /255.0 clipped compositing so software, hardware OpenGL, and Mesa llvmpipe
// produce bit-identical pixels.
@(private = "package")
draw_text_path :: proc(h: ^Host, el: dagda.Resolved_Element, scale_x, scale_y: f32, opacity: f32 = 1) -> bool {
	r := h.renderer
	if r == nil || opacity <= 0 {
		return false
	}
	entry, has_entry := text_path_entry_for(h, el.info.id)
	if !has_entry {
		return false
	}
	tp, has_tp := dagda.text_path_of(h.frame, el.info.id)
	if !has_tp {
		return false
	}
	if len(el.text) == 0 || !(tp.extent_window.width > 0 && tp.extent_window.height > 0) {
		return true
	}

	// Clip to visible viewport / active clip rect (pad by 2px for bilinear AA).
	ext_px := sdl.FRect{
		x = tp.extent_window.x * scale_x - 2,
		y = tp.extent_window.y * scale_y - 2,
		w = tp.extent_window.width * scale_x + 4,
		h = tp.extent_window.height * scale_y + 4,
	}
	draw_clip := intersect_sdl_rect(
		canvas_clip_rect(ext_px),
		canvas_clip_rect({0, 0, h.viewport.width * scale_x, h.viewport.height * scale_y}),
	)
	if sdl.RenderClipEnabled(r) {
		prev_c: sdl.Rect
		sdl.GetRenderClipRect(r, &prev_c)
		draw_clip = intersect_sdl_rect(draw_clip, prev_c)
	}
	if draw_clip.w <= 0 || draw_clip.h <= 0 {
		return true
	}
	cw, ch := int(draw_clip.w), int(draw_clip.h)
	if cw > 16384 || ch > 16384 {
		return false
	}

	el_t := text_path_element_transform(h.frame, el)
	pal := host_palette(h)
	style := dagda.label_style_of(h.frame, el.info.id)
	base_color := LABEL_TEXT_COLOR
	if c, has := pal.label_text.?; has {
		base_color = {c.r, c.g, c.b, c.a}
	}
	if c, has := style.color.?; has {
		base_color = {c.r, c.g, c.b, c.a}
	}
	base_family := font_family_index(&h.font, dagda.text_family_of(h.frame, el.info.id))
	spans: []dagda.Text_Style_Span
	if rich, has_rich := dagda.styled_text_of(h.frame, el.info.id); has_rich {
		spans = rich.spans
	}

	key := Text_Path_Cache_Key{
		id           = el.info.id,
		w            = draw_clip.w,
		h            = draw_clip.h,
		x            = draw_clip.x,
		y            = draw_clip.y,
		sx_bits      = transmute(u32)scale_x,
		sy_bits      = transmute(u32)scale_y,
		opacity_bits = transmute(u32)clamp(opacity, 0, 1),
		content_hash = tp_fnv_u32(text_path_content_hash(el, entry, style, base_color, base_family, spans, el_t), u32(h.font.legacy_text)),
	}

	h.text_path_cache.tick += 1
	if cached, found := &h.text_path_cache.entries[key]; found && len(cached.pixels) == cw * ch * 4 {
		cached.last_use = h.text_path_cache.tick
		return gradient_blend_exact(r, draw_clip, cached.pixels)
	}

	phys_scale := max(scale_x, scale_y)
	layout, refs, lok := text_path_build_layout(h, el, entry, phys_scale)
	if !lok {
		return true
	}
	defer dagda.path_text_layout_destroy(&layout)
	defer delete(refs)

	s := shaper_get(&h.font)
	if s == nil {
		return true
	}

	pixels, perr := make([]u8, cw * ch * 4)
	if perr != nil || len(pixels) != cw * ch * 4 {
		return false
	}
	keep_pixels := false
	defer if !keep_pixels { delete(pixels) }

	canvas_scale := el_t.scale > 0 ? el_t.scale : f32(1)
	// Map from physical pixels back to glyph bitmap pixels (shaped at canvas_scale * phys_scale).
	shape_scale := max(canvas_scale * max(phys_scale, 1), 0.25)
	px_to_glyph_x := shape_scale / (canvas_scale * scale_x)
	px_to_glyph_y := shape_scale / (canvas_scale * scale_y)

	for pl in layout.placements {
		if pl.glyph < 0 || pl.glyph >= len(refs) {
			continue
		}
		ref := refs[pl.glyph]
		tone := smooth_text_tone(ref.color, h.font.legacy_text)
		cg := shaped_glyph_get(&h.font, s, ref.face, ref.glyph_id, ref.px, 0, tone)
		if cg.width <= 0 || cg.height <= 0 || (len(cg.alpha) == 0 && len(cg.rgba) == 0) {
			continue
		}
		pen_win := dagda.canvas_point_to_window(el_t, pl.pos)
		pen_x := pen_win.x * scale_x
		pen_y := pen_win.y * scale_y

		ink_win := dagda.canvas_rect_to_window(el_t, pl.ink)
		gx0 := max(int(math.floor(ink_win.x * scale_x)) - 2, int(draw_clip.x))
		gy0 := max(int(math.floor(ink_win.y * scale_y)) - 2, int(draw_clip.y))
		gx1 := min(int(math.ceil((ink_win.x + ink_win.width) * scale_x)) + 2, int(draw_clip.x) + cw)
		gy1 := min(int(math.ceil((ink_win.y + ink_win.height) * scale_y)) + 2, int(draw_clip.y) + ch)
		if gx1 <= gx0 || gy1 <= gy0 {
			continue
		}

		rad := -pl.angle * math.RAD_PER_DEG
		cs := math.cos(rad)
		sn := math.sin(rad)
		col_a := (f32(ref.color.a) / 255.0) * clamp(opacity, 0, 1)
		if col_a <= 0 {
			continue
		}
		sr, sg_c, sb := f32(ref.color.r), f32(ref.color.g), f32(ref.color.b)

		for iy in gy0 ..< gy1 {
			py := f32(iy) + 0.5 - pen_y
			row_off := (iy - int(draw_clip.y)) * cw * 4
			for ix in gx0 ..< gx1 {
				px_d := f32(ix) + 0.5 - pen_x
				// Un-rotate into glyph pen space, then convert to glyph bitmap coordinates.
				lx := (px_d * cs - py * sn) * px_to_glyph_x
				ly := (px_d * sn + py * cs) * px_to_glyph_y
				bx := lx - f32(cg.bearing_x) - 0.5
				by := ly + f32(cg.bearing_y) - 0.5
				cov: f32
				if len(cg.rgba) > 0 {
					x, y := int(math.floor(bx + 0.5)), int(math.floor(by + 0.5))
					if x < 0 || y < 0 || x >= cg.width || y >= cg.height { continue }
					p := cg.rgba[(y*cg.width + x)*4:][:4]
					sr, sg_c, sb, cov = f32(p[0]), f32(p[1]), f32(p[2]), f32(p[3])/255
				} else {
					cov = sample_alpha_bilinear(cg.alpha, cg.width, cg.height, bx, by)
				}
				sa := cov * col_a
				if sa <= 0 {
					continue
				}
				off := row_off + (ix - int(draw_clip.x)) * 4
				da := f32(pixels[off + 3]) / 255.0
				out_a := sa + da * (1.0 - sa)
				if out_a <= 0 {
					continue
				}
				// Straight-alpha Porter-Duff source-over accumulation into RGBA32 buffer.
				w_dst := da * (1.0 - sa)
				out_r := (sr * sa + f32(pixels[off + 0]) * w_dst) / out_a
				out_g := (sg_c * sa + f32(pixels[off + 1]) * w_dst) / out_a
				out_b := (sb * sa + f32(pixels[off + 2]) * w_dst) / out_a
				pixels[off + 0] = u8(clamp(math.floor(out_r + 0.5), 0, 255))
				pixels[off + 1] = u8(clamp(math.floor(out_g + 0.5), 0, 255))
				pixels[off + 2] = u8(clamp(math.floor(out_b + 0.5), 0, 255))
				pixels[off + 3] = u8(clamp(math.floor(out_a * 255.0 + 0.5), 0, 255))
			}
		}
	}

	ok := gradient_blend_exact(r, draw_clip, pixels)
	entry_bytes := i64(cw) * i64(ch) * 4
	if entry_bytes <= TEXT_PATH_CACHE_MAX_BYTES {
		text_path_cache_evict_id(&h.text_path_cache, el.info.id)
		if _, merr := map_insert(&h.text_path_cache.entries, key, Text_Path_Cache_Entry{
			pixels   = pixels,
			bytes    = entry_bytes,
			last_use = h.text_path_cache.tick,
		}); merr == nil {
			h.text_path_cache.total_bytes += entry_bytes
			keep_pixels = true
			text_path_cache_prune(&h.text_path_cache)
		}
	}
	return ok
}
