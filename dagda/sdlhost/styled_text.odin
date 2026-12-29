package sdlhost

import "core:math"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Typing_Style_Entry binds an optional insertion style override to an
// editable Label element ID (for example after toggling Bold at an empty
// caret or in an empty field). Borrowed for the run like App.styled_texts
// and App.field_editing_colors: keep the backing array valid until
// sdlhost.run returns, and refresh entries only from the host-thread builder.
// Applied only at a collapsed caret; ignored over a non-empty selection.
//
// style.font_family (#219): nil inherits the family of the surrounding text,
// as the other fields do; a name picks that family; an explicitly empty (or
// blank) string asks for the element's default family (App.text_families),
// or the UI font when it has none, for example after choosing "Default"
// from a family dropdown at the end of a run in another family. (A blank
// family in a span, by contrast, is no style and is dropped.)
Typing_Style_Entry :: struct {
	id:    dagda.Object_Id,
	style: dagda.Text_Style,
}

@(private = "package")
typing_style_of :: proc(entries: []Typing_Style_Entry, id: dagda.Object_Id) -> Maybe(dagda.Text_Style) {
	for entry in entries {
		if entry.id == id {
			return entry.style
		}
	}
	return nil
}

// host_resolve_styled_texts rebuilds the frame's validated styled-text table
// from App.styled_texts and App.typing_styles. For each Label element present
// in the frame (editable or read-only), it filters spans to valid
// grapheme-aligned committed UTF-8 ranges and filters paragraph alignments to
// valid hard-break paragraph indices. First valid entry wins for a repeated
// element ID. Returns false on allocation failure so host_rebuild_frame
// propagates the error cleanly.
@(private = "package")
host_resolve_styled_texts :: proc(h: ^Host) -> bool {
	clear(&h.styled_texts)
	clear(&h.styled_text_spans)
	clear(&h.styled_text_aligns)
	clear(&h.paragraph_indents)
	clear(&h.paragraph_tabs)
	clear(&h.tab_stops)
	clear(&h.paragraph_spacings)
	clear(&h.text_edit.typing_styles)
	clear(&h.text_families)
	h.frame.styled_texts = nil
	h.frame.paragraph_indents = nil
	h.frame.paragraph_spacings = nil
	h.frame.text_families = nil
	h.frame.wrap_text_targets = h.app.wrap_text_targets
	h.font.registered = h.app.font_families

	// Default families (#219): the first entry for a Label wins; a blank
	// family is no entry. Each family is looked up (and its files opened)
	// here, before layout, so the faces exist when text is measured.
	family_outer: for entry in h.app.text_families {
		name := dagda.text_family_trim(entry.family)
		if len(name) == 0 {
			continue
		}
		for seen in h.text_families {
			if seen.id == entry.id {
				continue family_outer
			}
		}
		el, found := host_find_element(h, entry.id)
		if !found || el.kind != .Label || el.window_overlay {
			continue
		}
		_ = font_family_index(&h.font, name)
		prev_f := len(h.text_families)
		f_cnt, f_err := append(&h.text_families, dagda.Text_Family_Entry{id = entry.id, family = name})
		if f_err != nil || f_cnt != 1 || len(h.text_families) != prev_f + 1 {
			clear(&h.text_families)
			return false
		}
	}
	h.frame.text_families = h.text_families[:]

	for entry in h.app.typing_styles {
		if typing_style_of(h.text_edit.typing_styles[:], entry.id) != nil {
			continue
		}
		el, found := host_find_element(h, entry.id)
		if !found || el.kind != .Label || el.window_overlay {
			continue
		}
		san := dagda.text_style_sanitize(entry.style)
		// An explicitly blank family means "the element's default family"
		// here (see Typing_Style_Entry); keep it as "" rather than nil.
		requests_default := false
		if raw, has := entry.style.font_family.?; has && len(dagda.text_family_trim(raw)) == 0 {
			san.font_family = ""
			requests_default = true
		}
		if !dagda.text_style_is_set(san) && !requests_default {
			continue
		}
		if fam, has_fam := dagda.text_style_font_family(san); has_fam {
			_ = font_family_index(&h.font, fam)
		}
		prev_t := len(h.text_edit.typing_styles)
		t_cnt, t_err := append(&h.text_edit.typing_styles, Typing_Style_Entry{id = entry.id, style = san})
		if t_err != nil || t_cnt != 1 || len(h.text_edit.typing_styles) != prev_t + 1 {
			clear(&h.text_edit.typing_styles)
			return false
		}
	}

	if len(h.app.styled_texts) == 0 && len(h.app.paragraph_indents) == 0 && len(h.app.paragraph_tab_stops) == 0 && len(h.app.paragraph_spacings) == 0 && len(h.text_edit.typing_styles) == 0 && len(h.app.wrap_text_targets) == 0 && len(h.text_families) == 0 && len(h.frame.text_links) == 0 && len(h.frame.inline_images) == 0 {
		clear(&h.inline_text.styled_index)
		paragraph_cache_clear(&h.font.paragraph_cache)
		return true
	}

	// Paragraph indents (#263): validated against the element's current
	// paragraph count and resolved into the frame table. Geometry is
	// read from this table at every layout, so an indent-only update at
	// the same text revision takes effect on the next rebuild.
	for e in h.app.paragraph_indents {
		if !dagda.paragraph_indent_valid(e) {
			continue
		}
		el, found := host_find_element(h, e.id)
		if !found || el.kind != .Label || el.window_overlay || e.paragraph >= text_edit_line_count(el.text) {
			continue
		}
		prev_len := len(h.paragraph_indents)
		count, alloc_err := append(&h.paragraph_indents, e)
		if alloc_err != nil || count != 1 || len(h.paragraph_indents) != prev_len + 1 {
			clear(&h.paragraph_indents)
	clear(&h.paragraph_tabs)
	clear(&h.tab_stops)
			return false
		}
	}
	h.frame.paragraph_indents = h.paragraph_indents[:]

	// Line and paragraph spacing (#323): validated like indents.
	for e in h.app.paragraph_spacings {
		if !dagda.paragraph_spacing_valid(e) {
			continue
		}
		el, found := host_find_element(h, e.id)
		if !found || el.kind != .Label || el.window_overlay || e.paragraph >= text_edit_line_count(el.text) {
			continue
		}
		prev_len := len(h.paragraph_spacings)
		count, alloc_err := append(&h.paragraph_spacings, e)
		if alloc_err != nil || count != 1 || len(h.paragraph_spacings) != prev_len + 1 {
			clear(&h.paragraph_spacings)
			return false
		}
	}
	h.frame.paragraph_spacings = h.paragraph_spacings[:]

	// Paragraph tab stops (#263 part 2): validated like indents. Stop
	// slices are materialized only after every append finishes, so a
	// later paragraph cannot invalidate an earlier one's stops by
	// growing the shared storage.
	Pending_Tabs :: struct {
		id:               dagda.Object_Id,
		paragraph:        int,
		stop_start:       int,
		stop_count:       int,
		default_interval: f32,
	}
	pending_tabs: [dynamic]Pending_Tabs
	defer delete(pending_tabs)
	for e in h.app.paragraph_tab_stops {
		if !dagda.tab_stop_valid(e) {
			continue
		}
		el, found := host_find_element(h, e.id)
		if !found || el.kind != .Label || el.window_overlay || e.paragraph >= text_edit_line_count(el.text) {
			continue
		}
		stop_start := len(h.tab_stops)
		failed := false
		for st in e.stops {
			prev_len := len(h.tab_stops)
			count, alloc_err := append(&h.tab_stops, st)
			if alloc_err != nil || count != 1 || len(h.tab_stops) != prev_len + 1 {
				failed = true
				break
			}
		}
		if failed {
			clear(&h.paragraph_tabs)
			clear(&h.tab_stops)
			return false
		}
		prev_len := len(pending_tabs)
		count, alloc_err := append(&pending_tabs, Pending_Tabs{
			id = e.id, paragraph = e.paragraph,
			stop_start = stop_start, stop_count = len(h.tab_stops) - stop_start,
			default_interval = e.default_interval,
		})
		if alloc_err != nil || count != 1 || len(pending_tabs) != prev_len + 1 {
			clear(&h.paragraph_tabs)
			clear(&h.tab_stops)
			return false
		}
	}
	for p in pending_tabs {
		stops := p.stop_count > 0 ? h.tab_stops[p.stop_start:p.stop_start + p.stop_count] : nil
		prev_len := len(h.paragraph_tabs)
		count, alloc_err := append(&h.paragraph_tabs, dagda.Paragraph_Tabs{
			id = p.id, paragraph = p.paragraph, stops = stops,
			default_interval = p.default_interval,
		})
		if alloc_err != nil || count != 1 || len(h.paragraph_tabs) != prev_len + 1 {
			clear(&h.paragraph_tabs)
			clear(&h.tab_stops)
			return false
		}
	}
	h.frame.paragraph_tabs = h.paragraph_tabs[:]

	Pending_Entry :: struct {
		id:          dagda.Object_Id,
		span_start:  int,
		span_count:  int,
		align_start: int,
		align_count: int,
	}
	pending: [dynamic]Pending_Entry
	defer delete(pending)
	seen_pending := make(map[dagda.Object_Id]struct{}, len(h.app.styled_texts) + len(h.frame.text_links) + len(h.frame.inline_images), context.temp_allocator)
	defer delete(seen_pending)

	outer: for entry in h.app.styled_texts {
		if entry.id in seen_pending {
			continue outer
		}
		el, found := host_find_element(h, entry.id)
		if !found || el.kind != .Label || el.window_overlay {
			continue
		}
		span_start := len(h.styled_text_spans)
		for span in entry.spans {
			if !dagda.text_style_span_valid(el.text, span) {
				continue
			}
			sanitized := dagda.Text_Style_Span{
				start = span.start,
				end   = span.end,
				style = dagda.text_style_sanitize(span.style),
			}
			if fam, has_fam := dagda.text_style_font_family(sanitized.style); has_fam {
				_ = font_family_index(&h.font, fam)
			}
			prev_len := len(h.styled_text_spans)
			count, alloc_err := append(&h.styled_text_spans, sanitized)
			if alloc_err != nil || count != 1 || len(h.styled_text_spans) != prev_len + 1 {
				clear(&h.styled_texts)
				clear(&h.styled_text_spans)
				clear(&h.styled_text_aligns)
				return false
			}
		}
		span_count := len(h.styled_text_spans) - span_start

		para_count := text_edit_line_count(el.text)
		align_start := len(h.styled_text_aligns)
		for pa in entry.paragraph_aligns {
			if pa.paragraph < 0 || pa.paragraph >= para_count || !dagda.label_h_align_valid(pa.align) {
				continue
			}
			prev_len := len(h.styled_text_aligns)
			count, alloc_err := append(&h.styled_text_aligns, pa)
			if alloc_err != nil || count != 1 || len(h.styled_text_aligns) != prev_len + 1 {
				clear(&h.styled_texts)
				clear(&h.styled_text_spans)
				clear(&h.styled_text_aligns)
				return false
			}
		}
		align_count := len(h.styled_text_aligns) - align_start

		if span_count == 0 && align_count == 0 && !dagda.text_wraps(h.frame, entry.id) && typing_style_of(h.text_edit.typing_styles[:], entry.id) == nil && len(dagda.text_family_of(h.frame, entry.id)) == 0 {
			continue
		}
		prev_p := len(pending)
		p_count, p_err := append(&pending, Pending_Entry{
			id          = entry.id,
			span_start  = span_start,
			span_count  = span_count,
			align_start = align_start,
			align_count = align_count,
		})
		if p_err != nil || p_count != 1 || len(pending) != prev_p + 1 {
			clear(&h.styled_texts)
			clear(&h.styled_text_spans)
			clear(&h.styled_text_aligns)
			return false
		}
		seen_pending[entry.id] = {}
	}

	// Ensure fields with a typing_style but no spans/alignments still resolve
	// a Styled_Text_Entry so empty-field preedit uses the styled layout path.
	for ts in h.text_edit.typing_styles {
		if ts.id in seen_pending {
			continue
		}
		prev_p := len(pending)
		p_count, p_err := append(&pending, Pending_Entry{id = ts.id})
		if p_err != nil || p_count != 1 || len(pending) != prev_p + 1 {
			clear(&h.styled_texts)
			clear(&h.styled_text_spans)
			clear(&h.styled_text_aligns)
			return false
		}
		seen_pending[ts.id] = {}
	}

	// Labels with a default family use the styled layout even without spans.
	for tf in h.text_families {
		if tf.id in seen_pending {
			continue
		}
		prev_p := len(pending)
		p_count, p_err := append(&pending, Pending_Entry{id = tf.id})
		if p_err != nil || p_count != 1 || len(pending) != prev_p + 1 {
			clear(&h.styled_texts)
			clear(&h.styled_text_spans)
			clear(&h.styled_text_aligns)
			return false
		}
		seen_pending[tf.id] = {}
	}

	// Wrapped labels use the styled layout even without spans or alignments.
	for id in h.app.wrap_text_targets {
		if id in seen_pending {
			continue
		}
		el, found := host_find_element(h, id)
		if !found || el.kind != .Label || el.window_overlay {
			continue
		}
		prev_p := len(pending)
		p_count, p_err := append(&pending, Pending_Entry{id = id})
		if p_err != nil || p_count != 1 || len(pending) != prev_p + 1 {
			clear(&h.styled_texts)
			clear(&h.styled_text_spans)
			clear(&h.styled_text_aligns)
			return false
		}
		seen_pending[id] = {}
	}

	// An element with indents, tab stops, links, or inline images but no
	// styled entry still needs the styled layout: synthesize an empty entry
	// for it (spans stay empty, so all existing has_styled gating applies
	// unchanged).
	synth_ids := make([dynamic]dagda.Object_Id, 0, len(h.paragraph_indents) + len(h.paragraph_tabs) + len(h.paragraph_spacings) + len(h.frame.text_links) + len(h.frame.inline_images), context.temp_allocator)
	defer delete(synth_ids)
	for e in h.paragraph_indents {
		append(&synth_ids, e.id)
	}
	for e in h.paragraph_spacings {
		append(&synth_ids, e.id)
	}
	for e in h.paragraph_tabs {
		append(&synth_ids, e.id)
	}
	for link in h.frame.text_links {
		append(&synth_ids, link.id)
	}
	for img in h.frame.inline_images {
		append(&synth_ids, img.id)
	}
	for synth_id in synth_ids {
		if synth_id in seen_pending {
			continue
		}
		prev_p := len(pending)
		p_count, p_err := append(&pending, Pending_Entry{id = synth_id})
		if p_err != nil || p_count != 1 || len(pending) != prev_p + 1 {
			clear(&h.styled_texts)
			clear(&h.styled_text_spans)
			clear(&h.styled_text_aligns)
			clear(&h.paragraph_indents)
			clear(&h.paragraph_tabs)
			clear(&h.tab_stops)
			return false
		}
		seen_pending[synth_id] = {}
	}

	// Materialize slices after all span/align appends finish so backing pointers are stable.
	for p in pending {
		spans := p.span_count > 0 ? h.styled_text_spans[p.span_start:p.span_start + p.span_count] : nil
		aligns := p.align_count > 0 ? h.styled_text_aligns[p.align_start:p.align_start + p.align_count] : nil
		prev_len := len(h.styled_texts)
		count, alloc_err := append(&h.styled_texts, dagda.Styled_Text_Entry{
			id               = p.id,
			spans            = spans,
			paragraph_aligns = aligns,
		})
		if alloc_err != nil || count != 1 || len(h.styled_texts) != prev_len + 1 {
			clear(&h.styled_texts)
			clear(&h.styled_text_spans)
			clear(&h.styled_text_aligns)
			return false
		}
	}
	h.frame.styled_texts = h.styled_texts[:]
	clear(&h.inline_text.styled_index)
	if len(h.styled_texts) > 8 {
		for entry, idx in h.styled_texts {
			h.inline_text.styled_index[entry.id] = idx
		}
	}
	paragraph_cache_prune(&h.font.paragraph_cache, h.frame)
	return true
}

