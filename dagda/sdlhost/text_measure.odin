package sdlhost

import "core:math"
import "core:mem"
import "core:strings"
import "dagda:dagda"

// Public text measurement API (#339).
//
// Measures plain and styled text in logical points using the same shaping,
// fallback fonts, bidi/RTL, line-breaking, and paragraph-indent geometry that
// labels paint.
//
// Thread safety:
//   - measure_text, measure_text_metrics, and measure_styled_text read the
//     active host window's Font and must be called on the host thread inside
//     App.view or App.canvas builders. Outside a builder they return zero /
//     ok = false. Never call them from a worker thread.
//   - measure_text_with_font, measure_text_metrics_with_font, and
//     measure_styled_text_with_font operate only on the passed ^Font and are
//     safe from any thread provided each thread owns its own Font instance
//     (do not share one ^Font concurrently across threads).
//
// Caching:
//   Results are stored in Font.measure_cache (a bounded two-generation cache,
//   cleared automatically by font_clear_metrics / font_destroy). Repeated
//   measurements of hundreds or thousands of rows hit the cache with zero
//   heap allocations per hit.

// Text_Metrics is the measured geometry of a plain or styled text block in
// logical points, matching what a Label paints.
Text_Metrics :: struct {
	size:       dagda.Size, // width of the widest visual line (including indents) and total height
	line_count: int,        // number of visual lines (>= 1 on success, 0 when unmeasured)
	baseline:   f32,        // distance from the top of the first visual line to its baseline
}

// Per-generation limit for Font.measure_cache. Two generations (curr + prev)
// hold up to 2 * TEXT_MEASURE_GEN_LIMIT entries per kind so measuring 1,000+
// rows per rebuild never thrashes on a generation rollover.
@(private = "package")
TEXT_MEASURE_GEN_LIMIT :: 2048

@(private = "file")
Plain_Measure_Key :: struct {
	text:           string,
	font_size_bits: u32,
	max_width_bits: u32,
	family:         u8,
	style:          Font_Style_Face, // from the weight (font_weight_style)
}

@(private = "file")
Styled_Measure_Key :: struct {
	text:           string,
	font_size_bits: u32,
	max_width_bits: u32,
	family:         u8,
	style_h1:       u64,
	style_h2:       u64,
}

// Text_Measure_Cache caches Text_Metrics on a Font across rebuilds. Its zero
// value is empty and allocates nothing for apps that never call measure_text*.
@(private = "package")
Text_Measure_Cache :: struct {
	plain_curr:  map[Plain_Measure_Key]Text_Metrics,
	plain_prev:  map[Plain_Measure_Key]Text_Metrics,
	styled_curr: map[Styled_Measure_Key]Text_Metrics,
	styled_prev: map[Styled_Measure_Key]Text_Metrics,
	hits:        u64,
	misses:      u64,
}

@(private = "file")
text_measure_clear_plain_map :: proc(m: ^map[Plain_Measure_Key]Text_Metrics, alloc: mem.Allocator) {
	for k in m {
		delete(k.text, alloc)
	}
	delete(m^)
	m^ = nil
}

@(private = "file")
text_measure_clear_styled_map :: proc(m: ^map[Styled_Measure_Key]Text_Metrics, alloc: mem.Allocator) {
	for k in m {
		delete(k.text, alloc)
	}
	delete(m^)
	m^ = nil
}

@(private = "package")
text_measure_cache_clear :: proc(cache: ^Text_Measure_Cache, alloc: mem.Allocator) {
	if cache == nil {
		return
	}
	a := alloc
	if a.procedure == nil {
		a = context.allocator
	}
	text_measure_clear_plain_map(&cache.plain_curr, a)
	text_measure_clear_plain_map(&cache.plain_prev, a)
	text_measure_clear_styled_map(&cache.styled_curr, a)
	text_measure_clear_styled_map(&cache.styled_prev, a)
	cache.hits = 0
	cache.misses = 0
}

@(private = "file")
measure_cache_owner :: proc(font: ^Font) -> mem.Allocator {
	if font.allocator.procedure != nil {
		return font.allocator
	}
	return context.allocator
}

