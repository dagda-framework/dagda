package sdlhost

// Inline links, entities (@mentions, #channels), strikethrough helpers, and
// inline image runs in styled text (#342).
//
// Keeps edits to host.odin, styled_text.odin, text_hit.odin, focus_scope.odin,
// hover.odin, and text_edit.odin minimal. Adds zero per-frame work for apps
// that declare neither App.text_links nor App.inline_images.

import "core:encoding/endian"
import "core:math"
import "core:slice"
import "dagda:dagda"
import "dagda:dagda/icons"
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

@(private = "file")
Inline_Cached_El :: struct {
	sig:        u64,
	text_len:   int,
	el_bounds:  dagda.Rect,
	link_count: int,
	img_count:  int,
	rect_start: int,
	span_start: int,
	img_start:  int,
}

@(private = "file")
Inline_Hit_Cache :: struct {
	valid:        bool,
	frame_serial: u64,
	point:        dagda.Point,
	menu_open:    bool,
	palette_open: bool,
	scroll_x:     f32,
	scroll_y:     f32,
	link_index:   int,
	ok:           bool,
}

@(private = "package")
Inline_Text_State :: struct {
	text_links:        [dynamic]dagda.Resolved_Text_Link,    // backs frame.text_links
	inline_images:     [dynamic]dagda.Resolved_Inline_Image, // backs frame.inline_images
	link_spans:        map[dagda.Object_Id][2]int,           // element id -> [start, end) in text_links
	image_spans:       map[dagda.Object_Id][2]int,           // element id -> [start, end) in inline_images
	el_decl_ids:       [dynamic]dagda.Object_Id,             // distinct element IDs in declaration order
	el_frame_indices:  [dynamic]int,                         // frame.elements index for each el_decl_ids[i]
	styled_index:      map[dagda.Object_Id]int,              // O(1) styled_texts lookup when > 8 entries
	// Double-buffered bounds cache; prev_link_rects also backs frame.text_links[i].rects.
	prev_bounds_map:   map[dagda.Object_Id]Inline_Cached_El,
	prev_link_rects:   [dynamic]dagda.Rect,
	prev_link_spans:   [dynamic][2]int,
	prev_img_bounds:   [dynamic]dagda.Rect,
	next_bounds_map:   map[dagda.Object_Id]Inline_Cached_El,
	next_link_rects:   [dynamic]dagda.Rect,
	next_link_spans:   [dynamic][2]int,
	next_img_bounds:   [dynamic]dagda.Rect,
	has_hovered:       bool,
	hovered_action_id: dagda.Object_Id,
	press:             Inline_Link_Press,
	hit_cache:         Inline_Hit_Cache,
}

@(private = "package")
inline_text_destroy :: proc(s: ^Inline_Text_State) {
	delete(s.text_links)
	delete(s.inline_images)
	delete(s.link_spans)
	delete(s.image_spans)
	delete(s.el_decl_ids)
	delete(s.el_frame_indices)
	delete(s.styled_index)
	delete(s.prev_bounds_map)
	delete(s.prev_link_rects)
	delete(s.prev_link_spans)
	delete(s.prev_img_bounds)
	delete(s.next_bounds_map)
	delete(s.next_link_rects)
	delete(s.next_link_spans)
	delete(s.next_img_bounds)
	s^ = {}
}

// host_element_text_links returns the resolved links belonging to element id
// in O(1) when link_spans is populated (falling back to nil when empty).
@(private = "package")
host_element_text_links :: proc(h: ^Host, id: dagda.Object_Id) -> []dagda.Resolved_Text_Link {
	if len(h.frame.text_links) == 0 {
		return nil
	}
	if sp, ok := h.inline_text.link_spans[id]; ok {
		return h.frame.text_links[sp[0]:sp[1]]
	}
	return nil
}

// host_element_inline_images returns the resolved inline images belonging to
// element id in O(1) when image_spans is populated.
@(private = "package")
host_element_inline_images :: proc(h: ^Host, id: dagda.Object_Id) -> []dagda.Resolved_Inline_Image {
	if len(h.frame.inline_images) == 0 {
		return nil
	}
	if sp, ok := h.inline_text.image_spans[id]; ok {
		return h.frame.inline_images[sp[0]:sp[1]]
	}
	return nil
}

// host_styled_text_of looks up id in h.frame.styled_texts in O(1) for large
// styled-text tables (> 8 entries) and linearly for small ones.
@(private = "package")
host_styled_text_of :: proc(h: ^Host, id: dagda.Object_Id) -> (dagda.Styled_Text_Entry, bool) {
	if len(h.inline_text.styled_index) > 0 {
		if idx, ok := h.inline_text.styled_index[id]; ok && idx < len(h.frame.styled_texts) {
			return h.frame.styled_texts[idx], true
		}
		return {}, false
	}
	return dagda.styled_text_of(h.frame, id)
}

// --- Resolution & natural aspect ratio --------------------------------------