@(private = "package")
Resolved_Run_Style :: struct {
	px:            f32,
	style:         Run_Face,
	underline:     bool,
	color:         sdl.Color,
	has_color:     bool,
	strikethrough: bool,
}

@(private = "package")
Styled_Run :: struct {
	byte_start:        int,
	byte_end:          int,
	x:                 f32, // relative to line.origin_x
	width:             f32,
	px:                f32,
	ascender:          f32,
	style:             Run_Face,
	underline:         bool,
	color:             sdl.Color,
	is_preedit:        bool,
	preedit_use_color: bool,
	// Bytes [disp_start, disp_end) of the line's display text (the hard line
	// with any preedit spliced in), which is one UAX #9 paragraph; level is
	// the run's embedding level (runs are split where it changes).
	disp_start:        int,
	disp_end:          int,
	level:             u8,
	strikethrough:     bool,
	is_image:          bool,
	image_id:          u64,
	image_w:           f32,
	image_h:           f32,
	// A justified space (#323): width is wider than the shaped advance, and
	// styled_run_line stretches the cluster over it.
	stretched:         bool,
}

@(private = "package")
Styled_Line :: struct {
	paragraph:   int,
	byte_start:  int,
	byte_end:    int,
	run_start:   int,
	run_end:     int,
	y:           f32,
	height:      f32,
	max_px:      f32,
	ascender:    f32,
	width:       f32,
	origin_x:    f32, // relative to layout.text_x
	has_preedit: bool,
	display:     string, // the line's paragraph text (see Styled_Run)
	// The paragraph continues on the next line (a soft wrap, see
	// App.wrap_text_targets): byte_end is that line's byte_start, not a '\n'.
	soft_end:    bool,
}

@(private = "package")
Styled_Text_Layout :: struct {
	text_x:              f32,
	first_line_y:        f32,
	base_px:             f32,
	view_w:              f32,
	view_h:              f32,
	total_height:        f32,
	min_x:               f32,
	max_x:               f32,
	lines:               [dynamic]Styled_Line,
	runs:                [dynamic]Styled_Run,
	committed:           string,
	preedit:             string,
	composing:           bool,
	sel_start:           int,
	sel_end:             int,
	preedit_caret_bytes: int,
	zoomed:              bool,
	pre_display:         string, // owned display text of the preedit line
	allocator:           mem.Allocator,
	// The element's validated spans (borrowed from the frame), for the
	// highlights painted behind the runs (#291). Highlights never change
	// the layout, so they are resolved only when painting.
	spans:               []dagda.Text_Style_Span,
	// Inline links, entities, and image runs (#342), borrowed from the frame.
	element_id:          dagda.Object_Id,
	links:               []dagda.Resolved_Text_Link,
	inline_images:       []dagda.Resolved_Inline_Image,
	has_hovered_link:    bool,
	hovered_action_id:   dagda.Object_Id,
	device_baseline:     bool,
	optical_cap_height:  f32, // logical height of the tallest fitted cap
	// The element's base weight (Label_Style.weight): runs that no span
	// makes bold are measured and painted at it (styled_run_face).
	base_weight:         dagda.Font_Weight,
}

@(private = "package")
styled_text_layout_destroy :: proc(layout: ^Styled_Text_Layout) {
	delete(layout.lines)
	delete(layout.runs)
	if len(layout.pre_display) > 0 {
		delete(layout.pre_display, layout.allocator)
	}
	layout^ = {}
}

// styled_run_line returns the shaped layout of a run: its display bytes
// shaped with the line's paragraph context (nil without a shaper).
@(private = "package")
styled_run_line :: proc(font: ^Font, line: Styled_Line, run: Styled_Run) -> ^Shaped_Line {
	if run.is_image || len(line.display) == 0 || run.disp_end <= run.disp_start {
		return nil
	}
	sl := shape_line_range(font, line.display, run.disp_start, run.disp_end, run.px, run.style)
	if run.stretched && sl != nil && run.width > sl.width {
		return shaped_line_stretched(font, sl, run.width)
	}
	return sl
}

// styled_line_bidi lays out the runs [run_start:] of one line bidirectionally:
// levels are resolved over display (the whole line, one paragraph), runs are
// split where the level changes (on cluster boundaries), measured with
// paragraph-context shaping, and placed in visual order (UAX #9 L2). to_disp
// maps a run's own bytes to display bytes. Returns the line width. Without a
// shaper or memory, runs keep their logical left-to-right placement.
//
// A soft-wrapped paragraph calls this once per visual line with that line's
// display bytes [line_from, line_to) and only its runs: levels are still
// resolved over the whole display (the paragraph), and the line rules (L1,
// L2) apply to the visual line alone.
@(private = "file")
styled_line_bidi :: proc(layout: ^Styled_Text_Layout, font: ^Font, display: string, run_start: int, line_start, pre_at, pre_len, sel_end: int, has_pre: bool, fallback_w: f32, line_from := 0, line_to := -1) -> (width: f32, para: u8) {
	runs := layout.runs[run_start:]
	styled_runs_set_display(runs, line_start, pre_at, pre_len, sel_end, has_pre)
	if shaper_get(font) == nil || len(display) == 0 || len(runs) == 0 {
		return fallback_w, 0
	}
	n := utf8.rune_count_in_string(display)
	runes, e1 := make([]rune, n, context.temp_allocator)
	orig, e2 := make([]dagda.Bidi_Class, n, context.temp_allocator)
	classes, e3 := make([]dagda.Bidi_Class, n, context.temp_allocator)
	levels, e4 := make([]u8, n, context.temp_allocator)
	defer {
		delete(runes, context.temp_allocator)
		delete(orig, context.temp_allocator)
		delete(classes, context.temp_allocator)
		delete(levels, context.temp_allocator)
	}
	if e1 != nil || e2 != nil || e3 != nil || e4 != nil {
		return fallback_w, 0
	}
	{
		k := 0
		for r in display {
			runes[k] = r
			k += 1
		}
	}
	resolved, ok := dagda.bidi_resolve(runes, .Auto, orig, classes, levels)
	if !ok {
		return fallback_w, 0
	}
	para = resolved
	cp_from := utf8.rune_count_in_string(display[:clamp(line_from, 0, len(display))])
	cp_to := line_to < 0 ? n : utf8.rune_count_in_string(display[:clamp(line_to, 0, len(display))])
	dagda.bidi_line_levels(orig, levels, cp_from, cp_to, para)
	return styled_line_bidi_place(layout, font, display, run_start, levels, para, fallback_w), para
}

// styled_runs_set_display sets each run's display byte range from its own
// bytes: committed runs shift past a spliced preedit; the preedit run covers
// the preedit. Idempotent.
@(private = "file")
styled_runs_set_display :: proc(runs: []Styled_Run, line_start, pre_at, pre_len, sel_end: int, has_pre: bool) {
	for &run in runs {
		switch {
		case run.is_preedit:
			run.disp_start, run.disp_end = pre_at, pre_at + pre_len
		case has_pre && run.byte_start >= sel_end:
			d := pre_at + pre_len - sel_end
			run.disp_start, run.disp_end = run.byte_start + d, run.byte_end + d
		case:
			run.disp_start, run.disp_end = run.byte_start - line_start, run.byte_end - line_start
		}
	}
}

// styled_line_bidi_place splits runs [run_start:] where the resolved level
// changes (on grapheme boundaries), measures the pieces with paragraph-context
// shaping and places them in visual order. levels are per code point of
// display, with the line rules already applied.
@(private = "file")
styled_line_bidi_place :: proc(layout: ^Styled_Text_Layout, font: ^Font, display: string, run_start: int, levels: []u8, para: u8, fallback_w: f32) -> f32 {
	runs := layout.runs[run_start:]
	byte_level, e5 := make([]u8, len(display), context.temp_allocator)
	pieces, e6 := make([dynamic]Styled_Run, 0, len(runs) + 4, context.temp_allocator)
	defer {
		delete(byte_level, context.temp_allocator)
		delete(pieces)
	}
	if e5 != nil || e6 != nil {
		return fallback_w
	}

	{
		// Bytes actually consumed per code point (invalid UTF-8 decodes as
		// U+FFFD from one byte, whose encoded size would be 3).
		k := 0
		for i := 0; i < len(display); {
			_, size := utf8.decode_rune_in_string(display[i:])
			size = max(size, 1)
			for b in i ..< min(i + size, len(display)) {
				byte_level[b] = levels[k]
			}
			i += size
			k += 1
		}
	}
	// Split at level changes on grapheme boundaries.
	for run in runs {
		piece := run
		piece.level = byte_level[clamp(run.disp_start, 0, len(display) - 1)] if run.disp_start < len(display) else u8(para)
		if run.is_image {
			if _, err := append(&pieces, piece); err != nil {
				return fallback_w
			}
			continue
		}
		seg := display[run.disp_start:run.disp_end]
		it := utf8.decode_grapheme_iterator_make(seg)
		prev_tab := false
		for {
			cluster, g, more := utf8.decode_grapheme_iterate(&it)
			if !more {
				break
			}
			at := run.disp_start + g.byte_index
			is_tab := cluster == "\t"
			if at > piece.disp_start && (is_tab || prev_tab) {
				// Isolate every tab as its own piece so tab stops can
				// reposition it after placement.
				cut := piece
				cut.disp_end = at
				cut.byte_end = cut.byte_start + (at - cut.disp_start)
				if _, err := append(&pieces, cut); err != nil {
					return fallback_w
				}
				piece.byte_start = cut.byte_end
				piece.disp_start = at
			}
			prev_tab = is_tab
			lv := byte_level[at]
			if at > piece.disp_start && lv != piece.level {
				cut := piece
				cut.disp_end = at
				cut.byte_end = cut.byte_start + (at - cut.disp_start)
				if _, err := append(&pieces, cut); err != nil {
					return fallback_w
				}
				piece.byte_start = cut.byte_end
				piece.disp_start = at
				piece.level = lv
			}
		}
		if _, err := append(&pieces, piece); err != nil {
			return fallback_w
		}
	}
	// Widths from paragraph-context shaping; then L2 over the pieces.
	piece_levels, e7 := make([]u8, len(pieces), context.temp_allocator)
	order, e8 := make([]int, len(pieces), context.temp_allocator)
	defer {
		delete(piece_levels, context.temp_allocator)
		delete(order, context.temp_allocator)
	}
	if e7 != nil || e8 != nil {
		return fallback_w
	}
	for &pc, i in pieces {
		if !pc.is_image {
			if sl := shape_line_range(font, display, pc.disp_start, pc.disp_end, pc.px, pc.style); sl != nil {
				pc.width = sl.width
			}
		}
		piece_levels[i] = pc.level
	}
	// Kerning across the preedit's edges. Shaped apart, a preedit piece
	// loses the pair adjustment its characters get with their neighbours
	// once committed (one run), so the caret and the glyphs after it would
	// jump on commit. Where a preedit piece and the committed piece beside
	// it share a face and run left to right, the left piece's width is the
	// pair shaped together less the right piece.
	for i in 0 ..< len(pieces) - 1 {
		a, b := &pieces[i], &pieces[i + 1]
		if a.is_preedit == b.is_preedit || a.is_image || b.is_image || a.disp_end != b.disp_start ||
		   a.level % 2 != 0 || b.level % 2 != 0 || a.px != b.px || a.style != b.style {
			continue
		}
		if joint := shape_line_range(font, display, a.disp_start, b.disp_end, a.px, a.style); joint != nil {
			a.width = joint.width - b.width
		}
	}
	visual := dagda.bidi_visual_order(piece_levels, order)
	pen: f32 = 0
	for i in visual {
		pieces[i].x = pen
		pen += pieces[i].width
	}
	// Replace the line's runs (logical order kept in the array). Reserve
	// first, so a failed growth leaves the logical layout untouched.
	if err := reserve(&layout.runs, run_start + len(pieces)); err != nil || cap(layout.runs) < run_start + len(pieces) {
		return fallback_w
	}
	resize(&layout.runs, run_start + len(pieces))
	copy(layout.runs[run_start:], pieces[:])
	return pen
}

// --- Tab stops (#263 part 2) -------------------------------------------------
//
// Tab positions are logical points from the inline-start edge of the
// paragraph's indented line box (the right edge for RTL), converted to
// layout pixels like span font sizes. A tab advances to the next stop:
// explicit stops first (the one with the smallest positive advance),
// then the default-interval grid. Alignment positions the following
// field: Left starts it at the stop, Center centers it, Right ends it,
// Decimal puts its decimal separator (the stop's decimal rune, '.' by
// default) at the stop; a field without the separator aligns by its
// end, like Right. With no usable stop the tab keeps its shaped width.

@(private = "file")
Tab_Stop_Px :: struct {
	position: f32, // start-coordinate pixels
	align:    dagda.Tab_Stop_Align,
	decimal:  rune,
}

