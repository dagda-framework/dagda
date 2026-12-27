package dagda

// Inline links, entities (@mentions, #channels), and inline image runs in
// styled text (#342).
//
// Both live in their own borrowed host tables (sdlhost.App.text_links and
// sdlhost.App.inline_images) and resolve into Frame.text_links and
// Frame.inline_images on each rebuild, leaving Styled_Text_Entry and
// Text_Style_Span unchanged and adding zero per-frame work for apps that do
// not use them.

import "core:math"
import "core:unicode/utf8"

// Text_Link_Kind distinguishes an ordinary clickable link (such as a URL)
// from an atomic inline entity (such as an @mention or #channel). Both can be
// hovered, focused with Tab, clicked, activated with Enter, and invoked
// through the driver; in editable fields, .Entity is treated as one atomic
// unit for caret movement and deletion.
Text_Link_Kind :: enum {
	Link,
	Entity,
}

// Text_Link attaches an interactive link or entity to committed UTF-8 byte
// range [start, end) of Label element id. Clicking, pressing Enter while
// focused, assistive press, or a driver invoke on action_id all reach
// App.handle(user_data, action_id, .Activate) through the same handler path.
//
// Validation rules (applied on every rebuild):
//   - id must name a .Label in the frame (not a window overlay or text path).
//   - [start, end) must be a valid non-empty grapheme-aligned range in el.text.
//   - action_id must not collide with any element ID in frame.elements; for
//     repeated action_id or overlapping byte ranges on the same element, the
//     first valid entry wins.
//   - role is borrowed like element roles; keep its backing storage valid
//     until sdlhost.run returns.
Text_Link :: struct {
	id:          Object_Id,
	start:       int,
	end:         int,
	action_id:   Object_Id,
	role:        string,
	kind:        Text_Link_Kind,
	style:       Text_Style,
	hover_style: Text_Style,
}

// Resolved_Text_Link is one validated link or entity in Frame.text_links,
// carrying its laid-out logical window bounds for driver inspect/tree and
// accessibility adapters. For a wrapped link, rects holds one rectangle per
// visual line segment and bounds holds the primary (first) rect so clicking
// its centre always lands on link text.
Resolved_Text_Link :: struct {
	using spec: Text_Link,
	bounds:     Rect,
	has_bounds: bool,
	rects:      []Rect,
}

// Inline_Image places an image asset (from sdlhost.App.images) inline in
// Label element id over committed UTF-8 byte range [start, end) (typically a
// single placeholder rune such as U+FFFC "\uFFFC"). It participates in
// wrapping, hit-testing, caret movement, selection, and deletion as one
// character.
//
// Sizing (logical points, scaled by canvas scale):
//   - width == 0 && height == 0: sized to the run's line height, preserving
//     natural aspect ratio (or square if natural dimensions are unavailable).
//   - height > 0 && width == 0: explicit height, width from aspect ratio.
//   - width > 0 && height == 0: explicit width, height from aspect ratio.
//   - width > 0 && height > 0: explicit width x height.
// Negative or non-finite dimensions are treated as 0 (auto).
//
// alt says what the image shows, for agents and assistive technology
// (borrowed, like the element's text). When image_id names no image, or its
// image failed to decode, the host draws a missing-image mark in its place
// instead of the font's empty glyph box, and the resolved run reports
// missing = true. Pass image_id 0 for an image that did not load.
Inline_Image :: struct {
	id:       Object_Id,
	start:    int,
	end:      int,
	image_id: u64,
	width:    f32,
	height:   f32,
	alt:      string, // appended last
}

// Resolved_Inline_Image is one validated inline image run in
// Frame.inline_images, carrying its natural aspect ratio (width / height, or 1
// when unavailable) and laid-out logical window bounds.
Resolved_Inline_Image :: struct {
	using spec:      Inline_Image,
	aspect:          f32,
	resolved_width:  f32,
	resolved_height: f32,
	bounds:          Rect,
	has_bounds:      bool,
	missing:         bool, // no image to draw: the missing-image mark is drawn
}

text_link_kind_valid :: proc(k: Text_Link_Kind) -> bool {
	return k == .Link || k == .Entity
}