// inline_image_source_aspect returns the natural width/height aspect ratio of
// image_id from the host's image cache or App.images, or 1.0 when unavailable
// or while an async decode without declared dimensions is pending (#343).
@(private = "file")
inline_image_source_aspect :: proc(h: ^Host, image_id: u64) -> f32 {
	for item in h.image_cache {
		if item.id == image_id {
			if !item.pending && !item.failed && item.width > 0 && item.height > 0 {
				return f32(item.width) / f32(item.height)
			}
			// Pending placeholder (1x1) or failed decode: fall through to declared
			// dimensions or neutral 1.0 instead of locking in the 1x1 placeholder.
			break
		}
	}
	for src in h.app.images {
		if len(src.bytes) == 0 || src.id != image_id {
			continue
		}
		if src.width > 0 && src.height > 0 {
			// Declared size (always present for .RGBA; optional hint for async).
			return f32(src.width) / f32(src.height)
		}
		if src.async {
			// Wait for the worker decode; image_async_drain triggers a rebuild
			// once decoded so the cache entry above supplies the real size.
			return 1
		}
		// Synchronous source: go through #343's decode and cache once.
		if h.renderer != nil || src.sampling == .Smooth {
			item := cached_image(h, image_id)
			if !item.pending && !item.failed && item.width > 0 && item.height > 0 {
				return f32(item.width) / f32(item.height)
			}
		}
		// Fast PNG IHDR header read (8 bytes, no decode) for headless unit tests
		// where no renderer is attached.
		if src.format == .PNG && len(src.bytes) >= 24 &&
		   src.bytes[0] == 0x89 && src.bytes[1] == 'P' && src.bytes[2] == 'N' && src.bytes[3] == 'G' {
			w, w_ok := endian.get_u32(src.bytes[16:20], .Big)
			ht, h_ok := endian.get_u32(src.bytes[20:24], .Big)
			if w_ok && h_ok && w > 0 && ht > 0 {
				return f32(w) / f32(ht)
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
// into Frame.text_links and Frame.inline_images in O(m + n log n) time.
// Runs before host_resolve_styled_texts so labels with links or inline images
// automatically receive a Styled_Text_Entry and use the unified
// Styled_Text_Layout path. Costs nothing when both app tables are empty.
// Runs after host_resolve_masked_fields: entries on masked fields are dropped.
@(private = "package")
host_resolve_inline_texts :: proc(h: ^Host) -> bool {
	clear(&h.inline_text.text_links)
	clear(&h.inline_text.inline_images)
	clear(&h.inline_text.link_spans)
	clear(&h.inline_text.image_spans)
	clear(&h.inline_text.el_decl_ids)
	clear(&h.inline_text.el_frame_indices)
	h.inline_text.hit_cache = {}
	h.frame.text_links = nil
	h.frame.inline_images = nil

	if len(h.app.text_links) == 0 && len(h.app.inline_images) == 0 {
		clear(&h.inline_text.prev_bounds_map)
		clear(&h.inline_text.prev_link_rects)
		clear(&h.inline_text.prev_link_spans)
		clear(&h.inline_text.prev_img_bounds)
		h.inline_text.has_hovered = false
		h.inline_text.hovered_action_id = 0
		h.inline_text.press = {}
		return true
	}

	// Build O(1) element ID -> frame.elements index map once.
	el_index := make(map[dagda.Object_Id]int, len(h.frame.elements), context.temp_allocator)
	defer delete(el_index)
	for el, i in h.frame.elements {
		el_index[el.info.id] = i
	}

	// Per-element linked list of accepted byte ranges (links + inline images),
	// so overlap checks are O(ranges on that element) instead of O(total links).
	Range_Node :: struct {
		start, end: int,
		next:       int,
	}
	range_heads := make(map[dagda.Object_Id]int, len(h.app.text_links) + len(h.app.inline_images), context.temp_allocator)
	range_nodes := make([dynamic]Range_Node, 0, len(h.app.text_links) + len(h.app.inline_images), context.temp_allocator)
	defer delete(range_heads)
	defer delete(range_nodes)

	range_overlaps :: proc(heads: map[dagda.Object_Id]int, nodes: []Range_Node, id: dagda.Object_Id, start, end: int) -> bool {
		idx, has := heads[id]
		for has && idx >= 0 {
			n := nodes[idx]
			if start < n.end && n.start < end {
				return true
			}
			idx = n.next
		}
		return false
	}
	range_insert :: proc(heads: ^map[dagda.Object_Id]int, nodes: ^[dynamic]Range_Node, id: dagda.Object_Id, start, end: int) {
		prev, has := heads^[id]
		next_idx := has ? prev : -1
		append(nodes, Range_Node{start = start, end = end, next = next_idx})
		heads^[id] = len(nodes) - 1
	}

	// Optional O(1) text-path lookup when canvas has curved text.
	text_path_ids := make(map[dagda.Object_Id]struct{}, h.frame.has_canvas ? len(h.app.text_paths) : 0, context.temp_allocator)
	defer delete(text_path_ids)
	if h.frame.has_canvas {
		for tp in h.app.text_paths {
			if dagda.path_length(tp.path) > 0 {
				text_path_ids[tp.id] = {}
			}
		}
	}

	seen_actions := make(map[dagda.Object_Id]struct{}, len(h.app.text_links), context.temp_allocator)
	defer delete(seen_actions)

	Ordered_Link :: struct {
		order: int,
		link:  dagda.Resolved_Text_Link,
	}
	ordered_links := make([dynamic]Ordered_Link, 0, len(h.app.text_links), context.temp_allocator)
	defer delete(ordered_links)

	// Validate links: element must be a non-overlay, non-text-path Label;
	// action_id must not collide with any element ID in frame.elements or an
	// earlier valid link's action_id; byte ranges on the same element must not
	// overlap. First valid entry wins.
	for link in h.app.text_links {
		idx, found := el_index[link.id]
		if !found {
			continue
		}
		el := h.frame.elements[idx]
		// A masked field (#347) never carries links: their text, role and
		// hover would expose the secret, and atomic ranges address plain text.
		if el.kind != .Label || el.window_overlay || (link.id in text_path_ids) || dagda.is_masked_field(h.frame, link.id) {
			continue
		}
		if !dagda.text_link_valid(el.text, link) {
			continue
		}
		if (link.action_id in el_index) || (link.action_id in seen_actions) {
			continue
		}
		if range_overlaps(range_heads, range_nodes[:], link.id, link.start, link.end) {
			continue
		}
		sanitized := link
		sanitized.style = dagda.text_style_sanitize(link.style)
		sanitized.hover_style = dagda.text_link_hover_style_sanitize(link.hover_style)
		if fam, ok := dagda.text_style_font_family(sanitized.style); ok {
			_ = font_family_index(&h.font, fam)
		}
		seen_actions[link.action_id] = {}
		range_insert(&range_heads, &range_nodes, link.id, link.start, link.end)
		append(&ordered_links, Ordered_Link{order = idx, link = {spec = sanitized}})
	}

	// Sort once by (element declaration order, start byte offset) so Tab order,
	// inspect, and accessibility match reading order, and all links for a given
	// element are contiguous.
	if len(ordered_links) > 1 {
		slice.sort_by(ordered_links[:], proc(a, b: Ordered_Link) -> bool {
			if a.order != b.order {
				return a.order < b.order
			}
			return a.link.start < b.link.start
		})
	}
	if len(ordered_links) > 0 {
		if err := reserve(&h.inline_text.text_links, len(ordered_links)); err != nil || cap(h.inline_text.text_links) < len(ordered_links) {
			clear(&h.inline_text.text_links)
			return false
		}
		for item in ordered_links {
			prev := len(h.inline_text.text_links)
			cnt, err := append(&h.inline_text.text_links, item.link)
			if err != nil || cnt != 1 || len(h.inline_text.text_links) != prev + 1 {
				clear(&h.inline_text.text_links)
				return false
			}
		}
		// Record contiguous [start, end) spans per element in O(n).
		span_start := 0
		for i := 1; i <= len(h.inline_text.text_links); i += 1 {
			if i == len(h.inline_text.text_links) || h.inline_text.text_links[i].id != h.inline_text.text_links[span_start].id {
				h.inline_text.link_spans[h.inline_text.text_links[span_start].id] = {span_start, i}
				span_start = i
			}
		}
	}
	h.frame.text_links = h.inline_text.text_links[:]

	// Validate inline images: non-overlapping grapheme-aligned single-paragraph
	// ranges on non-overlay, non-text-path Label elements. Ranges overlapping
	// a valid link or an earlier valid inline image on the same element are
	// rejected so links and inline images occupy mutually disjoint byte ranges.
	Ordered_Image :: struct {
		order: int,
		img:   dagda.Resolved_Inline_Image,
	}
	ordered_imgs := make([dynamic]Ordered_Image, 0, len(h.app.inline_images), context.temp_allocator)
	defer delete(ordered_imgs)

	for raw in h.app.inline_images {
		idx, found := el_index[raw.id]
		if !found {
			continue
		}
		el := h.frame.elements[idx]
		if el.kind != .Label || el.window_overlay || (raw.id in text_path_ids) || dagda.is_masked_field(h.frame, raw.id) {
			continue
		}
		if !dagda.inline_image_valid(el.text, raw) {
			continue
		}
		if range_overlaps(range_heads, range_nodes[:], raw.id, raw.start, raw.end) {
			continue
		}
		san := dagda.inline_image_sanitize(raw)
		aspect: f32 = 1
		if san.width > 0 && san.height > 0 {
			aspect = san.width / san.height
		} else {
			aspect = inline_image_source_aspect(h, san.image_id)
		}
		range_insert(&range_heads, &range_nodes, raw.id, raw.start, raw.end)
		append(&ordered_imgs, Ordered_Image{
			order = idx,
			img   = {spec = san, aspect = aspect, missing = inline_image_known_missing(h, san.image_id)},
		})
	}

	// Sort once by (element declaration order, start byte offset) so images
	// match declaration order rather than numeric element ID order.
	if len(ordered_imgs) > 1 {
		slice.sort_by(ordered_imgs[:], proc(a, b: Ordered_Image) -> bool {
			if a.order != b.order {
				return a.order < b.order
			}
			return a.img.start < b.img.start
		})
	}
	if len(ordered_imgs) > 0 {
		if err := reserve(&h.inline_text.inline_images, len(ordered_imgs)); err != nil || cap(h.inline_text.inline_images) < len(ordered_imgs) {
			clear(&h.inline_text.inline_images)
			return false
		}
		for item in ordered_imgs {
			prev := len(h.inline_text.inline_images)
			cnt, err := append(&h.inline_text.inline_images, item.img)
			if err != nil || cnt != 1 || len(h.inline_text.inline_images) != prev + 1 {
				clear(&h.inline_text.inline_images)
				return false
			}
		}
		span_start := 0
		for i := 1; i <= len(h.inline_text.inline_images); i += 1 {
			if i == len(h.inline_text.inline_images) || h.inline_text.inline_images[i].id != h.inline_text.inline_images[span_start].id {
				h.inline_text.image_spans[h.inline_text.inline_images[span_start].id] = {span_start, i}
				span_start = i
			}
		}
	}
	h.frame.inline_images = h.inline_text.inline_images[:]

	// Collect distinct element IDs (with links or images) in declaration order
	// for host_layout_inline_text_bounds without rescanning frame.elements.
	if len(ordered_links) > 0 || len(ordered_imgs) > 0 {
		li, ii := 0, 0
		last_order := -1
		for li < len(ordered_links) || ii < len(ordered_imgs) {
			take_link := false
			if li < len(ordered_links) && ii < len(ordered_imgs) {
				take_link = ordered_links[li].order <= ordered_imgs[ii].order
			} else {
				take_link = li < len(ordered_links)
			}
			ord: int
			id: dagda.Object_Id
			if take_link {
				ord = ordered_links[li].order
				id = ordered_links[li].link.id
				li += 1
			} else {
				ord = ordered_imgs[ii].order
				id = ordered_imgs[ii].img.id
				ii += 1
			}
			if ord != last_order {
				append(&h.inline_text.el_decl_ids, id)
				append(&h.inline_text.el_frame_indices, ord)
				last_order = ord
			}
		}
	}

	// Reconcile hovered/pressed link state against the new frame in O(1).
	if h.inline_text.has_hovered {
		if !(h.inline_text.hovered_action_id in seen_actions) {
			h.inline_text.has_hovered = false
			h.inline_text.hovered_action_id = 0
		}
	}
	if h.inline_text.press.active {
		if !(h.inline_text.press.action_id in seen_actions) {
			h.inline_text.press = {}
		}
	}
	return true
}

// --- Sizing & layout bounds -------------------------------------------------

// inline_image_layout_size resolves an inline image's size in layout pixels
// (logical window coordinates) for a run at font size run_px and canvas_scale.
@(private = "package")
// auto_h is the height for an image with no declared size: the run's font
// ascender, so an auto-sized image sitting on the baseline never makes its
// line taller than a line of plain text.
inline_image_layout_size :: proc(img: dagda.Resolved_Inline_Image, run_px, canvas_scale, auto_h: f32) -> (w, h: f32) {
	aspect := img.aspect > 0 ? img.aspect : 1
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
		h = max(math.ceil(auto_h), 1)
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
	tracking: ^f32 = nil,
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
		tracking: ^f32,
	) {
		if ls, ok := dagda.text_style_letter_spacing(s); ok && tracking != nil {
			tracking^ = ls * canvas_scale
		}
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

	apply_hover :: proc(
		s: dagda.Text_Style,
		underline, strikethrough: ^bool,
		col: ^sdl.Color,
		has_color: ^bool,
	) {
		// Hover style is restricted to colour and decoration so hovering never
		// alters glyph metrics or disagrees with hit-testing.
		if ul, ok := s.underline.?; ok { underline^ = ul }
		if st, ok := s.strikethrough.?; ok { strikethrough^ = st }
		if c, ok := s.color.?; ok {
			col^ = {c.r, c.g, c.b, c.a}
			has_color^ = true
		}
	}

	for link in links {
		if link.id != element_id {
			continue
		}
		is_hov := has_hovered_link && link.action_id == hovered_action_id
		has_base := dagda.text_style_is_set(link.style) && !dagda.text_style_only_background(link.style)
		has_hov := is_hov && (link.hover_style.color != nil || link.hover_style.underline != nil || link.hover_style.strikethrough != nil)
		if !has_base && !has_hov {
			continue
		}
		if link.start > offset {
			next_change^ = min(next_change^, link.start)
		}
		if link.start <= offset && offset < link.end {
			next_change^ = min(next_change^, link.end)
			if has_base {
				apply_one(link.style, canvas_scale, font, bold, italic, underline, strikethrough, px, col, has_color, family, tracking)
			}
			if has_hov {
				apply_hover(link.hover_style, underline, strikethrough, col, has_color)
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
				img_y := line_y + line.ascender - run.image_h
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
					r := dagda.Rect{
						x      = line_x + run.x + sp.x0,
						y      = line_y,
						width  = sp.x1 - sp.x0,
						height = line.height,
					}
					if len(out^) > 0 {
						prev := &out^[len(out^) - 1]
						if prev.y == r.y && prev.height == r.height &&
						   r.x <= prev.x + prev.width + 0.5 && r.x + r.width >= prev.x - 0.5 {
							x0 := min(prev.x, r.x)
							x1 := max(prev.x + prev.width, r.x + r.width)
							prev.x = x0
							prev.width = x1 - x0
							continue
						}
					}
					append(out, r)
				}
			}
		}
	}
}

@(private = "file")
inline_hash_mix :: proc(h: ^u64, v: u64) {
	h^ ~= v
	h^ *= 1099511628211
}

@(private = "file")
inline_hash_f32 :: proc(h: ^u64, v: f32) {
	inline_hash_mix(h, u64(transmute(u32)v))
}

@(private = "file")
inline_hash_bytes :: proc(h: ^u64, s: string) {
	inline_hash_mix(h, u64(len(s)))
	for b in transmute([]u8)s {
		inline_hash_mix(h, u64(b))
	}
}

@(private = "file")
inline_hash_metric_style :: proc(h: ^u64, s: dagda.Text_Style) {
	if b, ok := s.bold.?; ok { inline_hash_mix(h, b ? 2 : 1) } else { inline_hash_mix(h, 0) }
	if it, ok := s.italic.?; ok { inline_hash_mix(h, it ? 2 : 1) } else { inline_hash_mix(h, 0) }
	if sz, ok := dagda.text_style_font_size(s); ok { inline_hash_f32(h, sz) } else { inline_hash_mix(h, 0) }
	if fam, ok := dagda.text_style_font_family(s); ok { inline_hash_bytes(h, fam) } else { inline_hash_mix(h, 0) }
	if ls, ok := dagda.text_style_letter_spacing(s); ok { inline_hash_f32(h, ls) } else { inline_hash_mix(h, 0) }
}

@(private = "file")
inline_bounds_signature :: proc(
	h: ^Host,
	el: dagda.Resolved_Element,
	is_editable, multiline: bool,
	rich: dagda.Styled_Text_Entry,
	has_rich: bool,
	label_style: dagda.Label_Style,
	sx, sy, scale_y: f32,
	el_links: []dagda.Resolved_Text_Link,
	el_images: []dagda.Resolved_Inline_Image,
) -> u64 {
	sig: u64 = 14695981039346656037
	inline_hash_bytes(&sig, el.text)
	inline_hash_f32(&sig, el.bounds.x)
	inline_hash_f32(&sig, el.bounds.y)
	inline_hash_f32(&sig, el.bounds.width)
	inline_hash_f32(&sig, el.bounds.height)
	inline_hash_mix(&sig, el.zoomed ? 1 : 0)
	inline_hash_mix(&sig, h.frame.has_canvas ? 1 : 0)
	inline_hash_mix(&sig, h.frame.has_zoom ? 1 : 0)
	inline_hash_f32(&sig, frame_canvas_scale(h.frame, el.zoomed))
	inline_hash_f32(&sig, frame_text_scale(h.frame, el.zoomed))
	inline_hash_mix(&sig, is_editable ? 1 : 0)
	inline_hash_mix(&sig, multiline ? 1 : 0)
	inline_hash_f32(&sig, scale_y)
	inline_hash_f32(&sig, sx)
	inline_hash_f32(&sig, sy)
	inline_hash_mix(&sig, dagda.text_wraps(h.frame, el.info.id) ? 1 : 0)
	inline_hash_mix(&sig, u64(len(h.font.families)))
	if len(h.frame.text_families) > 0 {
		inline_hash_bytes(&sig, dagda.text_family_of(h.frame, el.info.id))
	}
	if !is_editable {
		if sz, ok := dagda.label_style_font_size(label_style); ok { inline_hash_f32(&sig, sz) } else { inline_hash_mix(&sig, 0) }
		if ins, ok := dagda.label_style_inset(label_style); ok { inline_hash_f32(&sig, ins) } else { inline_hash_mix(&sig, 0) }
		if al, ok := label_style.align.?; ok { inline_hash_mix(&sig, u64(al) + 1) } else { inline_hash_mix(&sig, 0) }
		if va, ok := label_style.valign.?; ok { inline_hash_mix(&sig, u64(va) + 1) } else { inline_hash_mix(&sig, 0) }
	} else {
		// Per-field font size (#355) sets an editable field's base px, so it
		// moves every link rect and inline image bound in the field.
		if sz, ok := dagda.field_font_size_of(h.frame, el.info.id); ok { inline_hash_f32(&sig, sz) } else { inline_hash_mix(&sig, 0) }
		// Vertical anchoring (#323) moves every line of a rich field.
		if fs, ok := dagda.field_style_of(h.frame, el.info.id); ok {
			if va, has := fs.valign.?; has { inline_hash_mix(&sig, u64(va) + 1) } else { inline_hash_mix(&sig, 0) }
		}
	}
	inline_hash_mix(&sig, has_rich ? 1 : 0)
	for sp in rich.spans {
		inline_hash_mix(&sig, u64(sp.start))
		inline_hash_mix(&sig, u64(sp.end))
		inline_hash_metric_style(&sig, sp.style)
	}
	for pa in rich.paragraph_aligns {
		inline_hash_mix(&sig, u64(pa.paragraph))
		inline_hash_mix(&sig, u64(pa.align))
	}
	for ind in h.frame.paragraph_indents {
		if ind.id == el.info.id {
			inline_hash_mix(&sig, u64(ind.paragraph))
			inline_hash_f32(&sig, ind.left)
			inline_hash_f32(&sig, ind.first_line)
		}
	}
	for ps in h.frame.paragraph_spacings {
		if ps.id == el.info.id {
			inline_hash_mix(&sig, u64(ps.paragraph))
			inline_hash_f32(&sig, ps.line_spacing)
			inline_hash_f32(&sig, ps.space_before)
			inline_hash_f32(&sig, ps.space_after)
		}
	}
	for tb in h.frame.paragraph_tabs {
		if tb.id == el.info.id {
			inline_hash_mix(&sig, u64(tb.paragraph))
			inline_hash_f32(&sig, tb.default_interval)
			for st in tb.stops {
				inline_hash_f32(&sig, st.position)
				inline_hash_mix(&sig, u64(st.align))
				inline_hash_mix(&sig, u64(st.decimal))
			}
		}
	}
	for lk in el_links {
		inline_hash_mix(&sig, u64(lk.start))
		inline_hash_mix(&sig, u64(lk.end))
		inline_hash_metric_style(&sig, lk.style)
	}
	for im in el_images {
		inline_hash_mix(&sig, u64(im.start))
		inline_hash_mix(&sig, u64(im.end))
		inline_hash_f32(&sig, im.width)
		inline_hash_f32(&sig, im.height)
		inline_hash_f32(&sig, im.aspect)
	}
	return sig
}

// host_layout_inline_text_bounds computes logical window bounds and per-line
// rects for every resolved link and inline image in h.frame using the shared
// Styled_Text_Layout. Unchanged elements reuse their cached bounds in O(1).
// Costs nothing when neither table is populated.
@(private = "package")
host_layout_inline_text_bounds :: proc(h: ^Host) {
	if (len(h.inline_text.text_links) == 0 && len(h.inline_text.inline_images) == 0) || !h.font.loaded {
		return
	}
	_, scale_y := host_render_scale(h)
	clear(&h.inline_text.next_bounds_map)
	clear(&h.inline_text.next_link_rects)
	clear(&h.inline_text.next_link_spans)
	clear(&h.inline_text.next_img_bounds)

	// Per-link [start, end) into next_link_rects, materialized into slices
	// after all appends complete so backing pointers stay stable.
	link_rect_ranges := make([][2]int, len(h.inline_text.text_links), context.temp_allocator)
	defer delete(link_rect_ranges, context.temp_allocator)

	rects := make([dynamic]dagda.Rect, 0, 4, context.temp_allocator)
	defer delete(rects)

	for i in 0 ..< len(h.inline_text.el_decl_ids) {
		id := h.inline_text.el_decl_ids[i]
		frame_idx := h.inline_text.el_frame_indices[i]
		if frame_idx < 0 || frame_idx >= len(h.frame.elements) {
			continue
		}
		el := h.frame.elements[frame_idx]
		if el.kind != .Label {
			continue
		}
		lspan, has_lspan := h.inline_text.link_spans[id]
		ispan, has_ispan := h.inline_text.image_spans[id]
		el_links := has_lspan ? h.inline_text.text_links[lspan[0]:lspan[1]] : nil
		el_images := has_ispan ? h.inline_text.inline_images[ispan[0]:ispan[1]] : nil

		is_editable := text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, id)
		multiline := text_edit_is_multiline(h.app.text_edit, h.app.editable_text_targets, h.app.multiline_text_targets, id)
		rich, has_rich := host_styled_text_of(h, id)
		if !has_rich {
			rich = {id = id}
		}
		label_style: dagda.Label_Style
		if !is_editable {
			label_style = host_label_style_of(h, id)
		}
		raw_sx := is_editable ? text_edit_scroll_x(&h.text_edit, id) : 0
		raw_sy := is_editable ? text_edit_scroll_y(&h.text_edit, id) : 0

		sig := inline_bounds_signature(h, el, is_editable, multiline, rich, has_rich, label_style, raw_sx, raw_sy, scale_y, el_links, el_images)
		if prev, cached := h.inline_text.prev_bounds_map[id]; cached &&
		   prev.sig == sig && prev.text_len == len(el.text) && prev.el_bounds == el.bounds &&
		   prev.link_count == len(el_links) && prev.img_count == len(el_images) {
			next_rect_start := len(h.inline_text.next_link_rects)
			next_span_start := len(h.inline_text.next_link_spans)
			next_img_start := len(h.inline_text.next_img_bounds)
			for li in 0 ..< len(el_links) {
				ps := h.inline_text.prev_link_spans[prev.span_start + li]
				rs := len(h.inline_text.next_link_rects)
				for r in h.inline_text.prev_link_rects[ps[0]:ps[1]] {
					append(&h.inline_text.next_link_rects, r)
				}
				re := len(h.inline_text.next_link_rects)
				append(&h.inline_text.next_link_spans, [2]int{rs, re})
				link_rect_ranges[lspan[0] + li] = {rs, re}
				link := &h.inline_text.text_links[lspan[0] + li]
				if re > rs {
					link.bounds = h.inline_text.next_link_rects[rs]
					link.has_bounds = true
				} else {
					link.bounds = {}
					link.has_bounds = false
				}
			}
			for ii in 0 ..< len(el_images) {
				r := h.inline_text.prev_img_bounds[prev.img_start + ii]
				append(&h.inline_text.next_img_bounds, r)
				img := &h.inline_text.inline_images[ispan[0] + ii]
				if r.width > 0 && r.height > 0 {
					img.bounds = r
					img.resolved_width = r.width
					img.resolved_height = r.height
					img.has_bounds = true
				} else {
					img.bounds = {}
					img.has_bounds = false
				}
			}
			h.inline_text.next_bounds_map[id] = {
				sig        = sig,
				text_len   = len(el.text),
				el_bounds  = el.bounds,
				link_count = len(el_links),
				img_count  = len(el_images),
				rect_start = next_rect_start,
				span_start = next_span_start,
				img_start  = next_img_start,
			}
			continue
		}

		layout: Styled_Text_Layout
		sx, sy: f32
		if is_editable {
			valign: dagda.Label_V_Align = (has_rich || multiline) ? .Top : .Middle
			layout = styled_text_layout_build(
				&h.font, h.frame, el.bounds, el.text, rich, LABEL_TEXT_COLOR,
				default_align = .Left, default_valign = valign, scale_y = scale_y,
				el_links = el_links,
				el_images = el_images,
			)
			sx, sy = styled_layout_clamped_scroll(&layout, &h.text_edit, id)
		} else {
			pre_rich: Maybe(dagda.Styled_Text_Entry) = has_rich ? rich : nil
			layout = label_build_styled_layout(
				&h.font, h.frame, el, label_style, LABEL_TEXT_COLOR,
				el_links = el_links,
				el_images = el_images,
				pre_rich = pre_rich, scale_y = scale_y,
			)
		}
		defer styled_text_layout_destroy(&layout)

		next_rect_start := len(h.inline_text.next_link_rects)
		next_span_start := len(h.inline_text.next_link_spans)
		next_img_start := len(h.inline_text.next_img_bounds)

		for li in 0 ..< len(el_links) {
			link := &h.inline_text.text_links[lspan[0] + li]
			clear(&rects)
			inline_range_visual_rects(&layout, &h.font, sx, sy, link.start, link.end, &rects)
			rs := len(h.inline_text.next_link_rects)
			for r in rects {
				append(&h.inline_text.next_link_rects, r)
			}
			re := len(h.inline_text.next_link_rects)
			append(&h.inline_text.next_link_spans, [2]int{rs, re})
			link_rect_ranges[lspan[0] + li] = {rs, re}
			if re > rs {
				// Primary rect is the first per-line rect so its centre always
				// lies inside link text even when the link wraps across lines.
				link.bounds = h.inline_text.next_link_rects[rs]
				link.has_bounds = true
			} else {
				link.bounds = {}
				link.has_bounds = false
			}
		}

		for ii in 0 ..< len(el_images) {
			img := &h.inline_text.inline_images[ispan[0] + ii]
			clear(&rects)
			inline_range_visual_rects(&layout, &h.font, sx, sy, img.start, img.end, &rects)
			if len(rects) > 0 {
				img.bounds = rects[0]
				img.resolved_width = rects[0].width
				img.resolved_height = rects[0].height
				img.has_bounds = true
				append(&h.inline_text.next_img_bounds, rects[0])
			} else {
				img.bounds = {}
				img.has_bounds = false
				append(&h.inline_text.next_img_bounds, dagda.Rect{})
			}
		}

		h.inline_text.next_bounds_map[id] = {
			sig        = sig,
			text_len   = len(el.text),
			el_bounds  = el.bounds,
			link_count = len(el_links),
			img_count  = len(el_images),
			rect_start = next_rect_start,
			span_start = next_span_start,
			img_start  = next_img_start,
		}
	}

	// Swap double buffers so prev_link_rects owns the current frame's per-line
	// rects stably until the next rebuild.
	h.inline_text.prev_bounds_map, h.inline_text.next_bounds_map = h.inline_text.next_bounds_map, h.inline_text.prev_bounds_map
	h.inline_text.prev_link_rects, h.inline_text.next_link_rects = h.inline_text.next_link_rects, h.inline_text.prev_link_rects
	h.inline_text.prev_link_spans, h.inline_text.next_link_spans = h.inline_text.next_link_spans, h.inline_text.prev_link_spans
	h.inline_text.prev_img_bounds, h.inline_text.next_img_bounds = h.inline_text.next_img_bounds, h.inline_text.prev_img_bounds

	for &link, li in h.inline_text.text_links {
		rng := link_rect_ranges[li]
		if rng[1] > rng[0] {
			link.rects = h.inline_text.prev_link_rects[rng[0]:rng[1]]
		} else {
			link.rects = nil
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
	fill_rect_snapped(r, snapped)
}

// styled_draw_strikethrough_run draws strikethrough across a committed run,
// matching the selected text colour (editing_ink) over any selected slice when
// selection highlighting overrides text ink.
@(private = "package")
styled_draw_strikethrough_run :: proc(
	layout: ^Styled_Text_Layout,
	h: ^Host,
	line: Styled_Line,
	run: Styled_Run,
	run_x, baseline: f32,
	palette: Editing_Draw_Palette,
	show_selection: bool,
	scale_x, scale_y: f32,
) {
	if run.width <= 0 {
		return
	}
	if show_selection && !layout.composing && palette.field_override && layout.sel_start < layout.sel_end {
		a := max(layout.sel_start, run.byte_start)
		b := min(layout.sel_end, run.byte_end)
		if a < b {
			selected := editing_ink(run.color, palette.selection)
			if selected != run.color {
				spans := make([dynamic]Shaped_Span, 0, 4, context.temp_allocator)
				defer delete(spans)
				if sl := styled_run_line(&h.font, line, run); sl != nil {
					shaped_selection_spans(sl, a - run.byte_start, b - run.byte_start, &spans)
				} else {
					x0 := font_measure_width_face(&h.font, layout.committed[run.byte_start:a], run.px, run.style)
					x1 := x0 + font_measure_width_face(&h.font, layout.committed[a:b], run.px, run.style)
					append(&spans, Shaped_Span{x0, x1})
				}
				if len(spans) > 0 {
					slice.sort_by(spans[:], proc(u, v: Shaped_Span) -> bool { return u.x0 < v.x0 })
					pen: f32 = 0
					for sp in spans {
						s0 := clamp(sp.x0, pen, run.width)
						s1 := clamp(sp.x1, s0, run.width)
						if s0 > pen {
							styled_draw_strikethrough(h.renderer, run_x + pen, baseline, s0 - pen, run.px, run.ascender, run.color, scale_x, scale_y)
						}
						if s1 > s0 {
							styled_draw_strikethrough(h.renderer, run_x + s0, baseline, s1 - s0, run.px, run.ascender, selected, scale_x, scale_y)
						}
						pen = s1
					}
					if run.width > pen {
						styled_draw_strikethrough(h.renderer, run_x + pen, baseline, run.width - pen, run.px, run.ascender, run.color, scale_x, scale_y)
					}
					return
				}
			}
		}
	}
	styled_draw_strikethrough(h.renderer, run_x, baseline, run.width, run.px, run.ascender, run.color, scale_x, scale_y)
}

@(private = "file")
inline_image_fill_id :: proc(element_id: dagda.Object_Id, byte_start: int, image_id: u64) -> dagda.Object_Id {
	h: u64 = 14695981039346656037
	mix :: proc(h: ^u64, v: u64) {
		h^ ~= v
		h^ *= 1099511628211
	}
	mix(&h, 0x494E4C494E45494D) // "INLINEIM"
	mix(&h, u64(element_id))
	mix(&h, u64(byte_start))
	mix(&h, image_id)
	return dagda.Object_Id(h)
}

// inline_image_draw_run renders one inline image run sitting on the line's
// baseline through the shared #343 draw_image path (nearest texture blit,
// CPU-sampled smooth image, or async placeholder), snapped to physical pixels
// for exact Software vs GPU parity.
@(private = "package")
inline_image_draw_run :: proc(
	h: ^Host,
	element_id: dagda.Object_Id,
	run: Styled_Run,
	run_x, baseline: f32,
	scale_x, scale_y, canvas_scale: f32,
) {
	if !run.is_image || run.image_w <= 0 || run.image_h <= 0 {
		return
	}
	img_y := baseline - run.image_h
	raw := scale_frect(sdl.FRect{x = run_x, y = img_y, w = run.image_w, h = run.image_h}, scale_x, scale_y)
	dest := snap_physical_rect(raw, 1)
	if dest.w > 0 && dest.h > 0 {
		if !inline_image_drawable(h, run.image_id) {
			inline_image_draw_missing(h, element_id, run, dest, scale_x, scale_y, canvas_scale)
			return
		}
		g := Graphic{
			id        = inline_image_fill_id(element_id, run.byte_start, run.image_id),
			image_id  = run.image_id,
			image_fit = .Stretch,
		}
		draw_image(h, g, dest, scale_x, scale_y, 0, 1, canvas_scale)
	}
}

// MISSING_IMAGE_ALPHA is the share of the text colour's alpha the
// missing-image mark is drawn with: present, but quieter than the text.
@(private = "file")
MISSING_IMAGE_ALPHA :: 0.6

// inline_image_known_missing reports, without decoding anything, whether
// image_id certainly has no image: 0, an ID no App.images entry or bundled
// icon names, or an image whose decode already failed.
@(private = "package")
inline_image_known_missing :: proc(h: ^Host, image_id: u64) -> bool {
	if image_id == 0 {
		return true
	}
	if icons.is_icon_image_id(image_id) {
		return false
	}
	for item in h.image_cache {
		if item.id == image_id {
			return item.failed
		}
	}
	for src in h.app.images {
		if src.id == image_id && len(src.bytes) > 0 {
			return false
		}
	}
	return true
}

// inline_image_drawable reports whether image_id has something to paint:
// pixels, a vector, an animation or an async placeholder. A failed or
// unknown image has nothing, and the missing-image mark is drawn instead.
@(private = "file")
inline_image_drawable :: proc(h: ^Host, image_id: u64) -> bool {
	if inline_image_known_missing(h, image_id) {
		return false
	}
	item := cached_image(h, image_id)
	return item.texture != nil || item.smooth || item.pending || item.svg != nil || item.anim != nil
}

// inline_image_draw_missing paints the bundled image icon, in the run's text
// colour at MISSING_IMAGE_ALPHA, where an inline image could not be drawn.
@(private = "file")
inline_image_draw_missing :: proc(h: ^Host, element_id: dagda.Object_Id, run: Styled_Run, dest: sdl.FRect, scale_x, scale_y, canvas_scale: f32) {
	ink := run.color
	if ink.a == 0 {
		ink = {128, 128, 128, 255}
	}
	g := Graphic{
		id         = inline_image_fill_id(element_id, run.byte_start, icons.image_id(.Image)),
		image_id   = icons.image_id(.Image),
		image_fit  = .Fit,
		image_tint = {ink.r, ink.g, ink.b, u8(f32(ink.a) * MISSING_IMAGE_ALPHA)},
	}
	draw_image(h, g, dest, scale_x, scale_y, 0, 1, canvas_scale)
}

// merge_visual_spans sorts spans left-to-right and merges overlapping or
// touching pieces (within 0.5 layout pixels) so a multi-run or bidi link /
// highlight on one visual line paints as one continuous rounded shape (#460).
@(private = "package")
merge_visual_spans :: proc(spans: ^[dynamic]Shaped_Span) {
	if len(spans^) <= 1 {
		return
	}
	slice.sort_by(spans^[:], proc(a, b: Shaped_Span) -> bool {
		if a.x0 != b.x0 { return a.x0 < b.x0 }
		return a.x1 < b.x1
	})
	out_len := 0
	for sp in spans^ {
		if sp.x1 <= sp.x0 {
			continue
		}
		if out_len > 0 && sp.x0 <= spans^[out_len - 1].x1 + 0.5 {
			spans^[out_len - 1].x1 = max(spans^[out_len - 1].x1, sp.x1)
		} else {
			spans^[out_len] = sp
			out_len += 1
		}
	}
	resize(spans, out_len)
}

// text_chip_vertical_bounds computes the layout-relative (y, height) of a
// rounded or padded text background chip centred vertically on the covered
// glyphs' ascender and descender on line's shared baseline (#460).
@(private = "package")
text_chip_vertical_bounds :: proc(line: Styled_Line, font: ^Font, max_asc, max_desc: f32) -> (rel_y, height: f32) {
	asc := max_asc
	desc := max_desc
	if asc <= 0 && desc <= 0 {
		asc = line.ascender
		desc = font_descender_face(font, line.max_px, {})
	}
	baseline_rel := line.y + line.ascender
	rel_y = baseline_rel - asc
	height = max(asc + desc, 1)
	return
}

// inline_links_draw_backgrounds paints any Text_Link.style.background or
// hovered Text_Link.hover_style.background on line, behind the glyphs and
// under any active selection. When neither background_radius nor
// background_padding is set, it runs the legacy sharp-rectangle path
// byte-identically; when either is set (#460), spans on line are merged into
// one rounded, horizontally padded shape centred vertically on the glyphs'
// ascender/descender.
@(private = "package")
inline_links_draw_backgrounds :: proc(
	layout: ^Styled_Text_Layout,
	h: ^Host,
	line: Styled_Line,
	draw_origin_x, draw_origin_y: f32,
	scale_x, scale_y: f32,
	rclip: Rounded_Clip = {},
) {
	if len(layout.links) == 0 {
		return
	}
	spans := make([dynamic]Shaped_Span, 0, 4, context.temp_allocator)
	defer delete(spans)
	chip_spans := make([dynamic]Shaped_Span, 0, 4, context.temp_allocator)
	defer delete(chip_spans)
	cs := frame_canvas_scale(h.frame, layout.zoomed)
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
		bg_radius := link.style.background_radius
		bg_padding := link.style.background_padding
		if layout.has_hovered_link && link.action_id == layout.hovered_action_id {
			if c, ok := link.hover_style.background.?; ok {
				if c.a > 0 {
					bg = c
					has_bg = true
				} else {
					has_bg = false
				}
			}
			if r, ok := dagda.text_style_background_radius(link.hover_style); ok {
				bg_radius = r
			}
			if p, ok := dagda.text_style_background_padding(link.hover_style); ok {
				bg_padding = p
			}
		}
		if !has_bg {
			continue
		}
		rad_pt, has_rad := dagda.text_style_background_radius({background_radius = bg_radius})
		pad_pt, has_pad := dagda.text_style_background_padding({background_padding = bg_padding})
		if !has_rad && !has_pad {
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
						// Snap as before #460 so existing link backgrounds keep
						// their pixels; a rounded field then clips the snapped rect.
						rect := snap_physical_rect(raw)
						if rclip.active {
							field_fill_rect_clipped(h.renderer, rect, {bg.r, bg.g, bg.b, bg.a}, rclip)
						} else {
							fill_rect_with_alpha(h.renderer, &rect, {bg.r, bg.g, bg.b, bg.a})
						}
					}
				}
			}
			continue
		}

		clear(&chip_spans)
		max_asc, max_desc: f32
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
			added := false
			for sp in spans {
				if sp.x1 > sp.x0 {
					append(&chip_spans, Shaped_Span{line.origin_x + run.x + sp.x0, line.origin_x + run.x + sp.x1})
					added = true
				}
			}
			if added {
				if run.is_image {
					max_asc = max(max_asc, run.image_h)
				} else {
					asc := run.ascender > 0 ? run.ascender : font_ascender_face(&h.font, run.px, run.style)
					desc := font_descender_face(&h.font, run.px, run.style)
					max_asc = max(max_asc, asc)
					max_desc = max(max_desc, desc)
				}
			}
		}
		if len(chip_spans) == 0 {
			continue
		}
		merge_visual_spans(&chip_spans)
		chip_y, chip_h := text_chip_vertical_bounds(line, &h.font, max_asc, max_desc)
		pad := pad_pt * cs
		for sp in chip_spans {
			phys := scale_frect(sdl.FRect{
				x = draw_origin_x + sp.x0 - pad,
				y = draw_origin_y + chip_y,
				w = (sp.x1 - sp.x0) + 2 * pad,
				h = chip_h,
			}, scale_x, scale_y)
			draw_text_background_chip(h.renderer, phys, bg, rad_pt, cs * scale_x, cs * scale_y, rclip)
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
			stroke_rect_snapped(h.renderer, rect)
		}
		return
	}
}