// tab_field_start returns where a field's inline-start edge lands, in
// start coordinates (distance from the paragraph's inline-start edge:
// the left edge for LTR, the right edge for RTL), for a field of width
// fw whose decimal prefix is prefix wide.
@(private = "file")
tab_field_start :: proc(stop: Tab_Stop_Px, fw, prefix: f32) -> f32 {
	switch stop.align {
	case .Left:
		return stop.position
	case .Center:
		return stop.position - fw / 2
	case .Right:
		return stop.position - fw
	case .Decimal:
		return stop.position - prefix
	}
	return stop.position
}

@(private = "file")
tab_context_make :: proc(tabs: dagda.Paragraph_Tabs, canvas_scale: f32, rtl: bool, first_ind, rest_ind, view_w: f32) -> Tab_Context {
	stops := make([dynamic]Tab_Stop_Px, 0, len(tabs.stops), context.temp_allocator)
	for st in tabs.stops {
		append(&stops, Tab_Stop_Px{position = st.position * canvas_scale, align = st.align, decimal = st.decimal})
	}
	return {stops = stops[:], default_px = tabs.default_interval * canvas_scale, rtl = rtl, first_ind = first_ind, rest_ind = rest_ind, view_w = view_w}
}

// tab_pick returns the advance to the FIRST eligible stop in
// position order (stops sorted ascending by position, input order
// kept among equals): the first stop whose field would start after
// the current pen, so a later stop can never leapfrog an earlier
// eligible one. A stop whose aligned field would start at or before
// the pen (overlapping the prefix) is not eligible. When no explicit
// stop is eligible, the default-interval grid is tried.
@(private = "file")
tab_pick :: proc(stops: []Tab_Stop_Px, prefixes: []f32, default_px, pen_start, fw: f32) -> (tab_w: f32, ok: bool) {
	ordered := make([dynamic]int, 0, len(stops), context.temp_allocator)
	defer delete(ordered)
	for i in 0 ..< len(stops) {
		append(&ordered, i)
	}
	for i in 1 ..< len(ordered) {
		for j := i; j > 0 && stops[ordered[j - 1]].position > stops[ordered[j]].position; j -= 1 {
			ordered[j - 1], ordered[j] = ordered[j], ordered[j - 1]
		}
	}
	for idx in ordered {
		stop := stops[idx]
		prefix := stop.align == .Decimal ? prefixes[idx] : fw
		if w := tab_field_start(stop, fw, prefix) - pen_start; w > 0.01 {
			return w, true
		}
	}
	if default_px > 0 {
		k := int(pen_start / default_px) + 1
		for tries in 0 ..< 3 {
			stop := Tab_Stop_Px{position = f32(k + tries) * default_px, align = .Left}
			if w := tab_field_start(stop, fw, fw) - pen_start; w > 0.01 {
				return w, true
			}
		}
	}
	return 0, false
}

@(private = "file")
tab_piece :: proc(layout: ^Styled_Text_Layout, run: Styled_Run) -> bool {
	return !run.is_preedit && run.byte_end - run.byte_start == 1 && layout.committed[run.byte_start:run.byte_end] == "\t"
}

// styled_piece_text returns a piece's text from the right source: a
// preedit piece's byte range indexes layout.preedit, never
// layout.committed (slicing the committed text with preedit-local
// ranges panics when the composition is longer than the field).
@(private = "file")
styled_piece_text :: proc(layout: ^Styled_Text_Layout, run: Styled_Run) -> string {
	if run.is_preedit {
		lo := clamp(run.byte_start, 0, len(layout.preedit))
		hi := clamp(run.byte_end, lo, len(layout.preedit))
		return layout.preedit[lo:hi]
	}
	lo := clamp(run.byte_start, 0, len(layout.committed))
	hi := clamp(run.byte_end, lo, len(layout.committed))
	return layout.committed[lo:hi]
}

@(private = "file")
prefix_for_runs :: proc(layout: ^Styled_Text_Layout, font: ^Font, from, to: int, want: rune) -> (f32, bool) {
	prefix: f32 = 0
	for oj in from ..< to {
		fr := layout.runs[oj]
		text := styled_piece_text(layout, fr)
		for r, bi in text {
			if r == want {
				if sl := shape_line_range(font, text, 0, bi, fr.px, fr.style); sl != nil {
					return prefix + sl.width, true
				}
				return prefix + fr.width, true
			}
		}
		prefix += fr.width
	}
	return prefix, false
}

// styled_apply_tabs repositions the tab pieces of one laid-out line
// (layout.runs[run_start:run_end], x in visual order relative to the
// line origin) and returns the new line width. indent is the line's
// start indent (first-line or rest), already in layout pixels.
@(private = "file")
styled_apply_tabs :: proc(layout: ^Styled_Text_Layout, font: ^Font, run_start, run_end: int, tabs: dagda.Paragraph_Tabs, canvas_scale: f32, rtl: bool, view_w, indent: f32) -> f32 {
	box_w := max(view_w - indent, 0)
	stops := make([dynamic]Tab_Stop_Px, 0, len(tabs.stops), context.temp_allocator)
	defer delete(stops)
	for st in tabs.stops {
		append(&stops, Tab_Stop_Px{position = st.position * canvas_scale, align = st.align, decimal = st.decimal})
	}
	default_px := tabs.default_interval * canvas_scale

	// Walk the pieces in LOGICAL order (the runs array keeps it), tracking
	// the pen in start coordinates (distance consumed from inline-start).
	// A tab's field is the following logical pieces; growing the tab
	// shifts them in reading direction: right for LTR, left for RTL.
	pen_start: f32 = 0
	for oi in run_start ..< run_end {
		run := &layout.runs[oi]
		if !tab_piece(layout, run^) {
			pen_start += run.width
			continue
		}
		field_end := oi + 1
		fw: f32 = 0
		for field_end < run_end && !tab_piece(layout, layout.runs[field_end]) {
			fw += layout.runs[field_end].width
			field_end += 1
		}
		prefixes := make([]f32, len(stops), context.temp_allocator)
		defer delete(prefixes, context.temp_allocator)
		for stop, i in stops {
			prefixes[i] = fw
			if stop.align == .Decimal {
				want := stop.decimal != 0 ? stop.decimal : '.'
				// prefix_for walks logical pieces from oi+1; give it an
				// identity index range over the runs array.
				if pfx, found := prefix_for_runs(layout, font, oi + 1, field_end, want); found {
					prefixes[i] = pfx
				}
			}
		}
		best, picked := tab_pick(stops[:], prefixes, default_px, pen_start, fw)
		if !picked {
			pen_start += run.width
			continue
		}
		delta := best - run.width
		run.width = best
		if rtl {
			run.x -= delta
			for oj in oi + 1 ..< run_end {
				layout.runs[oj].x -= delta
			}
		} else {
			for oj in oi + 1 ..< run_end {
				layout.runs[oj].x += delta
			}
		}
		pen_start += run.width
	}
	_ = box_w
	// Normalize to a line-relative origin: RTL tab growth shifts the
	// following field left of 0, and the caller aligns the full span
	// (returned width) inside the line box instead of clipping it away.
	if run_end > run_start {
		min_x := layout.runs[run_start].x
		for i in run_start ..< run_end {
			min_x = min(min_x, layout.runs[i].x)
		}
		if min_x != 0 {
			for i in run_start ..< run_end {
				layout.runs[i].x -= min_x
			}
		}
		width: f32 = 0
		for i in run_start ..< run_end {
			width = max(width, layout.runs[i].x + layout.runs[i].width)
		}
		return width
	}
	return 0
}

// styled_layout_preedit_extent returns the window x extent of preedit bytes
// [a, z) as painted, with the field scrolled by sx: the union over every
// preedit run (bidi may split a mixed-direction preedit into pieces at level
// changes), each measured on its own paragraph-context shaped line. The
// preedit is one unbreakable cluster, so its pieces share one visual line.
// ok is false when the layout has no shaped preedit run covering [a, z).
@(private = "package")
styled_layout_preedit_extent :: proc(layout: ^Styled_Text_Layout, font: ^Font, sx: f32, a, z: int) -> (x0, x1: f32, ok: bool) {
	for ln in layout.lines {
		if !ln.has_preedit {
			continue
		}
		// The preedit's display start: the first byte of its first piece.
		pre := max(int)
		for run in layout.runs[ln.run_start:ln.run_end] {
			if run.is_preedit {
				pre = min(pre, run.disp_start)
			}
		}
		if pre == max(int) {
			continue
		}
		x0, x1 = max(f32), min(f32)
		spans := make([dynamic]Shaped_Span, 0, 4, context.temp_allocator)
		defer delete(spans)
		for run in layout.runs[ln.run_start:ln.run_end] {
			if !run.is_preedit {
				continue
			}
			lo, hi := max(pre + a, run.disp_start), min(pre + z, run.disp_end)
			if lo >= hi {
				continue
			}
			sl := styled_run_line(font, ln, run)
			if sl == nil {
				return 0, 0, false
			}
			clear(&spans)
			shaped_selection_spans(sl, lo - run.disp_start, hi - run.disp_start, &spans)
			origin := layout.text_x - sx + ln.origin_x + run.x
			for sp in spans {
				x0, x1 = min(x0, origin + sp.x0), max(x1, origin + sp.x1)
				ok = true
			}
		}
		if !ok {
			return 0, 0, false
		}
		return
	}
	return
}

// justify_gap reports whether cluster is a space that justification widens
// (#323): an ordinary or ideographic space, never a tab or a no-break space.
@(private = "file")
justify_gap :: proc(cluster: string) -> bool {
	if len(cluster) == 0 {
		return false
	}
	r := utf8.rune_at_pos(cluster, 0)
	return r != '\t' && !nonbreaking_space(r) && unicode.is_space(r)
}

// styled_justify_line stretches the visual line held by layout.runs
// [run_start:] to box_w (#323): each widenable space before the line's
// trailing whitespace becomes a piece of its own (Styled_Run.stretched),
// the free space is shared equally among those pieces, and the pieces are
// placed again in visual order. Trailing whitespace keeps its width and
// hangs past the box edge, as on any wrapped line. Returns the new width,
// or ok=false (layout unchanged) when the line has no space to widen,
// already fills the box, or memory runs out.
@(private = "file")
styled_justify_line :: proc(layout: ^Styled_Text_Layout, font: ^Font, display: string, run_start: int, box_w: f32) -> (width: f32, ok: bool) {
	runs := layout.runs[run_start:]
	if len(runs) == 0 || len(display) == 0 {
		return 0, false
	}
	// Where the line's trailing whitespace starts, in display bytes.
	line_to := 0
	for run in runs {
		line_to = max(line_to, run.disp_end)
	}
	content_end := line_to
	for content_end > 0 {
		r, size := utf8.decode_last_rune_in_string(display[:content_end])
		if !unicode.is_space(r) || size <= 0 {
			break
		}
		content_end -= size
	}
	pieces, e1 := make([dynamic]Styled_Run, 0, len(runs) * 2 + 4, context.temp_allocator)
	parent, e2 := make([dynamic]int, 0, len(runs) * 2 + 4, context.temp_allocator)
	defer {
		delete(pieces)
		delete(parent)
	}
	if e1 != nil || e2 != nil {
		return 0, false
	}
	gaps := 0
	for run, ri in runs {
		if run.is_image || run.is_preedit || run.disp_end <= run.disp_start {
			if _, err := append(&pieces, run); err != nil { return 0, false }
			if _, err := append(&parent, ri); err != nil { return 0, false }
			continue
		}
		piece := run
		it := utf8.decode_grapheme_iterator_make(display[run.disp_start:run.disp_end])
		for {
			cluster, g, more := utf8.decode_grapheme_iterate(&it)
			if !more {
				break
			}
			at := run.disp_start + g.byte_index
			if at >= content_end || !justify_gap(cluster) {
				continue
			}
			// Cut [piece.disp_start, at) and the space [at, at+len) off.
			if at > piece.disp_start {
				cut := piece
				cut.disp_end = at
				cut.byte_end = cut.byte_start + (at - cut.disp_start)
				if _, err := append(&pieces, cut); err != nil { return 0, false }
				if _, err := append(&parent, ri); err != nil { return 0, false }
				piece.byte_start = cut.byte_end
				piece.disp_start = at
			}
			gap := piece
			gap.disp_end = at + len(cluster)
			gap.byte_end = gap.byte_start + len(cluster)
			gap.stretched = true
			if _, err := append(&pieces, gap); err != nil { return 0, false }
			if _, err := append(&parent, ri); err != nil { return 0, false }
			gaps += 1
			piece.byte_start = gap.byte_end
			piece.disp_start = gap.disp_end
		}
		// Trailing whitespace is a piece of its own, outside the content
		// that fills the box, so it hangs past the line's end edge: right
		// of an LTR line, left of an RTL one.
		if piece.disp_start < content_end && content_end < piece.disp_end {
			cut := piece
			cut.disp_end = content_end
			cut.byte_end = cut.byte_start + (content_end - cut.disp_start)
			if _, err := append(&pieces, cut); err != nil { return 0, false }
			if _, err := append(&parent, ri); err != nil { return 0, false }
			piece.byte_start = cut.byte_end
			piece.disp_start = content_end
		}
		if piece.disp_end > piece.disp_start {
			if _, err := append(&pieces, piece); err != nil { return 0, false }
			if _, err := append(&parent, ri); err != nil { return 0, false }
		}
	}
	if gaps == 0 {
		return 0, false
	}
	// Each split piece's own shaped width; the content is everything before
	// the trailing whitespace.
	content_w: f32 = 0
	for &pc, i in pieces {
		r := runs[parent[i]]
		if !pc.is_image && !pc.is_preedit && (pc.disp_start != r.disp_start || pc.disp_end != r.disp_end) {
			if sl := shape_line_range(font, display, pc.disp_start, pc.disp_end, pc.px, pc.style); sl != nil {
				pc.width = sl.width
			} else {
				return 0, false
			}
		}
		if pc.disp_start < content_end || pc.is_image || pc.is_preedit {
			content_w += pc.width
		}
	}
	extra := box_w - content_w
	if extra <= 0.01 {
		return 0, false
	}
	per := extra / f32(gaps)
	for &pc in pieces {
		if pc.stretched {
			pc.width += per
		}
	}
	// Visual order: the line's runs left to right (by x), and within a run
	// its pieces in logical order, reversed in a right-to-left run.
	order, e3 := make([]int, len(runs), context.temp_allocator)
	defer delete(order, context.temp_allocator)
	if e3 != nil {
		return 0, false
	}
	for i in 0 ..< len(runs) {
		order[i] = i
	}
	for i in 1 ..< len(order) {
		for j := i; j > 0 && runs[order[j - 1]].x > runs[order[j]].x; j -= 1 {
			order[j - 1], order[j] = order[j], order[j - 1]
		}
	}
	pen: f32 = 0
	for ri in order {
		first, last := -1, -1
		for p, i in parent {
			if p == ri {
				if first < 0 { first = i }
				last = i
			}
		}
		if first < 0 {
			continue
		}
		if runs[ri].level % 2 == 1 {
			for i := last; i >= first; i -= 1 {
				pieces[i].x = pen
				pen += pieces[i].width
			}
		} else {
			for i in first ..= last {
				pieces[i].x = pen
				pen += pieces[i].width
			}
		}
	}
	if err := reserve(&layout.runs, run_start + len(pieces)); err != nil || cap(layout.runs) < run_start + len(pieces) {
		return 0, false
	}
	resize(&layout.runs, run_start + len(pieces))
	copy(layout.runs[run_start:], pieces[:])
	return pen, true
}

