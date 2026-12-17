package codeview

import "core:math"
import "dagda:dagda"
import "dagda:dagda/highlight"
import "dagda:dagda/sdlhost"

// Block entry point for embedding static syntax-highlighted code blocks inside
// another view, such as a Markdown renderer (#408) (#409).
//
// Callers pass (language, text) and get either:
//   - measure_block + emit_block: emits a complete rounded code block (surface,
//     optional language badge, optional non-selectable gutter line numbers, and
//     selectable syntax-highlighted monospace code.line labels with stable IDs);
//   - highlight.highlight_block(language, text, theme): pure-Odin data API that
//     returns []dagda.Text_Style_Span directly over the full text for single-
//     label rendering.

Block_Options :: struct {
	font_size:           f32,
	font_family:         string,
	show_line_numbers:   bool,
	show_language_badge: bool,
	wrap:                bool,
	padding:             f32,
	corner_radius:       f32,
	theme:               highlight.Theme,
	registry:            ^highlight.Registry,
}

Block_Result :: struct {
	bounds:              dagda.Rect,
	line_count:          int,
	recognized_language: bool,
}

default_block_options :: proc(dark := true) -> Block_Options {
	return Block_Options{
		font_size           = DEFAULT_FONT_SIZE,
		font_family         = DEFAULT_MONO_FAMILY,
		show_line_numbers   = false,
		show_language_badge = true,
		wrap                = false,
		padding             = 10,
		corner_radius       = 6,
		theme               = dark ? highlight.theme_dark() : highlight.theme_light(),
	}
}

@(private = "file")
resolve_block_opts :: proc(opts: Block_Options) -> Block_Options {
	o := opts
	if !(o.font_size > 0) {
		o.font_size = DEFAULT_FONT_SIZE
	}
	if len(o.font_family) == 0 {
		o.font_family = DEFAULT_MONO_FAMILY
	}
	if o.theme.background.a == 0 {
		o.theme = highlight.theme_dark()
	}
	if o.padding <= 0 {
		o.padding = 10
	}
	return o
}

@(private = "file")
count_text_lines :: proc(text: string) -> (lines: int, max_len: int) {
	n := len(text)
	if n == 0 {
		return 0, 0
	}
	start := 0
	for i := 0; i <= n; i += 1 {
		if i == n || text[i] == '\n' {
			end := i
			if end > start && text[end - 1] == '\r' {
				end -= 1
			}
			if i == n && start == n && lines > 0 {
				break
			}
			lines += 1
			if end - start > max_len {
				max_len = end - start
			}
			start = i + 1
		}
	}
	return lines, max_len
}

// measure_block computes the logical size needed to draw a fenced code block
// of (language, text) inside max_width (or intrinsic width if max_width <= 0).
measure_block :: proc(language: string, text: string, max_width: f32, opts := Block_Options{}) -> dagda.Size {
	o := resolve_block_opts(opts)
	lines, max_len := count_text_lines(text)
	row_h := single_row_height(o.font_size)
	header_h: f32 = (o.show_language_badge && len(language) > 0) ? (o.font_size + 10) : 0
	char_w := o.font_size * 0.62
	if sz := sdlhost.measure_text("MMMMMMMMMM", o.font_size, 0, o.font_family); sz.width > 0 {
		char_w = sz.width / 10.0
	}
	gutter_w: f32 = o.show_line_numbers ? max(40, f32(len(text) > 0 ? 3 : 2) * char_w + 16) : 0
	w := max_width > 0 ? max_width : max(f32(max_len) * char_w + gutter_w + LABEL_H_PAD + o.padding * 2, 120)
	h := header_h + o.padding * 2 + f32(max(lines, 1)) * row_h
	return {width = w, height = h}
}