@(private = "file")
measure_clone_text :: proc(s: string, alloc: mem.Allocator) -> (string, bool) {
	if len(s) == 0 {
		return "", true
	}
	out, err := strings.clone(s, alloc)
	if err != nil || len(out) != len(s) {
		delete(out, alloc)
		return "", false
	}
	return out, true
}

@(private = "file")
measure_plain_cache_put :: proc(font: ^Font, key: Plain_Measure_Key, val: Text_Metrics) {
	alloc := measure_cache_owner(font)
	cache := &font.measure_cache
	if len(cache.plain_curr) >= TEXT_MEASURE_GEN_LIMIT {
		text_measure_clear_plain_map(&cache.plain_prev, alloc)
		cache.plain_prev = cache.plain_curr
		cache.plain_curr = nil
	}
	if cache.plain_curr.allocator.procedure == nil {
		cache.plain_curr.allocator = alloc
	}
	owned, ok := measure_clone_text(key.text, alloc)
	if !ok {
		return
	}
	k := key
	k.text = owned
	if _, err := map_insert(&cache.plain_curr, k, val); err != nil || k not_in cache.plain_curr {
		delete(owned, alloc)
	}
}

@(private = "file")
measure_styled_cache_put :: proc(font: ^Font, key: Styled_Measure_Key, val: Text_Metrics) {
	alloc := measure_cache_owner(font)
	cache := &font.measure_cache
	if len(cache.styled_curr) >= TEXT_MEASURE_GEN_LIMIT {
		text_measure_clear_styled_map(&cache.styled_prev, alloc)
		cache.styled_prev = cache.styled_curr
		cache.styled_curr = nil
	}
	if cache.styled_curr.allocator.procedure == nil {
		cache.styled_curr.allocator = alloc
	}
	owned, ok := measure_clone_text(key.text, alloc)
	if !ok {
		return
	}
	k := key
	k.text = owned
	if _, err := map_insert(&cache.styled_curr, k, val); err != nil || k not_in cache.styled_curr {
		delete(owned, alloc)
	}
}

@(private = "file")
measure_valid_font_size :: proc(font_size: f32) -> bool {
	return font_size > 0 && !math.is_nan(font_size) && !math.is_inf(font_size)
}

@(private = "file")
measure_norm_max_width :: proc(max_width: f32) -> f32 {
	if !(max_width > 0) || math.is_nan(max_width) || math.is_inf(max_width) {
		return 0
	}
	return max_width
}

@(private = "file")
measure_f32_bits :: proc(v: f32) -> u32 {
	if v == 0 {
		return 0 // canonicalize -0.0 to +0.0
	}
	return transmute(u32)v
}

// Dual 64-bit hash (FNV-1a + SplitMix64 mixing) for style/indent/tab keys.
@(private = "file")
Measure_Hash :: struct {
	h1: u64,
	h2: u64,
}

@(private = "file")
measure_hash_init :: proc() -> Measure_Hash {
	return {h1 = 14695981039346656037, h2 = 0x9e3779b97f4a7c15}
}

@(private = "file")
measure_hash_u64 :: proc(h: ^Measure_Hash, v: u64) {
	h.h1 = (h.h1 ~ v) * 1099511628211
	x := h.h2 ~ (v + 0x9e3779b97f4a7c15)
	x = (x ~ (x >> 30)) * 0xbf58476d1ce4e5b9
	x = (x ~ (x >> 27)) * 0x94d049bb133111eb
	h.h2 = x ~ (x >> 31)
}