// styled_emit_line places one visual line at cur_y with its paragraph's
// alignment and appends it to the layout. line_spacing (#323) is the
// paragraph's multiple of the line height: the extra (or, below 1, the
// missing) space goes above the line's text, so line.y stays the top of the
// glyph box that caret, selection and hit-testing use. The text's first line
// never moves above the top of the text area.
@(private = "file")
styled_emit_line :: proc(layout: ^Styled_Text_Layout, line: Styled_Line, align: dagda.Label_H_Align, view_w: f32, cur_y: ^f32, start_indent: f32 = 0, rtl: bool = false, line_spacing: f32 = 1) {
	ln := line
	ln.height = math.ceil(ln.max_px * 1.35)
	if line_spacing != 1 {
		lead := math.round(ln.height * (line_spacing - 1))
		if len(layout.lines) == 0 {
			lead = max(lead, -cur_y^)
		}
		cur_y^ += lead
	}
	ln.y = cur_y^
	// The indent consumes inline-start space: from the left in an LTR
	// paragraph, mirrored to the right in an RTL one. Alignment stays
	// physical inside the remaining box, as before.
	box_x := rtl ? f32(0) : start_indent
	box_w := max(view_w - start_indent, 0)
	switch align {
	case .Left:   ln.origin_x = box_x
	case .Center: ln.origin_x = box_x + (box_w - ln.width) * 0.5
	case .Right:  ln.origin_x = box_x + box_w - ln.width
	case .Justify:
		// A justified line fills the box (styled_justify_line); the last
		// line, and one with no space to widen, sits at the start edge.
		ln.origin_x = rtl ? box_x + box_w - ln.width : box_x
	}
	append(&layout.lines, ln)
	if ln.origin_x < layout.min_x {
		layout.min_x = ln.origin_x
	}
	if ln.origin_x + ln.width > layout.max_x {
		layout.max_x = ln.origin_x + ln.width
	}
	cur_y^ += ln.height
}

// styled_wrap_breaks finds where a soft-wrapped paragraph breaks: display
// offsets at UAX #14 opportunities, packed by each cluster's advance from
// paragraph-context shaping of its run (so a ligature's advance is split over
// the clusters it covers, as when drawn). A spliced preedit [pre_from,
// pre_from+pre_len) is one unbreakable cluster. Returns false without a
// shaper or memory; the caller then keeps the paragraph on one line.
@(private = "file")
Tab_Context :: struct {
	stops:      []Tab_Stop_Px,
	default_px: f32,
	rtl:        bool,
	first_ind:  f32,
	rest_ind:   f32,
	view_w:     f32,
}

// styled_display_rtl reports the paragraph base direction of display
// (first strong character, UAX #9 P2/P3).
@(private = "file")
styled_display_rtl :: proc(display: string) -> bool {
	n := utf8.rune_count_in_string(display)
	if n == 0 {
		return false
	}
	classes := make([]dagda.Bidi_Class, n, context.temp_allocator)
	defer delete(classes, context.temp_allocator)
	k := 0
	for r in display {
		classes[k] = dagda.bidi_class(r)
		k += 1
	}
	return dagda.bidi_first_strong_level(classes, 0, n) == 1
}

@(private = "file")
styled_wrap_breaks :: proc(font: ^Font, display: string, runs: []Styled_Run, first_max_w, rest_max_w: f32, pre_from, pre_len: int, out: ^[dynamic]int, tabs: Tab_Context = {}) -> bool {
	opps := make([dynamic]int, 0, 16, context.temp_allocator)
	clusters := make([dynamic]Break_Cluster, 0, len(display), context.temp_allocator)
	defer {
		delete(opps)
		delete(clusters)
	}
	if !text_break_opportunities(display, &opps) {
		return false
	}
	if pre_from >= 0 {
		kept := 0
		for o in opps {
			if o <= pre_from || o >= pre_from + pre_len {
				opps[kept] = o
				kept += 1
			}
		}
		resize(&opps, kept)
	}
	for run in runs {
		if run.disp_end <= run.disp_start {
			continue
		}
		if run.is_image {
			// An inline image is one indivisible character for wrapping (#342).
			kept := 0
			for o in opps {
				if o <= run.disp_start || o >= run.disp_end {
					opps[kept] = o
					kept += 1
				}
			}
			resize(&opps, kept)
			if _, err := append(&clusters, Break_Cluster{start = run.disp_start, width = run.image_w, space = false}); err != nil {
				return false
			}
			continue
		}
		sl := shape_line_range(font, display, run.disp_start, run.disp_end, run.px, run.style)
		if sl == nil {
			return false
		}
		if run.is_preedit {
			if _, err := append(&clusters, Break_Cluster{start = run.disp_start, width = sl.width}); err != nil {
				return false
			}
			continue
		}
		for c in sl.clusters {
			at := run.disp_start + c.start
			if _, err := append(&clusters, Break_Cluster{
				start = at,
				width = c.x1 - c.x0,
				space = unicode.is_space(utf8.rune_at_pos(display[at:], 0)),
			}); err != nil {
				return false
			}
		}
	}
	if len(tabs.stops) > 0 || tabs.default_px > 0 {
		// Assign tab cluster widths by simulating the pen across the
		// paragraph (field = following clusters up to the next tab),
		// then packing; then re-simulate with the pen resetting at the
		// chosen breaks (rest indent) and pack again. Two passes keep
		// wrap decisions close to the final tabbed geometry.
		simulate :: proc(display: string, clusters: []Break_Cluster, tabs: Tab_Context, breaks: []int) {
			box_w := max(tabs.view_w - tabs.first_ind, 0)
			pen: f32 = 0 // box-relative pen on the current segment
			next_break := 0
			for cl, ci in clusters {
				for next_break < len(breaks) && cl.start >= breaks[next_break] {
					next_break += 1
					box_w = max(tabs.view_w - tabs.rest_ind, 0)
					pen = 0
					for cj in clusters[:ci] {
						if cj.start >= breaks[next_break - 1] {
							pen += cj.width
						}
					}
				}
				if cl.start < len(display) && display[cl.start] == '\t' {
					// Field: following clusters until the next tab,
					// with the decimal prefix width per stop.
					fw: f32 = 0
					field_end := ci + 1
					for field_end < len(clusters) &&
					    !(clusters[field_end].start < len(display) && display[clusters[field_end].start] == '\t') {
						fw += clusters[field_end].width
						field_end += 1
					}
					prefixes := make([]f32, len(tabs.stops), context.temp_allocator)
					defer delete(prefixes, context.temp_allocator)
					for stop, si in tabs.stops {
						prefixes[si] = fw
						if stop.align != .Decimal {
							continue
						}
						want := stop.decimal != 0 ? stop.decimal : '.'
					 acc:
						for cj in clusters[ci + 1:field_end] {
							text := display[cj.start:]
							for r, bi in text {
								if bi > 0 {
									break
								}
								if r == want {
									prefixes[si] = 0
									for ck in clusters[ci + 1:] {
										if ck.start >= cj.start {
											break acc
										}
										prefixes[si] += ck.width
									}
								}
							}
						}
					}
					if w, ok := tab_pick(tabs.stops, prefixes, tabs.default_px, pen, fw); ok {
						clusters[ci].width = w
					}
				}
				pen += clusters[ci].width
			}
		}
				simulate(display, clusters[:], tabs, nil)
		first_breaks := make([dynamic]int, 0, 8, context.temp_allocator)
		defer delete(first_breaks)
		if !break_clusters_limited(clusters[:], opps[:], first_max_w, rest_max_w, &first_breaks) {
			return false
		}
		simulate(display, clusters[:], tabs, first_breaks[:])
		clear(out)
		return break_clusters_limited(clusters[:], opps[:], first_max_w, rest_max_w, out)
	}
	return break_clusters_limited(clusters[:], opps[:], first_max_w, rest_max_w, out)
}

// styled_run_face is the face a run is measured and painted with: Bold where
// a span (or link style) makes it bold, else the element's base weight
// (Label_Style.weight, Button_Style.weight), so wrapping measures the weight
// that is drawn. Italic keeps the rich faces: a base at Semibold or heavier
// takes Bold_Italic (Semibold's nearest), lighter bases Italic.
@(private = "package")
styled_run_face :: proc(font: ^Font, bold, italic: bool, base_weight: dagda.Font_Weight) -> Font_Style_Face {
	if bold || base_weight == .Regular {
		return font_style_face(bold, italic)
	}
	if italic {
		return font_style_face(base_weight == .Bold || base_weight == .Semibold, true)
	}
	return font_weight_style(font, base_weight)
}

@(private = "package")
styled_resolve_byte_style :: proc(
	spans: []dagda.Text_Style_Span,
	offset: int,
	base_px: f32,
	canvas_scale: f32,
	base_color: sdl.Color,
	font: ^Font = nil,
	base_family: u8 = 0,
	links: []dagda.Resolved_Text_Link = nil,
	element_id: dagda.Object_Id = 0,
	has_hovered_link := false,
	hovered_action_id: dagda.Object_Id = 0,
	base_weight := dagda.Font_Weight.Regular,
) -> (resolved: Resolved_Run_Style, next_change: int) {
	next_change = max(int)
	family := base_family
	bold := false
	italic := false
	underline := false
	strikethrough := false
	px := base_px
	col := base_color
	has_color := false
	tracking: f32 = 0
	for span in spans {
		// A background-only span (#291) leaves glyphs as they are: its
		// edges are not style boundaries, so find highlights add no work to
		// the layout walk beyond this check.
		if dagda.text_style_only_background(span.style) {
			continue
		}
		if span.start > offset { next_change = min(next_change, span.start) }
		if span.start <= offset && offset < span.end {
			next_change = min(next_change, span.end)
			if b, ok := span.style.bold.?; ok { bold = b }
			if it, ok := span.style.italic.?; ok { italic = it }
			if ul, ok := span.style.underline.?; ok { underline = ul }
			if st, ok := span.style.strikethrough.?; ok { strikethrough = st }
			if sz, ok := dagda.text_style_font_size(span.style); ok {
				px = max(sz * canvas_scale, 1)
			}
			if c, ok := span.style.color.?; ok {
				col = {c.r, c.g, c.b, c.a}
				has_color = true
			}
			// An explicit family the host cannot find resolves to the UI font
			// (0), the same as the rest of the fallback chain.
			if name, ok := dagda.text_style_font_family(span.style); ok && font != nil {
				family = font_family_index(font, name)
			}
			if ls, ok := dagda.text_style_letter_spacing(span.style); ok {
				tracking = ls * canvas_scale
			}
		}
	}
	if len(links) > 0 {
		inline_apply_link_styles(
			links, element_id, offset, canvas_scale, font,
			has_hovered_link, hovered_action_id,
			&bold, &italic, &underline, &strikethrough,
			&px, &col, &has_color, &family, &next_change, &tracking,
		)
	}
	return {
		px            = px,
		style         = {style = styled_run_face(font, bold, italic, base_weight), family = family, tracking = tracking},
		underline     = underline,
		color         = col,
		has_color     = has_color,
		strikethrough = strikethrough,
	}, next_change
}

// styled_resolve_insertion_style determines the effective style for transient
// IME preedit at committed range [sel_start, sel_end).
//
// Deterministic policy:
//   - Non-empty selection (sel_start < sel_end): inherits the style of the
//     first replaced character at sel_start; typing_style is not applied over
//     a non-empty (potentially mixed-style) selection.
//   - Collapsed caret (sel_start == sel_end): inherits from the preceding
//     grapheme on the same paragraph (left-affinity at span boundaries), or
//     from the following character on that paragraph when at paragraph start
//     (offset 0 or right after '\n'), or field defaults on an empty line/field.
//     When styled.typing_style is set, its explicit fields then override the
//     inherited style (allowing e.g. Bold toggled at an empty caret).
@(private = "package")
styled_resolve_insertion_style :: proc(
	committed: string,
	styled: dagda.Styled_Text_Entry,
	sel_start, sel_end: int,
	base_px: f32,
	canvas_scale: f32,
	base_color: sdl.Color,
	typing_style: Maybe(dagda.Text_Style) = nil,
	font: ^Font = nil,
	base_family: u8 = 0,
	base_weight := dagda.Font_Weight.Regular,
) -> Resolved_Run_Style {
	res := Resolved_Run_Style{
		px        = base_px,
		style     = {style = styled_run_face(font, false, false, base_weight), family = base_family},
		underline = false,
		color     = base_color,
		has_color = false,
	}
	if sel_start < sel_end && sel_start < len(committed) {
		res, _ = styled_resolve_byte_style(styled.spans, sel_start, base_px, canvas_scale, base_color, font, base_family, base_weight = base_weight)
		return res
	}
	// Collapsed caret.
	if sel_start > 0 && committed[sel_start - 1] != '\n' {
		prev := dagda.prev_grapheme_boundary(committed, sel_start)
		res, _ = styled_resolve_byte_style(styled.spans, prev, base_px, canvas_scale, base_color, font, base_family, base_weight = base_weight)
	} else if sel_start < len(committed) && committed[sel_start] != '\n' {
		res, _ = styled_resolve_byte_style(styled.spans, sel_start, base_px, canvas_scale, base_color, font, base_family, base_weight = base_weight)
	}
	if ts, has_ts := typing_style.?; has_ts {
		bold := res.style.style == .Bold || res.style.style == .Bold_Italic
		italic := res.style.style == .Italic || res.style.style == .Bold_Italic
		if b, ok := ts.bold.?; ok { bold = b }
		if it, ok := ts.italic.?; ok { italic = it }
		res.style.style = styled_run_face(font, bold, italic, base_weight)
		if raw, has := ts.font_family.?; has {
			name := dagda.text_family_trim(raw)
			if len(name) == 0 {
				res.style.family = base_family // explicitly the element's default
			} else if font != nil {
				res.style.family = font_family_index(font, name)
			}
		}
		if ul, ok := ts.underline.?; ok { res.underline = ul }
		if st, ok := ts.strikethrough.?; ok { res.strikethrough = st }
		if ls, ok := dagda.text_style_letter_spacing(ts); ok { res.style.tracking = ls * canvas_scale }
		if sz, ok := dagda.text_style_font_size(ts); ok {
			res.px = max(sz * canvas_scale, 1)
		}
		if c, ok := ts.color.?; ok {
			res.color = {c.r, c.g, c.b, c.a}
			res.has_color = true
		}
	}
	return res
}