// --- Hit-testing (reuses shared text_hit.odin!) -----------------------------

// inline_link_hit_test maps window point p to a resolved link in
// h.frame.text_links using the shared text_hit_test_element path (#341).
// Caches the last result per (frame_serial, point, scroll, menu/palette) so
// inline_link_update_hover, hover_shape, and inline_link_arm_press reuse one
// layout per pointer event. Returns (-1, false) when no link is directly under p.
@(private = "package")
inline_link_hit_test :: proc(h: ^Host, p: dagda.Point) -> (link_index: int, ok: bool) {
	if h == nil || len(h.frame.text_links) == 0 || !h.font.loaded {
		return -1, false
	}
	pal_open := palette_is_open(h)
	menu_open := hover_over_menu(h, p)
	if pal_open || menu_open {
		return -1, false
	}

	// Fast 1-entry cache check before doing any element hit-test or layout.
	hc := &h.inline_text.hit_cache
	if hc.valid && hc.frame_serial == h.frame_serial && hc.point == p &&
	   hc.menu_open == menu_open && hc.palette_open == pal_open {
		scroll_matches := true
		if hc.ok && hc.link_index >= 0 && hc.link_index < len(h.frame.text_links) {
			lid := h.frame.text_links[hc.link_index].id
			if text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, lid) {
				scroll_matches = text_edit_scroll_x(&h.text_edit, lid) == hc.scroll_x &&
				                 text_edit_scroll_y(&h.text_edit, lid) == hc.scroll_y
			}
		} else if h.text_edit.focused {
			scroll_matches = text_edit_scroll_x(&h.text_edit, h.text_edit.active_id) == hc.scroll_x &&
			                 text_edit_scroll_y(&h.text_edit, h.text_edit.active_id) == hc.scroll_y
		}
		if scroll_matches {
			return hc.link_index, hc.ok
		}
	}

	store_cache :: proc(hc: ^Inline_Hit_Cache, h: ^Host, p: dagda.Point, menu_open, pal_open: bool, sx, sy: f32, idx: int, ok: bool) -> (int, bool) {
		hc^ = {
			valid        = true,
			frame_serial = h.frame_serial,
			point        = p,
			menu_open    = menu_open,
			palette_open = pal_open,
			scroll_x     = sx,
			scroll_y     = sy,
			link_index   = idx,
			ok           = ok,
		}
		return idx, ok
	}

	cur_sx := h.text_edit.focused ? text_edit_scroll_x(&h.text_edit, h.text_edit.active_id) : 0
	cur_sy := h.text_edit.focused ? text_edit_scroll_y(&h.text_edit, h.text_edit.active_id) : 0

	hit_id, hit_el := dagda.hit_test(h.frame, p)
	if !hit_el {
		return store_cache(hc, h, p, menu_open, pal_open, cur_sx, cur_sy, -1, false)
	}
	lspan, has_lspan := h.inline_text.link_spans[hit_id]
	if !has_lspan {
		return store_cache(hc, h, p, menu_open, pal_open, cur_sx, cur_sy, -1, false)
	}
	if !host_in_modal(h, hit_id) {
		return store_cache(hc, h, p, menu_open, pal_open, cur_sx, cur_sy, -1, false)
	}
	el, found := dagda.find(h.frame, hit_id)
	if !found || el.kind != .Label || el.window_overlay || el.disabled {
		return store_cache(hc, h, p, menu_open, pal_open, cur_sx, cur_sy, -1, false)
	}
	el_links := h.frame.text_links[lspan[0]:lspan[1]]
	el_images := host_element_inline_images(h, hit_id)
	is_editable := text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, hit_id)
	multiline := text_edit_is_multiline(h.app.text_edit, h.app.editable_text_targets, h.app.multiline_text_targets, hit_id)

	// Fast bounding-rect pre-check for non-editable labels: skip building a
	// Styled_Text_Layout altogether when p is outside every link rect on hit_id.
	if !is_editable {
		in_any_rect := false
		for lk in el_links {
			if len(lk.rects) > 0 {
				for r in lk.rects {
					if dagda.contains(r, p) {
						in_any_rect = true
						break
					}
				}
			} else if lk.has_bounds && dagda.contains(lk.bounds, p) {
				in_any_rect = true
			}
			if in_any_rect { break }
		}
		if !in_any_rect {
			return store_cache(hc, h, p, menu_open, pal_open, cur_sx, cur_sy, -1, false)
		}
	}

	sx, sy: f32
	_, scale_y := host_render_scale(h)
	raw_sx, raw_sy := cur_sx, cur_sy
	layout: Styled_Text_Layout
	rich, has_rich := host_styled_text_of(h, hit_id)
	if !has_rich {
		rich = {id = hit_id}
	}
	if is_editable {
		raw_sx = text_edit_scroll_x(&h.text_edit, hit_id)
		raw_sy = text_edit_scroll_y(&h.text_edit, hit_id)
		valign: dagda.Label_V_Align = (has_rich || multiline) ? .Top : .Middle
		layout = styled_text_layout_build(
			&h.font, h.frame, el.bounds, el.text, rich, LABEL_TEXT_COLOR,
			default_align = .Left, default_valign = valign, scale_y = scale_y,
			el_links = el_links,
			el_images = el_images,
		)
		sx, sy = styled_layout_clamped_scroll(&layout, &h.text_edit, hit_id)
	} else {
		style := host_label_style_of(h, hit_id)
		pre_rich: Maybe(dagda.Styled_Text_Entry) = has_rich ? rich : nil
		layout = label_build_styled_layout(
			&h.font, h.frame, el, style, LABEL_TEXT_COLOR,
			el_links = el_links,
			el_images = el_images,
			pre_rich = pre_rich, scale_y = scale_y,
		)
	}
	defer styled_text_layout_destroy(&layout)

	th := styled_layout_hit_test_detail(&layout, &h.font, sx, sy, p.x, p.y)
	if !th.inside_run {
		return store_cache(hc, h, p, menu_open, pal_open, raw_sx, raw_sy, -1, false)
	}
	for lk, local_i in el_links {
		if th.char_offset >= lk.start && th.char_offset < lk.end {
			return store_cache(hc, h, p, menu_open, pal_open, raw_sx, raw_sy, lspan[0] + local_i, true)
		}
	}
	return store_cache(hc, h, p, menu_open, pal_open, raw_sx, raw_sy, -1, false)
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