@(private = "file")
measure_via_styled_layout :: proc(
	font: ^Font,
	text: string,
	font_size: f32,
	max_width: f32,
	font_family: string,
	family_idx: u8,
	id: dagda.Object_Id,
	valid_spans: []dagda.Text_Style_Span,
	valid_indents: []dagda.Paragraph_Indent,
	valid_tabs: []dagda.Paragraph_Tabs,
	weight := dagda.Font_Weight.Regular,
	valid_spacings: []dagda.Paragraph_Spacing = nil,
) -> Text_Metrics {
	wrap := max_width > 0
	wrap_ids := [1]dagda.Object_Id{id}
	fam_entries := [1]dagda.Text_Family_Entry{{id = id, family = font_family}}
	frame := dagda.Frame{
		paragraph_indents = valid_indents,
		paragraph_tabs    = valid_tabs,
		paragraph_spacings = valid_spacings,
		text_families     = len(font_family) > 0 ? fam_entries[:] : nil,
		wrap_text_targets = wrap ? wrap_ids[:] : nil,
	}
	entry := dagda.Styled_Text_Entry{
		id    = id,
		spans = valid_spans,
	}
	// When unconstrained, give a large virtual view width so paragraph indents
	// are not clamped to zero; paragraph_aligns are omitted (.Left) so line
	// origins stay at their start indent rather than shifting toward view_w.
	view_w := wrap ? max_width : f32(1e9)
	bounds := dagda.Rect{width = wrap ? max_width + 2 * LABEL_INSET : 1e9, height = 1e9}

	layout := styled_text_layout_build(
		font,
		frame,
		bounds,
		text,
		entry,
		{},
		allocator = context.temp_allocator,
		default_px = font_size,
		default_align = .Left,
		default_valign = .Top,
		explicit_view_w = view_w,
		use_paragraph_cache = false,
		base_weight = weight,
	)
	defer styled_text_layout_destroy(&layout)

	max_w: f32 = 0
	prev_para := -1
	for ln in layout.lines {
		is_first := ln.paragraph != prev_para
		prev_para = ln.paragraph
		ind_left, ind_first, _ := dagda.paragraph_indent_of(frame, id, ln.paragraph)
		raw_ind := is_first ? (ind_left + ind_first) : ind_left
		start_ind := wrap ? clamp(raw_ind, 0, max_width) : max(raw_ind, 0)
		extent := start_ind + ln.width
		if extent > max_w {
			max_w = extent
		}
	}
	baseline := len(layout.lines) > 0 ? layout.lines[0].ascender : font_ascender_face(font, font_size, {family = family_idx})
	return Text_Metrics{
		size       = {width = max_w, height = layout.total_height},
		line_count = len(layout.lines),
		baseline   = baseline,
	}
}

// measure_text_metrics_with_font measures plain text using font, returning
// size, visual line count, and first-line baseline in logical points.
//
// When max_width > 0, paragraphs soft-wrap at UAX #14 opportunities using the
// same shaping, fallback, and bidi/RTL rules that wrapped labels paint with.
// When max_width <= 0 (or non-finite), only hard line breaks split lines.
//
// Thread safety: safe from any thread provided font is not used concurrently
// by another thread.
measure_text_metrics_with_font :: proc(
	font: ^Font,
	text: string,
	font_size: f32,
	max_width: f32 = 0,
	font_family: string = "",
	weight := dagda.Font_Weight.Regular,
) -> (metrics: Text_Metrics, ok: bool) {
	if font == nil || !font.loaded || !measure_valid_font_size(font_size) {
		return {}, false
	}
	mw := measure_norm_max_width(max_width)
	fam_trimmed := dagda.text_family_trim(font_family)
	family := len(fam_trimmed) > 0 ? font_family_index(font, fam_trimmed) : u8(0)

	key := Plain_Measure_Key{
		text           = text,
		font_size_bits = measure_f32_bits(font_size),
		max_width_bits = measure_f32_bits(mw),
		family         = family,
		style          = font_weight_style(font, weight),
	}
	if cached, found := font.measure_cache.plain_curr[key]; found {
		font.measure_cache.hits += 1
		return cached, true
	}
	if cached, found := font.measure_cache.plain_prev[key]; found {
		font.measure_cache.hits += 1
		measure_plain_cache_put(font, key, cached)
		return cached, true
	}
	font.measure_cache.misses += 1

	result: Text_Metrics
	if mw > 0 {
		// The wrapped layout label_draw paints, at the weight it paints.
		result = measure_via_styled_layout(font, text, font_size, mw, fam_trimmed, family, 0, nil, nil, nil, weight)
	} else {
		face := Run_Face{family = family, style = key.style}
		line_h := math.ceil(font_size * 1.35)
		asc := font_ascender_face(font, font_size, face)
		if !label_is_multiline(text) {
			tw := len(text) > 0 ? font_measure_width_face(font, text, font_size, face) : 0
			result = Text_Metrics{
				size       = {width = tw, height = line_h},
				line_count = 1,
				baseline   = asc,
			}
		} else {
			widest: f32 = 0
			line_count := 0
			start := 0
			for i := 0; i <= len(text); i += 1 {
				at_end := i == len(text)
				if !at_end && text[i] != '\n' && text[i] != '\r' {
					continue
				}
				if i > start {
					w := font_measure_width_face(font, text[start:i], font_size, face)
					if w > widest {
						widest = w
					}
				}
				line_count += 1
				if at_end {
					break
				}
				if text[i] == '\r' && i + 1 < len(text) && text[i + 1] == '\n' {
					i += 1
				}
				start = i + 1
			}
			result = Text_Metrics{
				size       = {width = widest, height = f32(line_count) * line_h},
				line_count = line_count,
				baseline   = asc,
			}
		}
	}

	measure_plain_cache_put(font, key, result)
	return result, true
}

