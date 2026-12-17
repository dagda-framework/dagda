package codeview

import "core:fmt"
import "core:math"
import "core:mem"
import "core:sync"
import "dagda:dagda"
import "dagda:dagda/highlight"
import "dagda:dagda/sdlhost"

// Virtualised read-only code and diff view (#409).
//
// Features:
//   - Monospace font via App.text_families + registered default_monospace_family().
//   - Optional line-number gutter that stays pinned while code scrolls sideways
//     and forwards wheel scrolling to the code pane via Scroll_Container.wheel_target.
//   - Soft wrap (via variable-height virtual list with lazy measure_row) or
//     horizontal scroll (via fixed-height virtual list).
//   - Bounded-chunk lazy lexing on cold jumps so 100,000+ line files never stall
//     a frame; not-yet-lexed lines draw plain briefly and repaint automatically
//     once the lexer frontier catches up.
//   - Current-line highlight band spanning gutter and code, selectable via
//     clicking a gutter line or invoking Activate on its code.gutter.line
//     element through the driver (one handler).
//   - Selection and copy via App.selectable_text_targets on code.line labels
//     only (gutter line numbers and hunk banners are never selected or copied).
//   - Diff mode (unified or side-by-side) with added/removed tints, word-level
//     intra-line highlights, and expandable collapsed unchanged regions.
//   - Collision-free per-view ID ranges checked on every frame, with semantic
//     roles "code.view", "code.line", "code.hunk", and "code.gutter.line".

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
	// Optional app-supplied ID range for all internal elements emitted by this
	// view (chrome, code.line, code.gutter.line, code.hunk, backgrounds).
	// Leave zeroed to automatically reserve a disjoint 2^28-ID block per view
	// ID in the high reserved namespace [2^48, 2^52).
	id_range:          Id_Range,
}

DEFAULT_FONT_SIZE          :: f32(13)
ROW_PAD_Y                  :: f32(4)
LABEL_H_PAD                :: f32(32) // 2 * LABEL_INSET (16pt) used by styled_text_layout_build
SCROLLBAR_RESERVE          :: f32(14)
MAX_VISIBLE_ROWS           :: 160
LEX_LINES_PER_FRAME        :: 4096

// Reserved high ID namespace for automatic per-view ranges (stays within 53-bit
// IEEE-754 integer precision so JSON tooling never loses precision).
DEFAULT_ID_NAMESPACE_BASE  :: u64(1 << 48)
DEFAULT_ID_RANGE_SIZE      :: u64(1 << 28) // 268,435,456 IDs per view (29,360,121 lines)
MIN_ID_RANGE_SIZE          :: u64(1 << 16) // 65,536 minimum IDs for custom ranges (7,161 lines)
AUTO_ID_SLOT_COUNT         :: u64(1 << 20) // 1,048,576 automatic slots in [2^48, 2^49)

CHROME_ID_SLOTS            :: u64(64)
HUNK_SUB_SLOTS             :: u64(4)
LINE_SUB_SLOTS             :: u64(8)

@(private = "file")
AUTO_ID_SLOT_MASK          :: AUTO_ID_SLOT_COUNT - 1
@(private = "file")
MAX_LIVE_ID_RANGES         :: 4096

// Id_Range_Capacity reports the exact element capacities that fit inside an
// Id_Range without spilling past [base, base + count):
//   usable   = count - CHROME_ID_SLOTS (64)
//   hunk_ids = max((usable / 8) & ~7, 256)
//   line_ids = usable - hunk_ids
//   hunks    = hunk_ids / 8   (odd 4-ID slots: File_Header / Hunk_Header banners)
//   regions  = hunk_ids / 8   (even 4-ID slots: collapsed unchanged regions)
//   lines    = line_ids / 8   (8-ID slots: code lines or diff line entries)
Id_Range_Capacity :: struct {
	chrome:  u64,
	hunks:   u64,
	regions: u64,
	lines:   u64,
}

@(private = "file")
Live_Range_Entry :: struct {
	token: u64,
	range: Id_Range,
}

@(private = "file")
id_registry_mu: sync.Mutex
@(private = "file")
id_registry_entries: [MAX_LIVE_ID_RANGES]Live_Range_Entry
@(private = "file")
id_registry_len: int
@(private = "file")
id_registry_next_token: u64 = 1

// Visible_Row_Geom records a materialized row's real canvas-relative Y span so
// gutter pointer hit-testing matches wrapped multi-line rows exactly.
@(private = "package")
Visible_Row_Geom :: struct {
	row_idx: int,
	y:       f32, // relative to cv.last_rect.y (after scroll offset)
	height:  f32,
}

