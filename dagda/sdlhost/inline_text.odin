package sdlhost

// Inline links, entities (@mentions, #channels), strikethrough helpers, and
// inline image runs in styled text (#342).
//
// Keeps edits to host.odin, styled_text.odin, text_hit.odin, focus_scope.odin,
// hover.odin, and text_edit.odin minimal. Adds zero per-frame work for apps
// that declare neither App.text_links nor App.inline_images.

import "core:encoding/endian"
import "core:image"
import "core:math"
import "core:slice"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Drag threshold in logical points: a press on a link in a selectable label or
// editable field that moves at least this far starts a text selection instead
// of activating the link on release.
@(private = "package")
INLINE_LINK_DRAG_THRESHOLD :: f32(4.0)

@(private = "package")
Inline_Link_Press :: struct {
	active:     bool,
	element_id: dagda.Object_Id,
	action_id:  dagda.Object_Id,
	start:      int,
	press_x:    f32,
	press_y:    f32,
	dragged:    bool,
}

@(private = "package")
Inline_Text_State :: struct {
	text_links:        [dynamic]dagda.Resolved_Text_Link,    // backs frame.text_links
	inline_images:     [dynamic]dagda.Resolved_Inline_Image, // backs frame.inline_images
	has_hovered:       bool,
	hovered_action_id: dagda.Object_Id,
	press:             Inline_Link_Press,
}

@(private = "package")
inline_text_destroy :: proc(s: ^Inline_Text_State) {
	delete(s.text_links)
	delete(s.inline_images)
	s^ = {}
}

// --- Resolution & natural aspect ratio --------------------------------------

// inline_image_source_aspect returns the natural width/height aspect ratio of
// image_id from the host's image cache or App.images, or 1.0 when unavailable.
@(private = "file")
inline_image_source_aspect :: proc(h: ^Host, image_id: u64) -> f32 {
	for item in h.image_cache {
		if item.id == image_id && item.width > 0 && item.height > 0 {
			return f32(item.width) / f32(item.height)
		}
	}
	for src in h.app.images {
		if len(src.bytes) == 0 || src.id != image_id {
			continue
		}
		if src.format == .RGBA {
			if src.width > 0 && src.height > 0 {
				return f32(src.width) / f32(src.height)
			}
			return 1
		}
		// Fast PNG IHDR header read (width @ 16..20, height @ 20..24) avoids
		// full decode when renderer is nil (headless unit tests).
		if src.format == .PNG && len(src.bytes) >= 24 &&
		   src.bytes[0] == 0x89 && src.bytes[1] == 'P' && src.bytes[2] == 'N' && src.bytes[3] == 'G' {
			w, w_ok := endian.get_u32(src.bytes[16:20], .Big)
			ht, h_ok := endian.get_u32(src.bytes[20:24], .Big)
			if w_ok && h_ok && w > 0 && ht > 0 {
				return f32(w) / f32(ht)
			}
		}
		if h.renderer != nil {
			item := cached_image(h, image_id)
			if item.width > 0 && item.height > 0 {
				return f32(item.width) / f32(item.height)
			}
		}
		// Fallback decode for JPEG when renderer is nil.
		if img, err := image.load_from_bytes(src.bytes, {.alpha_add_if_missing}); err == nil && img != nil {
			defer image.destroy(img)
			if img.width > 0 && img.height > 0 {
				return f32(img.width) / f32(img.height)
			}
		}
		return 1
	}
	return 1
}

@(private = "file")
inline_is_text_path :: proc(h: ^Host, id: dagda.Object_Id) -> bool {
	if !h.frame.has_canvas {
		return false
	}
	for tp in h.app.text_paths {
		if tp.id == id && dagda.path_length(tp.path) > 0 {
			return true
		}
	}
	return false
}