@(private = "package")
styled_append_committed_runs :: proc(
	layout: ^Styled_Text_Layout,
	font: ^Font,
	committed: string,
	seg_start, seg_end: int,
	spans: []dagda.Text_Style_Span,
	base_px, canvas_scale: f32,
	base_color: sdl.Color,
	pen_x: ^f32,
	max_px: ^f32,
	max_asc: ^f32,
	cached: []Paragraph_Cluster = nil,
	base_family: u8 = 0,
) -> (measured: bool) {
	if seg_start >= seg_end {
		return
	}
	seg := committed[seg_start:seg_end]
	it := utf8.decode_grapheme_iterator_make(seg)
	has_open := false
	open_start := seg_start
	open_end := seg_start
	open_style: Resolved_Run_Style
	open_width, open_asc: f32

	flush_run :: proc(
		layout: ^Styled_Text_Layout,
		start, end: int,
		st: Resolved_Run_Style,
		w, asc: f32,
		pen_x, max_px, max_asc: ^f32,
	) {
		append(&layout.runs, Styled_Run{
			byte_start    = start,
			byte_end      = end,
			x             = pen_x^,
			width         = w,
			px            = st.px,
			ascender      = asc,
			style         = st.style,
			underline     = st.underline,
			color         = st.color,
			is_preedit    = false,
			strikethrough = st.strikethrough,
		})
		pen_x^ += w
		if st.px > max_px^ { max_px^ = st.px }
		if asc > max_asc^ { max_asc^ = asc }
	}

	flush_image :: proc(
		layout: ^Styled_Text_Layout,
		font: ^Font,
		img: dagda.Resolved_Inline_Image,
		st: Resolved_Run_Style,
		canvas_scale: f32,
		pen_x, max_px, max_asc: ^f32,
	) {
		base_asc := font_ascender_face(font, st.px, st.style)
		img_w, img_h := inline_image_layout_size(img, st.px, canvas_scale, base_asc)
		base_line_h := math.ceil(st.px * 1.35)
		descender := max(base_line_h - base_asc, 0)
		eff_asc := max(base_asc, img_h)
		eff_px := eff_asc > base_asc ? max(st.px, math.ceil((eff_asc + descender) / 1.35)) : st.px
		append(&layout.runs, Styled_Run{
			byte_start    = img.start,
			byte_end      = img.end,
			x             = pen_x^,
			width         = img_w,
			px            = eff_px,
			ascender      = eff_asc,
			style         = st.style,
			underline     = false,
			color         = st.color,
			is_preedit    = false,
			strikethrough = false,
			is_image      = true,
			image_id      = img.image_id,
			image_w       = img_w,
			image_h       = img_h,
		})
		pen_x^ += img_w
		if eff_px > max_px^ { max_px^ = eff_px }
		if eff_asc > max_asc^ { max_asc^ = eff_asc }
	}

	has_images := len(layout.inline_images) > 0 && dagda.text_has_inline_images({inline_images = layout.inline_images}, layout.element_id)

	if cached == nil && (shaper_get(font) != nil || has_images) {
		abs_start := seg_start
		for abs_start < seg_end {
			if has_images {
				if img, has_img := inline_image_next_in(layout.inline_images, layout.element_id, abs_start, seg_end); has_img && img.start == abs_start && img.end <= seg_end {
					st, _ := styled_resolve_byte_style(spans, abs_start, base_px, canvas_scale, base_color, font, base_family, layout.links, layout.element_id, layout.has_hovered_link, layout.hovered_action_id, layout.base_weight)
					flush_image(layout, font, img, st, canvas_scale, pen_x, max_px, max_asc)
					measured = true
					abs_start = img.end
					continue
				}
			}
			st, next_change := styled_resolve_byte_style(spans, abs_start, base_px, canvas_scale, base_color, font, base_family, layout.links, layout.element_id, layout.has_hovered_link, layout.hovered_action_id, layout.base_weight)
			limit_end := seg_end
			if has_images {
				if img, has_img := inline_image_next_in(layout.inline_images, layout.element_id, abs_start, seg_end); has_img {
					limit_end = min(limit_end, img.start)
				}
			}
			run_end := min(limit_end, next_change)
			if run_end <= abs_start {
				break
			}
			for run_end < limit_end {
				st2, next2 := styled_resolve_byte_style(spans, run_end, base_px, canvas_scale, base_color, font, base_family, layout.links, layout.element_id, layout.has_hovered_link, layout.hovered_action_id, layout.base_weight)
				if st2 != st {
					break
				}
				next_end := min(limit_end, next2)
				if next_end <= run_end {
					break
				}
				run_end = next_end
			}
			w := font_measure_width_face(font, committed[abs_start:run_end], st.px, st.style)
			asc := font_ascender_face(font, st.px, st.style)
			flush_run(layout, abs_start, run_end, st, w, asc, pen_x, max_px, max_asc)
			measured = true
			abs_start = run_end
		}
		return
	}

	st: Resolved_Run_Style
	next_change := -1
	abs_start := seg_start
	for i := 0; abs_start < seg_end; i += 1 {
		abs_end := abs_start
		if cached != nil {
			abs_end = seg_start + int(cached[i].end)
		} else {
			cluster, _, ok := utf8.decode_grapheme_iterate(&it)
			if !ok { break }
			abs_end += len(cluster)
		}
		if abs_start >= next_change {
			st, next_change = styled_resolve_byte_style(spans, abs_start, base_px, canvas_scale, base_color, font, base_family, layout.links, layout.element_id, layout.has_hovered_link, layout.hovered_action_id, layout.base_weight)
		}
		cw: f32
		if cached != nil && cached[i].px == st.px && cached[i].style == st.style {
			cw = cached[i].width
		} else {
			cw = font_measure_width_face(font, committed[abs_start:abs_end], st.px, st.style)
			measured = true
			if cached != nil {
				cached[i].px, cached[i].style, cached[i].width = st.px, st.style, cw
				cached[i].ascender = font_ascender_face(font, st.px, st.style)
			}
		}
		if !has_open || st != open_style {
			if has_open {
				flush_run(layout, open_start, open_end, open_style, open_width, open_asc, pen_x, max_px, max_asc)
			}
			has_open = true
			open_start = abs_start
			open_style = st
			open_width = 0
			open_asc = cached != nil ? cached[i].ascender : font_ascender_face(font, st.px, st.style)
		}
		open_end = abs_end
		open_width += cw
		abs_start = abs_end
	}
	if has_open {
		flush_run(layout, open_start, open_end, open_style, open_width, open_asc, pen_x, max_px, max_asc)
	}
	return
}

