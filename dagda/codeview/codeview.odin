package codeview

import "core:math"
import "core:mem"
import "dagda:dagda"
import "dagda:dagda/highlight"
import "dagda:dagda/sdlhost"

// Virtualised read-only code and diff view (#409).
//
// Features:
//   - Monospace font via App.text_families + registered default_monospace_family().
//   - Optional line-number gutter that stays pinned while code scrolls sideways.
//   - Soft wrap (via variable-height virtual list with lazy measure_row) or
//     horizontal scroll (via fixed-height virtual list).
//   - Current-line highlight band spanning gutter and code.
//   - Selection and copy via App.selectable_text_targets on code.line labels
//     only (gutter line numbers and hunk banners are never selected or copied).
//   - Diff mode (unified or side-by-side) with added/removed tints, word-level
//     intra-line highlights, and expandable collapsed unchanged regions.
//   - Stable IDs and semantic roles: "code.view", "code.line", "code.hunk".

Mode :: enum u8 {
	Code,
	Diff,
}

Options :: struct {
	font_size:         f32,
	font_family:       string,
	show_line_numbers: bool,
	wrap:              bool,
	current_line:      int, // 0-based active line index, or -1 for none
	diff_layout:       highlight.Diff_Layout,
	theme:             highlight.Theme,
	registry:          ^highlight.Registry,
}

DEFAULT_FONT_SIZE   :: f32(13)
ROW_PAD_Y           :: f32(4)
LABEL_H_PAD         :: f32(32) // 2 * LABEL_INSET (16pt) used by styled_text_layout_build
SCROLLBAR_RESERVE   :: f32(14)
LINE_ID_STRIDE      :: u64(1_000_000)
HUNK_ID_STRIDE      :: u64(100_000_000)
MAX_VISIBLE_ROWS    :: 160

Code_View :: struct {
	allocator:    mem.Allocator,
	id:           dagda.Object_Id, // root "code.view" & primary scroll container ID
	line_id_base: dagda.Object_Id,
	hunk_id_base: dagda.Object_Id,

	mode: Mode,
	opts: Options,

	doc:  highlight.Document,
	diff: highlight.Diff_Document,

	// Cached layout measurements (host-thread only).
	last_rect:         dagda.Rect,
	last_code_vp:      dagda.Rect,
	last_gutter_w:     f32,
	last_wrap_w:       f32,
	measured_char_w:   f32,
	measured_font_px:  f32,
	last_visible_rows: int,

	// Reusable scratch buffers to keep per-frame allocations at zero.
	scratch_toks:   [dynamic]highlight.Token,
	scratch_spans:  [dynamic]dagda.Text_Style_Span,
	scratch_code:   [dynamic]dagda.Object_Id,
	scratch_gutter: [dynamic]dagda.Object_Id,
	// Diff row lookup for O(1) id -> row_index.
	diff_id_to_row: map[dagda.Object_Id]int,
}

default_options :: proc(dark := true) -> Options {
	return Options{
		font_size         = DEFAULT_FONT_SIZE,
		font_family       = DEFAULT_MONO_FAMILY,
		show_line_numbers = true,
		wrap              = false,
		current_line      = -1,
		diff_layout       = .Unified,
		theme             = dark ? highlight.theme_dark() : highlight.theme_light(),
	}
}

init :: proc(cv: ^Code_View, id: dagda.Object_Id, opts := Options{}, allocator := context.allocator) {
	resolved := opts
	if !(resolved.font_size > 0) {
		resolved.font_size = DEFAULT_FONT_SIZE
	}
	if len(resolved.font_family) == 0 {
		resolved.font_family = DEFAULT_MONO_FAMILY
	}
	if resolved.theme.background.a == 0 {
		resolved.theme = highlight.theme_dark()
	}
	cv^ = {
		allocator    = allocator,
		id           = id,
		line_id_base = dagda.Object_Id(u64(id) + LINE_ID_STRIDE),
		hunk_id_base = dagda.Object_Id(u64(id) + HUNK_ID_STRIDE),
		mode         = .Code,
		opts         = resolved,
	}
	cv.scratch_toks.allocator = allocator
	cv.scratch_spans.allocator = allocator
	cv.scratch_code.allocator = allocator
	cv.scratch_gutter.allocator = allocator
	cv.diff_id_to_row.allocator = allocator
	reserve(&cv.scratch_toks, 64)
	reserve(&cv.scratch_spans, 64)
	reserve(&cv.scratch_code, MAX_VISIBLE_ROWS * 3)
	reserve(&cv.scratch_gutter, MAX_VISIBLE_ROWS * 2)
}

destroy :: proc(cv: ^Code_View) {
	if cv == nil {
		return
	}
	highlight.doc_destroy(&cv.doc)
	highlight.diff_doc_destroy(&cv.diff)
	delete(cv.scratch_toks)
	delete(cv.scratch_spans)
	delete(cv.scratch_code)
	delete(cv.scratch_gutter)
	delete(cv.diff_id_to_row)
	cv^ = {}
}