// host_resolve_inline_texts validates App.text_links and App.inline_images
// into Frame.text_links and Frame.inline_images. Runs before
// host_resolve_styled_texts so labels with links or inline images automatically
// receive a Styled_Text_Entry and use the unified Styled_Text_Layout path.
// Costs nothing when both app tables are empty.
@(private = "package")
host_resolve_inline_texts :: proc(h: ^Host) -> bool {
	clear(&h.inline_text.text_links)
	clear(&h.inline_text.inline_images)
	h.frame.text_links = nil
	h.frame.inline_images = nil

	if len(h.app.text_links) == 0 && len(h.app.inline_images) == 0 {
		h.inline_text.has_hovered = false
		h.inline_text.hovered_action_id = 0
		h.inline_text.press = {}
		return true
	}

	// Validate links: element must be a non-overlay, non-text-path Label;
	// action_id must not collide with any element ID in frame.elements or an
	// earlier valid link's action_id; byte ranges on the same element must not
	// overlap. First valid entry wins.
	link_outer: for link in h.app.text_links {
		el, found := dagda.find(h.frame, link.id)
		if !found || el.kind != .Label || el.window_overlay || inline_is_text_path(h, link.id) {
			continue
		}
		if !dagda.text_link_valid(el.text, link) {
			continue
		}
		if _, collides_el := dagda.find(h.frame, link.action_id); collides_el {
			continue
		}
		for seen in h.inline_text.text_links {
			if seen.action_id == link.action_id {
				continue link_outer
			}
			if seen.id == link.id && link.start < seen.end && seen.start < link.end {
				continue link_outer
			}
		}
		sanitized := link
		sanitized.style = dagda.text_style_sanitize(link.style)
		sanitized.hover_style = dagda.text_style_sanitize(link.hover_style)
		if fam, ok := dagda.text_style_font_family(sanitized.style); ok {
			_ = font_family_index(&h.font, fam)
		}
		if fam, ok := dagda.text_style_font_family(sanitized.hover_style); ok {
			_ = font_family_index(&h.font, fam)
		}
		prev := len(h.inline_text.text_links)
		cnt, err := append(&h.inline_text.text_links, dagda.Resolved_Text_Link{spec = sanitized})
		if err != nil || cnt != 1 || len(h.inline_text.text_links) != prev + 1 {
			clear(&h.inline_text.text_links)
			return false
		}
	}

	// Keep links ordered by (element declaration order, start byte offset) so
	// Tab order, inspect, and accessibility match reading order.
	if len(h.inline_text.text_links) > 1 {
		// Sort within each element by start offset while preserving element order.
		// Using frame element index lookup (small table).
		for i := 1; i < len(h.inline_text.text_links); i += 1 {
			key := h.inline_text.text_links[i]
			key_el := inline_element_order(h.frame, key.id)
			j := i - 1
			for j >= 0 {
				cur := h.inline_text.text_links[j]
				cur_el := inline_element_order(h.frame, cur.id)
				if cur_el < key_el || (cur_el == key_el && cur.start <= key.start) {
					break
				}
				h.inline_text.text_links[j + 1] = cur
				j -= 1
			}
			h.inline_text.text_links[j + 1] = key
		}
	}
	h.frame.text_links = h.inline_text.text_links[:]

	// Validate inline images: non-overlapping grapheme-aligned single-paragraph
	// ranges on non-overlay, non-text-path Label elements.
	img_outer: for raw in h.app.inline_images {
		el, found := dagda.find(h.frame, raw.id)
		if !found || el.kind != .Label || el.window_overlay || inline_is_text_path(h, raw.id) {
			continue
		}
		if !dagda.inline_image_valid(el.text, raw) {
			continue
		}
		for seen in h.inline_text.inline_images {
			if seen.id == raw.id && raw.start < seen.end && seen.start < raw.end {
				continue img_outer
			}
		}
		san := dagda.inline_image_sanitize(raw)
		aspect: f32 = 1
		if san.width > 0 && san.height > 0 {
			aspect = san.width / san.height
		} else {
			aspect = inline_image_source_aspect(h, san.image_id)
		}
		prev := len(h.inline_text.inline_images)
		cnt, err := append(&h.inline_text.inline_images, dagda.Resolved_Inline_Image{
			spec   = san,
			aspect = aspect,
		})
		if err != nil || cnt != 1 || len(h.inline_text.inline_images) != prev + 1 {
			clear(&h.inline_text.inline_images)
			return false
		}
	}

	if len(h.inline_text.inline_images) > 1 {
		slice.stable_sort_by(h.inline_text.inline_images[:], proc(a, b: dagda.Resolved_Inline_Image) -> bool {
			if a.id != b.id {
				return a.id < b.id
			}
			return a.start < b.start
		})
	}
	h.frame.inline_images = h.inline_text.inline_images[:]

	// Reconcile hovered/pressed link state against the new frame.
	if h.inline_text.has_hovered {
		if _, ok := dagda.text_link_find_action(h.frame, h.inline_text.hovered_action_id); !ok {
			h.inline_text.has_hovered = false
			h.inline_text.hovered_action_id = 0
		}
	}
	if h.inline_text.press.active {
		if _, ok := dagda.text_link_find_action(h.frame, h.inline_text.press.action_id); !ok {
			h.inline_text.press = {}
		}
	}
	return true
}

