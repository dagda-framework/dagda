package sdlhost

// Shared styled-text hit-testing (#341, reused by #342).
//
// Maps a window-coordinate point to (byte offset, run index, visual line index)
// on the ONE shared measured Styled_Text_Layout used by both read-only labels
// and editable fields (docs/styled-text.md).
//
// Design invariants:
//   - Completely independent of selection state (read-only label selection and
//     editable Text_Session never influence geometry or hit results).
//   - Reports both caret placement (`offset`, `affinity`) and strict glyph-run
//     containment (`inside_run`, `char_offset`), so selection/caret code and
//     inline link/mention hit-testing and hover cursors (#342) share one path:
//       * Selection & caret: use `offset` (nearest grapheme boundary) and
//         `affinity` (bidi side).
//       * Inline links & mentions (#342): check `inside_run` (true only when
//         the point falls strictly inside a laid-out run's visual box) and
//         match `char_offset` against link byte ranges `[start, end)`, or
//         inspect `layout.runs[hit.run_index]` directly when calling
//         `styled_layout_hit_test_detail`.

import "core:unicode/utf8"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Text_Hit describes the result of hit-testing a point against a laid-out
// Styled_Text_Layout.
@(private = "package")
Text_Hit :: struct {
	// Nearest grapheme cluster byte boundary in layout.committed (for caret
	// placement, drag selection, Shift+click, and vertical arrow navigation).
	// Clamped to [0, len(layout.committed)].
	offset:      int,
	// Caret affinity at bidirectional boundaries when shaped.
	affinity:    Caret_Affinity,
	// Index into layout.runs of the hit run, or -1 if the line has no runs
	// (such as an empty paragraph or an empty layout).
	run_index:   int,
	// Index into layout.lines of the hit visual line, or -1 if the layout has
	// no lines.
	line_index:  int,
	// True only when the query point falls strictly inside a laid-out run's
	// painted box ([run_x, run_x + run.width) x [line_y, line_y + line.height))
	// rather than clamping to a margin, empty line, or past-the-end edge.
	inside_run:  bool,
	// Starting UTF-8 byte offset of the grapheme cluster directly under the
	// point when inside_run is true (never rounded past its trailing edge, so
	// clicking the right half of the last character of a link span [start, end)
	// still yields char_offset < end). Equal to offset when !inside_run.
	char_offset: int,
}

// label_build_styled_layout builds the measured Styled_Text_Layout for a
// read-only Label element, matching label_draw's resolved font size,
// horizontal/vertical alignment, and horizontal inset. Painting, hit-testing,
// selection, and keyboard navigation all call this helper so glyph placement
// and hit geometry always agree.
@(private = "package")
label_build_styled_layout :: proc(
	font: ^Font,
	frame: dagda.Frame,
	el: dagda.Resolved_Element,
	style: dagda.Label_Style,
	base_color: sdl.Color,
	sel_start := 0,
	sel_end := 0,
	allocator := context.allocator,
	has_hovered_link := false,
	hovered_action_id: dagda.Object_Id = 0,
	el_links: Maybe([]dagda.Resolved_Text_Link) = nil,
	el_images: Maybe([]dagda.Resolved_Inline_Image) = nil,
	pre_rich: Maybe(dagda.Styled_Text_Entry) = nil,
	scale_y: f32 = 1,
) -> Styled_Text_Layout {
	rich: dagda.Styled_Text_Entry
	has_rich: bool
	if pr, has_pr := pre_rich.?; has_pr {
		rich, has_rich = pr, true
	} else {
		rich, has_rich = dagda.styled_text_of(frame, el.info.id)
		if !has_rich {
			rich = {id = el.info.id}
		}
	}
	styled := dagda.label_style_is_set(style)
	default_px: f32 = 0
	if size, ok := dagda.label_style_font_size(style); ok {
		default_px = size * frame_canvas_scale(frame, el.zoomed)
	}
	default_align: dagda.Label_H_Align
	default_valign: dagda.Label_V_Align
	override_pad_x: Maybe(f32) = nil
	if has_rich {
		default_align = style.align.? or_else dagda.Label_H_Align.Left
		default_valign = dagda.Label_V_Align.Top
		if styled {
			default_valign = style.valign.? or_else (label_is_multiline(el.text) ? dagda.Label_V_Align.Top : dagda.Label_V_Align.Middle)
		}
	} else {
		multiline := label_is_multiline(el.text)
		default_align = style.align.? or_else (multiline ? dagda.Label_H_Align.Left : dagda.Label_H_Align.Center)
		default_valign = style.valign.? or_else (multiline ? dagda.Label_V_Align.Top : dagda.Label_V_Align.Middle)
	}
	// An explicit inset is the gap between the label's sides and its text on
	// both paths, so a label drawn in a named family (text_families) or with
	// styled runs keeps the inset a plain label has.
	if inset, ok := dagda.label_style_inset(style); ok {
		override_pad_x = inset * frame_canvas_scale(frame, el.zoomed)
	}
	return styled_text_layout_build(
		font,
		frame,
		el.bounds,
		el.text,
		rich,
		base_color,
		sel_start = sel_start,
		sel_end = sel_end,
		allocator = allocator,
		default_px = default_px,
		default_align = default_align,
		default_valign = default_valign,
		scale_y = scale_y,
		override_pad_x = override_pad_x,
		has_hovered_link = has_hovered_link,
		hovered_action_id = hovered_action_id,
		el_links = el_links,
		el_images = el_images,
		base_weight = style.weight.? or_else .Regular,
	)
}