Code_View :: struct {
	allocator:    mem.Allocator,
	id:           dagda.Object_Id, // root "code.view" & primary scroll container ID
	id_range:     Id_Range,        // contiguous reserved range for all internal IDs
	hunk_id_base: dagda.Object_Id,
	line_id_base: dagda.Object_Id,

	mode: Mode,
	opts: Options,

	doc:  highlight.Document,
	diff: highlight.Diff_Document,
	retired_diffs: [dynamic]highlight.Diff_Document, // replaced diffs the on-screen frame may still borrow; freed at the next emit

	// Cached layout measurements (host-thread only).
	last_rect:         dagda.Rect,
	last_code_vp:      dagda.Rect,
	last_gutter_w:     f32,
	last_wrap_w:       f32,
	measured_char_w:   f32,
	measured_font_px:  f32,
	last_visible_rows: int,

	// Deferred bounded lexing state for cold jumps into large files.
	lex_timer_id:    sdlhost.Timer_Id,
	lex_vis_first:   int,
	lex_target_line: int,

	// Reusable scratch buffers to keep per-frame allocations at zero.
	scratch_toks:   [dynamic]highlight.Token,
	scratch_spans:  [dynamic]dagda.Text_Style_Span,
	scratch_code:   [dynamic]dagda.Object_Id,
	scratch_gutter: [dynamic]dagda.Object_Id,
	visible_rows:   [dynamic]Visible_Row_Geom,
	// Diff row lookup for O(1) id -> row_index.
	diff_id_to_row: map[dagda.Object_Id]int,

	// Exact capacities derived from id_range and range-registry lifetime token.
	hunk_slot_capacity:       u64,
	hunk_capacity:            u64,
	region_capacity:          u64,
	line_capacity:            u64,
	id_range_token:           u64,
	id_range_overflow:        bool,
	id_range_overflow_logged: bool,
	last_overflow_rows:       int,
}

// id_range_for_slot returns a disjoint Id_Range for the given 0-based view
// slot index in the default reserved namespace.
id_range_for_slot :: proc(slot: u64, count := DEFAULT_ID_RANGE_SIZE) -> Id_Range {
	sz := max(count, MIN_ID_RANGE_SIZE)
	return Id_Range{
		base  = dagda.Object_Id(DEFAULT_ID_NAMESPACE_BASE + slot * sz),
		count = sz,
	}
}

@(private = "file")
partition_id_range :: proc(count: u64) -> (hunk_span, line_span: u64) {
	if count <= CHROME_ID_SLOTS {
		return 0, 0
	}
	usable := count - CHROME_ID_SLOTS
	hunk_span = (usable / 8) & ~(HUNK_SUB_SLOTS * 2 - 1)
	if hunk_span < HUNK_SUB_SLOTS * 64 {
		hunk_span = min(HUNK_SUB_SLOTS * 64, usable & ~(HUNK_SUB_SLOTS * 2 - 1))
	}
	line_span = usable - hunk_span
	return hunk_span, line_span
}

// id_range_capacity computes the exact chrome, hunk-header, collapsed-region,
// and line capacities for r.
id_range_capacity :: proc(r: Id_Range) -> Id_Range_Capacity {
	if r.count < MIN_ID_RANGE_SIZE {
		return {}
	}
	hunk_span, line_span := partition_id_range(r.count)
	hunk_slots := hunk_span / HUNK_SUB_SLOTS
	return Id_Range_Capacity{
		chrome  = CHROME_ID_SLOTS,
		hunks   = hunk_slots / 2,
		regions = hunk_slots / 2,
		lines   = line_span / LINE_SUB_SLOTS,
	}
}

@(private = "file")
acquire_auto_id_range :: proc(id: dagda.Object_Id) -> (r: Id_Range, token: u64, ok: bool) {
	sync.mutex_guard(&id_registry_mu)
	if id_registry_len >= MAX_LIVE_ID_RANGES {
		return {}, 0, false
	}
	start := u64(id) & AUTO_ID_SLOT_MASK
	for probe in u64(0) ..< AUTO_ID_SLOT_COUNT {
		slot := (start + probe) & AUTO_ID_SLOT_MASK
		cand := Id_Range{
			base  = dagda.Object_Id(DEFAULT_ID_NAMESPACE_BASE + slot * DEFAULT_ID_RANGE_SIZE),
			count = DEFAULT_ID_RANGE_SIZE,
		}
		if id_range_contains(cand, id) {
			continue
		}
		conflict := false
		for i in 0 ..< id_registry_len {
			if id_ranges_overlap(id_registry_entries[i].range, cand) {
				conflict = true
				break
			}
		}
		if !conflict {
			tok := id_registry_next_token
			id_registry_next_token += 1
			id_registry_entries[id_registry_len] = Live_Range_Entry{token = tok, range = cand}
			id_registry_len += 1
			return cand, tok, true
		}
	}
	return {}, 0, false
}

@(private = "file")
register_explicit_id_range :: proc(r: Id_Range) -> u64 {
	if r.count == 0 {
		return 0
	}
	sync.mutex_guard(&id_registry_mu)
	if id_registry_len >= MAX_LIVE_ID_RANGES {
		return 0
	}
	tok := id_registry_next_token
	id_registry_next_token += 1
	id_registry_entries[id_registry_len] = Live_Range_Entry{token = tok, range = r}
	id_registry_len += 1
	return tok
}

@(private = "file")
release_id_range :: proc(token: u64) {
	if token == 0 {
		return
	}
	sync.mutex_guard(&id_registry_mu)
	for i in 0 ..< id_registry_len {
		if id_registry_entries[i].token == token {
			id_registry_len -= 1
			id_registry_entries[i] = id_registry_entries[id_registry_len]
			id_registry_entries[id_registry_len] = {}
			return
		}
	}
}