@(private = "file")
inline_element_order :: proc(frame: dagda.Frame, id: dagda.Object_Id) -> int {
	for el, i in frame.elements {
		if el.info.id == id {
			return i
		}
	}
	return max(int)
}

// --- Sizing & layout bounds -------------------------------------------------

// inline_image_layout_size resolves an inline image's size in layout pixels
// (logical window coordinates) for a run at font size run_px and canvas_scale.
@(private = "package")
inline_image_layout_size :: proc(img: dagda.Resolved_Inline_Image, run_px, canvas_scale: f32) -> (w, h: f32) {
	aspect := img.aspect > 0 ? img.aspect : 1
	line_h := math.ceil(run_px * 1.35)
	has_w := img.width > 0
	has_h := img.height > 0
	switch {
	case has_w && has_h:
		w = max(img.width * canvas_scale, 1)
		h = max(img.height * canvas_scale, 1)
	case has_h:
		h = max(img.height * canvas_scale, 1)
		w = max(math.round(h * aspect), 1)
	case has_w:
		w = max(img.width * canvas_scale, 1)
		h = max(math.round(w / aspect), 1)
	case:
		h = max(line_h, 1)
		w = max(math.round(h * aspect), 1)
	}
	return
}

// inline_image_next_in returns the earliest resolved inline image on element
// element_id whose start falls in [from, to).
@(private = "package")
inline_image_next_in :: proc(images: []dagda.Resolved_Inline_Image, element_id: dagda.Object_Id, from, to: int) -> (img: dagda.Resolved_Inline_Image, ok: bool) {
	best_start := max(int)
	for item in images {
		if item.id == element_id && item.start >= from && item.start < to && item.start < best_start {
			best_start = item.start
			img = item
			ok = true
		}
	}
	return
}

// inline_offset_inside_entity reports whether byte offset lies strictly inside
// an atomic .Entity link on element_id (used by styled_line_caret_stops so
// visual arrow movement steps across entities as one unit).
@(private = "package")
inline_offset_inside_entity :: proc(links: []dagda.Resolved_Text_Link, element_id: dagda.Object_Id, offset: int) -> bool {
	for link in links {
		if link.id == element_id && link.kind == .Entity && offset > link.start && offset < link.end {
			return true
		}
	}
	return false
}

// inline_apply_link_styles merges any matching Text_Link.style (and
// hover_style when hovered) onto a resolved byte style, tightening next_change
// at link boundaries.
@(private = "package")
inline_apply_link_styles :: proc(
	links: []dagda.Resolved_Text_Link,
	element_id: dagda.Object_Id,
	offset: int,
	canvas_scale: f32,
	font: ^Font,
	has_hovered_link: bool,
	hovered_action_id: dagda.Object_Id,
	bold: ^bool,
	italic: ^bool,
	underline: ^bool,
	strikethrough: ^bool,
	px: ^f32,
	col: ^sdl.Color,
	has_color: ^bool,
	family: ^u8,
	next_change: ^int,
) {
	apply_one :: proc(
		s: dagda.Text_Style,
		canvas_scale: f32,
		font: ^Font,
		bold, italic, underline, strikethrough: ^bool,
		px: ^f32,
		col: ^sdl.Color,
		has_color: ^bool,
		family: ^u8,
	) {
		if b, ok := s.bold.?; ok { bold^ = b }
		if it, ok := s.italic.?; ok { italic^ = it }
		if ul, ok := s.underline.?; ok { underline^ = ul }
		if st, ok := s.strikethrough.?; ok { strikethrough^ = st }
		if sz, ok := dagda.text_style_font_size(s); ok {
			px^ = max(sz * canvas_scale, 1)
		}
		if c, ok := s.color.?; ok {
			col^ = {c.r, c.g, c.b, c.a}
			has_color^ = true
		}
		if name, ok := dagda.text_style_font_family(s); ok && font != nil {
			family^ = font_family_index(font, name)
		}
	}

	for link in links {
		if link.id != element_id {
			continue
		}
		is_hov := has_hovered_link && link.action_id == hovered_action_id
		has_base := dagda.text_style_is_set(link.style) && !dagda.text_style_only_background(link.style)
		has_hov := is_hov && dagda.text_style_is_set(link.hover_style) && !dagda.text_style_only_background(link.hover_style)
		if !has_base && !has_hov {
			continue
		}
		if link.start > offset {
			next_change^ = min(next_change^, link.start)
		}
		if link.start <= offset && offset < link.end {
			next_change^ = min(next_change^, link.end)
			if has_base {
				apply_one(link.style, canvas_scale, font, bold, italic, underline, strikethrough, px, col, has_color, family)
			}
			if has_hov {
				apply_one(link.hover_style, canvas_scale, font, bold, italic, underline, strikethrough, px, col, has_color, family)
			}
		}
	}
}