// text_link_hover_style_sanitize strips metric-changing fields (bold, italic,
// font_size, font_family) from a link's hover_style so hovering never alters
// glyph layout or disagrees with hit-testing. Only colour and paint-only
// decoration fields (color, background, background_radius, background_padding,
// underline, strikethrough) apply on hover.
text_link_hover_style_sanitize :: proc(style: Text_Style) -> Text_Style {
	s := text_style_sanitize(style)
	s.bold = nil
	s.italic = nil
	s.font_size = nil
	s.font_family = nil
	return s
}

// text_link_primary_rect returns the first per-line visual rect of link when
// laid out, falling back to link.bounds. Its centre always lies inside link
// text even when the link wraps across lines.
text_link_primary_rect :: proc(link: Resolved_Text_Link) -> (Rect, bool) {
	if len(link.rects) > 0 {
		return link.rects[0], true
	}
	if link.has_bounds {
		return link.bounds, true
	}
	return {}, false
}

// text_link_valid reports whether link names a valid non-empty grapheme-aligned
// UTF-8 byte range inside text with a valid kind.
text_link_valid :: proc(text: string, link: Text_Link) -> bool {
	if !utf8.valid_string(text) || !text_link_kind_valid(link.kind) {
		return false
	}
	if link.start < 0 || link.start >= link.end || link.end > len(text) {
		return false
	}
	if clamp_grapheme_boundary(text, link.start) != link.start {
		return false
	}
	if clamp_grapheme_boundary(text, link.end) != link.end {
		return false
	}
	return true
}

// inline_image_valid reports whether img names a valid non-empty
// grapheme-aligned single-paragraph UTF-8 byte range inside text.
inline_image_valid :: proc(text: string, img: Inline_Image) -> bool {
	if !utf8.valid_string(text) {
		return false
	}
	if img.start < 0 || img.start >= img.end || img.end > len(text) {
		return false
	}
	for i in img.start ..< img.end {
		if text[i] == '\n' || text[i] == '\r' {
			return false
		}
	}
	if clamp_grapheme_boundary(text, img.start) != img.start {
		return false
	}
	if clamp_grapheme_boundary(text, img.end) != img.end {
		return false
	}
	return true
}

// inline_image_sanitize clamps invalid (negative, NaN, infinite) explicit
// dimensions to 0 (auto).
inline_image_sanitize :: proc(img: Inline_Image) -> Inline_Image {
	out := img
	if !(out.width > 0) || math.is_nan(out.width) || math.is_inf(out.width) {
		out.width = 0
	}
	if !(out.height > 0) || math.is_nan(out.height) || math.is_inf(out.height) {
		out.height = 0
	}
	return out
}

// text_has_links reports whether Label element id has any resolved links.
text_has_links :: proc(frame: Frame, id: Object_Id) -> bool {
	for link in frame.text_links {
		if link.id == id {
			return true
		}
	}
	return false
}

// text_link_find_action looks up a resolved link by its stable action_id.
text_link_find_action :: proc(frame: Frame, action_id: Object_Id) -> (Resolved_Text_Link, bool) {
	for link in frame.text_links {
		if link.action_id == action_id {
			return link, true
		}
	}
	return {}, false
}

// text_link_at_offset returns the resolved link on element id covering
// byte_offset (start <= byte_offset < end), along with its index in
// frame.text_links.
text_link_at_offset :: proc(frame: Frame, id: Object_Id, byte_offset: int) -> (link: Resolved_Text_Link, index: int, ok: bool) {
	for item, i in frame.text_links {
		if item.id == id && byte_offset >= item.start && byte_offset < item.end {
			return item, i, true
		}
	}
	return {}, -1, false
}

// text_has_inline_images reports whether Label element id has any resolved
// inline image runs.
text_has_inline_images :: proc(frame: Frame, id: Object_Id) -> bool {
	for img in frame.inline_images {
		if img.id == id {
			return true
		}
	}
	return false
}

// text_inline_image_starting_at returns the resolved inline image on element id
// starting at byte_offset, if any.
text_inline_image_starting_at :: proc(frame: Frame, id: Object_Id, byte_offset: int) -> (Resolved_Inline_Image, bool) {
	for img in frame.inline_images {
		if img.id == id && img.start == byte_offset {
			return img, true
		}
	}
	return {}, false
}