// emit_block draws a self-contained highlighted code block for (language, text)
// at rect into target, using base_id for the root "code.view" element and
// deterministic stable IDs for every emitted "code.line" element.
emit_block :: proc(
	target: ^Target,
	base_id: dagda.Object_Id,
	rect: dagda.Rect,
	language: string,
	text: string,
	opts := Block_Options{},
) -> Block_Result {
	o := resolve_block_opts(opts)
	lang := highlight.find_language(language, o.registry)
	row_h := single_row_height(o.font_size)
	header_h: f32 = (o.show_language_badge && len(language) > 0) ? (o.font_size + 10) : 0

	lines, _ := count_text_lines(text)
	out_rect := rect
	if out_rect.height <= 0 {
		out_rect.height = header_h + o.padding * 2 + f32(max(lines, 1)) * row_h
	}
	if out_rect.width <= 0 {
		sz := measure_block(language, text, 0, o)
		out_rect.width = sz.width
	}

	// Block container surface.
	_ = target_add_rect(
		target,
		base_id,
		"code.view",
		out_rect,
		o.theme.background,
		o.theme.gutter_border,
		1,
		o.corner_radius,
	)

	// Optional non-selectable language badge.
	if header_h > 0 {
		badge_id := part_id(base_id, 1)
		badge_text := target_fmt_text(target, "%s", lang != nil ? lang.name : language)
		_ = target_add_element(target, {
			info   = {id = badge_id, role = "code.language"},
			kind   = .Label,
			text   = badge_text,
			bounds = {out_rect.x + o.padding, out_rect.y + 4, max(out_rect.width - o.padding * 2, 1), header_h},
		})
		_ = target_add_label_style(target, badge_id, {
			box       = .None,
			color     = o.theme.gutter_text,
			font_size = max(o.font_size - 2, 10),
			align     = .Left,
			valign    = .Middle,
			inset     = 4,
		})
		_ = target_add_text_family(target, badge_id, o.font_family)
	}

	gutter_w: f32 = 0
	if o.show_line_numbers {
		digits := 2
		v := max(lines, 1)
		d := 0
		for v > 0 { d += 1; v /= 10 }
		digits = max(d, 2)
		gutter_w = max(38, f32(digits) * o.font_size * 0.62 + 16)
	}

	toks := make([dynamic]highlight.Token, 0, 32, context.temp_allocator)
	spans := make([dynamic]dagda.Text_Style_Span, 0, 32, context.temp_allocator)
	defer delete(toks)
	defer delete(spans)

	// Emit non-selectable gutter labels first, then selectable code.line labels
	// in reading order so cross-line selection never includes line numbers.
	y0 := out_rect.y + header_h + o.padding
	if gutter_w > 0 {
		for idx in 0 ..< lines {
			ry := y0 + f32(idx) * row_h
			if ry >= out_rect.y + out_rect.height {
				break
			}
			gid := part_id(base_id, u64(1000 + idx))
			gtxt := target_fmt_text(target, "%d", idx + 1)
			_ = target_add_element(target, {
				info   = {id = gid, role = "code.gutter.line"},
				kind   = .Label,
				text   = gtxt,
				bounds = {out_rect.x + 2, ry, gutter_w - 4, row_h},
			})
			_ = target_add_label_style(target, gid, {
				box       = .None,
				color     = o.theme.gutter_text,
				font_size = o.font_size,
				align     = .Right,
				valign    = .Middle,
				inset     = 4,
			})
			_ = target_add_text_family(target, gid, o.font_family)
		}
	}

	state: highlight.Line_State
	n := len(text)
	start := 0
	idx := 0
	for i := 0; i <= n; i += 1 {
		if i < n && text[i] != '\n' {
			continue
		}
		end := i
		if end > start && text[end - 1] == '\r' {
			end -= 1
		}
		if i == n && start == n && idx > 0 {
			break
		}
		line := text[start:end]
		start = i + 1

		ry := y0 + f32(idx) * row_h
		if ry >= out_rect.y + out_rect.height {
			break
		}

		lid := part_id(base_id, u64(1_000_000 + idx))
		code_x := out_rect.x + gutter_w
		code_w := max(out_rect.width - gutter_w, 1)
		_ = target_add_element(target, {
			info   = {id = lid, role = "code.line"},
			kind   = .Label,
			text   = line,
			bounds = {code_x, ry, code_w, row_h},
		})
		_ = target_add_label_style(target, lid, {
			box       = .None,
			color     = o.theme.plain,
			font_size = o.font_size,
			align     = .Left,
			valign    = .Middle,
		})
		_ = target_add_text_family(target, lid, o.font_family)
		_ = target_add_selectable(target, lid)
		if o.wrap {
			_ = target_add_wrap(target, lid)
		}

		if lang != nil {
			clear(&toks)
			clear(&spans)
			state = highlight.lex_line(lang, line, state, &toks)
			highlight.spans_for_tokens(line, toks[:], o.theme, &spans)
			_ = target_add_styled_spans(target, lid, spans[:])
		}
		idx += 1
	}

	return Block_Result{
		bounds              = out_rect,
		line_count          = lines,
		recognized_language = lang != nil,
	}
}