// inline_range_visual_rects appends the logical window rectangles covering
// committed bytes [byte_start, byte_end) in layout (scrolled by sx, sy).
@(private = "package")
inline_range_visual_rects :: proc(
	layout: ^Styled_Text_Layout,
	font: ^Font,
	sx, sy: f32,
	byte_start, byte_end: int,
	out: ^[dynamic]dagda.Rect,
) {
	if byte_start >= byte_end || len(layout.lines) == 0 {
		return
	}
	draw_origin_x := layout.text_x - sx
	draw_origin_y := layout.first_line_y - sy
	spans := make([dynamic]Shaped_Span, 0, 4, context.temp_allocator)
	defer delete(spans)

	for line in layout.lines {
		if byte_end <= line.byte_start || byte_start >= line.byte_end {
			continue
		}
		line_y := draw_origin_y + line.y
		line_x := draw_origin_x + line.origin_x
		for run in layout.runs[line.run_start:line.run_end] {
			if run.is_preedit || byte_end <= run.byte_start || byte_start >= run.byte_end {
				continue
			}
			a := max(byte_start, run.byte_start)
			b := min(byte_end, run.byte_end)
			if run.is_image {
				img_y := line_y + (line.height - run.image_h) * 0.5
				append(out, dagda.Rect{x = line_x + run.x, y = img_y, width = run.image_w, height = run.image_h})
				continue
			}
			clear(&spans)
			if sl := styled_run_line(font, line, run); sl != nil {
				shaped_selection_spans(sl, a - run.byte_start, b - run.byte_start, &spans)
			} else {
				x0 := font_measure_width_face(font, layout.committed[run.byte_start:a], run.px, run.style)
				x1 := x0 + font_measure_width_face(font, layout.committed[a:b], run.px, run.style)
				append(&spans, Shaped_Span{x0, x1})
			}
			for sp in spans {
				if sp.x1 > sp.x0 {
					append(out, dagda.Rect{
						x      = line_x + run.x + sp.x0,
						y      = line_y,
						width  = sp.x1 - sp.x0,
						height = line.height,
					})
				}
			}
		}
	}
}

@(private = "file")
rect_union_f32 :: proc(a, b: dagda.Rect) -> dagda.Rect {
	x0 := min(a.x, b.x)
	y0 := min(a.y, b.y)
	x1 := max(a.x + a.width, b.x + b.width)
	y1 := max(a.y + a.height, b.y + b.height)
	return {x = x0, y = y0, width = max(x1 - x0, 0), height = max(y1 - y0, 0)}
}