// text_inline_image_at_offset returns the resolved inline image covering
// byte_offset (start <= byte_offset < end).
text_inline_image_at_offset :: proc(frame: Frame, id: Object_Id, byte_offset: int) -> (Resolved_Inline_Image, bool) {
	for img in frame.inline_images {
		if img.id == id && byte_offset >= img.start && byte_offset < img.end {
			return img, true
		}
	}
	return {}, false
}

// --- Atomic ranges (entities & inline images in editable fields) ------------

// text_has_atomic_ranges reports whether element id has any atomic inline
// range (a .Entity link or an inline image). Fast O(1) when neither table is
// populated. A hidden masked field (#347) has none: its caret moves over bullets.
text_has_atomic_ranges :: proc(frame: Frame, id: Object_Id) -> bool {
	if is_masked_hidden(frame, id) {
		return false // bullets, not plain text: no atomic ranges (#347)
	}
	for link in frame.text_links {
		if link.id == id && link.kind == .Entity {
			return true
		}
	}
	for img in frame.inline_images {
		if img.id == id {
			return true
		}
	}
	return false
}

// text_atomic_range_containing returns (start, end, true) when byte offset
// falls strictly inside an atomic entity or inline image (start < offset < end).
text_atomic_range_containing :: proc(frame: Frame, id: Object_Id, offset: int) -> (start, end: int, inside: bool) {
	if is_masked_hidden(frame, id) {
		return 0, 0, false
	}
	for link in frame.text_links {
		if link.id == id && link.kind == .Entity && offset > link.start && offset < link.end {
			return link.start, link.end, true
		}
	}
	for img in frame.inline_images {
		if img.id == id && offset > img.start && offset < img.end {
			return img.start, img.end, true
		}
	}
	return 0, 0, false
}

// text_atomic_range_ending_at returns (start, end, true) when an atomic entity
// or inline image ends at byte offset (for Backspace and leftward movement).
text_atomic_range_ending_at :: proc(frame: Frame, id: Object_Id, offset: int) -> (start, end: int, ok: bool) {
	if is_masked_hidden(frame, id) {
		return 0, 0, false
	}
	for link in frame.text_links {
		if link.id == id && link.kind == .Entity && link.end == offset {
			return link.start, link.end, true
		}
	}
	for img in frame.inline_images {
		if img.id == id && img.end == offset {
			return img.start, img.end, true
		}
	}
	return 0, 0, false
}

// text_atomic_range_starting_at returns (start, end, true) when an atomic
// entity or inline image starts at byte offset (for Delete and rightward move).
text_atomic_range_starting_at :: proc(frame: Frame, id: Object_Id, offset: int) -> (start, end: int, ok: bool) {
	if is_masked_hidden(frame, id) {
		return 0, 0, false
	}
	for link in frame.text_links {
		if link.id == id && link.kind == .Entity && link.start == offset {
			return link.start, link.end, true
		}
	}
	for img in frame.inline_images {
		if img.id == id && img.start == offset {
			return img.start, img.end, true
		}
	}
	return 0, 0, false
}

// text_snap_outside_atomic snaps a byte offset that lands strictly inside an
// atomic entity or inline image to one of its boundaries:
//   dir < 0 -> start (moving backward)
//   dir > 0 -> end   (moving forward)
//   dir == 0 -> nearest boundary (ties go to start)
text_snap_outside_atomic :: proc(frame: Frame, id: Object_Id, offset: int, dir: int) -> int {
	s, e, inside := text_atomic_range_containing(frame, id, offset)
	if !inside {
		return offset
	}
	if dir < 0 {
		return s
	}
	if dir > 0 {
		return e
	}
	return (offset - s <= e - offset) ? s : e
}

// text_expand_range_atomic widens [start, end) so neither endpoint splits an
// atomic entity or inline image.
text_expand_range_atomic :: proc(frame: Frame, id: Object_Id, start, end: int) -> (int, int) {
	lo, hi := min(start, end), max(start, end)
	if s, _, inside := text_atomic_range_containing(frame, id, lo); inside {
		lo = s
	}
	if _, e, inside := text_atomic_range_containing(frame, id, hi); inside {
		hi = e
	}
	return lo, hi
}