// --- Public state setters ----------------------------------------------------

set_code :: proc(cv: ^Code_View, language: string, text: string) {
	cv.mode = .Code
	highlight.doc_set_text(&cv.doc, language, text, cv.opts.registry)
	if cv.opts.current_line >= highlight.doc_line_count(&cv.doc) {
		cv.opts.current_line = -1
	}
	sdlhost.scroll_invalidate_all(cv.id)
}

set_language :: proc(cv: ^Code_View, language: string) {
	highlight.doc_set_language(&cv.doc, language, cv.opts.registry)
}

edit_line :: proc(cv: ^Code_View, line_idx: int, new_line: string) -> int {
	relexed := highlight.doc_edit_line(&cv.doc, line_idx, new_line)
	if cv.opts.wrap {
		sdlhost.scroll_invalidate_row(cv.id, line_idx)
	}
	return relexed
}

append_line :: proc(cv: ^Code_View, new_line: string) -> int {
	return highlight.doc_append_line(&cv.doc, new_line)
}

set_diff_texts :: proc(
	cv: ^Code_View,
	language: string,
	old_text: string,
	new_text: string,
	context_lines := 3,
) {
	cv.mode = .Diff
	highlight.diff_from_texts(
		&cv.diff,
		language,
		old_text,
		new_text,
		cv.opts.diff_layout,
		context_lines,
		cv.opts.registry,
		cv.allocator,
	)
	rebuild_diff_row_index(cv)
	sdlhost.scroll_invalidate_all(cv.id)
}

set_unified_diff :: proc(cv: ^Code_View, language: string, patch_text: string) {
	cv.mode = .Diff
	highlight.diff_from_unified(
		&cv.diff,
		language,
		patch_text,
		cv.opts.diff_layout,
		cv.opts.registry,
		cv.allocator,
	)
	rebuild_diff_row_index(cv)
	sdlhost.scroll_invalidate_all(cv.id)
}

set_diff_layout :: proc(cv: ^Code_View, layout: highlight.Diff_Layout) {
	cv.opts.diff_layout = layout
	if cv.mode == .Diff {
		highlight.diff_set_layout(&cv.diff, layout)
		rebuild_diff_row_index(cv)
		sdlhost.scroll_invalidate_all(cv.id)
	}
}

set_wrap :: proc(cv: ^Code_View, wrap: bool) {
	if cv.opts.wrap == wrap {
		return
	}
	cv.opts.wrap = wrap
	sdlhost.scroll_invalidate_all(cv.id)
}

set_show_line_numbers :: proc(cv: ^Code_View, show: bool) {
	if cv.opts.show_line_numbers == show {
		return
	}
	cv.opts.show_line_numbers = show
	sdlhost.scroll_invalidate_all(cv.id)
}

set_theme :: proc(cv: ^Code_View, theme: highlight.Theme) {
	cv.opts.theme = theme
}

set_current_line :: proc(cv: ^Code_View, line_idx: int) {
	cv.opts.current_line = line_idx
}

line_count :: proc(cv: ^Code_View) -> int {
	if cv.mode == .Diff {
		return len(cv.diff.rows)
	}
	return highlight.doc_line_count(&cv.doc)
}

// line_id returns the permanent stable Object_Id for 0-based line_idx in Code mode.
line_id :: proc(cv: ^Code_View, line_idx: int) -> dagda.Object_Id {
	return dagda.Object_Id(u64(cv.line_id_base) + u64(max(line_idx, 0)))
}

// hunk_id returns the permanent stable Object_Id for a collapsed diff region.
hunk_id :: proc(cv: ^Code_View, region_id: u64) -> dagda.Object_Id {
	return dagda.Object_Id(u64(cv.hunk_id_base) + region_id)
}

// handle processes activation actions for the code view (expanding collapsed
// diff regions via click or driver invoke — the one handler path).
handle :: proc(cv: ^Code_View, id: dagda.Object_Id, action: dagda.Action) -> bool {
	if cv == nil || action != .Activate || cv.mode != .Diff {
		return false
	}
	if u64(id) >= u64(cv.hunk_id_base) {
		reg_id := u64(id) - u64(cv.hunk_id_base)
		if highlight.diff_expand_region_by_id(&cv.diff, reg_id) {
			rebuild_diff_row_index(cv)
			sdlhost.scroll_invalidate_all(cv.id)
			return true
		}
	}
	return false
}

// handle_pointer updates current_line when clicking inside the gutter.
handle_pointer :: proc(cv: ^Code_View, ev: sdlhost.Pointer_Event) -> bool {
	if cv == nil || ev.phase != .Press || cv.mode != .Code || !cv.opts.show_line_numbers {
		return false
	}
	gutter_rect := dagda.Rect{
		x      = cv.last_rect.x,
		y      = cv.last_rect.y,
		width  = cv.last_gutter_w,
		height = cv.last_rect.height,
	}
	if !dagda.contains(gutter_rect, ev.point) {
		return false
	}
	off, _ := sdlhost.scroll_offset_of(cv.id)
	rel_y := ev.point.y - cv.last_rect.y + off.y
	if rel_y < 0 {
		return false
	}
	row_h := single_row_height(cv.opts.font_size)
	row := int(math.floor(rel_y / row_h))
	if row >= 0 && row < highlight.doc_line_count(&cv.doc) {
		cv.opts.current_line = row
		return true
	}
	return false
}