// shaped_cluster_char_offset returns the starting byte offset of the cluster
// directly under local_x in line (relative to the run's left edge).
@(private = "file")
shaped_cluster_char_offset :: proc(line: ^Shaped_Line, local_x: f32) -> (byte_offset: int, ok: bool) {
	if line == nil || len(line.clusters) == 0 {
		return 0, false
	}
	for c in line.clusters {
		if local_x >= c.x0 && local_x < c.x1 {
			return c.start, true
		}
	}
	// Fallback for boundary/rounding edge: pick the nearest cluster by box distance.
	best_dist := max(f32)
	best_start := line.clusters[0].start
	for c in line.clusters {
		d: f32 = 0
		if local_x < c.x0 {
			d = c.x0 - local_x
		} else if local_x > c.x1 {
			d = local_x - c.x1
		}
		if d < best_dist {
			best_dist = d
			best_start = c.start
		}
	}
	return best_start, true
}

// text_hit_test_detail returns both the nearest caret boundary (offset,
// affinity) and the starting byte offset of the grapheme cluster directly
// under line_x (char_offset, with inside_run true when line_x falls strictly
// inside the painted line width [0, width)). Used by editable fields for
// double-click word selection and triple-click paragraph selection (#458).
@(private = "package")
text_hit_test_detail :: proc(
	font: ^Font,
	text: string,
	px: f32,
	style: Run_Face,
	line_x: f32,
) -> (offset: int, affinity: Caret_Affinity, char_offset: int, inside_run: bool) {
	if len(text) == 0 {
		return 0, .Auto, 0, false
	}
	if line := shape_line(font, text, px, style); line != nil {
		off, aff := shaped_hit_test(line, line_x)
		inside := line_x >= 0 && line_x < line.width
		char_off := off
		if inside {
			if c, ok := shaped_cluster_char_offset(line, line_x); ok {
				char_off = clamp(c, 0, max(len(text) - 1, 0))
			}
		}
		return off, aff, char_off, inside
	}

	// Unshaped fallback: walk grapheme clusters with per-cluster widths.
	left: f32 = 0
	hit_off := len(text)
	hit_found := false
	char_off := 0
	char_found := false
	last_cluster_start := 0
	it := utf8.decode_grapheme_iterator_make(text)
	for {
		cluster, g, ok := utf8.decode_grapheme_iterate(&it)
		if !ok {
			break
		}
		c_start := g.byte_index
		last_cluster_start = c_start
		adv := font_measure_width_face(font, cluster, px, style)
		if !hit_found && line_x < left + adv * 0.5 {
			hit_off = c_start
			hit_found = true
		}
		if !char_found && line_x >= left && line_x < left + adv {
			char_off = c_start
			char_found = true
		}
		left += adv
	}
	inside := line_x >= 0 && line_x < left
	if !inside {
		char_off = hit_off
	} else if !char_found {
		char_off = last_cluster_start
	}
	return hit_off, .Auto, char_off, inside
}