@(private = "file")
resolve_id_range :: proc(
	id: dagda.Object_Id,
	requested: Id_Range,
) -> (
	r: Id_Range,
	hunk_base, line_base: dagda.Object_Id,
	hunk_slot_cap, line_cap, token: u64,
) {
	if requested.count > 0 {
		avail := max(u64) - u64(requested.base)
		want := max(requested.count, MIN_ID_RANGE_SIZE)
		if avail < MIN_ID_RANGE_SIZE {
			fmt.eprintf(
				"dagda/codeview: explicit Id_Range base=%d for Code_View id=%d overflows u64 address space\n",
				u64(requested.base), u64(id),
			)
			return {}, 0, 0, 0, 0, 0
		}
		r = Id_Range{
			base  = requested.base,
			count = min(want, avail),
		}
		token = register_explicit_id_range(r)
	} else {
		ok: bool
		r, token, ok = acquire_auto_id_range(id)
		if !ok {
			fmt.eprintf(
				"dagda/codeview: automatic Id_Range registry exhausted (%d live views) for Code_View id=%d; pass explicit Options.id_range\n",
				MAX_LIVE_ID_RANGES, u64(id),
			)
			return {}, 0, 0, 0, 0, 0
		}
	}
	hunk_span, line_span := partition_id_range(r.count)
	hunk_base = dagda.Object_Id(u64(r.base) + CHROME_ID_SLOTS)
	line_base = dagda.Object_Id(u64(hunk_base) + hunk_span)
	hunk_slot_cap = hunk_span / HUNK_SUB_SLOTS
	line_cap = line_span / LINE_SUB_SLOTS
	return r, hunk_base, line_base, hunk_slot_cap, line_cap, token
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
	id_range, hunk_base, line_base, hunk_slot_cap, line_cap, token := resolve_id_range(id, resolved.id_range)
	resolved.id_range = id_range
	cv^ = {
		allocator          = allocator,
		id                 = id,
		id_range           = id_range,
		hunk_id_base       = hunk_base,
		line_id_base       = line_base,
		mode               = .Code,
		opts               = resolved,
		lex_target_line    = -1,
		hunk_slot_capacity = hunk_slot_cap,
		hunk_capacity      = hunk_slot_cap / 2,
		region_capacity    = hunk_slot_cap / 2,
		line_capacity      = line_cap,
		id_range_token     = token,
	}
	cv.scratch_toks.allocator = allocator
	cv.scratch_spans.allocator = allocator
	cv.scratch_code.allocator = allocator
	cv.scratch_gutter.allocator = allocator
	cv.visible_rows.allocator = allocator
	cv.retired_diffs.allocator = allocator
	cv.diff_id_to_row.allocator = allocator
	highlight.doc_init(&cv.doc, "", "", nil, allocator)
	reserve(&cv.scratch_toks, 64)
	reserve(&cv.scratch_spans, 64)
	reserve(&cv.scratch_code, MAX_VISIBLE_ROWS * 3)
	reserve(&cv.scratch_gutter, MAX_VISIBLE_ROWS * 2)
	reserve(&cv.visible_rows, MAX_VISIBLE_ROWS)
}

@(private = "file")
cv_cancel_lex_timer :: proc(cv: ^Code_View) {
	if cv == nil {
		return
	}
	if cv.lex_timer_id != 0 {
		_ = sdlhost.cancel_timer(cv.lex_timer_id)
		cv.lex_timer_id = 0
	}
	cv.lex_target_line = -1
}

destroy :: proc(cv: ^Code_View) {
	if cv == nil {
		return
	}
	cv_cancel_lex_timer(cv)
	release_id_range(cv.id_range_token)
	highlight.doc_destroy(&cv.doc)
	highlight.diff_doc_destroy(&cv.diff)
	cv_free_retired_diffs(cv)
	delete(cv.retired_diffs)
	delete(cv.scratch_toks)
	delete(cv.scratch_spans)
	delete(cv.scratch_code)
	delete(cv.scratch_gutter)
	delete(cv.visible_rows)
	delete(cv.diff_id_to_row)
	cv^ = {}
}

// --- Public state setters ----------------------------------------------------

set_code :: proc(cv: ^Code_View, language: string, text: string) {
	cv_cancel_lex_timer(cv)
	cv.mode = .Code
	cv.id_range_overflow = false
	cv.id_range_overflow_logged = false
	highlight.doc_set_text(&cv.doc, language, text, cv.opts.registry)
	if cv.opts.current_line >= highlight.doc_line_count(&cv.doc) {
		cv.opts.current_line = -1
	}
	sdlhost.scroll_invalidate_all(cv.id)
}