// host_layout_inline_text_bounds computes logical window bounds for every
// resolved link and inline image in h.frame using the shared Styled_Text_Layout.
// Costs nothing when neither table is populated.
@(private = "package")
host_layout_inline_text_bounds :: proc(h: ^Host) {
	if (len(h.inline_text.text_links) == 0 && len(h.inline_text.inline_images) == 0) || !h.font.loaded {
		return
	}
	// Collect distinct Label element IDs that have links or inline images.
	el_ids := make([dynamic]dagda.Object_Id, 0, 8, context.temp_allocator)
	defer delete(el_ids)
	add_id :: proc(ids: ^[dynamic]dagda.Object_Id, id: dagda.Object_Id) {
		for seen in ids {
			if seen == id { return }
		}
		append(ids, id)
	}
	for link in h.inline_text.text_links { add_id(&el_ids, link.id) }
	for img in h.inline_text.inline_images { add_id(&el_ids, img.id) }

	rects := make([dynamic]dagda.Rect, 0, 4, context.temp_allocator)
	defer delete(rects)

	for id in el_ids {
		el, found := dagda.find(h.frame, id)
		if !found || el.kind != .Label {
			continue
		}
		is_editable := text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, id)
		multiline := text_edit_is_multiline(h.app.text_edit, h.app.editable_text_targets, h.app.multiline_text_targets, id)
		layout: Styled_Text_Layout
		sx, sy: f32
		if is_editable {
			rich, has_rich := dagda.styled_text_of(h.frame, id)
			if !has_rich { rich = {id = id} }
			valign: dagda.Label_V_Align = (has_rich || multiline) ? .Top : .Middle
			layout = styled_text_layout_build(
				&h.font, h.frame, el.bounds, el.text, rich, LABEL_TEXT_COLOR,
				default_align = .Left, default_valign = valign,
				has_hovered_link = h.inline_text.has_hovered,
				hovered_action_id = h.inline_text.hovered_action_id,
			)
			sx, sy = styled_layout_clamped_scroll(&layout, &h.text_edit, id)
		} else {
			style := dagda.label_style_of(h.frame, id)
			layout = label_build_styled_layout(
				&h.font, h.frame, el, style, LABEL_TEXT_COLOR,
				has_hovered_link = h.inline_text.has_hovered,
				hovered_action_id = h.inline_text.hovered_action_id,
			)
		}
		defer styled_text_layout_destroy(&layout)

		for &link in h.inline_text.text_links {
			if link.id != id { continue }
			clear(&rects)
			inline_range_visual_rects(&layout, &h.font, sx, sy, link.start, link.end, &rects)
			if len(rects) > 0 {
				u := rects[0]
				for r in rects[1:] {
					u = rect_union_f32(u, r)
				}
				link.bounds = u
				link.has_bounds = true
			} else {
				link.bounds = {}
				link.has_bounds = false
			}
		}

		for &img in h.inline_text.inline_images {
			if img.id != id { continue }
			clear(&rects)
			inline_range_visual_rects(&layout, &h.font, sx, sy, img.start, img.end, &rects)
			if len(rects) > 0 {
				img.bounds = rects[0]
				img.resolved_width = rects[0].width
				img.resolved_height = rects[0].height
				img.has_bounds = true
			} else {
				img.bounds = {}
				img.has_bounds = false
			}
		}
	}
	h.frame.text_links = h.inline_text.text_links[:]
	h.frame.inline_images = h.inline_text.inline_images[:]
}

// --- Drawing helpers (strikethrough, inline images, link backgrounds, focus) -

@(private = "file")
snap_physical_rect :: proc(rect: sdl.FRect, min_h: f32 = 0) -> sdl.FRect {
	x0 := math.round(rect.x)
	y0 := math.round(rect.y)
	x1 := math.round(rect.x + rect.w)
	y1 := math.round(rect.y + rect.h)
	h := max(y1 - y0, min_h)
	return {x = x0, y = y0, w = max(x1 - x0, 0), h = h}
}

// styled_draw_strikethrough draws a crisp horizontal strikethrough bar through
// the middle of a run's glyphs, snapped to physical pixels for exact Software
// vs GPU parity at 1x and 2x.
@(private = "package")
styled_draw_strikethrough :: proc(
	r: ^sdl.Renderer,
	run_x, baseline, run_width, run_px, run_ascender: f32,
	col: sdl.Color,
	scale_x, scale_y: f32,
) {
	if run_width <= 0 {
		return
	}
	asc := run_ascender > 0 ? run_ascender : run_px * 0.8
	st_y := math.floor(baseline) - math.round(asc * 0.38)
	st_h := max(math.round(run_px * 0.06), 1)
	raw := scale_frect(sdl.FRect{x = run_x, y = st_y, w = run_width, h = st_h}, scale_x, scale_y)
	snapped := snap_physical_rect(raw, max(math.round(st_h * scale_y), 1))
	sdl.SetRenderDrawColor(r, col.r, col.g, col.b, col.a)
	sdl.RenderFillRect(r, &snapped)
}