// styled_layout_hit_test_line_detail hit-tests target_rel_x (relative to
// layout.text_x) against visual line line_idx, returning the full Text_Hit
// (byte offset, bidi affinity, run index, visual line index, strict horizontal
// run containment, and cluster-start char_offset).
@(private = "package")
styled_layout_hit_test_line_detail :: proc(
	layout: ^Styled_Text_Layout,
	font: ^Font,
	line_idx: int,
	target_rel_x: f32,
) -> Text_Hit {
	if len(layout.lines) == 0 {
		return {run_index = -1, line_index = -1}
	}
	idx := clamp(line_idx, 0, len(layout.lines) - 1)
	line := layout.lines[idx]
	local_x := target_rel_x - line.origin_x

	// Find the run under or closest to local_x in visual order. At the shared
	// boundary between two adjacent runs, prefer the run whose half-open box
	// [run.x, run.x + run.width) strictly contains local_x.
	pick := -1
	best := max(f32)
	best_in_x := false
	for run, i in layout.runs[line.run_start:line.run_end] {
		d: f32 = 0
		if local_x < run.x {
			d = run.x - local_x
		} else if local_x > run.x + run.width {
			d = local_x - (run.x + run.width)
		}
		in_x := run.width > 0 && local_x >= run.x && local_x < run.x + run.width
		if d < best || (d == best && in_x && !best_in_x) {
			best, pick, best_in_x = d, line.run_start + i, in_x
		}
	}
	if pick < 0 {
		return {
			offset      = line.byte_start,
			run_index   = -1,
			line_index  = idx,
			inside_run  = false,
			char_offset = line.byte_start,
		}
	}
	run := layout.runs[pick]
	if run.is_preedit {
		off := clamp(layout.sel_start, line.byte_start, line.byte_end)
		return {
			offset      = off,
			run_index   = pick,
			line_index  = idx,
			inside_run  = false,
			char_offset = off,
		}
	}
	if run.is_image {
		run_local_x := local_x - run.x
		rtl := (run.level % 2) == 1
		in_right_half := run_local_x >= run.width * 0.5
		off := (in_right_half != rtl) ? run.byte_end : run.byte_start
		if line.soft_end && off >= line.byte_end && line.byte_end > line.byte_start {
			off = run.byte_start
		}
		return {
			offset      = off,
			affinity    = .Auto,
			run_index   = pick,
			line_index  = idx,
			inside_run  = best_in_x,
			char_offset = best_in_x ? run.byte_start : off,
		}
	}
	if sl := styled_run_line(font, line, run); sl != nil {
		run_local_x := local_x - run.x
		off, aff := shaped_hit_test(sl, run_local_x)
		hit := run.byte_start + clamp(off, 0, run.byte_end - run.byte_start)
		// The end of a soft-wrapped line is the start of the next one; keep a
		// hit on this line before its last cluster (usually the hanging space).
		if line.soft_end && hit >= line.byte_end && line.byte_end > line.byte_start {
			hit = dagda.prev_grapheme_boundary(layout.committed, line.byte_end)
		}
		char_off := hit
		if best_in_x {
			if rel_c, has_c := shaped_cluster_char_offset(sl, run_local_x); has_c {
				char_off = run.byte_start + clamp(rel_c, 0, max(run.byte_end - run.byte_start - 1, 0))
			}
		}
		return {
			offset      = hit,
			affinity    = aff,
			run_index   = pick,
			line_index  = idx,
			inside_run  = best_in_x,
			char_offset = char_off,
		}
	}

	// Unshaped fallback: walk grapheme clusters with per-cluster widths.
	seg := layout.committed[run.byte_start:run.byte_end]
	left := run.x
	hit_off := run.byte_end
	hit_found := false
	char_off := run.byte_start
	char_found := false
	last_cluster_start := run.byte_start
	it := utf8.decode_grapheme_iterator_make(seg)
	for {
		cluster, g, ok := utf8.decode_grapheme_iterate(&it)
		if !ok {
			break
		}
		c_start := run.byte_start + g.byte_index
		last_cluster_start = c_start
		adv := font_measure_width_face(font, cluster, run.px, run.style)
		if !hit_found && local_x < left + adv * 0.5 {
			hit_off = c_start
			hit_found = true
		}
		if !char_found && local_x >= left && local_x < left + adv {
			char_off = c_start
			char_found = true
		}
		left += adv
	}
	if line.soft_end && hit_off >= line.byte_end && line.byte_end > line.byte_start {
		hit_off = dagda.prev_grapheme_boundary(layout.committed, line.byte_end)
	}
	if !best_in_x {
		char_off = hit_off
	} else if !char_found {
		char_off = last_cluster_start
	}
	return {
		offset      = hit_off,
		affinity    = .Auto,
		run_index   = pick,
		line_index  = idx,
		inside_run  = best_in_x,
		char_offset = char_off,
	}
}