set_language :: proc(cv: ^Code_View, language: string) {
	cv_cancel_lex_timer(cv)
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

// step_lex advances deferred lazy lexing toward the last requested visible
// range by at most max_lines lines. Returns true once the visible range is
// fully covered (or when nothing is pending).
step_lex :: proc(cv: ^Code_View, max_lines := LEX_LINES_PER_FRAME) -> bool {
	if cv == nil || cv.mode != .Code || cv.lex_target_line < 0 {
		return true
	}
	_, reached := highlight.doc_lex_chunk(&cv.doc, cv.lex_target_line, max_lines)
	if reached {
		cv_cancel_lex_timer(cv)
	}
	return reached
}

@(private = "file")
cv_lex_timer_cb :: proc(user_data: rawptr, id: sdlhost.Timer_Id) -> bool {
	_ = id
	cv := (^Code_View)(user_data)
	if cv == nil {
		return false
	}
	cv.lex_timer_id = 0
	if cv.mode != .Code || cv.lex_target_line < 0 {
		return false
	}
	_, reached := highlight.doc_lex_chunk(&cv.doc, cv.lex_target_line, LEX_LINES_PER_FRAME)
	if reached {
		cv.lex_target_line = -1
		return true
	}
	cv.lex_timer_id = sdlhost.set_timer(1, cv_lex_timer_cb, cv)
	return cv.doc.lexed_to > cv.lex_vis_first
}

@(private = "file")
cv_schedule_lex_step :: proc(cv: ^Code_View, vis_first, target_line: int) {
	cv.lex_vis_first = vis_first
	cv.lex_target_line = target_line
	if cv.lex_timer_id == 0 {
		cv.lex_timer_id = sdlhost.set_timer(1, cv_lex_timer_cb, cv)
	}
}

// cv_retire_diff keeps the current diff alive until the next emit: the frame on
// screen still borrows its text, so it can't be freed before the rebuild.
@(private = "file")
cv_retire_diff :: proc(cv: ^Code_View) {
	append(&cv.retired_diffs, cv.diff)
	cv.diff = {}
}

@(private = "file")
cv_free_retired_diffs :: proc(cv: ^Code_View) {
	for &d in cv.retired_diffs {
		highlight.diff_doc_destroy(&d)
	}
	clear(&cv.retired_diffs)
}

set_diff_texts :: proc(
	cv: ^Code_View,
	language: string,
	old_text: string,
	new_text: string,
	context_lines := 3,
) {
	cv_cancel_lex_timer(cv)
	cv.mode = .Diff
	cv.id_range_overflow = false
	cv.id_range_overflow_logged = false
	cv_retire_diff(cv)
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
	cv_cancel_lex_timer(cv)
	cv.mode = .Diff
	cv.id_range_overflow = false
	cv.id_range_overflow_logged = false
	cv_retire_diff(cv)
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

// --- Collision-free internal ID derivation -----------------------------------

@(private = "file")
try_chrome_id :: proc(cv: ^Code_View, slot: u64) -> (dagda.Object_Id, bool) {
	if cv == nil || cv.id_range.count < CHROME_ID_SLOTS || slot >= CHROME_ID_SLOTS {
		return 0, false
	}
	return dagda.Object_Id(u64(cv.id_range.base) + slot), true
}

@(private = "file")
chrome_id :: proc(cv: ^Code_View, slot: u64) -> dagda.Object_Id {
	id, _ := try_chrome_id(cv, slot)
	return id
}

@(private = "file")
try_hunk_sub_id :: proc(cv: ^Code_View, slot: u64, sub: u64) -> (dagda.Object_Id, bool) {
	if cv == nil || slot >= cv.hunk_slot_capacity || sub >= HUNK_SUB_SLOTS {
		return 0, false
	}
	return dagda.Object_Id(u64(cv.hunk_id_base) + slot * HUNK_SUB_SLOTS + sub), true
}

@(private = "file")
try_line_sub_id :: proc(cv: ^Code_View, idx: u64, sub: u64) -> (dagda.Object_Id, bool) {
	if cv == nil || idx >= cv.line_capacity || sub >= LINE_SUB_SLOTS {
		return 0, false
	}
	return dagda.Object_Id(u64(cv.line_id_base) + idx * LINE_SUB_SLOTS + sub), true
}

// line_id returns the permanent stable Object_Id for 0-based line_idx in Code
// mode, or 0 if line_idx is negative or exceeds cv.line_capacity.
line_id :: proc(cv: ^Code_View, line_idx: int) -> dagda.Object_Id {
	if line_idx < 0 {
		return 0
	}
	id, ok := try_line_sub_id(cv, u64(line_idx), 0)
	return ok ? id : 0
}

// gutter_line_id returns the permanent stable Object_Id for the activatable
// code.gutter.line button of 0-based line_idx in Code mode, or 0 if out of
// range for cv.id_range.
gutter_line_id :: proc(cv: ^Code_View, line_idx: int) -> dagda.Object_Id {
	if line_idx < 0 {
		return 0
	}
	id, ok := try_line_sub_id(cv, u64(line_idx), 2)
	return ok ? id : 0
}

// hunk_id returns the permanent stable Object_Id for a collapsed diff region
// by 0-based region_idx, or 0 if out of range for cv.id_range.
hunk_id :: proc(cv: ^Code_View, region_idx: int) -> dagda.Object_Id {
	if region_idx < 0 {
		return 0
	}
	id, ok := try_hunk_sub_id(cv, u64(region_idx) * 2, 0)
	return ok ? id : 0
}

// handle processes activation actions for the code view via the one handler
// path (both pointer clicks and driver invoke reach this proc):
//   - In Code mode: activating a code.gutter.line (or code.line) ID sets
//     cv.opts.current_line to that 0-based line index.
//   - In Diff mode: activating an expandable code.hunk button expands its
//     collapsed unchanged region in place.
handle :: proc(cv: ^Code_View, id: dagda.Object_Id, action: dagda.Action) -> bool {
	if cv == nil || action != .Activate || !id_range_contains(cv.id_range, id) {
		return false
	}
	raw := u64(id)
	if cv.mode == .Diff {
		if raw >= u64(cv.hunk_id_base) && raw < u64(cv.line_id_base) {
			rel := raw - u64(cv.hunk_id_base)
			if rel % HUNK_SUB_SLOTS == 0 {
				slot := rel / HUNK_SUB_SLOTS
				if slot % 2 == 0 {
					reg_idx := int(slot / 2)
					if highlight.diff_expand_region(&cv.diff, reg_idx) {
						rebuild_diff_row_index(cv)
						sdlhost.scroll_invalidate_all(cv.id)
						return true
					}
				}
			}
		}
		return false
	}

	if raw >= u64(cv.line_id_base) {
		rel := raw - u64(cv.line_id_base)
		sub := rel % LINE_SUB_SLOTS
		if sub == 0 || sub == 2 {
			row := int(rel / LINE_SUB_SLOTS)
			if row >= 0 && row < highlight.doc_line_count(&cv.doc) {
				cv.opts.current_line = row
				return true
			}
		}
	}
	return false
}

// handle_pointer updates current_line when clicking inside the gutter using
// the real materialized row geometry (accurate in both wrap and non-wrap modes).
// Gutter clicks on code.gutter.line buttons also reach codeview.handle directly.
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
	local_y := ev.point.y - cv.last_rect.y
	for geom in cv.visible_rows {
		if local_y >= geom.y && local_y < geom.y + geom.height {
			if geom.row_idx >= 0 && geom.row_idx < highlight.doc_line_count(&cv.doc) {
				cv.opts.current_line = geom.row_idx
				return true
			}
			return false
		}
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
		if pid, ok := try_diff_row_primary_id(cv, row); ok {
			cv.diff_id_to_row[pid] = idx
		}
	}
}

@(private = "file")
diff_banner_slot :: proc(row: highlight.Diff_Row) -> u64 {
	if row.banner_kind == .Collapsed && row.region_idx >= 0 {
		return u64(row.region_idx) * 2
	}
	if row.banner_idx >= 0 {
		return u64(row.banner_idx) * 2 + 1
	}
	return row.id * 2 + 1
}

@(private = "file")
diff_line_idx :: proc(raw_id: u64) -> (u64, bool) {
	if raw_id == 0 {
		return 0, false
	}
	return raw_id - 1, true
}

@(private = "file")
try_diff_row_primary_id :: proc(cv: ^Code_View, row: highlight.Diff_Row) -> (dagda.Object_Id, bool) {
	if row.is_banner {
		return try_hunk_sub_id(cv, diff_banner_slot(row), 0)
	}
	if idx, ok := diff_line_idx(row.left_id); ok {
		return try_line_sub_id(cv, idx, 0)
	}
	if idx, ok := diff_line_idx(row.right_id); ok {
		return try_line_sub_id(cv, idx, 4)
	}
	return 0, false
}

@(private = "file")
cv_lookup_row_id :: proc(data: rawptr, row_index: int) -> (dagda.Object_Id, bool) {
	cv := (^Code_View)(data)
	if cv.mode == .Diff {
		if row_index < 0 || row_index >= len(cv.diff.rows) {
			return 0, false
		}
		return try_diff_row_primary_id(cv, cv.diff.rows[row_index])
	}
	if row_index < 0 || row_index >= highlight.doc_line_count(&cv.doc) {
		return 0, false
	}
	return try_line_sub_id(cv, u64(row_index), 0)
}

@(private = "file")
cv_lookup_row_index :: proc(data: rawptr, id: dagda.Object_Id) -> (int, bool) {
	cv := (^Code_View)(data)
	if !id_range_contains(cv.id_range, id) {
		return 0, false
	}
	if cv.mode == .Diff {
		idx, ok := cv.diff_id_to_row[id]
		return idx, ok
	}
	base := u64(cv.line_id_base)
	raw := u64(id)
	if raw < base {
		return 0, false
	}
	rel := raw - base
	if rel % LINE_SUB_SLOTS != 0 {
		return 0, false
	}
	slot := rel / LINE_SUB_SLOTS
	if slot >= cv.line_capacity {
		return 0, false
	}
	idx := int(slot)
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

@(private = "file")
check_range_capacity :: proc(cv: ^Code_View, target: ^Target) {
	lines: u64 = 0
	hunks: u64 = 0
	regions: u64 = 0
	if cv.mode == .Diff {
		lines = cv.diff.max_line_id
		hunks = u64(cv.diff.banner_count)
		regions = u64(len(cv.diff.regions))
	} else {
		lines = u64(highlight.doc_line_count(&cv.doc))
	}
	exceeded := lines > cv.line_capacity || hunks > cv.hunk_capacity || regions > cv.region_capacity
	cv.id_range_overflow = exceeded
	if exceeded {
		target.id_range_overflow = true
		if !cv.id_range_overflow_logged {
			cv.id_range_overflow_logged = true
			fmt.eprintf(
				"dagda/codeview: Code_View id=%d content exceeds Id_Range capacity (lines=%d/%d, hunks=%d/%d, regions=%d/%d); omitting out-of-range element IDs — enlarge Options.id_range\n",
				u64(cv.id), lines, cv.line_capacity, hunks, cv.hunk_capacity, regions, cv.region_capacity,
			)
		}
	}
}

@(private = "file")
emit_overflow_notice :: proc(cv: ^Code_View, target: ^Target, y, width, height: f32) {
	notice_id, ok := try_chrome_id(cv, 6)
	if !ok {
		return
	}
	msg := target_fmt_text(
		target,
		"ID range capacity exceeded (%d lines / %d hunks max); enlarge Options.id_range",
		cv.line_capacity,
		cv.hunk_capacity,
	)
	_ = target_add_element(target, {
		info   = {id = notice_id, role = "code.overflow"},
		kind   = .Label,
		text   = msg,
		bounds = {0, y, max(width, 40), height},
	})
	_ = target_add_label_style(target, notice_id, {
		box       = .None,
		color     = cv.opts.theme.gutter_text,
		font_size = cv.opts.font_size,
		align     = .Left,
		valign    = .Middle,
	})
	_ = target_add_text_family(target, notice_id, cv.opts.font_family)
	append(&cv.scratch_code, notice_id)
}

// emit builds the visible portion of cv inside rect into target. Safe to call
// on every rebuild for 100,000+ line files: only visible (+ overscan) rows are
// materialized and lexing advances in bounded per-frame chunks.
//
// Collision & capacity guarantees:
//   - If cv's root ID or Id_Range collides with a previously emitted view in
//     this frame (or is invalid), emit refuses to emit any elements for cv,
//     marks target.id_collision = true, and logs an error in every build.
//   - On every build, actual line, hunk, and collapsed-region counts are
//     checked against cv's Id_Range capacities; rows whose IDs do not fit are
//     never emitted (no silent spill into adjacent ranges).
emit :: proc(cv: ^Code_View, target: ^Target, rect: dagda.Rect) {
	emit_at_scroll_y(cv, target, rect, 0)
}

@(private = "package")
emit_at_scroll_y :: proc(cv: ^Code_View, target: ^Target, rect: dagda.Rect, fallback_scroll_y: f32) {
	if cv == nil || target == nil || rect.width <= 0 || rect.height <= 0 {
		return
	}
	if !target_register_view_range(target, cv.id, cv.id_range) {
		return
	}
	highlight.doc_begin_frame(&cv.doc)
	cv_free_retired_diffs(cv)
	check_range_capacity(cv, target)
	cv.last_rect = rect
	cv.last_overflow_rows = 0
	if cv.mode == .Diff && cv.diff.layout == .Side_By_Side {
		emit_diff_side_by_side(cv, target, rect, fallback_scroll_y)
		return
	}
	emit_single_stream(cv, target, rect, fallback_scroll_y)
}

@(private = "file")
emit_single_stream :: proc(cv: ^Code_View, target: ^Target, rect: dagda.Rect, fallback_scroll_y: f32 = 0) {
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
	gutter_clip_id := chrome_id(cv, 1)
	if gutter_w > 0 {
		_ = target_add_rect(
			target,
			chrome_id(cv, 2),
			"code.gutter.bg",
			{rect.x, rect.y, gutter_w, rect.height},
			theme.gutter_background,
		)
		_ = target_add_rect(
			target,
			chrome_id(cv, 3),
			"code.gutter.border",
			{rect.x + gutter_w - 1, rect.y, 1, rect.height},
			theme.gutter_border,
		)
	}

	off, has_off := sdlhost.scroll_offset_of(cv.id)
	spec := make_vlist_spec(cv)
	vis: dagda.Virtual_Row_Range
	if !has_off && fallback_scroll_y > 0 {
		vis = dagda.virtual_row_range(fallback_scroll_y, code_vp.height, total_rows, row_h, overscan = 1)
	} else {
		vis = sdlhost.scroll_virtual_rows(cv.id, code_vp.height, spec, overscan = 1)
		if vis.count == 0 && total_rows > 0 {
			// Outside sdlhost (e.g. direct unit test call without a running Host).
			vis = dagda.virtual_row_range(fallback_scroll_y, code_vp.height, total_rows, row_h, overscan = 1)
		}
	}
	count := min(vis.count, MAX_VISIBLE_ROWS)
	cv.last_visible_rows = count

	max_len := cv.mode == .Diff ? cv.diff.max_line_len : cv.doc.max_line_len
	content_w := code_vp.width
	if !cv.opts.wrap {
		content_w = max(code_vp.width, f32(max_len) * char_w + LABEL_H_PAD + SCROLLBAR_RESERVE + 16)
	}
	total_h := max(vis.total_height, code_vp.height)

	clear(&cv.scratch_code)
	clear(&cv.scratch_gutter)
	clear(&cv.visible_rows)

	// Advance lazy lexer state in bounded chunks so a cold jump to line 100k
	// stays strictly within the 16.67 ms frame budget. Any not-yet-lexed lines
	// draw plain for at most a few frames while a 1 ms host timer catches up
	// and repaints them automatically.
	if cv.mode == .Code && count > 0 {
		last_vis := vis.first + count - 1
		_, reached := highlight.doc_lex_chunk(&cv.doc, last_vis, LEX_LINES_PER_FRAME)
		if !reached {
			cv_schedule_lex_step(cv, vis.first, last_vis)
		} else {
			cv_cancel_lex_timer(cv)
		}
	}

	// Pass 1: Row backgrounds (current line or diff tints) and gutter items.
	// Emitting backgrounds before code labels ensures code labels always win
	// hit-testing and text draws cleanly over every highlight.
	for i in 0 ..< count {
		row_idx := vis.first + i
		ry, rh := row_y_and_h(cv, row_idx, row_h)

		if cv.mode == .Code {
			if row_idx < 0 || u64(row_idx) >= cv.line_capacity {
				continue
			}
			append(&cv.visible_rows, Visible_Row_Geom{row_idx = row_idx, y = ry - off.y, height = rh})
			is_cur := cv.opts.current_line == row_idx
			if is_cur {
				if bg_id, ok_bg := try_line_sub_id(cv, u64(row_idx), 1); ok_bg {
					_ = target_add_rect(target, bg_id, "code.line.bg", {0, ry, content_w, rh}, theme.current_line)
					append(&cv.scratch_code, bg_id)
				}
				if gutter_w > 0 {
					if gbg_id, ok_gbg := try_line_sub_id(cv, u64(row_idx), 3); ok_gbg {
						_ = target_add_rect(target, gbg_id, "code.gutter.bg.line", {0, ry - off.y, gutter_w - 1, rh}, theme.current_line)
						append(&cv.scratch_gutter, gbg_id)
					}
				}
			}
			if gutter_w > 0 {
				// Emit as a borderless .Button covering the full wrapped row
				// height so both clicking the gutter and driver `invoke`
				// reach the exact same codeview.handle proc (one-handler rule),
				// while remaining excluded from selectable_text_targets.
				if gid, ok_g := try_line_sub_id(cv, u64(row_idx), 2); ok_g {
					num_txt := target_fmt_text(target, "%d", row_idx + 1)
					_ = target_add_element(target, {
						info   = {id = gid, role = "code.gutter.line"},
						kind   = .Button,
						text   = num_txt,
						bounds = {0, ry - off.y, gutter_w - 2, rh},
					})
					_ = target_add_button_style(target, gid, {
						fill          = dagda.Color{0, 0, 0, 0},
						hover         = theme.current_line,
						pressed       = theme.current_line,
						border        = dagda.Color{0, 0, 0, 0},
						text          = is_cur ? theme.plain : theme.gutter_text,
						font_size     = fs,
						align         = .Right,
						inset         = 8,
						corner_radius = 0,
					})
					append(&cv.scratch_gutter, gid)
				}
			}
		} else {
			drow := cv.diff.rows[row_idx]
			if drow.is_banner {
				if gutter_w > 0 {
					if gbg_id, ok_gbg := try_hunk_sub_id(cv, diff_banner_slot(drow), 2); ok_gbg {
						_ = target_add_rect(target, gbg_id, "code.gutter.bg.line", {0, ry - off.y, gutter_w - 1, rh}, theme.diff_hunk_bg)
						append(&cv.scratch_gutter, gbg_id)
					}
				}
				continue
			}

			lidx, ok_li := diff_line_idx(drow.left_id)
			if !ok_li || lidx >= cv.line_capacity {
				continue
			}
			append(&cv.visible_rows, Visible_Row_Geom{row_idx = row_idx, y = ry - off.y, height = rh})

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
				if bg_id, ok_bg := try_line_sub_id(cv, lidx, 1); ok_bg {
					_ = target_add_rect(target, bg_id, "code.line.bg", {0, ry, content_w, rh}, bg_col)
					append(&cv.scratch_code, bg_id)
				}
				if gutter_w > 0 {
					if gbg_id, ok_gbg := try_line_sub_id(cv, lidx, 3); ok_gbg {
						_ = target_add_rect(target, gbg_id, "code.gutter.bg.line", {0, ry - off.y, gutter_w - 1, rh}, bg_col)
						append(&cv.scratch_gutter, gbg_id)
					}
				}
			}
			if gutter_w > 0 {
				if gid, ok_g := try_line_sub_id(cv, lidx, 2); ok_g {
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
	}

	// Pass 2: Selectable code.line labels and interactive code.hunk banners
	// in strict ascending reading order. Rows whose IDs exceed cv.id_range
	// capacity are refused (never spilling into adjacent ranges).
	overflow_rows := 0
	first_overflow_y: f32 = 0
	label_w := cv.opts.wrap ? max(code_vp.width - SCROLLBAR_RESERVE, 40) : content_w

	for i in 0 ..< count {
		row_idx := vis.first + i
		ry, rh := row_y_and_h(cv, row_idx, row_h)

		if cv.mode == .Code {
			lid, ok_l := try_line_sub_id(cv, u64(max(row_idx, 0)), 0)
			if row_idx < 0 || !ok_l {
				if overflow_rows == 0 {
					first_overflow_y = ry
				}
				overflow_rows += 1
				continue
			}
			line_text := highlight.doc_line(&cv.doc, row_idx)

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
			// Only lex and attach syntax spans when the lazy frontier has
			// reached row_idx; not-yet-lexed lines draw plain until catch-up.
			if highlight.doc_has_state(&cv.doc, row_idx) {
				clear(&cv.scratch_toks)
				clear(&cv.scratch_spans)
				_ = highlight.doc_lex_line(&cv.doc, row_idx, &cv.scratch_toks)
				highlight.spans_for_tokens(line_text, cv.scratch_toks[:], theme, &cv.scratch_spans)
				_ = target_add_styled_spans(target, lid, cv.scratch_spans[:])
			}
			append(&cv.scratch_code, lid)
		} else {
			drow := cv.diff.rows[row_idx]
			pid, ok_p := try_diff_row_primary_id(cv, drow)
			if !ok_p {
				if overflow_rows == 0 {
					first_overflow_y = ry
				}
				overflow_rows += 1
				continue
			}

			if drow.is_banner {
				is_expandable := drow.banner_kind == .Collapsed && drow.region_idx >= 0
				if !is_expandable {
					if bg_id, ok_bg := try_hunk_sub_id(cv, diff_banner_slot(drow), 1); ok_bg {
						_ = target_add_rect(target, bg_id, "code.hunk.bg", {0, ry, label_w, rh}, theme.diff_hunk_bg)
						append(&cv.scratch_code, bg_id)
					}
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

	cv.last_overflow_rows = overflow_rows
	if overflow_rows > 0 {
		emit_overflow_notice(cv, target, first_overflow_y, label_w, row_h)
	}

	// Register the primary code scroll container FIRST so keyboard scrolling
	// (Up/Down/PageUp/PageDown/Home/End) always targets code.view.
	_ = target_add_scroll_with_children(target, {
		id           = cv.id,
		role         = "code.view",
		viewport     = code_vp,
		content_size = {content_w, total_h},
		virtual_list = spec,
	}, cv.scratch_code[:])

	// Register the clip-only gutter container (max_offset = {0, 0} -> no
	// scrollbars, stays pinned horizontally while code.view scrolls sideways)
	// with wheel_target = cv.id so wheeling over the gutter scrolls the code!
	if gutter_w > 0 && len(cv.scratch_gutter) > 0 {
		_ = target_add_scroll_with_children(target, {
			id           = gutter_clip_id,
			role         = "code.gutter",
			viewport     = {rect.x, rect.y, gutter_w, rect.height},
			content_size = {gutter_w, rect.height},
			wheel_target = cv.id,
		}, cv.scratch_gutter[:])
	}
}

@(private = "file")
emit_diff_side_by_side :: proc(cv: ^Code_View, target: ^Target, rect: dagda.Rect, fallback_scroll_y: f32 = 0) {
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
		_ = target_add_rect(target, chrome_id(cv, 2), "code.gutter.bg", {rect.x, rect.y, sbs_gutter_w, rect.height}, theme.gutter_background)
		_ = target_add_rect(target, chrome_id(cv, 5), "code.gutter.bg", {rect.x + half_w + 1, rect.y, sbs_gutter_w, rect.height}, theme.gutter_background)
	}
	_ = target_add_rect(target, chrome_id(cv, 4), "code.diff.divider", {rect.x + half_w, rect.y, 1, rect.height}, theme.gutter_border)

	_, has_off := sdlhost.scroll_offset_of(cv.id)
	spec := make_vlist_spec(cv)
	vis: dagda.Virtual_Row_Range
	if !has_off && fallback_scroll_y > 0 {
		vis = dagda.virtual_row_range(fallback_scroll_y, rect.height, total_rows, row_h, overscan = 1)
	} else {
		vis = sdlhost.scroll_virtual_rows(cv.id, rect.height, spec, overscan = 1)
		if vis.count == 0 && total_rows > 0 {
			vis = dagda.virtual_row_range(fallback_scroll_y, rect.height, total_rows, row_h, overscan = 1)
		}
	}
	count := min(vis.count, MAX_VISIBLE_ROWS)
	cv.last_visible_rows = count
	total_h := max(vis.total_height, rect.height)

	clear(&cv.scratch_code)
	clear(&cv.visible_rows)

	overflow_rows := 0
	first_overflow_y: f32 = 0

	// Pass 1: Backgrounds, non-selectable gutters, and hunk banners.
	for i in 0 ..< count {
		row_idx := vis.first + i
		ry, rh := row_y_and_h(cv, row_idx, row_h)
		drow := cv.diff.rows[row_idx]

		if drow.is_banner {
			pid, ok_p := try_diff_row_primary_id(cv, drow)
			if !ok_p {
				if overflow_rows == 0 {
					first_overflow_y = ry
				}
				overflow_rows += 1
				continue
			}
			is_expandable := drow.banner_kind == .Collapsed && drow.region_idx >= 0
			if !is_expandable {
				if bg_id, ok_bg := try_hunk_sub_id(cv, diff_banner_slot(drow), 1); ok_bg {
					_ = target_add_rect(target, bg_id, "code.hunk.bg", {0, ry, rect.width - SCROLLBAR_RESERVE, rh}, theme.diff_hunk_bg)
					append(&cv.scratch_code, bg_id)
				}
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

		// Row key for backgrounds & gutters: left_id when present, else right_id.
		row_key := drow.left_id != 0 ? drow.left_id : drow.right_id
		ridx, ok_rk := diff_line_idx(row_key)
		if !ok_rk || ridx >= cv.line_capacity {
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
			if bg_id, ok_bg := try_line_sub_id(cv, ridx, 1); ok_bg {
				_ = target_add_rect(target, bg_id, "code.line.bg", {0, ry, half_w, rh}, l_bg)
				append(&cv.scratch_code, bg_id)
			}
		}
		if sbs_gutter_w > 0 && drow.left_kind != .Empty && drow.left_line_no > 0 {
			if gid, ok_g := try_line_sub_id(cv, ridx, 2); ok_g {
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
			if bg_id, ok_bg := try_line_sub_id(cv, ridx, 5); ok_bg {
				_ = target_add_rect(target, bg_id, "code.line.bg", {half_w + 1, ry, half_w, rh}, r_bg)
				append(&cv.scratch_code, bg_id)
			}
		}
		if sbs_gutter_w > 0 && drow.right_kind != .Empty && drow.right_line_no > 0 {
			if gid, ok_g := try_line_sub_id(cv, ridx, 6); ok_g {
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
			lidx, ok_li := diff_line_idx(raw_id)
			lid, ok_l := try_line_sub_id(cv, lidx, side == 0 ? 0 : 4)
			if !ok_li || !ok_l {
				if overflow_rows == 0 {
					first_overflow_y = ry
				}
				overflow_rows += 1
				continue
			}
			text := side == 0 ? drow.left_text : drow.right_text
			in_st := side == 0 ? drow.left_in_state : drow.right_in_state
			words := side == 0 ? drow.left_words : drow.right_words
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

	cv.last_overflow_rows = overflow_rows
	if overflow_rows > 0 {
		emit_overflow_notice(cv, target, first_overflow_y, rect.width - SCROLLBAR_RESERVE, row_h)
	}

	_ = target_add_scroll_with_children(target, {
		id           = cv.id,
		role         = "code.view",
		viewport     = rect,
		content_size = {rect.width, total_h},
		virtual_list = spec,
	}, cv.scratch_code[:])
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