// --- Metrics & Virtual_List_Spec callbacks -----------------------------------

line_step_height :: proc(font_size: f32) -> f32 {
	fs := font_size > 0 ? font_size : DEFAULT_FONT_SIZE
	return math.ceil(fs * 1.35)
}

single_row_height :: proc(font_size: f32) -> f32 {
	return line_step_height(font_size) + ROW_PAD_Y
}

@(private = "file")
count_digits :: proc(n: int) -> int {
	v := max(n, 1)
	d := 0
	for v > 0 {
		d += 1
		v /= 10
	}
	return d
}

@(private = "file")
ensure_char_width :: proc(cv: ^Code_View) -> f32 {
	fs := cv.opts.font_size
	if cv.measured_char_w > 0 && cv.measured_font_px == fs {
		return cv.measured_char_w
	}
	if sz := sdlhost.measure_text("MMMMMMMMMM", fs, 0, cv.opts.font_family); sz.width > 0 {
		cv.measured_char_w = sz.width / 10.0
		cv.measured_font_px = fs
		return cv.measured_char_w
	}
	return fs * 0.62
}

@(private = "file")
rebuild_diff_row_index :: proc(cv: ^Code_View) {
	clear(&cv.diff_id_to_row)
	for row, idx in cv.diff.rows {
		cv.diff_id_to_row[diff_row_primary_id(cv, row)] = idx
	}
}

@(private = "file")
diff_row_primary_id :: proc(cv: ^Code_View, row: highlight.Diff_Row) -> dagda.Object_Id {
	if row.is_banner {
		return dagda.Object_Id(u64(cv.hunk_id_base) + row.id)
	}
	if row.left_id != 0 {
		return dagda.Object_Id(u64(cv.line_id_base) + row.left_id)
	}
	return dagda.Object_Id(u64(cv.line_id_base) + row.right_id)
}

@(private = "file")
cv_lookup_row_id :: proc(data: rawptr, row_index: int) -> (dagda.Object_Id, bool) {
	cv := (^Code_View)(data)
	if cv.mode == .Diff {
		if row_index < 0 || row_index >= len(cv.diff.rows) {
			return 0, false
		}
		return diff_row_primary_id(cv, cv.diff.rows[row_index]), true
	}
	if row_index < 0 || row_index >= highlight.doc_line_count(&cv.doc) {
		return 0, false
	}
	return line_id(cv, row_index), true
}

@(private = "file")
cv_lookup_row_index :: proc(data: rawptr, id: dagda.Object_Id) -> (int, bool) {
	cv := (^Code_View)(data)
	if cv.mode == .Diff {
		idx, ok := cv.diff_id_to_row[id]
		return idx, ok
	}
	base := u64(cv.line_id_base)
	raw := u64(id)
	if raw < base {
		return 0, false
	}
	idx := int(raw - base)
	if idx < 0 || idx >= highlight.doc_line_count(&cv.doc) {
		return 0, false
	}
	return idx, true
}

@(private = "file")
measure_wrapped_lines :: proc(cv: ^Code_View, text: string, wrap_w: f32) -> int {
	if len(text) == 0 || wrap_w <= 20 {
		return 1
	}
	char_w := ensure_char_width(cv)
	// Fast O(1) path: short lines cannot wrap.
	if f32(len(text)) * char_w < wrap_w * 0.85 {
		return 1
	}
	if m, ok := sdlhost.measure_text_metrics(text, cv.opts.font_size, wrap_w, cv.opts.font_family); ok && m.line_count > 0 {
		return m.line_count
	}
	return max(int(math.ceil(f32(len(text)) * char_w / wrap_w)), 1)
}

@(private = "file")
cv_measure_row :: proc(data: rawptr, row_index: int, id: dagda.Object_Id) -> (f32, bool) {
	_ = id
	cv := (^Code_View)(data)
	step := line_step_height(cv.opts.font_size)
	row_h := step + ROW_PAD_Y
	if !cv.opts.wrap {
		return row_h, true
	}
	if cv.mode == .Code {
		if row_index < 0 || row_index >= highlight.doc_line_count(&cv.doc) {
			return row_h, true
		}
		lines := measure_wrapped_lines(cv, highlight.doc_line(&cv.doc, row_index), cv.last_wrap_w)
		return f32(lines) * step + ROW_PAD_Y, true
	}
	if row_index < 0 || row_index >= len(cv.diff.rows) {
		return row_h, true
	}
	row := cv.diff.rows[row_index]
	if row.is_banner {
		return row_h + 4, true
	}
	if cv.diff.layout == .Unified {
		lines := measure_wrapped_lines(cv, row.left_text, cv.last_wrap_w)
		return f32(lines) * step + ROW_PAD_Y, true
	}
	l_lines := row.left_kind != .Empty ? measure_wrapped_lines(cv, row.left_text, cv.last_wrap_w) : 1
	r_lines := row.right_kind != .Empty ? measure_wrapped_lines(cv, row.right_text, cv.last_wrap_w) : 1
	return f32(max(l_lines, r_lines)) * step + ROW_PAD_Y, true
}