// styled_layout_hit_test_detail maps window coordinates (point_x, point_y)
// onto layout (scrolled by scroll_x, scroll_y), returning the full Text_Hit:
// nearest grapheme boundary byte offset, bidi affinity, run index, visual line
// index, strict glyph-run containment (`inside_run`), and `char_offset`.
//
// Independent of selection state; safe to call for editable fields, read-only
// labels, and inline link/mention hit-testing and hover cursors (#342).
@(private = "package")
styled_layout_hit_test_detail :: proc(
	layout: ^Styled_Text_Layout,
	font: ^Font,
	scroll_x, scroll_y: f32,
	point_x, point_y: f32,
) -> Text_Hit {
	if len(layout.lines) == 0 {
		return {run_index = -1, line_index = -1}
	}
	rel_y := point_y - (layout.first_line_y - scroll_y)
	line_idx := 0
	in_line_y := false
	if rel_y < 0 {
		line_idx = 0
		in_line_y = false
	} else {
		line_idx = len(layout.lines) - 1
		for line, i in layout.lines {
			if rel_y < line.y + line.height {
				line_idx = i
				in_line_y = rel_y >= line.y
				break
			}
		}
	}
	rel_x := point_x - (layout.text_x - scroll_x)
	hit := styled_layout_hit_test_line_detail(layout, font, line_idx, rel_x)
	if !in_line_y {
		hit.inside_run = false
		hit.char_offset = hit.offset
	}
	return hit
}

// text_hit_test_element builds the element's shared Styled_Text_Layout and
// hit-tests window coordinates (point_x, point_y) against it. Works uniformly
// for both read-only labels (is_editable = false) and editable fields
// (is_editable = true, passing the field's scroll offset and multiline flag).
//
// Returns ok = false when font is nil/unloaded or el.kind != .Label.
// Callers that also need to inspect layout.runs[hit.run_index] or
// layout.lines[hit.line_index] should build the layout once with
// label_build_styled_layout / styled_text_layout_build and call
// styled_layout_hit_test_detail directly.
@(private = "package")
text_hit_test_element :: proc(
	font: ^Font,
	frame: dagda.Frame,
	el: dagda.Resolved_Element,
	point_x, point_y: f32,
	scroll_x: f32 = 0,
	scroll_y: f32 = 0,
	is_editable := false,
	multiline := false,
	scale_y: f32 = 1,
) -> (hit: Text_Hit, ok: bool) {
	if font == nil || !font.loaded || el.kind != .Label {
		return {run_index = -1, line_index = -1}, false
	}
	if is_editable {
		rich, has_rich := dagda.styled_text_of(frame, el.info.id)
		if !has_rich {
			rich = {id = el.info.id}
		}
		valign: dagda.Label_V_Align = (has_rich || multiline) ? .Top : .Middle
		layout := styled_text_layout_build(
			font,
			frame,
			el.bounds,
			el.text,
			rich,
			LABEL_TEXT_COLOR,
			default_align = .Left,
			default_valign = valign, scale_y = scale_y,
		)
		defer styled_text_layout_destroy(&layout)
		return styled_layout_hit_test_detail(&layout, font, scroll_x, scroll_y, point_x, point_y), true
	}
	style := dagda.label_style_of(frame, el.info.id)
	layout := label_build_styled_layout(font, frame, el, style, LABEL_TEXT_COLOR, scale_y = scale_y)
	defer styled_text_layout_destroy(&layout)
	return styled_layout_hit_test_detail(&layout, font, scroll_x, scroll_y, point_x, point_y), true
}