// inline_image_draw_run renders one inline image run vertically centered in
// its line box, snapped to physical pixels for exact Software vs GPU parity.
@(private = "package")
inline_image_draw_run :: proc(
	h: ^Host,
	run: Styled_Run,
	run_x, line_y, line_height: f32,
	scale_x, scale_y: f32,
) {
	if !run.is_image || run.image_w <= 0 || run.image_h <= 0 {
		return
	}
	item := cached_image(h, run.image_id)
	if item.texture == nil {
		return
	}
	img_y := line_y + (line_height - run.image_h) * 0.5
	raw := scale_frect(sdl.FRect{x = run_x, y = img_y, w = run.image_w, h = run.image_h}, scale_x, scale_y)
	dest := snap_physical_rect(raw, 1)
	if dest.w > 0 && dest.h > 0 {
		sdl.RenderTexture(h.renderer, item.texture, nil, &dest)
	}
}

// inline_links_draw_backgrounds paints any Text_Link.style.background or
// hovered Text_Link.hover_style.background on line, behind the glyphs and
// under any active selection.
@(private = "package")
inline_links_draw_backgrounds :: proc(
	layout: ^Styled_Text_Layout,
	h: ^Host,
	line: Styled_Line,
	draw_origin_x, draw_origin_y: f32,
	scale_x, scale_y: f32,
) {
	if len(layout.links) == 0 {
		return
	}
	spans := make([dynamic]Shaped_Span, 0, 4, context.temp_allocator)
	defer delete(spans)
	for link in layout.links {
		if link.id != layout.element_id || link.end <= line.byte_start || link.start >= line.byte_end {
			continue
		}
		bg: dagda.Color
		has_bg := false
		if c, ok := link.style.background.?; ok && c.a > 0 {
			bg = c
			has_bg = true
		}
		if layout.has_hovered_link && link.action_id == layout.hovered_action_id {
			if c, ok := link.hover_style.background.?; ok {
				if c.a > 0 {
					bg = c
					has_bg = true
				} else {
					has_bg = false
				}
			}
		}
		if !has_bg {
			continue
		}
		for run in layout.runs[line.run_start:line.run_end] {
			if run.is_preedit || link.end <= run.byte_start || link.start >= run.byte_end {
				continue
			}
			a := max(link.start, run.byte_start)
			b := min(link.end, run.byte_end)
			clear(&spans)
			if run.is_image {
				append(&spans, Shaped_Span{0, run.width})
			} else if sl := styled_run_line(&h.font, line, run); sl != nil {
				shaped_selection_spans(sl, a - run.byte_start, b - run.byte_start, &spans)
			} else {
				x0 := font_measure_width_face(&h.font, layout.committed[run.byte_start:a], run.px, run.style)
				x1 := x0 + font_measure_width_face(&h.font, layout.committed[a:b], run.px, run.style)
				append(&spans, Shaped_Span{x0, x1})
			}
			for sp in spans {
				if sp.x1 > sp.x0 {
					raw := scale_frect(sdl.FRect{
						x = draw_origin_x + line.origin_x + run.x + sp.x0,
						y = draw_origin_y + line.y - 2,
						w = sp.x1 - sp.x0,
						h = line.max_px + 4,
					}, scale_x, scale_y)
					rect := snap_physical_rect(raw)
					fill_rect_with_alpha(h.renderer, &rect, {bg.r, bg.g, bg.b, bg.a})
				}
			}
		}
	}
}