@(private = "file")
make_vlist_spec :: proc(cv: ^Code_View) -> dagda.Virtual_List_Spec {
	row_h := single_row_height(cv.opts.font_size)
	spec := dagda.Virtual_List_Spec{
		row_count       = line_count(cv),
		row_height      = row_h,
		row_index_of    = cv_lookup_row_index,
		row_id_of       = cv_lookup_row_id,
		row_lookup_data = cv,
	}
	if cv.opts.wrap {
		spec.estimated_row_height = row_h
		spec.measure_row = cv_measure_row
		spec.measure_data = cv
	}
	return spec
}

// --- Emit into Target --------------------------------------------------------

// emit builds the visible portion of cv inside rect into target. Safe to call
// on every rebuild for 100,000+ line files: only visible (+ overscan) rows are
// materialized and lexed.
emit :: proc(cv: ^Code_View, target: ^Target, rect: dagda.Rect) {
	if cv == nil || target == nil || rect.width <= 0 || rect.height <= 0 {
		return
	}
	cv.last_rect = rect
	if cv.mode == .Diff && cv.diff.layout == .Side_By_Side {
		emit_diff_side_by_side(cv, target, rect)
		return
	}
	emit_single_stream(cv, target, rect)
}

@(private = "file")
emit_single_stream :: proc(cv: ^Code_View, target: ^Target, rect: dagda.Rect) {
	theme := cv.opts.theme
	fs := cv.opts.font_size
	fam := cv.opts.font_family
	char_w := ensure_char_width(cv)
	row_h := single_row_height(fs)
	total_rows := line_count(cv)

	// Gutter width scales to total line count digits.
	gutter_w: f32 = 0
	diff_digits := 2
	if cv.opts.show_line_numbers {
		if cv.mode == .Diff {
			max_no := max(highlight.doc_line_count(&cv.diff.old_doc), highlight.doc_line_count(&cv.diff.new_doc), total_rows, 1)
			diff_digits = max(count_digits(max_no), 2)
			gutter_w = max(76, f32(diff_digits * 2 + 3) * char_w + 24)
		} else {
			digits := max(count_digits(max(total_rows, 1)), 2)
			gutter_w = max(48, f32(digits) * char_w + 22)
		}
		gutter_w = min(gutter_w, rect.width * 0.45)
	}
	cv.last_gutter_w = gutter_w

	code_vp := dagda.Rect{
		x      = rect.x + gutter_w,
		y      = rect.y,
		width  = max(rect.width - gutter_w, 1),
		height = rect.height,
	}
	cv.last_code_vp = code_vp

	new_wrap_w := max(code_vp.width - SCROLLBAR_RESERVE - LABEL_H_PAD, 40)
	if cv.opts.wrap && abs(new_wrap_w - cv.last_wrap_w) > 0.5 {
		cv.last_wrap_w = new_wrap_w
		sdlhost.scroll_invalidate_all(cv.id)
	} else {
		cv.last_wrap_w = new_wrap_w
	}

	// Root code.view container background.
	_ = target_add_rect(target, cv.id, "code.view", rect, theme.background)

	// Gutter background & divider border (pinned visually outside horizontal scroll).
	gutter_clip_id := part_id(cv.id, 1)
	if gutter_w > 0 {
		_ = target_add_rect(
			target,
			part_id(cv.id, 2),
			"code.gutter.bg",
			{rect.x, rect.y, gutter_w, rect.height},
			theme.gutter_background,
		)
		_ = target_add_rect(
			target,
			part_id(cv.id, 3),
			"code.gutter.border",
			{rect.x + gutter_w - 1, rect.y, 1, rect.height},
			theme.gutter_border,
		)
	}

	spec := make_vlist_spec(cv)
	vis := sdlhost.scroll_virtual_rows(cv.id, code_vp.height, spec, overscan = 1)
	if vis.count == 0 && total_rows > 0 {
		// Outside sdlhost (e.g. direct unit test call without a running Host).
		vis = dagda.virtual_row_range(0, code_vp.height, total_rows, row_h, overscan = 1)
	}
	count := min(vis.count, MAX_VISIBLE_ROWS)
	cv.last_visible_rows = count

	off, _ := sdlhost.scroll_offset_of(cv.id)

	max_len := cv.mode == .Diff ? cv.diff.max_line_len : cv.doc.max_line_len
	content_w := code_vp.width
	if !cv.opts.wrap {
		content_w = max(code_vp.width, f32(max_len) * char_w + LABEL_H_PAD + SCROLLBAR_RESERVE + 16)
	}
	total_h := max(vis.total_height, code_vp.height)

	clear(&cv.scratch_code)
	clear(&cv.scratch_gutter)

	// Advance lazy lexer state once up to the bottom visible line in Code mode.
	if cv.mode == .Code && count > 0 {
		_ = highlight.doc_ensure_states_to(&cv.doc, vis.first + count - 1)
	}

	// Pass 1: Row backgrounds (current line or diff tints) and gutter labels.
	// Emitting backgrounds before code labels ensures code labels always win
	// hit-testing and text draws cleanly over every highlight.
	for i in 0 ..< count {
		row_idx := vis.first + i
		ry, rh := row_y_and_h(cv, row_idx, row_h)

		if cv.mode == .Code {
			lid := line_id(cv, row_idx)
			is_cur := cv.opts.current_line == row_idx
			if is_cur {
				bg_id := part_id(lid, 1)
				_ = target_add_rect(target, bg_id, "code.line.bg", {0, ry, content_w, rh}, theme.current_line)
				append(&cv.scratch_code, bg_id)
				if gutter_w > 0 {
					gbg_id := part_id(lid, 3)
					_ = target_add_rect(target, gbg_id, "code.gutter.bg.line", {0, ry - off.y, gutter_w - 1, rh}, theme.current_line)
					append(&cv.scratch_gutter, gbg_id)
				}
			}
			if gutter_w > 0 {
				gid := part_id(lid, 2)
				num_txt := target_fmt_text(target, "%d", row_idx + 1)
				_ = target_add_element(target, {
					info   = {id = gid, role = "code.gutter.line"},
					kind   = .Label,
					text   = num_txt,
					bounds = {0, ry - off.y, gutter_w - 2, row_h},
				})
				_ = target_add_label_style(target, gid, {
					box       = .None,
					color     = is_cur ? theme.plain : theme.gutter_text,
					font_size = fs,
					align     = .Right,
					valign    = .Middle,
					inset     = 8,
				})
				_ = target_add_text_family(target, gid, fam)
				append(&cv.scratch_gutter, gid)
			}
		} else {
			drow := cv.diff.rows[row_idx]
			pid := diff_row_primary_id(cv, drow)
			if drow.is_banner {
				if gutter_w > 0 {
					gbg_id := part_id(pid, 3)
					_ = target_add_rect(target, gbg_id, "code.gutter.bg.line", {0, ry - off.y, gutter_w - 1, rh}, theme.diff_hunk_bg)
					append(&cv.scratch_gutter, gbg_id)
				}
				continue
			}

			bg_col: dagda.Color
			has_bg := false
			sign := " "
			sign_col := theme.gutter_text
			#partial switch drow.left_kind {
			case .Added:
				bg_col, has_bg = theme.diff_add_bg, true
				sign, sign_col = "+", theme.diff_add_gutter
			case .Removed:
				bg_col, has_bg = theme.diff_remove_bg, true
				sign, sign_col = "-", theme.diff_remove_gutter
			}
			if has_bg {
				bg_id := part_id(pid, 1)
				_ = target_add_rect(target, bg_id, "code.line.bg", {0, ry, content_w, rh}, bg_col)
				append(&cv.scratch_code, bg_id)
				if gutter_w > 0 {
					gbg_id := part_id(pid, 3)
					_ = target_add_rect(target, gbg_id, "code.gutter.bg.line", {0, ry - off.y, gutter_w - 1, rh}, bg_col)
					append(&cv.scratch_gutter, gbg_id)
				}
			}
			if gutter_w > 0 {
				gid := part_id(pid, 2)
				gtxt: string
				if drow.left_kind == .Added {
					gtxt = target_fmt_text(target, "%*s %*d %s", diff_digits, "", diff_digits, drow.right_line_no, sign)
				} else if drow.left_kind == .Removed {
					gtxt = target_fmt_text(target, "%*d %*s %s", diff_digits, drow.left_line_no, diff_digits, "", sign)
				} else {
					gtxt = target_fmt_text(target, "%*d %*d %s", diff_digits, drow.left_line_no, diff_digits, drow.right_line_no, sign)
				}
				_ = target_add_element(target, {
					info   = {id = gid, role = "code.gutter.line"},
					kind   = .Label,
					text   = gtxt,
					bounds = {0, ry - off.y, gutter_w - 2, row_h},
				})
				_ = target_add_label_style(target, gid, {
					box       = .None,
					color     = sign_col,
					font_size = fs,
					align     = .Right,
					valign    = .Middle,
					inset     = 6,
				})
				_ = target_add_text_family(target, gid, fam)
				append(&cv.scratch_gutter, gid)
			}
		}
	}

	// Pass 2: Selectable code.line labels and interactive code.hunk banners
	// in strict ascending reading order.
	for i in 0 ..< count {
		row_idx := vis.first + i
		ry, rh := row_y_and_h(cv, row_idx, row_h)

		if cv.mode == .Code {
			lid := line_id(cv, row_idx)
			line_text := highlight.doc_line(&cv.doc, row_idx)
			label_w := cv.opts.wrap ? max(code_vp.width - SCROLLBAR_RESERVE, 40) : content_w

			_ = target_add_element(target, {
				info   = {id = lid, role = "code.line"},
				kind   = .Label,
				text   = line_text,
				bounds = {0, ry, label_w, rh},
			})
			_ = target_add_label_style(target, lid, {
				box       = .None,
				color     = theme.plain,
				font_size = fs,
				align     = .Left,
				valign    = .Middle,
			})
			_ = target_add_text_family(target, lid, fam)
			_ = target_add_selectable(target, lid)
			if cv.opts.wrap {
				_ = target_add_wrap(target, lid)
			}
			clear(&cv.scratch_toks)
			clear(&cv.scratch_spans)
			_ = highlight.doc_lex_line(&cv.doc, row_idx, &cv.scratch_toks)
			highlight.spans_for_tokens(line_text, cv.scratch_toks[:], theme, &cv.scratch_spans)
			_ = target_add_styled_spans(target, lid, cv.scratch_spans[:])
			append(&cv.scratch_code, lid)
		} else {
			drow := cv.diff.rows[row_idx]
			pid := diff_row_primary_id(cv, drow)
			label_w := cv.opts.wrap ? max(code_vp.width - SCROLLBAR_RESERVE, 40) : content_w

			if drow.is_banner {
				is_expandable := drow.banner_kind == .Collapsed && drow.region_idx >= 0
				if !is_expandable {
					bg_id := part_id(pid, 1)
					_ = target_add_rect(target, bg_id, "code.hunk.bg", {0, ry, label_w, rh}, theme.diff_hunk_bg)
					append(&cv.scratch_code, bg_id)
				}
				_ = target_add_element(target, {
					info   = {id = pid, role = "code.hunk"},
					kind   = is_expandable ? .Button : .Label,
					text   = drow.banner_text,
					bounds = {0, ry, label_w, rh},
				})
				if is_expandable {
					_ = target_add_button_style(target, pid, {
						fill          = theme.diff_hunk_bg,
						hover         = theme.current_line,
						pressed       = theme.diff_hunk_bg,
						border        = theme.gutter_border,
						text          = theme.diff_hunk_text,
						font_size     = fs,
						align         = .Left,
						corner_radius = 0,
					})
				} else {
					_ = target_add_label_style(target, pid, {
						box       = .None,
						color     = drow.banner_kind == .File_Header ? theme.diff_header_text : theme.diff_hunk_text,
						font_size = fs,
						align     = .Left,
						valign    = .Middle,
					})
					_ = target_add_text_family(target, pid, fam)
				}
				append(&cv.scratch_code, pid)
				continue
			}

			_ = target_add_element(target, {
				info   = {id = pid, role = "code.line"},
				kind   = .Label,
				text   = drow.left_text,
				bounds = {0, ry, label_w, rh},
			})
			_ = target_add_label_style(target, pid, {
				box       = .None,
				color     = theme.plain,
				font_size = fs,
				align     = .Left,
				valign    = .Middle,
			})
			_ = target_add_text_family(target, pid, fam)
			_ = target_add_selectable(target, pid)
			if cv.opts.wrap {
				_ = target_add_wrap(target, pid)
			}

			clear(&cv.scratch_toks)
			clear(&cv.scratch_spans)
			if cv.diff.language != nil {
				_ = highlight.lex_line(cv.diff.language, drow.left_text, drow.left_in_state, &cv.scratch_toks)
				highlight.spans_for_tokens(drow.left_text, cv.scratch_toks[:], theme, &cv.scratch_spans)
			}
			word_bg := drow.left_kind == .Added ? theme.diff_add_word : theme.diff_remove_word
			for w in drow.left_words {
				append(&cv.scratch_spans, dagda.Text_Style_Span{
					start = w.start,
					end   = w.end,
					style = {background = word_bg},
				})
			}
			_ = target_add_styled_spans(target, pid, cv.scratch_spans[:])
			append(&cv.scratch_code, pid)
		}
	}

	// Register the primary code scroll container FIRST so keyboard scrolling
	// (Up/Down/PageUp/PageDown/Home/End) always targets code.view.
	code_children := target_alloc_child_slice(target, cv.scratch_code[:])
	_ = target_add_scroll(target, {
		id           = cv.id,
		role         = "code.view",
		viewport     = code_vp,
		content_size = {content_w, total_h},
		child_ids    = code_children,
		virtual_list = spec,
	})

	// Register the clip-only gutter container (max_offset = {0, 0} -> no scrollbars,
	// stays pinned horizontally while code.view scrolls sideways).
	if gutter_w > 0 && len(cv.scratch_gutter) > 0 {
		gutter_children := target_alloc_child_slice(target, cv.scratch_gutter[:])
		_ = target_add_scroll(target, {
			id           = gutter_clip_id,
			role         = "code.gutter",
			viewport     = {rect.x, rect.y, gutter_w, rect.height},
			content_size = {gutter_w, rect.height},
			child_ids    = gutter_children,
		})
	}
}