// measure_text_with_font measures plain text using font and returns its size
// in logical points, or {} when font is unloaded or font_size is invalid.
measure_text_with_font :: proc(
	font: ^Font,
	text: string,
	font_size: f32,
	max_width: f32 = 0,
	font_family: string = "",
	weight := dagda.Font_Weight.Regular,
) -> dagda.Size {
	m, ok := measure_text_metrics_with_font(font, text, font_size, max_width, font_family, weight)
	return ok ? m.size : {}
}

// measure_styled_text_with_font measures styled text (inline spans, paragraph
// indents, optional tab stops, optional line and paragraph spacing, and
// optional wrapping at max_width) using font,
// returning size, visual line count, and first-line baseline in logical points.
//
// Invalid spans, indents, or tabs are ignored deterministically just as
// host_resolve_styled_texts does; indents and tabs are filtered by styled.id
// so an app can pass its App.paragraph_indents slice directly or pass ad-hoc
// entries with id = 0 alongside a zero-id Styled_Text_Entry.
//
// Thread safety: safe from any thread provided font is not used concurrently
// by another thread.
measure_styled_text_with_font :: proc(
	font: ^Font,
	text: string,
	font_size: f32,
	styled: dagda.Styled_Text_Entry = {},
	indents: []dagda.Paragraph_Indent = nil,
	max_width: f32 = 0,
	font_family: string = "",
	tabs: []dagda.Paragraph_Tabs = nil,
	weight := dagda.Font_Weight.Regular,
	spacings: []dagda.Paragraph_Spacing = nil,
) -> (metrics: Text_Metrics, ok: bool) {
	if font == nil || !font.loaded || !measure_valid_font_size(font_size) {
		return {}, false
	}
	mw := measure_norm_max_width(max_width)
	fam_trimmed := dagda.text_family_trim(font_family)
	family := len(fam_trimmed) > 0 ? font_family_index(font, fam_trimmed) : u8(0)

	// Fast path: no spans, indents, tabs or spacing at all -> share the plain cache.
	if len(styled.spans) == 0 && len(indents) == 0 && len(tabs) == 0 && len(spacings) == 0 {
		return measure_text_metrics_with_font(font, text, font_size, mw, fam_trimmed, weight)
	}

	// Validate inputs and compute the style fingerprint without persistent
	// allocations. Background-only spans never affect layout and are skipped.
	h := measure_hash_init()
	valid_span_count := 0
	for sp in styled.spans {
		if !dagda.text_style_span_valid(text, sp) {
			continue
		}
		san := dagda.text_style_sanitize(sp.style)
		if dagda.text_style_only_background(san) {
			continue
		}
		valid_span_count += 1
		measure_hash_u64(&h, 1)
		measure_hash_u64(&h, u64(sp.start))
		measure_hash_u64(&h, u64(sp.end))
		flags: u64 = 0
		if b, has := san.bold.?; has { flags |= b ? 3 : 1 }
		if it, has := san.italic.?; has { flags |= it ? (3 << 2) : (1 << 2) }
		if ul, has := san.underline.?; has { flags |= ul ? (3 << 4) : (1 << 4) }
		if sz, has := dagda.text_style_font_size(san); has {
			flags |= 1 << 6
			measure_hash_u64(&h, u64(measure_f32_bits(sz)))
		}
		if c, has := san.color.?; has {
			flags |= 1 << 7
			measure_hash_u64(&h, u64(c.r) | (u64(c.g) << 8) | (u64(c.b) << 16) | (u64(c.a) << 24))
		}
		if fam_name, has := dagda.text_style_font_family(san); has {
			flags |= 1 << 8
			measure_hash_u64(&h, u64(font_family_index(font, fam_name)))
		}
		if ls, has := dagda.text_style_letter_spacing(san); has {
			flags |= 1 << 9
			measure_hash_u64(&h, u64(measure_f32_bits(ls)))
		}
		measure_hash_u64(&h, flags)
	}
	measure_hash_u64(&h, 0x1111_2222_3333_4444)
	measure_hash_u64(&h, u64(font_weight_style(font, weight)))

	valid_indent_count := 0
	for e in indents {
		if e.id != styled.id || !dagda.paragraph_indent_valid(e) {
			continue
		}
		valid_indent_count += 1
		measure_hash_u64(&h, 2)
		measure_hash_u64(&h, u64(e.paragraph))
		measure_hash_u64(&h, u64(measure_f32_bits(e.left)))
		measure_hash_u64(&h, u64(measure_f32_bits(e.first_line)))
	}
	measure_hash_u64(&h, 0x5555_6666_7777_8888)

	valid_tab_count := 0
	for e in tabs {
		if e.id != styled.id || !dagda.tab_stop_valid(e) {
			continue
		}
		valid_tab_count += 1
		measure_hash_u64(&h, 3)
		measure_hash_u64(&h, u64(e.paragraph))
		measure_hash_u64(&h, u64(measure_f32_bits(e.default_interval)))
		measure_hash_u64(&h, u64(len(e.stops)))
		for st in e.stops {
			measure_hash_u64(&h, u64(measure_f32_bits(st.position)))
			measure_hash_u64(&h, u64(st.align) | (u64(u32(st.decimal)) << 8))
		}
	}

	measure_hash_u64(&h, 0x9999_aaaa_bbbb_cccc)
	valid_spacing_count := 0
	for e in spacings {
		if e.id != styled.id || !dagda.paragraph_spacing_valid(e) {
			continue
		}
		valid_spacing_count += 1
		measure_hash_u64(&h, 4)
		measure_hash_u64(&h, u64(e.paragraph))
		measure_hash_u64(&h, u64(measure_f32_bits(e.line_spacing)))
		measure_hash_u64(&h, u64(measure_f32_bits(e.space_before)))
		measure_hash_u64(&h, u64(measure_f32_bits(e.space_after)))
	}

	if valid_span_count == 0 && valid_indent_count == 0 && valid_tab_count == 0 && valid_spacing_count == 0 {
		return measure_text_metrics_with_font(font, text, font_size, mw, fam_trimmed, weight)
	}

	key := Styled_Measure_Key{
		text           = text,
		font_size_bits = measure_f32_bits(font_size),
		max_width_bits = measure_f32_bits(mw),
		family         = family,
		style_h1       = h.h1,
		style_h2       = h.h2,
	}
	if cached, found := font.measure_cache.styled_curr[key]; found {
		font.measure_cache.hits += 1
		return cached, true
	}
	if cached, found := font.measure_cache.styled_prev[key]; found {
		font.measure_cache.hits += 1
		measure_styled_cache_put(font, key, cached)
		return cached, true
	}
	font.measure_cache.misses += 1

	valid_spans: [dynamic]dagda.Text_Style_Span
	valid_indents: [dynamic]dagda.Paragraph_Indent
	valid_tabs: [dynamic]dagda.Paragraph_Tabs
	valid_spacings: [dynamic]dagda.Paragraph_Spacing
	defer {
		delete(valid_spans)
		delete(valid_indents)
		delete(valid_tabs)
		delete(valid_spacings)
	}
	if valid_spacing_count > 0 {
		valid_spacings = make([dynamic]dagda.Paragraph_Spacing, 0, valid_spacing_count, context.temp_allocator)
		for e in spacings {
			if e.id == styled.id && dagda.paragraph_spacing_valid(e) {
				append(&valid_spacings, e)
			}
		}
	}
	if valid_span_count > 0 {
		valid_spans = make([dynamic]dagda.Text_Style_Span, 0, valid_span_count, context.temp_allocator)
		for sp in styled.spans {
			if !dagda.text_style_span_valid(text, sp) {
				continue
			}
			san := dagda.text_style_sanitize(sp.style)
			if dagda.text_style_only_background(san) {
				continue
			}
			append(&valid_spans, dagda.Text_Style_Span{start = sp.start, end = sp.end, style = san})
		}
	}
	if valid_indent_count > 0 {
		valid_indents = make([dynamic]dagda.Paragraph_Indent, 0, valid_indent_count, context.temp_allocator)
		for e in indents {
			if e.id == styled.id && dagda.paragraph_indent_valid(e) {
				append(&valid_indents, e)
			}
		}
	}
	if valid_tab_count > 0 {
		valid_tabs = make([dynamic]dagda.Paragraph_Tabs, 0, valid_tab_count, context.temp_allocator)
		for e in tabs {
			if e.id == styled.id && dagda.tab_stop_valid(e) {
				append(&valid_tabs, e)
			}
		}
	}

	result := measure_via_styled_layout(
		font,
		text,
		font_size,
		mw,
		fam_trimmed,
		family,
		styled.id,
		valid_spans[:],
		valid_indents[:],
		valid_tabs[:],
		weight,
		valid_spacings[:],
	)
	measure_styled_cache_put(font, key, result)
	return result, true
}