// styled_text_layout_build builds the ONE shared measured layout used by both
// editable fields and read-only presentation for painting, hit-testing, caret,
// selection, vertical navigation, scrolling, and IME candidate positioning.
// Optional default_px, default_align, and default_valign let read-only labels
// inherit their resolved Label_Style defaults while explicit span and
// paragraph overrides still apply locally.
@(private = "package")
styled_text_layout_build :: proc(
	font: ^Font,
	frame: dagda.Frame,
	bounds: dagda.Rect,
	committed: string,
	styled: dagda.Styled_Text_Entry,
	base_color: sdl.Color,
	composing := false,
	preedit := "",
	sel_start := 0,
	sel_end := 0,
	preedit_caret_bytes := 0,
	allocator := context.allocator,
	default_px: f32 = 0,
	default_align: dagda.Label_H_Align = .Left,
	default_valign: dagda.Label_V_Align = .Top,
	typing_style: Maybe(dagda.Text_Style) = nil,
	override_pad_x: Maybe(f32) = nil,
	explicit_view_w: f32 = -1,
	use_paragraph_cache := true,
	has_hovered_link := false,
	hovered_action_id: dagda.Object_Id = 0,
	el_links: Maybe([]dagda.Resolved_Text_Link) = nil,
	el_images: Maybe([]dagda.Resolved_Inline_Image) = nil,
	scale_y: f32 = 1,
	base_weight := dagda.Font_Weight.Regular,
) -> (layout: Styled_Text_Layout) {
	when FRAME_PROBE { if probe.active != .None { probe.styled_layouts += 1 } }
	zoomed := frame_element_zoomed(frame, styled.id)
	tx, first_y, layout_base_px, _, view_w, view_h := text_edit_multiline_layout(frame, bounds, zoomed, styled.id)
	if pad_override, has_pad := override_pad_x.?; has_pad {
		box := (zoomed && frame.has_zoom) ? bounds : text_edit_visible_rect(frame, bounds, zoomed)
		pad := min(pad_override, max((box.width - TEXT_EDIT_CARET_WIDTH) * 0.5, 0))
		tx = box.x + pad
		view_w = max(box.width - 2 * pad, 0)
	}
	if explicit_view_w >= 0 {
		view_w = explicit_view_w
	}
	base_px := default_px > 0 ? default_px : layout_base_px
	if default_px > 0 && (default_valign == .Top || default_valign == .Bottom) {
		text_scale := frame_text_scale(frame, zoomed)
		pad_y := max(12 * text_scale, zoomed ? 3 : 8)
		box := (zoomed && frame.has_zoom) ? bounds : text_edit_visible_rect(frame, bounds, zoomed)
		pad_top := min(pad_y, max((box.height - math.ceil(base_px * 1.35)) * 0.5, 0))
		first_y = box.y + pad_top
		view_h = max(box.height - 2 * pad_top, 0)
	}
	canvas_scale := frame_canvas_scale(frame, zoomed)
	links_slice := el_links.? or_else frame.text_links
	images_slice := el_images.? or_else frame.inline_images
	layout = {
		text_x              = tx,
		first_line_y        = first_y,
		base_px             = base_px,
		view_w              = view_w,
		view_h              = view_h,
		committed           = committed,
		preedit             = preedit,
		composing           = composing,
		sel_start           = clamp(sel_start, 0, len(committed)),
		sel_end             = clamp(sel_end, clamp(sel_start, 0, len(committed)), len(committed)),
		preedit_caret_bytes = clamp(preedit_caret_bytes, 0, len(preedit)),
		zoomed              = zoomed,
		spans               = styled.spans,
		element_id          = styled.id,
		links               = links_slice,
		inline_images       = images_slice,
		has_hovered_link    = has_hovered_link,
		hovered_action_id   = hovered_action_id,
		base_weight         = base_weight,
	}
	layout.lines.allocator = allocator
	layout.runs.allocator = allocator
	layout.allocator = allocator

	start_line := composing ? text_edit_line_index_at(committed, layout.sel_start) : -1
	end_line := composing ? text_edit_line_index_at(committed, layout.sel_end) : -1

	// Labels with inline links are cacheable because hover_style cannot alter
	// glyph metrics and Paragraph_Cluster keys each cluster by (px, Run_Face).
	// Only elements with inline image runs bypass the grapheme-width cache.
	has_el_images := false
	if imgs, has_pre := el_images.?; has_pre {
		has_el_images = len(imgs) > 0
	} else {
		has_el_images = dagda.text_has_inline_images(frame, styled.id)
	}
	use_cache := use_paragraph_cache && !has_el_images
	field := use_cache ? paragraph_cache_field(&font.paragraph_cache, styled.id, font.allocator) : nil
	// The element's default family (#219) is the base every run inherits.
	base_family := font_family_index(font, dagda.text_family_of(frame, styled.id))
	base_asc := font_ascender_face(font, base_px, {family = base_family})
	cur_y: f32 = 0
	line_idx := 0
	line_start := 0
	for {
		rel_nl := strings.index_byte(committed[line_start:], '\n')
		line_end := rel_nl >= 0 ? line_start + rel_nl : len(committed)

		if !(composing && line_idx > start_line && line_idx <= end_line) {
			run_start := len(layout.runs)
			pen_x: f32 = 0
			max_px: f32 = base_px
			max_asc: f32 = base_asc
			vis_byte_end := line_end
			has_pre := false

			if composing && line_idx == start_line {
				when ODIN_TEST && #config(DAGDA_PARAGRAPH_BENCH, false) { paragraph_bench_measurements += 1 }
				has_pre = true
				vis_byte_end = dagda.line_end_offset(committed, layout.sel_end)
				max_px = 0
				max_asc = 0
				styled_append_committed_runs(&layout, font, committed, line_start, layout.sel_start, styled.spans, base_px, canvas_scale, base_color, &pen_x, &max_px, &max_asc, nil, base_family)
				// Measure transient IME preedit in the effective insertion style so
				// glyphs, baseline, and caret match committed text on accept.
				pre_style := styled_resolve_insertion_style(committed, styled, layout.sel_start, layout.sel_end, base_px, canvas_scale, base_color, typing_style, font, base_family, layout.base_weight)
				pre_w := font_measure_width_face(font, preedit, pre_style.px, pre_style.style)
				pre_asc := font_ascender_face(font, pre_style.px, pre_style.style)
				append(&layout.runs, Styled_Run{
					byte_start        = 0,
					byte_end          = len(preedit),
					x                 = pen_x,
					width             = pre_w,
					px                = pre_style.px,
					ascender          = pre_asc,
					style             = pre_style.style,
					underline         = pre_style.underline,
					color             = pre_style.color,
					is_preedit        = true,
					preedit_use_color = pre_style.has_color,
					strikethrough     = pre_style.strikethrough,
				})
				pen_x += pre_w
				if pre_style.px > max_px { max_px = pre_style.px }
				if pre_asc > max_asc { max_asc = pre_asc }
				styled_append_committed_runs(&layout, font, committed, layout.sel_end, vis_byte_end, styled.spans, base_px, canvas_scale, base_color, &pen_x, &max_px, &max_asc, nil, base_family)
				if max_px <= 0 {
					max_px = base_px
					max_asc = base_asc
				}
			} else {
				cached := paragraph_cache_clusters(field, line_idx, committed[line_start:line_end])
				// If the line has runs, size the line to the runs' max_px (not forced up to base_px if all runs are smaller).
				if line_start < line_end {
					max_px = 0
					max_asc = 0
					measured := styled_append_committed_runs(&layout, font, committed, line_start, line_end, styled.spans, base_px, canvas_scale, base_color, &pen_x, &max_px, &max_asc, cached, base_family)
					when ODIN_TEST && #config(DAGDA_PARAGRAPH_BENCH, false) {
						if measured { paragraph_bench_measurements += 1 }
					}
					if max_px <= 0 {
						max_px = base_px
						max_asc = base_asc
					}
				}
			}

			// Bidirectional placement over the line's display text.
			display := committed[line_start:line_end]
			pre_at := 0
			if has_pre {
				pre_at = layout.sel_start - line_start
				spliced, owned := splice_preedit(committed[line_start:vis_byte_end], pre_at, layout.sel_end - line_start, preedit)
				if owned {
					cloned, err := strings.clone(spliced, allocator)
					delete(spliced)
					if err == nil {
						if len(layout.pre_display) > 0 {
							delete(layout.pre_display, allocator)
						}
						layout.pre_display = cloned
						display = cloned
					} else {
						display = ""
					}
				} else {
					display = ""
				}
			}
			// Paragraph indents (#263) for this hard paragraph: points
			// scale like span font sizes; the first line's total indent
			// (left + first_line) clamps at 0 and at the text area.
			ind_left_pt, ind_first_pt, _ := dagda.paragraph_indent_of(frame, styled.id, line_idx)
			ind_rest := clamp(ind_left_pt * canvas_scale, 0, view_w)
			ind_first := clamp((ind_left_pt + ind_first_pt) * canvas_scale, 0, view_w)

			// Soft wrap (App.wrap_text_targets): break the paragraph's display
			// text into visual lines no wider than the text area.
			breaks := make([dynamic]int, 0, 4, context.temp_allocator)
			defer delete(breaks)
			tabs_for_para, has_tabs := dagda.paragraph_tabs_of(frame, styled.id, line_idx)
			if dagda.text_wraps(frame, styled.id) && view_w > 0 && len(display) > 0 {
				styled_runs_set_display(layout.runs[run_start:], line_start, pre_at, len(preedit), layout.sel_end, has_pre)
				tab_ctx: Tab_Context
				if has_tabs {
					tab_ctx = tab_context_make(tabs_for_para, canvas_scale, styled_display_rtl(display), ind_first, ind_rest, view_w)
					defer delete(tab_ctx.stops, context.temp_allocator)
				}
				if !styled_wrap_breaks(font, display, layout.runs[run_start:], max(view_w - ind_first, 0), max(view_w - ind_rest, 0), has_pre ? pre_at : -1, len(preedit), &breaks, tab_ctx) {
					clear(&breaks)
				}
			}
			// The wrapped path needs a copy of the logical runs and room for
			// every piece and line up front (each break splits at most one
			// run); without memory the paragraph stays on one line.
			n_logical := len(layout.runs) - run_start
			logical: []Styled_Run
			if len(breaks) > 0 {
				err: mem.Allocator_Error
				logical, err = make([]Styled_Run, n_logical, context.temp_allocator)
				if err != nil ||
				   reserve(&layout.runs, run_start + n_logical + len(breaks)) != nil || cap(layout.runs) < run_start + n_logical + len(breaks) ||
				   reserve(&layout.lines, len(layout.lines) + len(breaks) + 1) != nil || cap(layout.lines) < len(layout.lines) + len(breaks) + 1 {
					clear(&breaks)
				} else {
					copy(logical, layout.runs[run_start:])
				}
			}
			defer delete(logical, context.temp_allocator)
			// Line and paragraph spacing (#323): points scale like span font
			// sizes, rounded to whole layout pixels so baselines stay sharp.
			para_ls, para_before, para_after, _ := dagda.paragraph_spacing_of(frame, styled.id, line_idx)
			cur_y += math.round(para_before * canvas_scale)
			if len(breaks) == 0 {
				para_level: u8
				pen_x, para_level = styled_line_bidi(&layout, font, display, run_start, line_start, pre_at, len(preedit), layout.sel_end, has_pre, pen_x)
				if has_tabs {
					pen_x = styled_apply_tabs(&layout, font, run_start, len(layout.runs), tabs_for_para, canvas_scale, para_level == 1, view_w, ind_first)
				}
				styled_emit_line(&layout, Styled_Line{
					paragraph   = line_idx,
					byte_start  = line_start,
					byte_end    = vis_byte_end,
					run_start   = run_start,
					run_end     = len(layout.runs),
					max_px      = max_px,
					ascender    = max_asc,
					width       = pen_x,
					has_preedit = has_pre,
					display     = display,
				}, dagda.styled_text_align_of(styled, line_idx, default_align), view_w, &cur_y, ind_first, para_level == 1, para_ls)
			} else {
				resize(&layout.runs, run_start)
				align := dagda.styled_text_align_of(styled, line_idx, default_align)
				seg_from := 0
				for k in 0 ..= len(breaks) {
					last := k == len(breaks)
					seg_to := last ? len(display) : breaks[k]
					seg_run_start := len(layout.runs)
					seg_px, seg_asc, seg_w: f32 = 0, 0, 0
					seg_pre := false
					b_start, b_end := max(int), -1
					for run in logical {
						empty := run.disp_start == run.disp_end
						inside := empty ? (run.disp_start >= seg_from && (run.disp_start < seg_to || last)) : (run.disp_end > seg_from && run.disp_start < seg_to)
						if !inside {
							continue
						}
						piece := run
						if !run.is_preedit {
							a := max(run.disp_start, seg_from)
							e := min(run.disp_end, seg_to)
							piece.byte_start = run.byte_start + (a - run.disp_start)
							piece.byte_end = run.byte_start + (e - run.disp_start)
							piece.disp_start, piece.disp_end = a, e
							if !run.is_image && (a != run.disp_start || e != run.disp_end) {
								piece.width = font_measure_width_face(font, layout.committed[piece.byte_start:piece.byte_end], piece.px, piece.style)
							}
							b_start = min(b_start, piece.byte_start)
							b_end = max(b_end, piece.byte_end)
						} else {
							seg_pre = true
						}
						piece.x = seg_w
						seg_w += piece.width
						seg_px = max(seg_px, piece.px)
						seg_asc = max(seg_asc, piece.ascender)
						append(&layout.runs, piece)
					}
					if seg_px <= 0 {
						seg_px, seg_asc = max_px, max_asc
					}
					if b_end < 0 {
						b_start, b_end = layout.sel_start, layout.sel_start
					}
					w, seg_para := styled_line_bidi(&layout, font, display, seg_run_start, line_start, pre_at, len(preedit), layout.sel_end, has_pre, seg_w, seg_from, seg_to)
					if has_tabs {
						w = styled_apply_tabs(&layout, font, seg_run_start, len(layout.runs), tabs_for_para, canvas_scale, seg_para == 1, view_w, k == 0 ? ind_first : ind_rest)
					} else if align == .Justify && !last {
						if jw, justified := styled_justify_line(&layout, font, display, seg_run_start, max(view_w - (k == 0 ? ind_first : ind_rest), 0)); justified {
							w = jw
						}
					}
					styled_emit_line(&layout, Styled_Line{
						paragraph   = line_idx,
						byte_start  = k == 0 ? line_start : b_start,
						byte_end    = last ? vis_byte_end : b_end,
						run_start   = seg_run_start,
						run_end     = len(layout.runs),
						max_px      = seg_px,
						ascender    = seg_asc,
						width       = w,
						has_preedit = seg_pre,
						display     = display,
						soft_end    = !last,
					}, align, view_w, &cur_y, k == 0 ? ind_first : ind_rest, seg_para == 1, para_ls)
					seg_from = seg_to
				}
			}
			cur_y += math.round(para_after * canvas_scale)
		}

		if rel_nl < 0 {
			break
		}
		line_start = line_end + 1
		line_idx += 1
	}
	layout.total_height = cur_y
	// Bottom anchoring (#323): the last line's box ends at the bottom
	// padding. A label overflows above; an editable rich field
	// (Field_Style.valign, which also offers .Middle) anchors only while its
	// text fits, so it scrolls from the top as before once it does not.
	if default_valign == .Bottom && len(layout.lines) > 0 {
		layout.first_line_y = first_y + view_h - layout.total_height
	} else if default_valign == .Top && default_px == 0 && len(layout.lines) > 0 && len(frame.field_styles) > 0 {
		if fs, has_fs := dagda.field_style_of(frame, styled.id); has_fs {
			if anchor, has_anchor := fs.valign.?; has_anchor && anchor != .Top && layout.total_height <= view_h {
				if _, rich := dagda.styled_text_of(frame, styled.id); rich {
					free := view_h - layout.total_height
					layout.first_line_y = first_y + (anchor == .Bottom ? free : math.round(free * 0.5))
				}
			}
		}
	}
	if default_valign == .Middle && len(layout.lines) > 0 {
		last := layout.lines[len(layout.lines) - 1]
		block_h := layout.total_height - (last.height - last.max_px)
		layout.first_line_y = bounds.y + (bounds.height - block_h) * 0.5
		// Runs share a baseline. Centre the tallest cap on a text-only
		// line; an inline image or a paragraph keeps its block alignment.
		if len(layout.lines) == 1 && font.loaded {
			cap: f32
			for run in layout.runs[last.run_start:last.run_end] {
				if run.is_image { return layout }
				cap = max(cap, font_cap_height(font, u32(max(math.round(run.px * scale_y), 1)), run.style))
			}
			if cap > 0 {
				layout.first_line_y = math.round((bounds.y + bounds.height * 0.5) * scale_y + cap * 0.5) / scale_y - last.ascender
				layout.optical_cap_height = cap / scale_y
				layout.device_baseline = true
			}
		}
	}
	return layout
}

// styled_layout_offset_x_in_line returns X relative to layout.text_x for a
// committed byte offset on line.
@(private = "package")
styled_layout_offset_x_in_line :: proc(layout: ^Styled_Text_Layout, font: ^Font, line: Styled_Line, offset: int) -> f32 {
	off := clamp(offset, line.byte_start, line.byte_end)
	// The run holding the offset: the one it starts or falls inside, else the
	// one it ends (a run's logical start/end is its visual left or right edge
	// depending on its direction).
	pick := -1
	for run, i in layout.runs[line.run_start:line.run_end] {
		if run.is_preedit {
			continue
		}
		if off >= run.byte_start && off < run.byte_end {
			pick = line.run_start + i
			break
		}
		if off == run.byte_end && pick < 0 {
			pick = line.run_start + i
		}
	}
	if pick < 0 {
		// Empty line, or an offset with no committed run: the paragraph's
		// starting edge.
		if len(line.display) > 0 {
			if sl := shape_line(font, line.display, line.max_px, {}); sl != nil && sl.rtl {
				return line.origin_x + line.width
			}
		}
		return line.origin_x + (off <= line.byte_start ? 0 : line.width)
	}
	run := layout.runs[pick]
	if run.is_image {
		rtl := (run.level % 2) == 1
		if off <= run.byte_start {
			return line.origin_x + (rtl ? run.x + run.width : run.x)
		}
		return line.origin_x + (rtl ? run.x : run.x + run.width)
	}
	if sl := styled_run_line(font, line, run); sl != nil {
		aff: Caret_Affinity = off == run.byte_end ? .Backward : .Forward
		return line.origin_x + run.x + shaped_caret_x(sl, off - run.byte_start, aff)
	}
	rel_w := font_measure_width_face(font, layout.committed[run.byte_start:off], run.px, run.style)
	return line.origin_x + run.x + rel_w
}

// styled_layout_caret returns caret geometry relative to (layout.text_x, layout.first_line_y).
@(private = "package")
styled_layout_caret :: proc(
	layout: ^Styled_Text_Layout,
	font: ^Font,
	caret_offset: int,
) -> (rel_x: f32, rel_y: f32, px: f32, line_h: f32, line_idx: int) {
	if len(layout.lines) == 0 {
		return 0, 0, layout.base_px, math.ceil(layout.base_px * 1.35), 0
	}
	if layout.composing {
		for line, i in layout.lines {
			if line.has_preedit {
				for run in layout.runs[line.run_start:line.run_end] {
					if run.is_preedit {
						pre_w: f32
						if layout.preedit_caret_bytes >= len(layout.preedit) && run.level % 2 == 0 && run.disp_end - run.disp_start == len(layout.preedit) {
							// The end of the preedit is where the next run
							// starts (its width carries the kerning).
							pre_w = run.width
						} else if sl := styled_run_line(font, line, run); sl != nil {
							pre_w = shaped_caret_x(sl, layout.preedit_caret_bytes, .Backward)
						} else {
							pre_w = font_measure_width_face(font, layout.preedit[:layout.preedit_caret_bytes], run.px, run.style)
						}
						return line.origin_x + run.x + pre_w, line.y, line.max_px, line.height, i
					}
				}
				return line.origin_x, line.y, line.max_px, line.height, i
			}
		}
	}
	off := clamp(caret_offset, 0, len(layout.committed))
	target_line := len(layout.lines) - 1
	for line, i in layout.lines {
		// At a soft wrap the offset ends one line and starts the next: the
		// caret belongs to the start of the next line.
		if off >= line.byte_start && (off < line.byte_end || (off == line.byte_end && !line.soft_end)) {
			target_line = i
			break
		}
	}
	line := layout.lines[target_line]
	return styled_layout_offset_x_in_line(layout, font, line, off), line.y, line.max_px, line.height, target_line
}

Styled_Caret_Stop :: struct {
	x:      f32, // as painted (styled_layout_offset_x_in_line)
	offset: int,
}