@(private = "file")
emit_diff_side_by_side :: proc(cv: ^Code_View, target: ^Target, rect: dagda.Rect) {
	theme := cv.opts.theme
	fs := cv.opts.font_size
	fam := cv.opts.font_family
	char_w := ensure_char_width(cv)
	row_h := single_row_height(fs)
	total_rows := len(cv.diff.rows)

	half_w := math.floor((rect.width - SCROLLBAR_RESERVE) * 0.5)
	sbs_gutter_w: f32 = 0
	if cv.opts.show_line_numbers {
		max_no := max(highlight.doc_line_count(&cv.diff.old_doc), highlight.doc_line_count(&cv.diff.new_doc), total_rows, 1)
		digits := max(count_digits(max_no), 2)
		sbs_gutter_w = min(max(44, f32(digits + 1) * char_w + 14), half_w * 0.35)
	}
	cv.last_gutter_w = sbs_gutter_w
	cv.last_code_vp = rect
	pane_code_w := max(half_w - sbs_gutter_w - 2, 40)

	new_wrap_w := max(pane_code_w - LABEL_H_PAD, 40)
	if cv.opts.wrap && abs(new_wrap_w - cv.last_wrap_w) > 0.5 {
		cv.last_wrap_w = new_wrap_w
		sdlhost.scroll_invalidate_all(cv.id)
	} else {
		cv.last_wrap_w = new_wrap_w
	}

	_ = target_add_rect(target, cv.id, "code.view", rect, theme.background)
	if sbs_gutter_w > 0 {
		_ = target_add_rect(target, part_id(cv.id, 2), "code.gutter.bg", {rect.x, rect.y, sbs_gutter_w, rect.height}, theme.gutter_background)
		_ = target_add_rect(target, part_id(cv.id, 5), "code.gutter.bg", {rect.x + half_w + 1, rect.y, sbs_gutter_w, rect.height}, theme.gutter_background)
	}
	_ = target_add_rect(target, part_id(cv.id, 4), "code.diff.divider", {rect.x + half_w, rect.y, 1, rect.height}, theme.gutter_border)

	spec := make_vlist_spec(cv)
	vis := sdlhost.scroll_virtual_rows(cv.id, rect.height, spec, overscan = 1)
	if vis.count == 0 && total_rows > 0 {
		vis = dagda.virtual_row_range(0, rect.height, total_rows, row_h, overscan = 1)
	}
	count := min(vis.count, MAX_VISIBLE_ROWS)
	cv.last_visible_rows = count
	total_h := max(vis.total_height, rect.height)

	clear(&cv.scratch_code)

	// Pass 1: Backgrounds, non-selectable gutters, and hunk banners.
	for i in 0 ..< count {
		row_idx := vis.first + i
		ry, rh := row_y_and_h(cv, row_idx, row_h)
		drow := cv.diff.rows[row_idx]
		pid := diff_row_primary_id(cv, drow)

		if drow.is_banner {
			is_expandable := drow.banner_kind == .Collapsed && drow.region_idx >= 0
			if !is_expandable {
				bg_id := part_id(pid, 1)
				_ = target_add_rect(target, bg_id, "code.hunk.bg", {0, ry, rect.width - SCROLLBAR_RESERVE, rh}, theme.diff_hunk_bg)
				append(&cv.scratch_code, bg_id)
			}
			_ = target_add_element(target, {
				info   = {id = pid, role = "code.hunk"},
				kind   = is_expandable ? .Button : .Label,
				text   = drow.banner_text,
				bounds = {0, ry, rect.width - SCROLLBAR_RESERVE, rh},
			})
			if is_expandable {
				_ = target_add_button_style(target, pid, {
					fill          = theme.diff_hunk_bg,
					hover         = theme.current_line,
					pressed       = theme.diff_hunk_bg,
					border        = theme.gutter_border,
					text          = theme.diff_hunk_text,
					font_size     = fs,
					align         = .Left,
					corner_radius = 0,
				})
			} else {
				_ = target_add_label_style(target, pid, {
					box       = .None,
					color     = drow.banner_kind == .File_Header ? theme.diff_header_text : theme.diff_hunk_text,
					font_size = fs,
					align     = .Left,
					valign    = .Middle,
				})
				_ = target_add_text_family(target, pid, fam)
			}
			append(&cv.scratch_code, pid)
			continue
		}

		// Left side background & gutter.
		l_bg: dagda.Color
		has_l_bg := false
		if drow.left_kind == .Removed {
			l_bg, has_l_bg = theme.diff_remove_bg, true
		} else if drow.left_kind == .Empty {
			l_bg, has_l_bg = theme.diff_empty_bg, true
		}
		if has_l_bg {
			bg_id := part_id(pid, 10)
			_ = target_add_rect(target, bg_id, "code.line.bg", {0, ry, half_w, rh}, l_bg)
			append(&cv.scratch_code, bg_id)
		}
		if sbs_gutter_w > 0 && drow.left_kind != .Empty && drow.left_line_no > 0 {
			gid := part_id(pid, 11)
			gtxt := target_fmt_text(target, "%d", drow.left_line_no)
			_ = target_add_element(target, {
				info   = {id = gid, role = "code.gutter.line"},
				kind   = .Label,
				text   = gtxt,
				bounds = {0, ry, sbs_gutter_w - 2, row_h},
			})
			_ = target_add_label_style(target, gid, {
				box       = .None,
				color     = drow.left_kind == .Removed ? theme.diff_remove_gutter : theme.gutter_text,
				font_size = fs,
				align     = .Right,
				valign    = .Middle,
				inset     = 6,
			})
			_ = target_add_text_family(target, gid, fam)
			append(&cv.scratch_code, gid)
		}

		// Right side background & gutter.
		r_bg: dagda.Color
		has_r_bg := false
		if drow.right_kind == .Added {
			r_bg, has_r_bg = theme.diff_add_bg, true
		} else if drow.right_kind == .Empty {
			r_bg, has_r_bg = theme.diff_empty_bg, true
		}
		if has_r_bg {
			bg_id := part_id(pid, 20)
			_ = target_add_rect(target, bg_id, "code.line.bg", {half_w + 1, ry, half_w, rh}, r_bg)
			append(&cv.scratch_code, bg_id)
		}
		if sbs_gutter_w > 0 && drow.right_kind != .Empty && drow.right_line_no > 0 {
			gid := part_id(pid, 21)
			gtxt := target_fmt_text(target, "%d", drow.right_line_no)
			_ = target_add_element(target, {
				info   = {id = gid, role = "code.gutter.line"},
				kind   = .Label,
				text   = gtxt,
				bounds = {half_w + 1, ry, sbs_gutter_w - 2, row_h},
			})
			_ = target_add_label_style(target, gid, {
				box       = .None,
				color     = drow.right_kind == .Added ? theme.diff_add_gutter : theme.gutter_text,
				font_size = fs,
				align     = .Right,
				valign    = .Middle,
				inset     = 6,
			})
			_ = target_add_text_family(target, gid, fam)
			append(&cv.scratch_code, gid)
		}
	}

	// Pass 2: All visible LEFT-column selectable code.line labels in order,
	// followed by Pass 3: all visible RIGHT-column selectable code.line labels
	// in order — so vertical drag selection inside either column never mixes
	// lines from the opposite side!
	for side in 0 ..< 2 {
		for i in 0 ..< count {
			row_idx := vis.first + i
			drow := cv.diff.rows[row_idx]
			if drow.is_banner {
				continue
			}
			ry, rh := row_y_and_h(cv, row_idx, row_h)

			kind := side == 0 ? drow.left_kind : drow.right_kind
			if kind == .Empty {
				continue
			}
			raw_id := side == 0 ? drow.left_id : drow.right_id
			text := side == 0 ? drow.left_text : drow.right_text
			in_st := side == 0 ? drow.left_in_state : drow.right_in_state
			words := side == 0 ? drow.left_words : drow.right_words
			lid := dagda.Object_Id(u64(cv.line_id_base) + raw_id)
			x := side == 0 ? sbs_gutter_w : (half_w + 1 + sbs_gutter_w)

			_ = target_add_element(target, {
				info   = {id = lid, role = "code.line"},
				kind   = .Label,
				text   = text,
				bounds = {x, ry, pane_code_w, rh},
			})
			_ = target_add_label_style(target, lid, {
				box       = .None,
				color     = theme.plain,
				font_size = fs,
				align     = .Left,
				valign    = .Middle,
			})
			_ = target_add_text_family(target, lid, fam)
			_ = target_add_selectable(target, lid)
			if cv.opts.wrap {
				_ = target_add_wrap(target, lid)
			}

			clear(&cv.scratch_toks)
			clear(&cv.scratch_spans)
			if cv.diff.language != nil {
				_ = highlight.lex_line(cv.diff.language, text, in_st, &cv.scratch_toks)
				highlight.spans_for_tokens(text, cv.scratch_toks[:], theme, &cv.scratch_spans)
			}
			word_bg := kind == .Added ? theme.diff_add_word : theme.diff_remove_word
			for w in words {
				append(&cv.scratch_spans, dagda.Text_Style_Span{
					start = w.start,
					end   = w.end,
					style = {background = word_bg},
				})
			}
			_ = target_add_styled_spans(target, lid, cv.scratch_spans[:])
			append(&cv.scratch_code, lid)
		}
	}

	children := target_alloc_child_slice(target, cv.scratch_code[:])
	_ = target_add_scroll(target, {
		id           = cv.id,
		role         = "code.view",
		viewport     = rect,
		content_size = {rect.width, total_h},
		child_ids    = children,
		virtual_list = spec,
	})
}

@(private = "file")
row_y_and_h :: proc(cv: ^Code_View, row_idx: int, fallback_h: f32) -> (y, h: f32) {
	if cv.opts.wrap {
		y, h = sdlhost.scroll_row_metrics(cv.id, row_idx, fallback_h)
		if h <= 0 {
			h = fallback_h
		}
		return y, h
	}
	return f32(row_idx) * fallback_h, fallback_h
}