// measure_text measures plain text using the active host window's font inside
// an App.view or App.canvas builder, returning its size in logical points.
// Pass max_width > 0 to measure a wrapped paragraph at that width.
//
// Host-thread only; returns {} outside a builder or when font_size is invalid.
measure_text :: proc(
	text: string,
	font_size: f32,
	max_width: f32 = 0,
	font_family: string = "",
	weight := dagda.Font_Weight.Regular,
) -> dagda.Size {
	m, ok := measure_text_metrics(text, font_size, max_width, font_family, weight)
	return ok ? m.size : {}
}

// measure_text_metrics measures plain text using the active host window's font
// inside an App.view or App.canvas builder, returning size, visual line count,
// and first-line baseline in logical points.
//
// Host-thread only; returns ({}, false) outside a builder.
measure_text_metrics :: proc(
	text: string,
	font_size: f32,
	max_width: f32 = 0,
	font_family: string = "",
	weight := dagda.Font_Weight.Regular,
) -> (metrics: Text_Metrics, ok: bool) {
	if !dispatch_in_builder || dispatch_host == nil {
		return {}, false
	}
	dispatch_host.font.registered = dispatch_host.app.font_families
	return measure_text_metrics_with_font(&dispatch_host.font, text, font_size, max_width, font_family, weight)
}

// measure_styled_text measures styled text (inline spans, paragraph indents,
// optional tab stops, optional line and paragraph spacing (#323), and
// optional wrapping at max_width) using the active
// host window's font inside an App.view or App.canvas builder.
//
// Host-thread only; returns ({}, false) outside a builder.
measure_styled_text :: proc(
	text: string,
	font_size: f32,
	styled: dagda.Styled_Text_Entry = {},
	indents: []dagda.Paragraph_Indent = nil,
	max_width: f32 = 0,
	font_family: string = "",
	tabs: []dagda.Paragraph_Tabs = nil,
	weight := dagda.Font_Weight.Regular,
	spacings: []dagda.Paragraph_Spacing = nil,
) -> (metrics: Text_Metrics, ok: bool) {
	if !dispatch_in_builder || dispatch_host == nil {
		return {}, false
	}
	dispatch_host.font.registered = dispatch_host.app.font_families
	return measure_styled_text_with_font(&dispatch_host.font, text, font_size, styled, indents, max_width, font_family, tabs, weight, spacings)
}