// inline_links_draw_focus_ring paints a keyboard focus outline around a
// focused inline link span on line using Palette.focus_ring.
@(private = "package")
inline_links_draw_focus_ring :: proc(
	layout: ^Styled_Text_Layout,
	h: ^Host,
	line: Styled_Line,
	draw_origin_x, draw_origin_y: f32,
	scale_x, scale_y: f32,
) {
	if len(layout.links) == 0 || h.text_edit.focused || !h.focus.has_focus {
		return
	}
	target := h.focus.focused_id
	for link in layout.links {
		if link.id != layout.element_id || link.action_id != target {
			continue
		}
		if link.end <= line.byte_start || link.start >= line.byte_end {
			return
		}
		pal := host_palette(h)
		ring := to_sdl_color(pal.focus_ring.? or_else dagda.Color{255, 206, 84, 255})
		spans := make([dynamic]Shaped_Span, 0, 4, context.temp_allocator)
		defer delete(spans)
		min_x := max(f32)
		max_x := min(f32)
		for run in layout.runs[line.run_start:line.run_end] {
			if run.is_preedit || link.end <= run.byte_start || link.start >= run.byte_end {
				continue
			}
			a := max(link.start, run.byte_start)
			b := min(link.end, run.byte_end)
			clear(&spans)
			if run.is_image {
				append(&spans, Shaped_Span{0, run.width})
			} else if sl := styled_run_line(&h.font, line, run); sl != nil {
				shaped_selection_spans(sl, a - run.byte_start, b - run.byte_start, &spans)
			} else {
				x0 := font_measure_width_face(&h.font, layout.committed[run.byte_start:a], run.px, run.style)
				x1 := x0 + font_measure_width_face(&h.font, layout.committed[a:b], run.px, run.style)
				append(&spans, Shaped_Span{x0, x1})
			}
			for sp in spans {
				if sp.x1 > sp.x0 {
					min_x = min(min_x, draw_origin_x + line.origin_x + run.x + sp.x0)
					max_x = max(max_x, draw_origin_x + line.origin_x + run.x + sp.x1)
				}
			}
		}
		if max_x > min_x {
			raw := scale_frect(sdl.FRect{
				x = min_x - 2,
				y = draw_origin_y + line.y - 2,
				w = (max_x - min_x) + 4,
				h = line.max_px + 5,
			}, scale_x, scale_y)
			rect := snap_physical_rect(raw)
			sdl.SetRenderDrawColor(h.renderer, ring.r, ring.g, ring.b, ring.a)
			sdl.RenderRect(h.renderer, &rect)
		}
		return
	}
}

// --- Hit-testing (reuses shared text_hit.odin!) -----------------------------

// inline_link_hit_test maps window point p to a resolved link in
// h.frame.text_links using the shared text_hit_test_element helper (#341).
// Returns (-1, false) when no link is directly under p.
@(private = "package")
inline_link_hit_test :: proc(h: ^Host, p: dagda.Point) -> (link_index: int, ok: bool) {
	if h == nil || len(h.frame.text_links) == 0 || !h.font.loaded {
		return -1, false
	}
	if palette_is_open(h) || hover_over_menu(h, p) {
		return -1, false
	}
	hit_id, hit_el := dagda.hit_test(h.frame, p)
	if !hit_el || !dagda.text_has_links(h.frame, hit_id) {
		return -1, false
	}
	if !host_in_modal(h, hit_id) {
		return -1, false
	}
	el, found := dagda.find(h.frame, hit_id)
	if !found || el.kind != .Label || el.window_overlay {
		return -1, false
	}
	is_editable := text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, hit_id)
	multiline := text_edit_is_multiline(h.app.text_edit, h.app.editable_text_targets, h.app.multiline_text_targets, hit_id)
	sx, sy: f32
	if is_editable {
		focused := h.text_edit.focused && h.text_edit.active_id == hit_id
		sx, sy = text_edit_clamped_scroll_2d(&h.text_edit, &h.font, h.frame, hit_id, el.bounds, el.text, focused, multiline)
	}
	th, th_ok := text_hit_test_element(&h.font, h.frame, el, p.x, p.y, sx, sy, is_editable, multiline)
	if !th_ok || !th.inside_run {
		return -1, false
	}
	_, idx, found_link := dagda.text_link_at_offset(h.frame, hit_id, th.char_offset)
	if !found_link {
		return -1, false
	}
	return idx, true
}

// inline_link_update_hover updates hovered link tracking from a pointer motion
// or leave event. Returns true when hovered link state changed (caller should
// mark needs_redraw so hover_style repaints).
@(private = "package")
inline_link_update_hover :: proc(h: ^Host, p: dagda.Point, left: bool) -> bool {
	if len(h.frame.text_links) == 0 {
		if h.inline_text.has_hovered {
			h.inline_text.has_hovered = false
			h.inline_text.hovered_action_id = 0
			return true
		}
		return false
	}
	new_has := false
	new_id: dagda.Object_Id
	if !left && !h.pointer.active && !h.text_edit.dragging && !h.label_sel.dragging {
		if idx, ok := inline_link_hit_test(h, p); ok {
			new_has = true
			new_id = h.frame.text_links[idx].action_id
		}
	}
	if new_has != h.inline_text.has_hovered || (new_has && new_id != h.inline_text.hovered_action_id) {
		h.inline_text.has_hovered = new_has
		h.inline_text.hovered_action_id = new_id
		return true
	}
	return false
}