// styled_line_caret_stops appends the caret stops of visual line line_idx,
// sorted left to right: every committed cluster boundary the line owns (a
// soft line's end belongs to the next line), each at the x where the caret
// is painted for it (styled_layout_offset_x_in_line's rule: the run an offset
// starts or falls in, else the run it ends, so a run's end is a stop of its
// own only where no run starts). One pass over each run's shaped clusters;
// offsets are unique by construction. Offsets with the same x keep logical
// order. Returns false without memory.
@(private = "package")
styled_line_caret_stops :: proc(layout: ^Styled_Text_Layout, font: ^Font, line_idx: int, out: ^[dynamic]Styled_Caret_Stop) -> bool {
	clear(out)
	ln := layout.lines[line_idx]
	owns :: proc(ln: Styled_Line, off: int) -> bool {
		return off >= ln.byte_start && (off < ln.byte_end || (off == ln.byte_end && !ln.soft_end))
	}
	starts_run :: proc(layout: ^Styled_Text_Layout, ln: Styled_Line, off: int) -> bool {
		for run in layout.runs[ln.run_start:ln.run_end] {
			if !run.is_preedit && run.byte_start == off && run.byte_end > off {
				return true
			}
		}
		return false
	}
	add :: proc(layout: ^Styled_Text_Layout, ln: Styled_Line, out: ^[dynamic]Styled_Caret_Stop, x: f32, off: int) -> bool {
		if !owns(ln, off) {
			return true
		}
		if len(layout.links) > 0 && inline_offset_inside_entity(layout.links, layout.element_id, off) {
			return true
		}
		_, err := append(out, Styled_Caret_Stop{x, off})
		return err == nil
	}
	any_run := false
	for run in layout.runs[ln.run_start:ln.run_end] {
		if run.is_preedit || run.byte_end <= run.byte_start {
			continue
		}
		any_run = true
		at_end := !starts_run(layout, ln, run.byte_end)
		if run.is_image {
			rtl := (run.level % 2) == 1
			if !add(layout, ln, out, ln.origin_x + (rtl ? run.x + run.width : run.x), run.byte_start) {
				return false
			}
			if at_end && !add(layout, ln, out, ln.origin_x + (rtl ? run.x : run.x + run.width), run.byte_end) {
				return false
			}
			continue
		}
		if sl := styled_run_line(font, ln, run); sl != nil && len(sl.clusters) > 0 {
			base := ln.origin_x + run.x
			for c in sl.clusters {
				// Leading edge (shaped_caret_x, .Forward at a cluster start).
				if !add(layout, ln, out, base + (c.rtl ? c.x1 : c.x0), run.byte_start + c.start) {
					return false
				}
			}
			if at_end {
				last := sl.clusters[len(sl.clusters) - 1]
				if !add(layout, ln, out, base + (last.rtl ? last.x0 : last.x1), run.byte_end) {
					return false
				}
			}
			continue
		}
		// Unshaped: grapheme boundaries, measured as painted.
		for off := run.byte_start; off < run.byte_end; off = dagda.next_grapheme_boundary(layout.committed, off) {
			if !add(layout, ln, out, styled_layout_offset_x_in_line(layout, font, ln, off), off) {
				return false
			}
		}
		if at_end && !add(layout, ln, out, styled_layout_offset_x_in_line(layout, font, ln, run.byte_end), run.byte_end) {
			return false
		}
	}
	if !any_run && !add(layout, ln, out, styled_layout_offset_x_in_line(layout, font, ln, ln.byte_start), ln.byte_start) {
		return false
	}
	slice.sort_by(out[:], proc(a, b: Styled_Caret_Stop) -> bool {
		return a.x < b.x || (a.x == b.x && a.offset < b.offset)
	})
	return true
}

// styled_line_rtl reports the direction of the paragraph visual line
// line_idx belongs to.
@(private = "package")
styled_line_rtl :: proc(layout: ^Styled_Text_Layout, font: ^Font, line_idx: int) -> bool {
	ln := layout.lines[line_idx]
	if len(ln.display) == 0 {
		return false
	}
	if sl := shape_line(font, ln.display, ln.max_px, {}); sl != nil {
		return sl.rtl
	}
	return false
}

// styled_layout_visual_move returns the caret offset one painted stop left
// (dir < 0) or right of caret, on its visual line. Off a line's edge it
// continues on the visual line that comes logically next in that direction
// (next for Right in a left-to-right paragraph, previous in a right-to-left
// one), entering at its opposite edge, so a sweep visits every stop of every
// line. At the first or last line's edge the caret stays. ok is false
// without memory (the caller moves logically).
@(private = "package")
styled_layout_visual_move :: proc(layout: ^Styled_Text_Layout, font: ^Font, caret, dir: int) -> (next: int, ok: bool) {
	if len(layout.lines) == 0 {
		return caret, true
	}
	cx, _, _, _, li := styled_layout_caret(layout, font, caret)
	stops := make([dynamic]Styled_Caret_Stop, 0, 64, context.temp_allocator)
	defer delete(stops)
	if !styled_line_caret_stops(layout, font, li, &stops) || len(stops) == 0 {
		return caret, false
	}
	i := -1
	for s, k in stops {
		if s.offset == caret {
			i = k
			break
		}
	}
	if i < 0 {
		// Not on a stop (inside a cluster): the nearest painted one.
		best := max(f32)
		for s, k in stops {
			if d := abs(s.x - cx); d < best {
				best, i = d, k
			}
		}
	}
	if j := i + (dir < 0 ? -1 : 1); j >= 0 && j < len(stops) {
		return stops[j].offset, true
	}
	forward := (dir > 0) != styled_line_rtl(layout, font, li)
	to := li + (forward ? 1 : -1)
	if to < 0 || to >= len(layout.lines) {
		return caret, true
	}
	if !styled_line_caret_stops(layout, font, to, &stops) || len(stops) == 0 {
		return caret, false
	}
	return dir > 0 ? stops[0].offset : stops[len(stops) - 1].offset, true
}

// styled_layout_hit_test_line_x hit-tests target_rel_x (relative to layout.text_x)
// against line_idx, returning the nearest grapheme cluster byte boundary.
// Delegates to the shared hit-test helper in text_hit.odin.
@(private = "package")
styled_layout_hit_test_line_x :: proc(layout: ^Styled_Text_Layout, font: ^Font, line_idx: int, target_rel_x: f32) -> int {
	return styled_layout_hit_test_line_detail(layout, font, line_idx, target_rel_x).offset
}

@(private = "package")
styled_layout_hit_test :: proc(
	layout: ^Styled_Text_Layout,
	font: ^Font,
	scroll_x, scroll_y: f32,
	point_x, point_y: f32,
) -> int {
	return styled_layout_hit_test_detail(layout, font, scroll_x, scroll_y, point_x, point_y).offset
}

@(private = "package")
styled_layout_clamped_scroll :: proc(layout: ^Styled_Text_Layout, te: ^Text_Edit_State, id: dagda.Object_Id) -> (sx, sy: f32) {
	min_sx := min(layout.min_x, 0)
	max_sx := max(layout.max_x + TEXT_EDIT_CARET_WIDTH - layout.view_w, 0)
	max_sy := max(layout.total_height - layout.view_h, 0)
	return clamp(text_edit_scroll_x(te, id), min_sx, max_sx), clamp(text_edit_scroll_y(te, id), 0, max_sy)
}

@(private = "package")
styled_layout_sync_scroll :: proc(layout: ^Styled_Text_Layout, font: ^Font, te: ^Text_Edit_State, id: dagda.Object_Id) {
	if te == nil {
		return
	}
	min_sx := min(layout.min_x, 0)
	max_sx := max(layout.max_x + TEXT_EDIT_CARET_WIDTH - layout.view_w, 0)
	max_sy := max(layout.total_height - layout.view_h, 0)
	sx := clamp(text_edit_scroll_x(te, id), min_sx, max_sx)
	sy := clamp(text_edit_scroll_y(te, id), 0, max_sy)

	cx, cy, _, line_h, _ := styled_layout_caret(layout, font, te.session.caret)
	if cx < sx {
		sx = cx
	} else if cx + TEXT_EDIT_CARET_WIDTH > sx + layout.view_w {
		sx = cx + TEXT_EDIT_CARET_WIDTH - layout.view_w
	}
	sx = clamp(sx, min_sx, max_sx)

	if cy < sy {
		sy = cy
	} else if cy + line_h > sy + layout.view_h {
		sy = cy + line_h - layout.view_h
	}
	sy = clamp(sy, 0, max_sy)
	te.scroll_offsets[id] = {sx, sy}
}

// styled_text_layout_draw renders the unified layout for both editable fields
// (focused=true/false) and read-only presentation (focused=false, sx=0, sy=0).
@(private = "package")
styled_text_layout_draw :: proc(
	layout: ^Styled_Text_Layout,
	h: ^Host,
	bounds: dagda.Rect,
	palette: Editing_Draw_Palette,
	focused: bool,
	sx, sy: f32,
	scale_x, scale_y: f32,
	spell_words: []dagda.Spell_Range = nil, // misspelled words to underline (#158)
	spell_typing := -1,                     // start of the word being typed, not underlined
	draw_selection := false,                // paint selection highlight without focus/caret (read-only selectable labels, #341)
	rclip: Rounded_Clip = {},               // optional rounded inner clip (#397)
	base_clip: sdl.Rect = {},               // active rectangular clip rect when rclip.active
) {
	r := h.renderer
	vis := text_edit_visible_rect(h.frame, bounds, layout.zoomed)
	draw_origin_x := layout.text_x - sx
	draw_origin_y := layout.first_line_y - sy
	round_clips: [dynamic]sdl.Rect
	defer delete(round_clips)

	// Highlights (#291), resolved once per paint: nothing to do (and no
	// allocation) when no span sets a background.
	highlights: [dynamic]dagda.Text_Highlight
	hl_rects: [dynamic]Highlight_Rect
	if dagda.text_style_spans_have_background(layout.spans) {
		highlights = make([dynamic]dagda.Text_Highlight, 0, 16, context.temp_allocator)
		hl_rects = make([dynamic]Highlight_Rect, 0, 16, context.temp_allocator)
		dagda.text_highlights_resolve(layout.spans, &highlights, context.temp_allocator)
	}
	defer delete(highlights)
	defer delete(hl_rects)

	for line in layout.lines {
		line_y := draw_origin_y + line.y
		caret_h := line.max_px + 6
		if line_y + caret_h < vis.y || line_y - 3 > vis.y + vis.height {
			continue
		}

		// 0. Highlights: behind the glyphs, in the selection's line boxes
		// (or centred rounded/padded chips when background_radius or
		// background_padding is set, #460), and under the selection painted next.
		cs := frame_canvas_scale(h.frame, layout.zoomed)
		if len(highlights) > 0 {
			clear(&hl_rects)
			styled_line_highlight_rects(layout, &h.font, line, highlights[:], &hl_rects, cs)
			for hr in hl_rects {
				rect := scale_frect(sdl.FRect{x = draw_origin_x + hr.x, y = draw_origin_y + hr.y, w = hr.width, h = hr.height}, scale_x, scale_y)
				if hr.is_chip {
					draw_text_background_chip(r, rect, hr.color, hr.radius, cs * scale_x, cs * scale_y, rclip)
				} else if rclip.active {
					field_fill_rect_clipped(r, rect, {hr.color.r, hr.color.g, hr.color.b, hr.color.a}, rclip)
				} else {
					fill_rect_with_alpha(r, &rect, {hr.color.r, hr.color.g, hr.color.b, hr.color.a})
				}
			}
		}
		if len(layout.links) > 0 {
			inline_links_draw_backgrounds(layout, h, line, draw_origin_x, draw_origin_y, scale_x, scale_y, rclip)
		}
		line_split := false
		if rclip.active {
			line_y0 := i32(math.floor((line_y - line.max_px * 0.5 - 3) * scale_y))
			line_y1 := i32(math.ceil((line_y + line.max_px * 1.5 + 3) * scale_y))
			line_split = field_rounded_clip_regions(rclip, base_clip, line_y0, line_y1, &round_clips)
		}

		// 1. Selection highlight (focused editable field or read-only selectable label, not composing).
		if (focused || draw_selection) && !layout.composing && layout.sel_start < layout.sel_end &&
		   layout.sel_end > line.byte_start && layout.sel_start <= line.byte_end {
			hl_s := clamp(layout.sel_start, line.byte_start, line.byte_end)
			hl_e := clamp(layout.sel_end, line.byte_start, line.byte_end)
			if !rclip.active {
				set_edit_color(r, palette.selection)
			}
			// One rectangle per visual span of each run the selection covers
			// (bidirectional text splits a logical range).
			spans := make([dynamic]Shaped_Span, 0, 4, context.temp_allocator)
			defer delete(spans)
			for run in layout.runs[line.run_start:line.run_end] {
				if run.is_preedit || hl_e <= run.byte_start || hl_s >= run.byte_end {
					continue
				}
				a, b := max(hl_s, run.byte_start), min(hl_e, run.byte_end)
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
						sel_rect := scale_frect(sdl.FRect{x = draw_origin_x + line.origin_x + run.x + sp.x0, y = line_y - 3, w = sp.x1 - sp.x0, h = caret_h}, scale_x, scale_y)
						if draw_selection && !focused {
							x0 := math.round(sel_rect.x)
							y0 := math.round(sel_rect.y)
							x1 := math.round(sel_rect.x + sel_rect.w)
							y1 := math.round(sel_rect.y + sel_rect.h)
							sel_rect = {x = x0, y = y0, w = max(x1 - x0, 0), h = max(y1 - y0, 0)}
						}
						if rclip.active {
							field_fill_rect_clipped(r, sel_rect, palette.selection, rclip)
						} else {
							fill_rect_snapped(r, sel_rect)
						}
					}
				}
			}
			if layout.sel_end > line.byte_end && !line.soft_end {
				// The selected newline, past the line's paragraph-end edge.
				end_x := draw_origin_x + styled_layout_offset_x_in_line(layout, &h.font, line, line.byte_end)
				nl_rect := scale_frect(sdl.FRect{x = end_x, y = line_y - 3, w = max(line.max_px * 0.35, 6), h = caret_h}, scale_x, scale_y)
				if draw_selection && !focused {
					x0 := math.round(nl_rect.x)
					y0 := math.round(nl_rect.y)
					x1 := math.round(nl_rect.x + nl_rect.w)
					y1 := math.round(nl_rect.y + nl_rect.h)
					nl_rect = {x = x0, y = y0, w = max(x1 - x0, 0), h = max(y1 - y0, 0)}
				}
				if rclip.active {
					field_fill_rect_clipped(r, nl_rect, palette.selection, rclip)
				} else {
					fill_rect_snapped(r, nl_rect)
				}
			}
		}

		// 2. Runs aligned on the line's shared baseline.
		baseline := line_y + line.ascender
		line_x := draw_origin_x + line.origin_x
		pass_count := line_split ? len(round_clips) : 1
		for pass in 0 ..< pass_count {
			if line_split {
				cl := round_clips[pass]
				_ = sdl.SetRenderClipRect(r, &cl)
			}
			for run in layout.runs[line.run_start:line.run_end] {
				run_x := line_x + run.x
				if run.is_preedit {
					// Transient IME preedit decoration: strictly separate from document styles.
					pre_bg := scale_frect(sdl.FRect{x = run_x - 2, y = line_y - 3, w = max(run.width + 4, 6), h = caret_h}, scale_x, scale_y)
					if rclip.active && !line_split {
						field_fill_rect_clipped(r, pre_bg, palette.preedit_background, rclip)
					} else {
						set_edit_color(r, palette.preedit_background)
						fill_rect_snapped(r, pre_bg)
					}

					ime_ul := scale_frect(sdl.FRect{x = run_x, y = line_y + line.max_px + 2, w = max(run.width, 6), h = 2}, scale_x, scale_y)
					if rclip.active && !line_split {
						field_fill_rect_clipped(r, ime_ul, palette.preedit_underline, rclip)
					} else {
						set_edit_color(r, palette.preedit_underline)
						fill_rect_snapped(r, ime_ul)
					}

					if len(layout.preedit) > 0 {
						pre_col := run.preedit_use_color ? run.color : palette.preedit_text
						if sl := styled_run_line(&h.font, line, run); sl != nil {
							_ = shaped_draw(&h.font, r, sl, run_x, baseline, pre_col, scale_x, scale_y)
						} else {
							_ = font_draw_text_baseline_face(&h.font, r, layout.preedit, run_x, baseline, run.px, run.style, pre_col, scale_x, scale_y)
						}
						if run.underline && run.width > 0 {
							ul_y := math.floor(baseline) + max(math.round(run.px * 0.12), 2)
							ul_h := max(math.round(run.px * 0.06), 1)
							ul_rect := scale_frect(sdl.FRect{x = run_x, y = ul_y, w = run.width, h = ul_h}, scale_x, scale_y)
							sdl.SetRenderDrawColor(r, pre_col.r, pre_col.g, pre_col.b, pre_col.a)
							fill_rect_snapped(r, ul_rect)
						}
						if run.strikethrough && run.width > 0 {
							styled_draw_strikethrough(r, run_x, baseline, run.width, run.px, run.ascender, pre_col, scale_x, scale_y)
						}
					}
				} else {
					if run.is_image {
						inline_image_draw_run(h, layout.element_id, run, run_x, baseline, scale_x, scale_y, frame_canvas_scale(h.frame, layout.zoomed))
					} else {
						seg := layout.committed[run.byte_start:run.byte_end]
						if seg == "\t" {
							// A tab stop gap paints no glyph (its underline
							// below still spans the advance).
						} else if sl := styled_run_line(&h.font, line, run); sl != nil {
							editing_draw_shaped_run(&h.font, r, sl, run_x, baseline, run.color, palette, layout.sel_start - run.byte_start, layout.sel_end - run.byte_start, scale_x, scale_y, layout.device_baseline)
						} else if len(seg) > 0 {
							editing_draw_run(&h.font, r, seg, run_x, baseline, run.px, run.style, run.color, palette, layout.sel_start - run.byte_start, layout.sel_end - run.byte_start, scale_x, scale_y, layout.device_baseline)
						}
					}
					if !run.is_image && run.underline && run.width > 0 {
						ul_y := math.floor(baseline) + max(math.round(run.px * 0.12), 2)
						ul_h := max(math.round(run.px * 0.06), 1)
						ul_rect := scale_frect(sdl.FRect{x = run_x, y = ul_y, w = run.width, h = ul_h}, scale_x, scale_y)
						sdl.SetRenderDrawColor(r, run.color.r, run.color.g, run.color.b, run.color.a)
						fill_rect_snapped(r, ul_rect)
					}
					if !run.is_image && run.strikethrough && run.width > 0 {
						styled_draw_strikethrough_run(layout, h, line, run, run_x, baseline, palette, focused || draw_selection, scale_x, scale_y)
					}
					if !layout.composing && !run.is_image {
						styled_draw_spelling(layout, h, line, run, run_x, baseline, spell_words, spell_typing, scale_x, scale_y)
					}
				}
			}
			if len(layout.links) > 0 {
				inline_links_draw_focus_ring(layout, h, line, draw_origin_x, draw_origin_y, scale_x, scale_y)
			}
		}
		if line_split {
			restore := base_clip
			_ = sdl.SetRenderClipRect(r, &restore)
		}
	}

	// 3. Caret (focused, visible blink phase).
	if focused && !h.caret_blink.hidden {
		cx, cy, cpx, _, _ := styled_layout_caret(layout, &h.font, h.text_edit.session.caret)
		caret_rect := scale_frect(sdl.FRect{x = draw_origin_x + cx, y = draw_origin_y + cy - 3, w = TEXT_EDIT_CARET_WIDTH, h = cpx + 6}, scale_x, scale_y)
		field_fill_rect_clipped(r, caret_rect, palette.caret, rclip)
	}
}

// Highlight_Rect is one painted piece of a text highlight (#291, #460),
// relative to the layout's text origin (layout.text_x, layout.first_line_y)
// before scrolling. Without background_radius or background_padding, each piece
// covers one visual span in the selection's line box (line.y - 3,
// line.max_px + 6 tall). When either chip field is set, is_chip is true,
// contiguous visual spans on the line are joined into one piece with horizontal
// padding applied and vertical bounds centred on the glyphs' ascender/descender,
// and radius carries the corner radius in logical points.
@(private = "package")
Highlight_Rect :: struct {
	x, y, width, height: f32,
	color:               dagda.Color,
	start, end:          int,  // the committed bytes this piece paints behind
	radius:              f32,  // logical points (0 when sharp)
	is_chip:             bool, // true when background_radius or background_padding is set
}

// styled_line_highlight_rects appends the rectangles that paint highlights
// (sorted, non-overlapping, from dagda.text_highlights_resolve) behind the
// committed runs of line. Geometry comes from the same shaped spans that
// place the selection and hit-test the line, so a highlight follows wrapping
// and bidirectional reordering exactly as the glyphs do. A preedit run is
// not highlighted (it has its own decoration), nor is the line's newline.
@(private = "package")
styled_line_highlight_rects :: proc(layout: ^Styled_Text_Layout, font: ^Font, line: Styled_Line, highlights: []dagda.Text_Highlight, out: ^[dynamic]Highlight_Rect, canvas_scale: f32 = 1) {
	if len(highlights) == 0 || line.run_end <= line.run_start {
		return
	}
	// First highlight that ends after the line starts.
	lo, hi := 0, len(highlights)
	for lo < hi {
		mid := (lo + hi) / 2
		if highlights[mid].end <= line.byte_start { lo = mid + 1 } else { hi = mid }
	}
	if lo >= len(highlights) || highlights[lo].start >= line.byte_end {
		return
	}

	hl_is_chip :: proc(hl: dagda.Text_Highlight) -> bool {
		_, has_r := hl.background_radius.?
		_, has_p := hl.background_padding.?
		return has_r || has_p
	}
	maybe_f32_eq :: proc(a, b: Maybe(f32)) -> bool {
		va, ha := a.?
		vb, hb := b.?
		return ha == hb && (!ha || va == vb)
	}

	any_chip := false
	for k := lo; k < len(highlights) && highlights[k].start < line.byte_end; k += 1 {
		if hl_is_chip(highlights[k]) {
			any_chip = true
			break
		}
	}

	spans := make([dynamic]Shaped_Span, 0, 4, context.temp_allocator)
	defer delete(spans)

	if !any_chip {
		for run in layout.runs[line.run_start:line.run_end] {
			if run.is_preedit || run.byte_end <= run.byte_start {
				continue
			}
			for k := lo; k < len(highlights) && highlights[k].start < run.byte_end; k += 1 {
				hl := highlights[k]
				if hl.end <= run.byte_start {
					continue
				}
				a, b := max(hl.start, run.byte_start), min(hl.end, run.byte_end)
				clear(&spans)
				if run.is_image {
					append(&spans, Shaped_Span{0, run.width})
				} else if sl := styled_run_line(font, line, run); sl != nil {
					shaped_selection_spans(sl, a - run.byte_start, b - run.byte_start, &spans)
				} else {
					x0 := font_measure_width_face(font, layout.committed[run.byte_start:a], run.px, run.style)
					x1 := x0 + font_measure_width_face(font, layout.committed[a:b], run.px, run.style)
					append(&spans, Shaped_Span{x0, x1})
				}
				for sp in spans {
					if sp.x1 > sp.x0 {
						append(out, Highlight_Rect{
							x = line.origin_x + run.x + sp.x0, y = line.y - 3,
							width = sp.x1 - sp.x0, height = line.max_px + 6,
							color = hl.background, start = a, end = b,
						})
					}
				}
			}
		}
		return
	}

	chip_spans := make([dynamic]Shaped_Span, 0, 4, context.temp_allocator)
	defer delete(chip_spans)
	for k := lo; k < len(highlights) && highlights[k].start < line.byte_end; {
		hl := highlights[k]
		if !hl_is_chip(hl) {
			for run in layout.runs[line.run_start:line.run_end] {
				if run.is_preedit || run.byte_end <= run.byte_start || hl.end <= run.byte_start || hl.start >= run.byte_end {
					continue
				}
				a, b := max(hl.start, run.byte_start), min(hl.end, run.byte_end)
				clear(&spans)
				if run.is_image {
					append(&spans, Shaped_Span{0, run.width})
				} else if sl := styled_run_line(font, line, run); sl != nil {
					shaped_selection_spans(sl, a - run.byte_start, b - run.byte_start, &spans)
				} else {
					x0 := font_measure_width_face(font, layout.committed[run.byte_start:a], run.px, run.style)
					x1 := x0 + font_measure_width_face(font, layout.committed[a:b], run.px, run.style)
					append(&spans, Shaped_Span{x0, x1})
				}
				for sp in spans {
					if sp.x1 > sp.x0 {
						append(out, Highlight_Rect{
							x = line.origin_x + run.x + sp.x0, y = line.y - 3,
							width = sp.x1 - sp.x0, height = line.max_px + 6,
							color = hl.background, start = a, end = b,
						})
					}
				}
			}
			k += 1
			continue
		}

		// Join adjacent highlights that differ only in text colour so one
		// chip with mixed ink colours paints as a single seamless shape.
		grp_start := hl.start
		grp_end := hl.end
		k2 := k + 1
		for k2 < len(highlights) && highlights[k2].start < line.byte_end {
			nxt := highlights[k2]
			if nxt.start != grp_end || nxt.background != hl.background ||
			   !maybe_f32_eq(nxt.background_radius, hl.background_radius) ||
			   !maybe_f32_eq(nxt.background_padding, hl.background_padding) {
				break
			}
			grp_end = nxt.end
			k2 += 1
		}
		k = k2

		clear(&chip_spans)
		max_asc, max_desc: f32
		for run in layout.runs[line.run_start:line.run_end] {
			if run.is_preedit || run.byte_end <= run.byte_start || grp_end <= run.byte_start || grp_start >= run.byte_end {
				continue
			}
			a, b := max(grp_start, run.byte_start), min(grp_end, run.byte_end)
			clear(&spans)
			if run.is_image {
				append(&spans, Shaped_Span{0, run.width})
			} else if sl := styled_run_line(font, line, run); sl != nil {
				shaped_selection_spans(sl, a - run.byte_start, b - run.byte_start, &spans)
			} else {
				x0 := font_measure_width_face(font, layout.committed[run.byte_start:a], run.px, run.style)
				x1 := x0 + font_measure_width_face(font, layout.committed[a:b], run.px, run.style)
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
					asc := run.ascender > 0 ? run.ascender : font_ascender_face(font, run.px, run.style)
					desc := font_descender_face(font, run.px, run.style)
					max_asc = max(max_asc, asc)
					max_desc = max(max_desc, desc)
				}
			}
		}
		if len(chip_spans) == 0 {
			continue
		}
		merge_visual_spans(&chip_spans)
		chip_y, chip_h := text_chip_vertical_bounds(line, font, max_asc, max_desc)
		rad_pt := hl.background_radius.? or_else 0
		pad := (hl.background_padding.? or_else 0) * canvas_scale
		piece_start := max(grp_start, line.byte_start)
		piece_end := min(grp_end, line.byte_end)
		for sp in chip_spans {
			append(out, Highlight_Rect{
				x       = sp.x0 - pad,
				y       = chip_y,
				width   = (sp.x1 - sp.x0) + 2 * pad,
				height  = chip_h,
				color   = hl.background,
				start   = piece_start,
				end     = piece_end,
				radius  = rad_pt,
				is_chip = true,
			})
		}
	}
}

// styled_draw_spelling underlines the part of each misspelled word that falls
// in run, under the run's own glyphs (a word may cross runs of different
// sizes, and bidirectional text may split it into several spans).
@(private = "package")
styled_draw_spelling :: proc(layout: ^Styled_Text_Layout, h: ^Host, line: Styled_Line, run: Styled_Run, run_x, baseline: f32, words: []dagda.Spell_Range, typing_start: int, scale_x, scale_y: f32) {
	if len(words) == 0 || run.byte_end <= run.byte_start {
		return
	}
	spans := make([dynamic]Shaped_Span, 0, 4)
	defer delete(spans)
	for w in words {
		if w.start == typing_start || w.end <= run.byte_start || w.start >= run.byte_end {
			continue
		}
		a, b := max(w.start, run.byte_start), min(w.end, run.byte_end)
		clear(&spans)
		if sl := styled_run_line(&h.font, line, run); sl != nil {
			shaped_selection_spans(sl, a - run.byte_start, b - run.byte_start, &spans)
		} else {
			x0 := font_measure_width_face(&h.font, layout.committed[run.byte_start:a], run.px, run.style)
			x1 := x0 + font_measure_width_face(&h.font, layout.committed[a:b], run.px, run.style)
			append(&spans, Shaped_Span{x0, x1})
		}
		for sp in spans {
			spell_draw_wave(h, run_x + sp.x0, run_x + sp.x1, math.floor(baseline) + max(math.round(run.px * 0.14), 2), run.px, scale_x, scale_y)
		}
	}
}