// --- Click vs drag and activation (one handler path) ------------------------

// inline_link_arm_press arms a pending link activation on left mouse press
// when p lands on a link span. In selectable labels and editable fields, a
// subsequent drag cancels activation so text selection works naturally.
@(private = "package")
inline_link_arm_press :: proc(h: ^Host, p: dagda.Point, clicks: u8, shift: bool) -> bool {
	h.inline_text.press = {}
	if len(h.frame.text_links) == 0 || shift || clicks > 1 {
		return false
	}
	idx, ok := inline_link_hit_test(h, p)
	if !ok {
		return false
	}
	link := h.frame.text_links[idx]
	h.inline_text.press = {
		active     = true,
		element_id = link.id,
		action_id  = link.action_id,
		start      = link.start,
		press_x    = p.x,
		press_y    = p.y,
		dragged    = false,
	}
	return true
}

// inline_link_note_motion marks an armed link press as dragged once the
// pointer moves past INLINE_LINK_DRAG_THRESHOLD.
@(private = "package")
inline_link_note_motion :: proc(h: ^Host, p: dagda.Point) {
	if !h.inline_text.press.active || h.inline_text.press.dragged {
		return
	}
	dx := abs(p.x - h.inline_text.press.press_x)
	dy := abs(p.y - h.inline_text.press.press_y)
	if dx >= INLINE_LINK_DRAG_THRESHOLD || dy >= INLINE_LINK_DRAG_THRESHOLD {
		h.inline_text.press.dragged = true
	}
}

@(private = "package")
inline_link_cancel_press :: proc(h: ^Host) {
	h.inline_text.press = {}
}

// inline_link_activate dispatches link activation through the exact same
// dagda.invoke + action_dispatch_trampoline path as button clicks and driver
// invoke.
@(private = "package")
inline_link_activate :: proc(h: ^Host, action_id: dagda.Object_Id, origin: Action_Origin) -> bool {
	action := Action_Dispatch{
		handler   = h.app.handle,
		user_data = h.app.user_data,
		origin    = origin,
		host      = h,
	}
	handler: dagda.Action_Handler = h.app.handle != nil || h.app.on_action != nil ? action_dispatch_trampoline : nil
	return dagda.invoke(h.frame, action_id, .Activate, handler, &action) == .Applied
}

// inline_link_release completes a pending link press on left mouse release.
// Returns (activated, needs_redraw). If the press turned into a drag or left
// an active text selection, activation is skipped and the selection is kept.
@(private = "package")
inline_link_release :: proc(h: ^Host, p: dagda.Point) -> (activated: bool, needs_redraw: bool) {
	if !h.inline_text.press.active {
		return false, false
	}
	press := h.inline_text.press
	h.inline_text.press = {}

	inline_link_note_motion_check := abs(p.x - press.press_x) >= INLINE_LINK_DRAG_THRESHOLD || abs(p.y - press.press_y) >= INLINE_LINK_DRAG_THRESHOLD
	if press.dragged || inline_link_note_motion_check {
		return false, false
	}
	if label_sel_has_selection(h) {
		return false, false
	}
	if h.text_edit.focused && h.text_edit.active_id == press.element_id && dagda.has_selection(&h.text_edit.session) {
		return false, false
	}
	idx, ok := inline_link_hit_test(h, p)
	if !ok {
		return false, false
	}
	link := h.frame.text_links[idx]
	if link.id != press.element_id || link.action_id != press.action_id || link.start != press.start {
		return false, false
	}
	// If clicking a link in a selectable label had left a collapsed cursor,
	// clear it now so the click cleanly activates the link without stale state.
	if h.label_sel.active && !label_sel_has_selection(h) {
		_ = label_sel_clear(&h.label_sel)
		needs_redraw = true
	}
	if inline_link_activate(h, link.action_id, .Local) {
		return true, true
	}
	return false, needs_redraw
}
