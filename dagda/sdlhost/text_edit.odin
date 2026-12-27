package sdlhost

import "core:c"
import "core:math"
import "core:mem"
import "core:strings"
import "core:unicode/utf8"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Text_Commit_Handler commits a proposed full replacement string for an
// editable text element. Return true if the app accepted and committed it.
Text_Commit_Handler :: #type proc(user_data: rawptr, id: dagda.Object_Id, new_text: string) -> bool

// Text_Edit_Source identifies how a pending user text edit was produced so a
// pre-commit hook (App.on_text_before_commit) can distinguish typed Return,
// Tab/Shift+Tab, clipboard paste, IME final commit, and ordinary typing.
Text_Edit_Source :: enum {
	Typing,     // TEXT_INPUT without an active IME composition
	IME_Commit, // TEXT_INPUT committing an active IME composition
	Return,     // Return / Enter key in a multiline field
	Tab,        // Tab key in an opted-in multiline field
	Shift_Tab,  // Shift+Tab key in an opted-in multiline field
	Paste,      // primary+V clipboard paste
	Cut,        // primary+X clipboard cut
	Backspace,  // Backspace key
	Delete,     // Delete key
	Spelling,   // a suggestion chosen from the spelling menu (#158)
}

// Text_Edit_Proposal describes one pending user edit before the host calls
// on_commit. All string slices are borrowed for the duration of the callback;
// do not retain them after it returns. Byte offsets are on grapheme cluster
// boundaries of current_text (range_start, range_end, anchor, caret) and
// proposed_text (proposed_caret).
Text_Edit_Proposal :: struct {
	field_id:       dagda.Object_Id,
	source:         Text_Edit_Source,
	current_text:   string,
	range_start:    int,
	range_end:      int,
	anchor:         int,
	caret:          int,
	inserted_text:  string,
	proposed_text:  string,
	proposed_caret: int,
}

// Text_Edit_Decision_Kind is the app's pre-commit decision. The zero value
// (.Accept) accepts the host's proposed edit as-is.
Text_Edit_Decision_Kind :: enum {
	Accept,
	Refuse,
	Replace,
}

// Text_Edit_Decision is returned by App.on_text_before_commit.
//
// For .Replace:
//   - text must be valid UTF-8 with no CR (and no LF for single-line fields).
//     The host clones text immediately before calling on_commit or returning,
//     so app-owned temporary or scratch storage need not outlive the callback.
//   - caret (and anchor when has_selection is true) must be valid byte offsets
//     on grapheme cluster boundaries of text. When has_selection is false, the
//     selection collapses to caret. When has_selection is true, directional
//     selection (anchor < caret or anchor > caret) is preserved after rebuild.
//   - Any invalid text, out-of-range offset, mid-grapheme offset, or failed
//     clone is treated as .Refuse: on_commit is not called, and caret,
//     selection, and any active IME composition remain untouched.
Text_Edit_Decision :: struct {
	kind:          Text_Edit_Decision_Kind,
	text:          string,
	caret:         int,
	anchor:        int,
	has_selection: bool,
}

// Text_Before_Commit_Handler inspects a pending user edit before on_commit and
// returns whether to accept it, refuse it, or replace it with new text and a
// new caret or directional selection.
Text_Before_Commit_Handler :: #type proc(user_data: rawptr, proposal: Text_Edit_Proposal) -> Text_Edit_Decision

// Text_Undo_Handler handles primary+Z while the editable text element is focused
// and not composing. Return true if the app applied an undo step.
Text_Undo_Handler :: #type proc(user_data: rawptr, id: dagda.Object_Id) -> bool

// Text_Version_Handler (App.text_version_of) supplies an
// optional opaque version
// for an editable field's committed text. The version is
// app-owned bookkeeping (a document revision is the obvious
// choice): the host only stores the value captured with a
// composition snapshot, compares it with the value belonging
// to a later frame, and hands both to the remap callback.
// ok=false means the field is unversioned, in which case
// only byte changes invoke the mapper. Version zero is a
// valid version whenever ok is true.
Text_Version_Handler :: #type proc(user_data: rawptr, field_id: dagda.Object_Id) -> (version: u64, ok: bool)

// Editable_Text_Config opts a single-line text element into host-managed
// grapheme movement, selection, and IME composition backed by dagda.Text_Session.
// The app owns committed text, revision, and undo history.
// For multiple editable elements in one window, set App.editable_text_targets.
Editable_Text_Config :: struct {
	enabled:   bool,
	target_id: dagda.Object_Id,
	on_commit: Text_Commit_Handler,
	on_undo:   Text_Undo_Handler,
}

Text_Edit_State :: struct {
	focused:         bool,
	active_id:       dagda.Object_Id,
	dragging:        bool,
	drag_target_id:  dagda.Object_Id,
	has_preferred_x: bool,
	preferred_x:     f32,
	logical_arrows:  bool, // App.text_caret_movement == .Logical
	// Bidirectional caret affinity (shape.odin), meaningful only while the
	// caret is still at affinity_at; any other caret change reverts to .Auto.
	affinity:        Caret_Affinity,
	affinity_at:     int,

	scroll_offsets:  map[dagda.Object_Id][2]f32,
	typing_styles:   [dynamic]Typing_Style_Entry,
	session:         dagda.Text_Session,
	// Session-owned snapshot of the composing field's
	// committed text, cloned at composition start and
	// advanced only after a successful remap. It keeps the
	// old bytes alive when the app builder replaces its own
	// storage, and is released when composition ends.
	composition_snapshot:     string,
	has_composition_snapshot: bool,
	snapshot_allocator:       mem.Allocator,
	// Opaque app version captured with the snapshot, when
	// the field is versioned. Advanced together with the
	// snapshot text after a successful remap.
	snapshot_version:     u64,
	has_snapshot_version: bool,
	// The last field whose session ended without another element taking
	// focus, kept for an explicit restore_text_focus. Cleared when any field
	// or button takes focus.
	saved:        Text_Focus,
	has_saved:    bool,
	// Current SDL3 text-input property mode (#347). Normal unless a masked
	// field has focus, so apps without masked fields pay zero extra SDL calls.
	ime_mode:     Secure_Input_Mode,
	drag_start_x:     f32,
	drag_start_y:     f32,
	drag_moved:       bool,
	// Multi-click selection granularity and originating unit bounds (#458):
	// double-click selects a word, triple-click selects a hard-break paragraph,
	// and dragging keeps extending by that unit in either direction.
	drag_granularity: Label_Sel_Granularity,
	drag_anchor_lo:   int,
	drag_anchor_hi:   int,
	// Updated on rebuild, including window density changes, for caret and IME geometry.
	render_scale_y: f32,
}

text_edit_snapshot_clear :: proc(te: ^Text_Edit_State) {
	if te.has_composition_snapshot {
		delete(te.composition_snapshot, te.snapshot_allocator)
		te.composition_snapshot = ""
		te.has_composition_snapshot = false
		te.snapshot_version = 0
		te.has_snapshot_version = false
	}
}

text_edit_snapshot_set :: proc(te: ^Text_Edit_State, text: string) -> bool {
	alloc := te.session.allocator
	cloned, err := strings.clone(text, alloc)
	if err != nil || (len(text) > 0 && len(cloned) != len(text)) {
		delete(cloned, alloc)
		return false
	}
	text_edit_snapshot_clear(te)
	te.composition_snapshot = cloned
	te.has_composition_snapshot = true
	te.snapshot_allocator = alloc
	return true
}

// Active_Composition identifies which visual field in the current host window
// has an active IME preedit, using an explicit active flag because
// Object_Id(0) is a valid element ID.
Active_Composition :: struct {
	active:   bool,
	field_id: dagda.Object_Id,
}

@(private="package", thread_local)
dispatch_host: ^Host

@(private="package")
host_active_composition :: proc(h: ^Host) -> Active_Composition {
	if h != nil && h.text_edit.focused && dagda.is_composing(&h.text_edit.session) {
		return {active = true, field_id = h.text_edit.active_id}
	}
	return {}
}

// current_composition reports which visual field in the dispatching host window
// currently has an active IME composition. Outside dispatch, it returns an
// inactive Active_Composition{active = false, field_id = 0}. Intended for an
// app's external Edit_Handler to decide whether an incoming edit conflicts with
// live user composition.
current_composition :: proc() -> Active_Composition {
	return host_active_composition(dispatch_host)
}

text_edit_is_target :: proc(cfg: Editable_Text_Config, targets: []dagda.Object_Id, id: dagda.Object_Id) -> bool {
	if !cfg.enabled {
		return false
	}
	if len(targets) > 0 {
		for tid in targets {
			if tid == id {
				return true
			}
		}
		return false
	}
	return id == cfg.target_id
}

text_edit_is_multiline :: proc(
	cfg: Editable_Text_Config,
	targets: []dagda.Object_Id,
	multiline_targets: []dagda.Object_Id,
	id: dagda.Object_Id,
) -> bool {
	if !text_edit_is_target(cfg, targets, id) || len(multiline_targets) == 0 {
		return false
	}
	for mid in multiline_targets {
		if mid == id {
			return true
		}
	}
	return false
}

text_edit_accepts_tab :: proc(
	cfg: Editable_Text_Config,
	targets: []dagda.Object_Id,
	multiline_targets: []dagda.Object_Id,
	tab_targets: []dagda.Object_Id,
	id: dagda.Object_Id,
) -> bool {
	if !text_edit_is_multiline(cfg, targets, multiline_targets, id) || len(tab_targets) == 0 {
		return false
	}
	for tid in tab_targets {
		if tid == id {
			return true
		}
	}
	return false
}

Line_Span :: struct {
	start: int,
	end:   int,
}

text_edit_line_count :: proc(s: string) -> int {
	return strings.count(s, "\n") + 1
}

text_edit_line_index_at :: proc(s: string, offset: int) -> int {
	pos := clamp(offset, 0, len(s))
	line := 0
	for i in 0 ..< pos {
		if s[i] == '\n' {
			line += 1
		}
	}
	return line
}

text_edit_line_span :: proc(s: string, target_line: int) -> (span: Line_Span, ok: bool) {
	if target_line < 0 {
		return {}, false
	}
	line := 0
	start := 0
	for i := 0; i < len(s); i += 1 {
		if s[i] == '\n' {
			if line == target_line {
				return {start = start, end = i}, true
			}
			line += 1
			start = i + 1
		}
	}
	if line == target_line {
		return {start = start, end = len(s)}, true
	}
	return {}, false
}

text_edit_default_target :: proc(cfg: Editable_Text_Config, targets: []dagda.Object_Id = nil) -> dagda.Object_Id {
	if len(targets) > 0 {
		return targets[0]
	}
	return cfg.target_id
}

Text_Edit_Result :: struct {
	consumed:         bool,
	needs_redraw:     bool,
	needs_rebuild:    bool,
	has_pending_edit: bool,
	pending_edit:     dagda.Text_Edit,
}

TEXT_EDIT_CARET_WIDTH :: f32(1)

frame_element_zoomed :: proc(frame: dagda.Frame, id: dagda.Object_Id) -> bool {
	if !frame.has_zoom {
		return false
	}
	if el, ok := dagda.find(frame, id); ok {
		return el.zoomed
	}
	return false
}

frame_canvas_scale :: proc(frame: dagda.Frame, zoomed: bool) -> f32 {
	if !frame.has_canvas {
		return 1.0
	}
	return zoomed && frame.has_zoom ? frame.zoom_transform.scale : frame.transform.scale
}

frame_text_scale :: proc(frame: dagda.Frame, zoomed: bool) -> f32 {
	if !frame.has_canvas {
		return 1.0
	}
	if zoomed && frame.has_zoom {
		return clamp(frame.zoom_transform.scale, 0.25, 8.0)
	}
	return clamp(frame.transform.scale, 0.4, 2.0)
}

// text_edit_visible_rect intersects rect with the fitted canvas bounds (or the
// zoomed region clip when zoomed && frame.has_zoom), returning the actually
// visible window-space rect of an editable field.
text_edit_visible_rect :: proc(frame: dagda.Frame, rect: dagda.Rect, zoomed := false) -> dagda.Rect {
	if !frame.has_canvas {
		return rect
	}
	t := frame.transform
	fitted_x0 := t.offset.x
	fitted_y0 := t.offset.y
	fitted_x1 := t.offset.x + t.canvas.width * t.scale
	fitted_y1 := t.offset.y + t.canvas.height * t.scale
	if zoomed && frame.has_zoom {
		fitted_x0 = max(fitted_x0, frame.zoom_clip_window.x)
		fitted_y0 = max(fitted_y0, frame.zoom_clip_window.y)
		fitted_x1 = min(fitted_x1, frame.zoom_clip_window.x + frame.zoom_clip_window.width)
		fitted_y1 = min(fitted_y1, frame.zoom_clip_window.y + frame.zoom_clip_window.height)
	}
	x0 := max(rect.x, fitted_x0)
	y0 := max(rect.y, fitted_y0)
	x1 := min(rect.x + rect.width, fitted_x1)
	y1 := min(rect.y + rect.height, fitted_y1)
	return {
		x      = x0,
		y      = y0,
		width  = max(x1 - x0, 0),
		height = max(y1 - y0, 0),
	}
}

// text_edit_layout returns the exact rendered text origin and pixel height
// shared by painting, click/drag hit-testing, scrolling, and IME candidate
// placement. When zoomed && frame.has_zoom, layout derives origin and width
// from the transformed full element rect so panning moves glyphs with the box
// while rendering and IME candidate rects clip to the visible region.
// Horizontal padding stays fixed (does not scale with Field_Style.font_size)
// so mixed-size fields align vertically with each other and with labels.
// Vertical queries supply the font and backing scale used by the painter.
text_edit_layout :: proc(frame: dagda.Frame, rect: dagda.Rect, zoomed := false, id: Maybe(dagda.Object_Id) = nil, font: ^Font = nil, scale_y: f32 = 1) -> (text_x: f32, text_y: f32, px: f32) {
	text_scale := frame_text_scale(frame, zoomed)
	px = text_edit_px(frame, zoomed, id)
	pad_x := max(16 * text_scale, zoomed ? 4 : 10)
	box := (zoomed && frame.has_zoom) ? rect : text_edit_visible_rect(frame, rect, zoomed)
	pad := min(pad_x, max((box.width - TEXT_EDIT_CARET_WIDTH) * 0.5, 0))
	text_x = box.x + pad
	text_y = optical_text_y(font, rect, px, scale_y = scale_y)
	return
}

// text_edit_view_width returns the horizontal visible text width inside rect
// (or the transformed full element rect when zoomed && frame.has_zoom).
text_edit_view_width :: proc(frame: dagda.Frame, rect: dagda.Rect, zoomed := false) -> f32 {
	text_scale := frame_text_scale(frame, zoomed)
	pad_x := max(16 * text_scale, zoomed ? 4 : 10)
	box := (zoomed && frame.has_zoom) ? rect : text_edit_visible_rect(frame, rect, zoomed)
	pad := min(pad_x, max((box.width - TEXT_EDIT_CARET_WIDTH) * 0.5, 0))
	return max(box.width - 2 * pad, 0)
}

// text_edit_multiline_layout returns the shared top-aligned line geometry for
// multiline painting, click/drag hit-testing, vertical navigation, scrolling,
// and IME candidate placement.
text_edit_multiline_layout :: proc(frame: dagda.Frame, rect: dagda.Rect, zoomed := false, id: Maybe(dagda.Object_Id) = nil) -> (
	text_x: f32,
	first_line_y: f32,
	px: f32,
	line_h: f32,
	view_w: f32,
	view_h: f32,
) {
	text_scale := frame_text_scale(frame, zoomed)
	px = text_edit_px(frame, zoomed, id)
	line_h = math.ceil(px * 1.35)
	pad_x := max(16 * text_scale, zoomed ? 4 : 10)
	pad_y := max(12 * text_scale, zoomed ? 3 : 8)
	box := (zoomed && frame.has_zoom) ? rect : text_edit_visible_rect(frame, rect, zoomed)
	pad := min(pad_x, max((box.width - TEXT_EDIT_CARET_WIDTH) * 0.5, 0))
	pad_top := min(pad_y, max((box.height - line_h) * 0.5, 0))
	text_x = box.x + pad
	first_line_y = box.y + pad_top
	view_w = max(box.width - 2 * pad, 0)
	view_h = max(box.height - 2 * pad_top, 0)
	return
}

text_edit_scroll_x :: proc(te: ^Text_Edit_State, id: dagda.Object_Id) -> f32 {
	if te == nil {
		return 0
	}
	v := te.scroll_offsets[id]
	return v[0]
}

text_edit_scroll_y :: proc(te: ^Text_Edit_State, id: dagda.Object_Id) -> f32 {
	if te == nil {
		return 0
	}
	v := te.scroll_offsets[id]
	return v[1]
}

text_edit_content_metrics :: proc(
	te: ^Text_Edit_State,
	font: ^Font,
	frame: dagda.Frame,
	bounds: dagda.Rect,
	committed: string,
	is_active: bool,
	multiline := false,
	zoomed := false,
	masked_hidden := false,
	id: Maybe(dagda.Object_Id) = nil,
) -> (content_w: f32, caret_content_x: f32, total_lines: int, caret_line: int) {
	total_lines = 1
	caret_line = 0
	if font == nil || !font.loaded {
		return 0, 0, 1, 0
	}
	fid := id
	if fid == nil && is_active && te != nil && te.focused {
		fid = te.active_id
	}
	_, _, px := text_edit_layout(frame, bounds, zoomed, fid)
	if masked_hidden {
		m_buf: [192]u8
		m_committed, m_owned := masked_display_buf(committed, m_buf[:])
		defer if m_owned { delete(m_committed) }
		if is_active && te != nil && dagda.is_composing(&te.session) {
			sel_start, sel_end := dagda.selection_bounds(&te.session)
			sel_start = clamp(sel_start, 0, len(committed))
			sel_end = clamp(sel_end, sel_start, len(committed))
			ms := dagda.masked_byte_offset(committed, sel_start)
			me := dagda.masked_byte_offset(committed, sel_end)
			p_buf: [192]u8
			m_pre, p_owned := masked_display_buf(te.session.preedit, p_buf[:])
			defer if p_owned { delete(m_pre) }
			display, spliced := splice_preedit(m_committed, ms, me, m_pre)
			defer if spliced { delete(display) }
			m_caret := spliced ? dagda.masked_byte_offset(te.session.preedit, text_edit_preedit_caret_bytes(&te.session)) : 0
			return font_measure_width(font, display, px), text_caret_x(font, display, px, {}, ms + m_caret), 1, 0
		}
		content_w = font_measure_width(font, m_committed, px)
		if is_active && te != nil {
			caret_off := dagda.masked_byte_offset(committed, clamp(te.session.caret, 0, len(committed)))
			caret_content_x = text_caret_x(font, m_committed, px, {}, caret_off)
		}
		return content_w, caret_content_x, 1, 0
	}
	if !multiline {
		if is_active && te != nil && dagda.is_composing(&te.session) {
			sel_start, sel_end := dagda.selection_bounds(&te.session)
			sel_start = clamp(sel_start, 0, len(committed))
			sel_end = clamp(sel_end, sel_start, len(committed))
			// One shaped layout of the painted line (preedit spliced in).
			display, spliced := splice_preedit(committed, sel_start, sel_end, te.session.preedit)
			defer if spliced { delete(display) }
			caret_bytes := spliced ? text_edit_preedit_caret_bytes(&te.session) : 0
			return font_measure_width(font, display, px), text_caret_x(font, display, px, {}, sel_start + caret_bytes), 1, 0
		}
		content_w = font_measure_width(font, committed, px)
		if is_active && te != nil {
			caret_off := clamp(te.session.caret, 0, len(committed))
			caret_content_x = text_caret_x(font, committed, px, {}, caret_off, text_edit_affinity(te))
		}
		return content_w, caret_content_x, 1, 0
	}

	// Multiline metrics: measure max visual line width, total visual lines,
	// and caret (x, line) using the exact same line decomposition as drawing.
	composing := is_active && te != nil && dagda.is_composing(&te.session)
	sel_start, sel_end := 0, 0
	if composing {
		sel_start, sel_end = dagda.selection_bounds(&te.session)
		sel_start = clamp(sel_start, 0, len(committed))
		sel_end = clamp(sel_end, sel_start, len(committed))
	}
	start_line := composing ? text_edit_line_index_at(committed, sel_start) : -1
	end_line := composing ? text_edit_line_index_at(committed, sel_end) : -1

	raw_lines := text_edit_line_count(committed)
	total_lines = composing ? (raw_lines - (end_line - start_line)) : raw_lines
	if total_lines < 1 {
		total_lines = 1
	}

	line_idx := 0
	line_start := 0
	for {
		rel_nl := strings.index_byte(committed[line_start:], '\n')
		line_end := rel_nl >= 0 ? line_start + rel_nl : len(committed)

		if composing {
			if line_idx == start_line {
				end_line_end := dagda.line_end_offset(committed, sel_end)
				display, spliced := splice_preedit(committed[line_start:end_line_end], sel_start - line_start, sel_end - line_start, te.session.preedit)
				defer if spliced { delete(display) }
				content_w = max(content_w, font_measure_width(font, display, px))
				caret_bytes := spliced ? text_edit_preedit_caret_bytes(&te.session) : 0
				caret_content_x = text_caret_x(font, display, px, {}, sel_start - line_start + caret_bytes)
				caret_line = start_line
			} else if line_idx < start_line || line_idx > end_line {
				lw := font_measure_width(font, committed[line_start:line_end], px)
				content_w = max(content_w, lw)
			}
		} else {
			lw := font_measure_width(font, committed[line_start:line_end], px)
			content_w = max(content_w, lw)
		}

		if rel_nl < 0 {
			break
		}
		line_start = line_end + 1
		line_idx += 1
	}

	if is_active && te != nil && !composing {
		caret_off := clamp(te.session.caret, 0, len(committed))
		caret_line = text_edit_line_index_at(committed, caret_off)
		ls := dagda.line_start_offset(committed, caret_off)
		le := dagda.line_end_offset(committed, caret_off)
		caret_content_x = text_caret_x(font, committed[ls:le], px, {}, caret_off - ls, text_edit_affinity(te))
	}
	return content_w, caret_content_x, total_lines, caret_line
}

text_edit_clamped_scroll_2d :: proc(
	te: ^Text_Edit_State,
	font: ^Font,
	frame: dagda.Frame,
	id: dagda.Object_Id,
	bounds: dagda.Rect,
	committed: string,
	is_active: bool,
	multiline := false,
) -> (scroll_x: f32, scroll_y: f32) {
	if font == nil || !font.loaded {
		return 0, 0
	}
	masked_hidden := dagda.is_masked_hidden(frame, id)
	multiline := multiline
	if dagda.is_masked_field(frame, id) {
		multiline = false
	}
	if !masked_hidden {
		if rich, has_rich := dagda.styled_text_of(frame, id); has_rich {
			composing := is_active && te != nil && dagda.is_composing(&te.session)
			sel_s, sel_e := 0, 0
			preedit := ""
			pre_caret := 0
			if is_active && te != nil {
				sel_s, sel_e = dagda.selection_bounds(&te.session)
				if composing {
					preedit = te.session.preedit
					pre_caret = text_edit_preedit_caret_bytes(&te.session)
				}
			}
			ts := te != nil ? typing_style_of(te.typing_styles[:], id) : nil
			layout := styled_text_layout_build(font, frame, bounds, committed, rich, LABEL_TEXT_COLOR, composing, preedit, sel_s, sel_e, pre_caret, typing_style = ts)
			defer styled_text_layout_destroy(&layout)
			return styled_layout_clamped_scroll(&layout, te, id)
		}
	}
	zoomed := frame_element_zoomed(frame, id)
	content_w, _, total_lines, _ := text_edit_content_metrics(te, font, frame, bounds, committed, is_active, multiline, zoomed, masked_hidden, id)
	if !multiline {
		view_w := text_edit_view_width(frame, bounds, zoomed)
		max_scroll_x := max(content_w + TEXT_EDIT_CARET_WIDTH - view_w, 0)
		return clamp(text_edit_scroll_x(te, id), 0, max_scroll_x), 0
	}
	_, _, _, line_h, view_w, view_h := text_edit_multiline_layout(frame, bounds, zoomed, id)
	max_scroll_x := max(content_w + TEXT_EDIT_CARET_WIDTH - view_w, 0)
	max_scroll_y := max(f32(total_lines) * line_h - view_h, 0)
	return clamp(text_edit_scroll_x(te, id), 0, max_scroll_x), clamp(text_edit_scroll_y(te, id), 0, max_scroll_y)
}

text_edit_clamped_scroll :: proc(
	te: ^Text_Edit_State,
	font: ^Font,
	frame: dagda.Frame,
	id: dagda.Object_Id,
	bounds: dagda.Rect,
	committed: string,
	is_active: bool,
) -> f32 {
	sx, _ := text_edit_clamped_scroll_2d(te, font, frame, id, bounds, committed, is_active, false)
	return sx
}

text_edit_sync_scroll :: proc(
	te: ^Text_Edit_State,
	font: ^Font,
	frame: dagda.Frame,
	cfg: Editable_Text_Config,
	targets: []dagda.Object_Id = nil,
	multiline_targets: []dagda.Object_Id = nil,
) {
	if !cfg.enabled || !te.focused || font == nil || !font.loaded {
		return
	}
	el, found := dagda.find(frame, te.active_id)
	if !found {
		return
	}
	masked_hidden := dagda.is_masked_hidden(frame, te.active_id)
	if !masked_hidden {
		if rich, has_rich := dagda.styled_text_of(frame, te.active_id); has_rich {
			composing := dagda.is_composing(&te.session)
			sel_s, sel_e := dagda.selection_bounds(&te.session)
			preedit := composing ? te.session.preedit : ""
			pre_caret := composing ? text_edit_preedit_caret_bytes(&te.session) : 0
			ts := typing_style_of(te.typing_styles[:], te.active_id)
			layout := styled_text_layout_build(font, frame, el.bounds, el.text, rich, LABEL_TEXT_COLOR, composing, preedit, sel_s, sel_e, pre_caret, typing_style = ts)
			defer styled_text_layout_destroy(&layout)
			styled_layout_sync_scroll(&layout, font, te, te.active_id)
			return
		}
	}
	multiline := !dagda.is_masked_field(frame, te.active_id) && (te.session.multiline || text_edit_is_multiline(cfg, targets, multiline_targets, te.active_id))
	content_w, caret_content_x, total_lines, caret_line := text_edit_content_metrics(te, font, frame, el.bounds, el.text, true, multiline, el.zoomed, masked_hidden, te.active_id)
	if !multiline {
		view_w := text_edit_view_width(frame, el.bounds, el.zoomed)
		max_scroll := max(content_w + TEXT_EDIT_CARET_WIDTH - view_w, 0)
		scroll := clamp(text_edit_scroll_x(te, te.active_id), 0, max_scroll)
		if caret_content_x < scroll {
			scroll = caret_content_x
		} else if caret_content_x + TEXT_EDIT_CARET_WIDTH > scroll + view_w {
			scroll = caret_content_x + TEXT_EDIT_CARET_WIDTH - view_w
		}
		scroll = clamp(scroll, 0, max_scroll)
		te.scroll_offsets[te.active_id] = {scroll, 0}
		return
	}
	_, _, _, line_h, view_w, view_h := text_edit_multiline_layout(frame, el.bounds, el.zoomed, te.active_id)
	max_scroll_x := max(content_w + TEXT_EDIT_CARET_WIDTH - view_w, 0)
	sx := clamp(text_edit_scroll_x(te, te.active_id), 0, max_scroll_x)
	if caret_content_x < sx {
		sx = caret_content_x
	} else if caret_content_x + TEXT_EDIT_CARET_WIDTH > sx + view_w {
		sx = caret_content_x + TEXT_EDIT_CARET_WIDTH - view_w
	}
	sx = clamp(sx, 0, max_scroll_x)

	max_scroll_y := max(f32(total_lines) * line_h - view_h, 0)
	sy := clamp(text_edit_scroll_y(te, te.active_id), 0, max_scroll_y)
	caret_top := f32(caret_line) * line_h
	caret_bot := caret_top + line_h
	if caret_top < sy {
		sy = caret_top
	} else if caret_bot > sy + view_h {
		sy = caret_bot - view_h
	}
	sy = clamp(sy, 0, max_scroll_y)
	te.scroll_offsets[te.active_id] = {sx, sy}
}

// text_edit_preedit_caret_bytes returns the byte offset of the caret within
// session.preedit. An explicit non-negative preedit_start (including 0 with
// length 0) is honored; a negative preedit_start falls back to the end of the
// preedit string.
text_edit_preedit_caret_bytes :: proc(session: ^dagda.Text_Session) -> int {
	preedit := session.preedit
	if session.preedit_start < 0 {
		return len(preedit)
	}
	caret_runes := session.preedit_start + max(session.preedit_length, 0)
	return rune_offset_to_bytes(preedit, caret_runes)
}

// text_edit_caret_pos computes the exact window-space (x, y) and font px height
// of the caret using the same scrolled line geometry used by text_edit_draw and
// SDL_SetTextInputArea.
text_edit_caret_pos :: proc(
	te: ^Text_Edit_State,
	font: ^Font,
	frame: dagda.Frame,
	bounds: dagda.Rect,
	committed: string,
	multiline := false,
) -> (caret_x: f32, caret_y: f32, px: f32) {
	fid: Maybe(dagda.Object_Id) = nil
	if te != nil && te.focused {
		fid = te.active_id
	}
	zoomed := te != nil && te.focused && frame_element_zoomed(frame, te.active_id)
	masked_hidden := te != nil && te.focused && dagda.is_masked_hidden(frame, te.active_id)
	multiline := multiline
	if te != nil && te.focused && dagda.is_masked_field(frame, te.active_id) {
		multiline = false
	}
	if te != nil && te.focused && !masked_hidden {
		if rich, has_rich := dagda.styled_text_of(frame, te.active_id); has_rich {
			tx, first_line_y, base_px, _, _, _ := text_edit_multiline_layout(frame, bounds, zoomed, fid)
			if font == nil || !font.loaded {
				return tx, first_line_y, base_px
			}
			composing := dagda.is_composing(&te.session)
			sel_s, sel_e := dagda.selection_bounds(&te.session)
			preedit := composing ? te.session.preedit : ""
			pre_caret := composing ? text_edit_preedit_caret_bytes(&te.session) : 0
			ts := typing_style_of(te.typing_styles[:], te.active_id)
			layout := styled_text_layout_build(font, frame, bounds, committed, rich, LABEL_TEXT_COLOR, composing, preedit, sel_s, sel_e, pre_caret, typing_style = ts)
			defer styled_text_layout_destroy(&layout)
			sx, sy := styled_layout_clamped_scroll(&layout, te, te.active_id)
			cx, cy, cpx, _, _ := styled_layout_caret(&layout, font, te.session.caret)
			return layout.text_x - sx + cx, layout.first_line_y - sy + cy, cpx
		}
	}
	if !multiline {
		scale_y := te != nil && te.render_scale_y > 0 ? te.render_scale_y : 1
		tx, ty, single_px := text_edit_layout(frame, bounds, zoomed, fid, font, scale_y)
		if font == nil || !font.loaded {
			return tx, ty, single_px
		}
		sx: f32 = 0
		if te != nil && te.focused {
			sx, _ = text_edit_clamped_scroll_2d(te, font, frame, te.active_id, bounds, committed, true, false)
		}
		_, caret_content_x, _, _ := text_edit_content_metrics(te, font, frame, bounds, committed, true, false, zoomed, masked_hidden, fid)
		return tx - sx + caret_content_x, ty, single_px
	}
	tx, first_line_y, multi_px, line_h, _, _ := text_edit_multiline_layout(frame, bounds, zoomed, fid)
	if font == nil || !font.loaded {
		return tx, first_line_y, multi_px
	}
	sx, sy: f32 = 0, 0
	if te != nil && te.focused {
		sx, sy = text_edit_clamped_scroll_2d(te, font, frame, te.active_id, bounds, committed, true, true)
	}
	_, caret_content_x, _, caret_line := text_edit_content_metrics(te, font, frame, bounds, committed, true, true, zoomed, false, fid)
	return tx - sx + caret_content_x, first_line_y + f32(caret_line) * line_h - sy, multi_px
}

// text_edit_caret_x computes the exact window-space X coordinate of the caret
// using the same scrolled text origin and font metrics used by text_edit_draw
// and SDL_SetTextInputArea.
text_edit_caret_x :: proc(
	te: ^Text_Edit_State,
	font: ^Font,
	frame: dagda.Frame,
	bounds: dagda.Rect,
	committed: string,
) -> f32 {
	multiline := te != nil && te.session.multiline
	cx, _, _ := text_edit_caret_pos(te, font, frame, bounds, committed, multiline)
	return cx
}

text_edit_destroy :: proc(te: ^Text_Edit_State) {
	text_edit_snapshot_clear(te)
	dagda.text_session_destroy(&te.session)
	delete(te.scroll_offsets)
	delete(te.typing_styles)
	te.scroll_offsets = nil
	te.has_saved = false
	te.focused = false
	te.active_id = 0
	te.dragging = false
	te.drag_target_id = 0
	te.has_preferred_x = false
	te.preferred_x = 0
	te.ime_mode = .Normal
}

// text_edit_preedit_line returns the painted line holding the preedit of a
// plain (non-rich) field: the hard line around the selection with the preedit
// spliced in at byte at, and origin, the window x of the line's start, placed
// so its caret lands on caret_x (the same shaped geometry painting uses).
// The caller deletes display when owned.
@(private = "package")
text_edit_preedit_line :: proc(
	te: ^Text_Edit_State, font: ^Font, frame: dagda.Frame, bounds: dagda.Rect, text: string, caret_x: f32,
) -> (display: string, owned: bool, at: int, origin: f32, px: f32, ok: bool) {
	if !dagda.is_composing(&te.session) || len(te.session.preedit) == 0 {
		return
	}
	_, _, px = text_edit_caret_pos(te, font, frame, bounds, text, te.session.multiline)
	s := clamp(min(te.session.caret, te.session.anchor), 0, len(text))
	e := clamp(max(te.session.caret, te.session.anchor), 0, len(text))
	if dagda.is_masked_hidden(frame, te.active_id) {
		m_text, m_ok := dagda.masked_string(text)
		defer delete(m_text)
		m_pre, p_ok := dagda.masked_string(te.session.preedit)
		defer delete(m_pre)
		if !m_ok || !p_ok {
			return "", false, 0, 0, px, false
		}
		ms := dagda.masked_byte_offset(text, s)
		me := dagda.masked_byte_offset(text, e)
		display, owned = splice_preedit(m_text, ms, me, m_pre)
		if !owned {
			return "", false, 0, 0, px, false
		}
		at = ms
		m_caret := dagda.masked_byte_offset(te.session.preedit, text_edit_preedit_caret_bytes(&te.session))
		origin = caret_x - text_caret_x(font, display, px, {}, at + m_caret, .Backward)
		return display, owned, at, origin, px, true
	}
	ls := s
	for ls > 0 && text[ls - 1] != '\n' {
		ls -= 1
	}
	le := e
	for le < len(text) && text[le] != '\n' {
		le += 1
	}
	display, owned = splice_preedit(text[ls:le], s - ls, e - ls, te.session.preedit)
	if !owned {
		return "", false, 0, 0, px, false
	}
	at = s - ls
	origin = caret_x - text_caret_x(font, display, px, {}, at + text_edit_preedit_caret_bytes(&te.session), .Backward)
	return display, owned, at, origin, px, true
}

// text_edit_active_clause_x returns the window-x extent of the clause the
// input method selected inside the preedit (SDL TEXT_EDITING start/length),
// or ok = false when there is none. In a styled (rich or soft-wrapped) field
// it is the clause as painted, on the visual line that holds the preedit.
@(private = "package")
text_edit_active_clause_x :: proc(
	te: ^Text_Edit_State, font: ^Font, frame: dagda.Frame, bounds: dagda.Rect, text: string, caret_x: f32,
) -> (x0, x1: f32, ok: bool) {
	ss, sl := te.session.preedit_start, te.session.preedit_length
	if ss < 0 || sl <= 0 {
		return
	}
	masked_hidden := dagda.is_masked_hidden(frame, te.active_id)
	if !masked_hidden {
		if rich, has_rich := dagda.styled_text_of(frame, te.active_id); has_rich {
			// Styled (rich or soft-wrapped) fields: the clause as painted, on the
			// visual line that holds the preedit.
			if font == nil || !font.loaded || !dagda.is_composing(&te.session) {
				return
			}
			sel_s, sel_e := dagda.selection_bounds(&te.session)
			ts := typing_style_of(te.typing_styles[:], te.active_id)
			layout := styled_text_layout_build(font, frame, bounds, text, rich, LABEL_TEXT_COLOR, true, te.session.preedit, sel_s, sel_e, text_edit_preedit_caret_bytes(&te.session), typing_style = ts)
			defer styled_text_layout_destroy(&layout)
			sx, _ := styled_layout_clamped_scroll(&layout, te, te.active_id)
			preedit := te.session.preedit
			return styled_layout_preedit_extent(&layout, font, sx, rune_offset_to_bytes(preedit, ss), rune_offset_to_bytes(preedit, ss + sl))
		}
	}
	display, owned, at, origin, px, line_ok := text_edit_preedit_line(te, font, frame, bounds, text, caret_x)
	defer if owned { delete(display) }
	if !line_ok {
		return
	}
	preedit := te.session.preedit
	a_rel := rune_offset_to_bytes(preedit, ss)
	z_rel := rune_offset_to_bytes(preedit, ss + sl)
	if masked_hidden {
		a_rel = dagda.masked_byte_offset(preedit, a_rel)
		z_rel = dagda.masked_byte_offset(preedit, z_rel)
	}
	a := at + a_rel
	z := at + z_rel
	spans := make([dynamic]Shaped_Span, 0, 4)
	defer delete(spans)
	text_spans(font, display, px, {}, a, z, &spans)
	if len(spans) == 0 {
		return
	}
	x0, x1 = max(f32), min(f32)
	for sp in spans {
		x0, x1 = min(x0, sp.x0), max(x1, sp.x1)
	}
	return origin + x0, origin + x1, true
}

// IME area shape. SDL's Cocoa backend answers firstRectForCharacterRange with
// the text-input rect itself and ignores the cursor offset, so macOS input
// methods (Kotoeri) place their candidate panel at the rect's left edge: a
// field-wide rect puts it at the field's left. Under Cocoa the host gives a
// narrow rect starting at the selected clause (or the caret). Other backends
// keep the field-wide rect plus cursor offset, which they honor.
@(private = "package", thread_local)
ime_area_narrow_override: Maybe(bool) // tests

@(private = "package")
ime_area_narrow :: proc() -> bool {
	if v, ok := ime_area_narrow_override.?; ok {
		return v
	}
	drv := sdl.GetCurrentVideoDriver()
	return drv != nil && string(drv) == "cocoa"
}

// ime_area_rect computes the SDL text-input rect and cursor offset. vis is
// the field's visible rect, (caret_x, band_y, band_h) the caret's line band,
// clause_x0/x1 the active clause (equal to caret_x when there is none).
@(private = "package")
ime_area_rect :: proc(vis: dagda.Rect, caret_x, band_y, band_h: f32, multiline, narrow: bool, clause_x0, clause_x1: f32) -> (area: sdl.Rect, cursor: c.int) {
	switch {
	case narrow:
		x0 := clamp(min(clause_x0, caret_x), vis.x, vis.x + vis.width)
		x1 := clamp(max(clause_x1, caret_x), x0, vis.x + vis.width)
		area = sdl.Rect{
			x = c.int(math.floor(x0)),
			y = c.int(math.floor(band_y)),
			w = max(c.int(math.ceil(x1 - math.floor(x0))), 1),
			h = max(c.int(math.ceil(band_h)), 1),
		}
	case !multiline:
		area = sdl.Rect{
			x = c.int(math.floor(vis.x)),
			y = c.int(math.floor(vis.y)),
			w = max(c.int(math.ceil(vis.width)), 1),
			h = max(c.int(math.ceil(vis.height)), 1),
		}
	case:
		area = sdl.Rect{
			x = c.int(math.floor(vis.x)),
			y = c.int(math.floor(band_y)),
			w = max(c.int(math.ceil(vis.width)), 1),
			h = max(c.int(math.ceil(band_h)), 1),
		}
	}
	cursor = c.int(math.round(caret_x)) - area.x
	return
}

// text_edit_caret_band is the focused field el's caret as the IME sees it:
// the field's visible rect, the caret's x and its line band (caret_y - 3,
// px + 6 tall, clipped to vis). Popovers anchored to the caret (#346) use the
// same band.
@(private = "package")
text_edit_caret_band :: proc(
	te: ^Text_Edit_State, font: ^Font, frame: dagda.Frame, cfg: Editable_Text_Config, el: dagda.Resolved_Element,
	targets: []dagda.Object_Id = nil, multiline_targets: []dagda.Object_Id = nil,
) -> (vis: dagda.Rect, caret_x: f32, band_y: f32, band_h: f32, multiline: bool) {
	vis = text_edit_visible_rect(frame, el.bounds, el.zoomed)
	_, has_rich := dagda.styled_text_of(frame, el.info.id)
	multiline = has_rich || te.session.multiline || text_edit_is_multiline(cfg, targets, multiline_targets, el.info.id)
	caret_y, px: f32
	caret_x, caret_y, px = text_edit_caret_pos(te, font, frame, el.bounds, el.text, multiline)
	band_y = clamp(caret_y - 3, vis.y, vis.y + vis.height)
	band_h = max(min(px + 6, vis.y + vis.height - band_y), 1)
	return
}

text_edit_update_ime_area :: proc(
	te: ^Text_Edit_State,
	window: ^sdl.Window,
	font: ^Font,
	frame: dagda.Frame,
	cfg: Editable_Text_Config,
	targets: []dagda.Object_Id = nil,
	multiline_targets: []dagda.Object_Id = nil,
) {
	if !cfg.enabled || !te.focused {
		return
	}
	text_edit_sync_scroll(te, font, frame, cfg, targets, multiline_targets)
	if window == nil {
		return
	}
	el, found := dagda.find(frame, te.active_id)
	if !found {
		return
	}
	vis, caret_x, band_y, band_h, multiline := text_edit_caret_band(te, font, frame, cfg, el, targets, multiline_targets)
	narrow := ime_area_narrow()
	cx0, cx1 := caret_x, caret_x
	if narrow {
		if a, z, ok := text_edit_active_clause_x(te, font, frame, el.bounds, el.text, caret_x); ok {
			cx0, cx1 = a, z
		}
	}
	area, cursor := ime_area_rect(vis, caret_x, band_y, band_h, multiline, narrow, cx0, cx1)
	_ = set_text_input_area_logical(window, area, cursor)
}

text_edit_focus_id :: proc(
	te: ^Text_Edit_State,
	window: ^sdl.Window,
	font: ^Font,
	frame: dagda.Frame,
	cfg: Editable_Text_Config,
	target_id: dagda.Object_Id,
	targets: []dagda.Object_Id = nil,
	multiline_targets: []dagda.Object_Id = nil,
) -> bool {
	if !text_edit_is_target(cfg, targets, target_id) {
		return false
	}
	// Keep focus, caret, selection, and preedit in the originating field
	// until composition commits or is cancelled.
	if te.focused && te.active_id != target_id && dagda.is_composing(&te.session) {
		return false
	}
	el, found := dagda.find(frame, target_id)
	if !found {
		return false
	}
	multiline := !dagda.is_masked_field(frame, target_id) && text_edit_is_multiline(cfg, targets, multiline_targets, target_id)
	was_focused := te.focused
	switched := !te.focused || te.active_id != target_id
	if switched {
		te.has_saved = false
		dagda.text_session_destroy(&te.session)
		dagda.text_session_init(&te.session, el.text, context.allocator, multiline)
		te.focused = true
		te.active_id = target_id
		te.dragging = false
		te.drag_target_id = 0
		te.has_preferred_x = false
		te.preferred_x = 0
		// Native input may already be on (App.on_unfocused_text, #305):
		// restarting it could end the composition this field takes over.
		if window != nil && !was_focused && !sdl.TextInputActive(window) {
			_ = sdl.StartTextInput(window)
		}
		text_edit_update_ime_area(te, window, font, frame, cfg, targets, multiline_targets)
	} else {
		te.session.multiline = multiline
		if !dagda.is_composing(&te.session) {
			dagda.text_session_sync(&te.session, el.text)
			text_edit_update_ime_area(te, window, font, frame, cfg, targets, multiline_targets)
		}
	}
	return switched
}

text_edit_focus :: proc(
	te: ^Text_Edit_State,
	window: ^sdl.Window,
	font: ^Font,
	frame: dagda.Frame,
	cfg: Editable_Text_Config,
	targets: []dagda.Object_Id = nil,
	multiline_targets: []dagda.Object_Id = nil,
) -> bool {
	return text_edit_focus_id(te, window, font, frame, cfg, text_edit_default_target(cfg, targets), targets, multiline_targets)
}

@(private = "package")
Text_Edit_Hit :: struct {
	offset:      int,
	char_offset: int,
	inside_run:  bool,
	affinity:    Caret_Affinity,
}

text_edit_hit_test_detail :: proc(
	font: ^Font,
	frame: dagda.Frame,
	bounds: dagda.Rect,
	text: string,
	scroll_x, scroll_y: f32,
	point_x, point_y: f32,
	multiline: bool,
	styled: dagda.Styled_Text_Entry = {},
	has_styled := false,
	zoomed := false,
	masked_hidden := false,
	id: Maybe(dagda.Object_Id) = nil,
) -> Text_Edit_Hit {
	if font == nil || !font.loaded {
		return {}
	}
	if masked_hidden {
		text_x, _, px := text_edit_layout(frame, bounds, zoomed, id)
		m_buf: [192]u8
		m_text, m_owned := masked_display_buf(text, m_buf[:])
		defer if m_owned { delete(m_text) }
		m_off, aff := text_hit_test(font, m_text, px, {}, point_x - (text_x - scroll_x))
		off := dagda.committed_byte_from_masked(text, m_off)
		return {offset = off, char_offset = off, inside_run = false, affinity = aff}
	}
	if has_styled {
		layout := styled_text_layout_build(font, frame, bounds, text, styled, LABEL_TEXT_COLOR)
		defer styled_text_layout_destroy(&layout)
		th := styled_layout_hit_test_detail(&layout, font, scroll_x, scroll_y, point_x, point_y)
		return {
			offset      = th.offset,
			char_offset = th.char_offset,
			inside_run  = th.inside_run,
			affinity    = th.affinity,
		}
	}
	if !multiline {
		text_x, _, px := text_edit_layout(frame, bounds, zoomed, id)
		off, aff, char_off, inside := text_hit_test_detail(font, text, px, {}, point_x - (text_x - scroll_x))
		return {offset = off, char_offset = char_off, inside_run = inside, affinity = aff}
	}
	text_x, first_line_y, px, line_h, _, _ := text_edit_multiline_layout(frame, bounds, zoomed, id)
	num_lines := text_edit_line_count(text)
	raw_line := line_h > 0 ? int(math.floor((point_y - (first_line_y - scroll_y)) / line_h)) : 0
	line_idx := clamp(raw_line, 0, num_lines - 1)
	span, ok := text_edit_line_span(text, line_idx)
	if !ok {
		return {offset = len(text), char_offset = len(text)}
	}
	rel, aff, rel_char, inside := text_hit_test_detail(font, text[span.start:span.end], px, {}, point_x - (text_x - scroll_x))
	return {
		offset      = span.start + rel,
		char_offset = span.start + rel_char,
		inside_run  = inside,
		affinity    = aff,
	}
}

text_edit_hit_test_offset :: proc(
	font: ^Font,
	frame: dagda.Frame,
	bounds: dagda.Rect,
	text: string,
	scroll_x, scroll_y: f32,
	point_x, point_y: f32,
	multiline: bool,
	styled: dagda.Styled_Text_Entry = {},
	has_styled := false,
	zoomed := false,
	affinity_out: ^Caret_Affinity = nil,
	masked_hidden := false,
	id: Maybe(dagda.Object_Id) = nil,
) -> int {
	h := text_edit_hit_test_detail(font, frame, bounds, text, scroll_x, scroll_y, point_x, point_y, multiline, styled, has_styled, zoomed, masked_hidden, id)
	if affinity_out != nil {
		affinity_out^ = h.affinity
	}
	return h.offset
}

// text_edit_unit_range resolves the [lo, hi) byte range for a word or
// hard-break paragraph click/drag in an editable field (#458):
//   - Hidden masked fields select the entire value to avoid revealing word
//     boundaries.
//   - Atomic ranges (mentions, inline images) are selected whole on word
//     selection, and neither selection edge ever lands inside an atomic range.
@(private = "package")
text_edit_unit_range :: proc(
	frame: dagda.Frame,
	target_id: dagda.Object_Id,
	text: string,
	hit: Text_Edit_Hit,
	granularity: Label_Sel_Granularity,
	masked_hidden: bool,
) -> (lo, hi: int) {
	if len(text) == 0 {
		return 0, 0
	}
	if masked_hidden {
		return 0, len(text)
	}
	pos := hit.inside_run ? hit.char_offset : hit.offset
	pos = clamp(pos, 0, len(text))
	if granularity == .Paragraph {
		lo, hi = label_paragraph_range(text, pos)
		if dagda.text_has_atomic_ranges(frame, target_id) {
			lo, hi = dagda.text_expand_range_atomic(frame, target_id, lo, hi)
		}
		return lo, hi
	}
	// .Word granularity.
	ls := dagda.line_start_offset(text, pos)
	le := dagda.line_end_offset(text, pos)
	if ls >= le {
		return ls, le
	}
	probe := clamp(pos, ls, le)
	if probe >= le {
		probe = dagda.prev_grapheme_boundary(text, le)
	}
	has_atomic := dagda.text_has_atomic_ranges(frame, target_id)
	if has_atomic {
		if s, e, inside := dagda.text_atomic_range_containing(frame, target_id, probe); inside {
			return s, e
		}
		if s, e, ok := dagda.text_atomic_range_starting_at(frame, target_id, probe); ok {
			return s, e
		}
	}
	lo, hi = label_word_range(text, probe)
	if has_atomic {
		lo, hi = dagda.text_expand_range_atomic(frame, target_id, lo, hi)
	}
	return lo, hi
}

// text_edit_affinity is the caret's affinity if it was set for the current
// caret offset, else .Auto.
text_edit_affinity :: proc(te: ^Text_Edit_State) -> Caret_Affinity {
	if te == nil || te.session.caret != te.affinity_at {
		return .Auto
	}
	return te.affinity
}

// text_edit_click_id focuses target_id and places the caret at the clicked
// grapheme boundary using font_hit_test_caret with the exact painted text
// origin and font height. While another editable field has an active preedit,
// clicking target_id leaves focus, caret, selection, and preedit untouched.
text_edit_click_id :: proc(
	te: ^Text_Edit_State,
	window: ^sdl.Window,
	font: ^Font,
	frame: dagda.Frame,
	cfg: Editable_Text_Config,
	target_id: dagda.Object_Id,
	click_x: f32,
	targets: []dagda.Object_Id = nil,
	extend_selection := false,
	click_y: f32 = 0,
	multiline_targets: []dagda.Object_Id = nil,
	clicks: u8 = 1,
) -> bool {
	if !text_edit_is_target(cfg, targets, target_id) {
		return false
	}
	if te.focused && te.active_id != target_id && dagda.is_composing(&te.session) {
		return false
	}
	el, found := dagda.find(frame, target_id)
	if !found {
		return false
	}
	multiline := !dagda.is_masked_field(frame, target_id) && text_edit_is_multiline(cfg, targets, multiline_targets, target_id)
	masked_hidden := dagda.is_masked_hidden(frame, target_id)
	was_same_field := te.focused && te.active_id == target_id
	// Hit-test against the exact scroll offset currently painted for target_id
	// before focus switching can scroll to the default end caret.
	click_sx, click_sy := text_edit_clamped_scroll_2d(te, font, frame, target_id, el.bounds, el.text, was_same_field, multiline)
	changed := text_edit_focus_id(te, window, font, frame, cfg, target_id, targets, multiline_targets)
	if dagda.cancel_composition(&te.session) {
		changed = true
	}
	te.has_preferred_x = false
	te.drag_granularity = .Char
	te.drag_anchor_lo = 0
	te.drag_anchor_hi = 0
	if font != nil && font.loaded {
		rich, has_rich := dagda.styled_text_of(frame, target_id)
		hit := text_edit_hit_test_detail(font, frame, el.bounds, el.text, click_sx, click_sy, click_x, click_y, multiline, rich, has_rich && !masked_hidden, el.zoomed, masked_hidden, target_id)
		prev_caret := te.session.caret
		prev_anchor := te.session.anchor
		eff_clicks := clicks > 0 ? clicks : 1
		// Shift+click on the same field always extends from the existing anchor;
		// otherwise 1 -> char, 2 -> word, 3 -> paragraph, cycling on 4, 5, 6 (#458).
		gran := Label_Sel_Granularity.Char
		if !(extend_selection && was_same_field) {
			switch (eff_clicks - 1) % 3 {
			case 1: gran = .Word
			case 2: gran = .Paragraph
			}
		}
		if gran == .Char {
			offset := hit.offset
			// A hidden masked field hit-tests bullets, so atomic ranges (which
			// address the plain text) never apply to it.
			if !masked_hidden && dagda.text_has_atomic_ranges(frame, target_id) {
				offset = dagda.text_snap_outside_atomic(frame, target_id, offset, 0)
			}
			dagda.set_caret(&te.session, el.text, offset, extend_selection && was_same_field)
			te.affinity, te.affinity_at = hit.affinity, te.session.caret
			te.drag_granularity = .Char
			te.drag_anchor_lo = te.session.anchor
			te.drag_anchor_hi = te.session.anchor
		} else {
			lo, hi := text_edit_unit_range(frame, target_id, el.text, hit, gran, masked_hidden)
			dagda.set_caret(&te.session, el.text, lo, false)
			dagda.set_caret(&te.session, el.text, hi, true)
			te.affinity, te.affinity_at = .Auto, te.session.caret
			te.drag_granularity = gran
			te.drag_anchor_lo = lo
			te.drag_anchor_hi = hi
		}
		if te.session.caret != prev_caret || te.session.anchor != prev_anchor {
			changed = true
		}
		te.scroll_offsets[target_id] = {click_sx, click_sy}
	}
	text_edit_update_ime_area(te, window, font, frame, cfg, targets, multiline_targets)
	return changed
}

text_edit_click :: proc(
	te: ^Text_Edit_State,
	window: ^sdl.Window,
	font: ^Font,
	frame: dagda.Frame,
	cfg: Editable_Text_Config,
	click_x: f32,
	targets: []dagda.Object_Id = nil,
	click_y: f32 = 0,
	multiline_targets: []dagda.Object_Id = nil,
) -> bool {
	return text_edit_click_id(te, window, font, frame, cfg, text_edit_default_target(cfg, targets), click_x, targets, false, click_y, multiline_targets)
}

// text_edit_press_id focuses target_id, places the caret at press_x using the
// existing click-to-caret metrics, and begins mouse drag selection along
// target_id. When extend_selection is true on an already-focused field, the
// existing selection anchor is kept and only the caret moves; entering a
// different field always starts a fresh selection. While another editable
// field has an active preedit, pressing target_id leaves focus, caret,
// selection, and preedit untouched.
text_edit_press_id :: proc(
	te: ^Text_Edit_State,
	window: ^sdl.Window,
	font: ^Font,
	frame: dagda.Frame,
	cfg: Editable_Text_Config,
	target_id: dagda.Object_Id,
	press_x: f32,
	targets: []dagda.Object_Id = nil,
	extend_selection := false,
	press_y: f32 = 0,
	multiline_targets: []dagda.Object_Id = nil,
	clicks: u8 = 1,
) -> (started: bool, changed: bool) {
	if !text_edit_is_target(cfg, targets, target_id) {
		return false, false
	}
	if te.focused && te.active_id != target_id && dagda.is_composing(&te.session) {
		return false, false
	}
	if _, found := dagda.find(frame, target_id); !found {
		return false, false
	}
	changed = text_edit_click_id(te, window, font, frame, cfg, target_id, press_x, targets, extend_selection, press_y, multiline_targets, clicks)
	if te.focused && te.active_id == target_id && !dagda.is_composing(&te.session) {
		te.dragging = true
		te.drag_target_id = target_id
		te.drag_start_x = press_x
		te.drag_start_y = press_y
		te.drag_moved = false
		started = true
	}
	return started, changed
}

// How far the pointer must move, on either axis, before a press becomes a
// drag. A multi-click press can scroll the field to show the end of its word or
// paragraph, which leaves the pointer over other text, so a word or paragraph
// drag needs a deliberate movement: a hand tremor must not add the next word.
@(private = "file")
TEXT_EDIT_DRAG_THRESHOLD :: f32(0.5)
@(private = "file")
TEXT_EDIT_UNIT_DRAG_THRESHOLD :: f32(4)

// text_edit_drag_move extends the selection in either direction along the
// originating field, clamping past either end and landing on grapheme
// boundaries through Text_Session (or word/paragraph units when started from
// a double- or triple-click, #458).
text_edit_drag_move :: proc(
	te: ^Text_Edit_State,
	window: ^sdl.Window,
	font: ^Font,
	frame: dagda.Frame,
	cfg: Editable_Text_Config,
	move_x: f32,
	targets: []dagda.Object_Id = nil,
	move_y: f32 = 0,
	multiline_targets: []dagda.Object_Id = nil,
) -> bool {
	if !te.dragging || !te.focused || te.active_id != te.drag_target_id || dagda.is_composing(&te.session) {
		return false
	}
	if !te.drag_moved {
		threshold := te.drag_granularity == .Char ? TEXT_EDIT_DRAG_THRESHOLD : TEXT_EDIT_UNIT_DRAG_THRESHOLD
		if abs(move_x - te.drag_start_x) < threshold && abs(move_y - te.drag_start_y) < threshold {
			return false
		}
		te.drag_moved = true
	}
	if !text_edit_is_target(cfg, targets, te.drag_target_id) {
		text_edit_drag_end(te)
		return false
	}
	el, found := dagda.find(frame, te.drag_target_id)
	if !found {
		text_edit_drag_end(te)
		return false
	}
	if font == nil || !font.loaded {
		return false
	}
	multiline := !dagda.is_masked_field(frame, te.drag_target_id) && (te.session.multiline || text_edit_is_multiline(cfg, targets, multiline_targets, te.drag_target_id))
	masked_hidden := dagda.is_masked_hidden(frame, te.drag_target_id)
	vis := text_edit_visible_rect(frame, el.bounds, el.zoomed)
	sx, sy := text_edit_clamped_scroll_2d(te, font, frame, te.drag_target_id, el.bounds, el.text, true, multiline)
	rich, has_rich := dagda.styled_text_of(frame, te.drag_target_id)
	if masked_hidden {
		has_rich = false
	}
	hit: Text_Edit_Hit
	if !multiline && !has_rich {
		text_x, _, px := text_edit_layout(frame, el.bounds, el.zoomed, te.drag_target_id)
		// Past the field's visual edges, the caret goes to the text's visual
		// edge (the logical end on the left of a right-to-left line).
		rel_x := move_x - (text_x - sx)
		if move_x <= vis.x {
			rel_x = -1e9
		} else if move_x >= vis.x + vis.width {
			rel_x = 1e9
		}
		if masked_hidden {
			m_buf: [192]u8
			m_text, m_owned := masked_display_buf(el.text, m_buf[:])
			defer if m_owned { delete(m_text) }
			m_off, aff := text_hit_test(font, m_text, px, {}, rel_x)
			off := dagda.committed_byte_from_masked(el.text, m_off)
			hit = {offset = off, char_offset = off, inside_run = false, affinity = aff}
		} else {
			off, aff, char_off, inside := text_hit_test_detail(font, el.text, px, {}, rel_x)
			hit = {offset = off, char_offset = char_off, inside_run = inside, affinity = aff}
		}
	} else {
		if move_y <= vis.y && move_x <= vis.x {
			hit = {offset = 0, char_offset = 0}
		} else if move_y >= vis.y + vis.height && move_x >= vis.x + vis.width {
			hit = {offset = len(el.text), char_offset = len(el.text)}
		} else {
			hit = text_edit_hit_test_detail(font, frame, el.bounds, el.text, sx, sy, move_x, move_y, true, rich, has_rich, el.zoomed, false, te.drag_target_id)
		}
	}
	te.has_preferred_x = false
	prev_anchor := te.session.anchor
	prev_caret := te.session.caret
	prev_sx, prev_sy := sx, sy
	if te.drag_granularity == .Char {
		offset := hit.offset
		if dagda.text_has_atomic_ranges(frame, te.drag_target_id) {
			dir := offset >= te.session.anchor ? 1 : -1
			offset = dagda.text_snap_outside_atomic(frame, te.drag_target_id, offset, dir)
		}
		dagda.set_caret(&te.session, el.text, offset, true)
		te.affinity, te.affinity_at = hit.affinity, te.session.caret
	} else {
		r_lo, r_hi := text_edit_unit_range(frame, te.drag_target_id, el.text, hit, te.drag_granularity, masked_hidden)
		new_anchor, new_caret: int
		if r_lo < te.drag_anchor_lo {
			new_anchor = te.drag_anchor_hi
			new_caret = r_lo
		} else {
			new_anchor = te.drag_anchor_lo
			new_caret = r_hi
		}
		dagda.set_caret(&te.session, el.text, new_anchor, false)
		dagda.set_caret(&te.session, el.text, new_caret, true)
		te.affinity, te.affinity_at = .Auto, te.session.caret
	}
	text_edit_update_ime_area(te, window, font, frame, cfg, targets, multiline_targets)
	if te.session.caret != prev_caret || te.session.anchor != prev_anchor || text_edit_scroll_x(te, te.drag_target_id) != prev_sx || text_edit_scroll_y(te, te.drag_target_id) != prev_sy {
		return true
	}
	return false
}

text_edit_drag_end :: proc(te: ^Text_Edit_State) {
	te.dragging = false
	te.drag_target_id = 0
	te.drag_moved = false
	te.drag_granularity = .Char
	te.drag_anchor_lo = 0
	te.drag_anchor_hi = 0
}

text_edit_blur :: proc(te: ^Text_Edit_State, window: ^sdl.Window) -> bool {
	if !te.focused {
		return false
	}
	_ = dagda.cancel_composition(&te.session)
	text_edit_snapshot_clear(te)
	te.saved = {id = te.active_id, anchor = te.session.anchor, caret = te.session.caret}
	te.has_saved = true
	te.focused = false
	te.active_id = 0
	te.dragging = false
	te.drag_target_id = 0
	te.drag_moved = false
	te.drag_granularity = .Char
	te.drag_anchor_lo = 0
	te.drag_anchor_hi = 0
	te.has_preferred_x = false
	te.preferred_x = 0
	te.ime_mode = .Normal
	if window != nil {
		_ = sdl.StopTextInput(window)
	}
	return true
}

text_edit_prune_scroll_offsets :: proc(
	te: ^Text_Edit_State,
	frame: dagda.Frame,
	cfg: Editable_Text_Config,
	targets: []dagda.Object_Id = nil,
) {
	if len(te.scroll_offsets) == 0 {
		return
	}
	if !cfg.enabled {
		clear(&te.scroll_offsets)
		return
	}
	stale: [dynamic]dagda.Object_Id
	defer delete(stale)
	for id in te.scroll_offsets {
		if !text_edit_is_target(cfg, targets, id) {
			append(&stale, id)
			continue
		}
		if _, found := dagda.find(frame, id); !found {
			append(&stale, id)
		}
	}
	for id in stale {
		delete_key(&te.scroll_offsets, id)
	}
}

text_edit_reconcile :: proc(
	te: ^Text_Edit_State,
	window: ^sdl.Window,
	font: ^Font,
	frame: dagda.Frame,
	cfg: Editable_Text_Config,
	targets: []dagda.Object_Id = nil,
	multiline_targets: []dagda.Object_Id = nil,
) {
	text_edit_prune_scroll_offsets(te, frame, cfg, targets)
	if !te.focused {
		return
	}
	if !text_edit_is_target(cfg, targets, te.active_id) {
		_ = text_edit_blur(te, window)
		return
	}
	el, found := dagda.find(frame, te.active_id)
	if !found {
		_ = text_edit_blur(te, window)
		return
	}
	te.session.multiline = !dagda.is_masked_field(frame, te.active_id) && text_edit_is_multiline(cfg, targets, multiline_targets, te.active_id)
	if !dagda.is_composing(&te.session) {
		dagda.text_session_sync(&te.session, el.text)
		if dagda.text_has_atomic_ranges(frame, te.active_id) {
			te.session.caret = dagda.text_snap_outside_atomic(frame, te.active_id, te.session.caret, 0)
			te.session.anchor = dagda.text_snap_outside_atomic(frame, te.active_id, te.session.anchor, 0)
		}
	}
	text_edit_update_ime_area(te, window, font, frame, cfg, targets, multiline_targets)
}

text_edit_apply_committed :: proc(
	te: ^Text_Edit_State,
	window: ^sdl.Window,
	font: ^Font,
	frame: dagda.Frame,
	cfg: Editable_Text_Config,
	edit: ^dagda.Text_Edit,
	targets: []dagda.Object_Id = nil,
	multiline_targets: []dagda.Object_Id = nil,
) {
	if el, found := dagda.find(frame, te.active_id); found {
		dagda.apply_edit(&te.session, edit^, el.text)
		te.has_preferred_x = false
		text_edit_update_ime_area(te, window, font, frame, cfg, targets, multiline_targets)
	}
	dagda.edit_destroy(&te.session, edit)
}

rune_offset_to_bytes :: proc(s: string, rune_count: int) -> int {
	if rune_count <= 0 {
		return 0
	}
	seen := 0
	for _, byte_idx in s {
		if seen == rune_count {
			return byte_idx
		}
		seen += 1
	}
	return len(s)
}

@(private="package")
Clipboard_Get_Proc :: #type proc(ctx: rawptr, allocator := context.allocator) -> (text: string, ok: bool)

@(private="package")
Clipboard_Set_Proc :: #type proc(ctx: rawptr, text: string) -> bool

@(private="package")
Clipboard :: struct {
	ctx:      rawptr,
	get:      Clipboard_Get_Proc,
	set:      Clipboard_Set_Proc,
	has_data: Clipboard_Has_Data_Proc,
	get_data: Clipboard_Get_Data_Proc,
	set_data: Clipboard_Set_Data_Proc,
}

@(private="package")
Memory_Clipboard :: struct {
	text:      string,
	mime_type: string,
	data:      []u8,
	allocator: mem.Allocator,
}

@(private="package")
memory_clipboard_set :: proc(ctx: rawptr, text: string) -> bool {
	mc := (^Memory_Clipboard)(ctx)
	if mc == nil {
		return false
	}
	alloc := mc.allocator.procedure != nil ? mc.allocator : context.allocator
	cloned, err := strings.clone(text, alloc)
	if err != nil {
		return false
	}
	delete(mc.text, alloc)
	memory_clipboard_clear_data(mc)
	mc.text = cloned
	mc.allocator = alloc
	return true
}

@(private="package")
memory_clipboard_get :: proc(ctx: rawptr, allocator := context.allocator) -> (string, bool) {
	mc := (^Memory_Clipboard)(ctx)
	if mc == nil || len(mc.text) == 0 {
		return "", false
	}
	cloned, err := strings.clone(mc.text, allocator)
	if err != nil {
		return "", false
	}
	return cloned, true
}

@(private="package")
memory_clipboard_destroy :: proc(mc: ^Memory_Clipboard) {
	if mc == nil {
		return
	}
	alloc := mc.allocator.procedure != nil ? mc.allocator : context.allocator
	delete(mc.text, alloc)
	memory_clipboard_clear_data(mc)
	mc^ = {}
}

@(private="package")
memory_clipboard_interface :: proc(mc: ^Memory_Clipboard) -> Clipboard {
	return {
		ctx      = mc,
		get      = memory_clipboard_get,
		set      = memory_clipboard_set,
		has_data = memory_clipboard_has_data,
		get_data = memory_clipboard_get_data,
		set_data = memory_clipboard_set_data,
	}
}

@(private="package")
clipboard_set :: proc(cb: Clipboard, text: string) -> bool {
	// C-string clipboard APIs (SDL_SetClipboardText) cannot represent embedded NUL
	// bytes without silent truncation; decline before writing to either backend.
	if strings.index_byte(text, 0) >= 0 {
		return false
	}
	if cb.set != nil {
		return cb.set(cb.ctx, text)
	}
	cstr, err := strings.clone_to_cstring(text)
	if err != nil {
		return false
	}
	defer delete(cstr)
	return sdl.SetClipboardText(cstr)
}

@(private="package")
clipboard_get :: proc(cb: Clipboard, allocator := context.allocator) -> (string, bool) {
	if cb.get != nil {
		return cb.get(cb.ctx, allocator)
	}
	if !sdl.HasClipboardText() {
		return "", false
	}
	raw := sdl.GetClipboardText()
	if raw == nil {
		return "", false
	}
	defer sdl.free(raw)
	s := string(cstring(raw))
	if len(s) == 0 {
		return "", false
	}
	cloned, err := strings.clone(s, allocator)
	if err != nil {
		return "", false
	}
	return cloned, true
}

text_edit_move_vertical :: proc(
	te: ^Text_Edit_State,
	font: ^Font,
	frame: dagda.Frame,
	bounds: dagda.Rect,
	text: string,
	delta_line: int,
	extend_selection: bool,
) -> bool {
	if font == nil || !font.loaded {
		return false
	}
	if rich, has_rich := dagda.styled_text_of(frame, te.active_id); has_rich {
		layout := styled_text_layout_build(font, frame, bounds, text, rich, LABEL_TEXT_COLOR)
		defer styled_text_layout_destroy(&layout)
		base_off := clamp(te.session.caret, 0, len(text))
		if !extend_selection && dagda.has_selection(&te.session) {
			sel_s, sel_e := dagda.selection_bounds(&te.session)
			base_off = delta_line < 0 ? sel_s : sel_e
			te.has_preferred_x = false
		}
		cx, _, _, _, cur_line := styled_layout_caret(&layout, font, base_off)
		if !te.has_preferred_x {
			te.preferred_x = cx
			te.has_preferred_x = true
		}
		target_line := cur_line + delta_line
		if target_line < 0 || target_line >= len(layout.lines) {
			if !extend_selection && dagda.has_selection(&te.session) {
				dagda.set_caret(&te.session, text, base_off, false)
				return true
			}
			return false
		}
		target_off := styled_layout_hit_test_line_x(&layout, font, target_line, te.preferred_x)
		dagda.set_caret(&te.session, text, target_off, extend_selection)
		return true
	}
	_, _, px, _, _, _ := text_edit_multiline_layout(frame, bounds, frame_element_zoomed(frame, te.active_id), te.active_id)
	base_off := clamp(te.session.caret, 0, len(text))
	if !extend_selection && dagda.has_selection(&te.session) {
		sel_s, sel_e := dagda.selection_bounds(&te.session)
		base_off = delta_line < 0 ? sel_s : sel_e
		te.has_preferred_x = false
	}
	cur_line := text_edit_line_index_at(text, base_off)
	if !te.has_preferred_x {
		cur_start := dagda.line_start_offset(text, base_off)
		cur_end := dagda.line_end_offset(text, base_off)
		te.preferred_x = text_caret_x(font, text[cur_start:cur_end], px, {}, base_off - cur_start)
		te.has_preferred_x = true
	}
	num_lines := text_edit_line_count(text)
	target_line := cur_line + delta_line
	if target_line < 0 || target_line >= num_lines {
		if !extend_selection && dagda.has_selection(&te.session) {
			dagda.set_caret(&te.session, text, base_off, false)
			return true
		}
		return false
	}
	span, ok := text_edit_line_span(text, target_line)
	if !ok {
		return false
	}
	rel := font_hit_test_caret(font, text[span.start:span.end], px, te.preferred_x)
	dagda.set_caret(&te.session, text, span.start + rel, extend_selection)
	return true
}

// text_edit_move_visual moves the caret one cluster visually left (dir < 0)
// or right in its hard line, using the line's shaped layout; in a styled
// field (rich or soft-wrapped) one painted caret stop on its visual line
// (styled_layout_visual_move). Without shift, a selection collapses to its
// visually left or right end. Returns false when logical movement applies
// instead (App opt-in, composition, or no shaping).
text_edit_move_visual :: proc(
	te: ^Text_Edit_State,
	font: ^Font,
	frame: dagda.Frame,
	el: dagda.Resolved_Element,
	multiline: bool,
	dir: int,
	shift: bool,
) -> bool {
	if te.logical_arrows || dagda.is_masked_hidden(frame, te.active_id) || font == nil || !font.loaded || shaper_get(font) == nil {
		return false
	}
	if rich, has_rich := dagda.styled_text_of(frame, te.active_id); has_rich {
		return text_edit_move_visual_styled(te, font, frame, el, rich, dir, shift)
	}
	text := el.text
	px: f32
	if multiline {
		_, _, px, _, _, _ = text_edit_multiline_layout(frame, el.bounds, el.zoomed, el.info.id)
	} else {
		_, _, px = text_edit_layout(frame, el.bounds, el.zoomed, el.info.id)
	}
	caret := clamp(te.session.caret, 0, len(text))
	ls, le := dagda.line_start_offset(text, caret), dagda.line_end_offset(text, caret)
	line := text[ls:le]
	if !shift && dagda.has_selection(&te.session) {
		a, b := dagda.selection_bounds(&te.session)
		// Collapse to whichever end is visually further in dir (on the
		// caret's line; across lines the logical end is also the visual one).
		target := dir < 0 ? a : b
		if a >= ls && b <= le {
			xa := text_caret_x(font, line, px, {}, a - ls)
			xb := text_caret_x(font, line, px, {}, b - ls)
			if (dir < 0) == (xb < xa) {
				target = b
			} else {
				target = a
			}
		}
		te.session.caret, te.session.anchor = target, target
		return true
	}
	rel, aff := text_visual_move(font, line, px, {}, caret - ls, text_edit_affinity(te), dir)
	next := ls + rel
	if next == caret && aff == text_edit_affinity(te) {
		// At a visual line edge: continue to the adjacent line logically.
		if dir < 0 && ls > 0 && caret == ls {
			next = ls - 1
		} else if dir > 0 && le < len(text) && caret == le {
			next = le + 1
		}
	}
	te.session.caret = next
	te.affinity, te.affinity_at = aff, next
	if !shift {
		te.session.anchor = next
	}
	return true
}

// text_edit_move_visual_styled is text_edit_move_visual for a styled field,
// on the same visual lines and painted caret positions as the drawing.
@(private = "file")
text_edit_move_visual_styled :: proc(
	te: ^Text_Edit_State, font: ^Font, frame: dagda.Frame, el: dagda.Resolved_Element,
	rich: dagda.Styled_Text_Entry, dir: int, shift: bool,
) -> bool {
	if dagda.is_composing(&te.session) {
		return false
	}
	text := el.text
	layout := styled_text_layout_build(font, frame, el.bounds, text, rich, LABEL_TEXT_COLOR)
	defer styled_text_layout_destroy(&layout)
	if len(layout.lines) == 0 {
		return false
	}
	caret := clamp(te.session.caret, 0, len(text))
	if !shift && dagda.has_selection(&te.session) {
		a, b := dagda.selection_bounds(&te.session)
		// Collapse to whichever end is visually further in dir when both
		// are on one visual line. Across lines, to the end that lies that
		// way in the paragraphs' reading order: Right reads forward in a
		// left-to-right paragraph (the later end) and backward in a
		// right-to-left one (the earlier end); Left the opposite.
		xa, _, _, _, la := styled_layout_caret(&layout, font, a)
		xb, _, _, _, lb := styled_layout_caret(&layout, font, b)
		target: int
		if la == lb {
			target = (dir < 0) == (xb < xa) ? b : a
		} else {
			rtl := styled_line_rtl(&layout, font, la) && styled_line_rtl(&layout, font, lb)
			target = (dir > 0) != rtl ? b : a
		}
		te.session.caret, te.session.anchor = target, target
		te.affinity, te.affinity_at = .Auto, target
		return true
	}
	next, ok := styled_layout_visual_move(&layout, font, caret, dir)
	if !ok {
		return false
	}
	te.session.caret = next
	te.affinity, te.affinity_at = .Auto, next
	if !shift {
		te.session.anchor = next
	}
	return true
}

@(private = "package")
text_edit_resolve_proposal :: proc(
	te: ^Text_Edit_State,
	user_data: rawptr,
	committed: string,
	edit: ^dagda.Text_Edit,
	proposal: Text_Edit_Proposal,
	on_before_commit: Text_Before_Commit_Handler,
	clear_composition_on_accept: bool,
	res: ^Text_Edit_Result,
) -> bool {
	if edit.err != .None {
		dagda.edit_destroy(&te.session, edit)
		res.needs_redraw = true
		return false
	}
	if on_before_commit == nil || (!edit.changed && proposal.source != .Shift_Tab) {
		return true
	}
	decision := on_before_commit(user_data, proposal)
	switch decision.kind {
	case .Accept:
		return true
	case .Refuse:
		dagda.edit_destroy(&te.session, edit)
		res.needs_redraw = true
		return false
	case .Replace:
		if !dagda.valid_text_for_session(&te.session, decision.text) {
			dagda.edit_destroy(&te.session, edit)
			res.needs_redraw = true
			return false
		}
		caret := decision.caret
		anchor := decision.has_selection ? decision.anchor : decision.caret
		if caret < 0 || caret > len(decision.text) || anchor < 0 || anchor > len(decision.text) {
			dagda.edit_destroy(&te.session, edit)
			res.needs_redraw = true
			return false
		}
		if dagda.clamp_grapheme_boundary(decision.text, caret) != caret ||
		   dagda.clamp_grapheme_boundary(decision.text, anchor) != anchor {
			dagda.edit_destroy(&te.session, edit)
			res.needs_redraw = true
			return false
		}
		// Clone decision.text immediately into session-owned storage so
		// app-returned temporary or scratch buffers need not outlive the callback.
		alloc := te.session.allocator.procedure != nil ? te.session.allocator : context.allocator
		cloned := ""
		if len(decision.text) > 0 {
			c, err := strings.clone(decision.text, alloc)
			if err != nil || len(c) != len(decision.text) {
				delete(c, alloc)
				dagda.edit_destroy(&te.session, edit)
				res.needs_redraw = true
				return false
			}
			cloned = c
		}
		dagda.edit_destroy(&te.session, edit)
		if cloned == committed {
			delete(cloned, alloc)
			if clear_composition_on_accept {
				_ = dagda.cancel_composition(&te.session)
			}
			te.session.caret = caret
			te.session.anchor = anchor
			te.has_preferred_x = false
			res.needs_redraw = true
			return false
		}
		edit^ = dagda.Text_Edit{
			text       = cloned,
			caret      = caret,
			anchor     = anchor,
			has_anchor = true,
			changed    = true,
		}
		return true
	case:
		dagda.edit_destroy(&te.session, edit)
		res.needs_redraw = true
		return false
	}
}

@(private = "package")
text_edit_submit_proposal :: proc(
	te: ^Text_Edit_State,
	cfg: Editable_Text_Config,
	user_data: rawptr,
	edit: ^dagda.Text_Edit,
	clear_composition_on_accept: bool,
	res: ^Text_Edit_Result,
) {
	if edit.err != .None {
		dagda.edit_destroy(&te.session, edit)
		res.needs_redraw = true
		return
	}
	if !edit.changed {
		if clear_composition_on_accept {
			_ = dagda.cancel_composition(&te.session)
		}
		dagda.edit_destroy(&te.session, edit)
		res.needs_redraw = true
		return
	}
	if cfg.on_commit != nil && cfg.on_commit(user_data, te.active_id, edit.text) {
		if clear_composition_on_accept {
			_ = dagda.cancel_composition(&te.session)
		}
		te.has_preferred_x = false
		res.needs_rebuild = true
		res.needs_redraw = true
		res.has_pending_edit = true
		res.pending_edit = edit^
		edit^ = {}
		return
	}
	// Proposal rejected: preserve selection and any active composition for retry.
	dagda.edit_destroy(&te.session, edit)
	res.needs_redraw = true
}

@(private = "package")
text_edit_commit_proposal :: proc(
	te: ^Text_Edit_State,
	cfg: Editable_Text_Config,
	user_data: rawptr,
	committed: string,
	edit: ^dagda.Text_Edit,
	proposal: Text_Edit_Proposal,
	on_before_commit: Text_Before_Commit_Handler,
	clear_composition_on_accept: bool,
	res: ^Text_Edit_Result,
) {
	if !text_edit_resolve_proposal(te, user_data, committed, edit, proposal, on_before_commit, clear_composition_on_accept, res) {
		return
	}
	text_edit_submit_proposal(te, cfg, user_data, edit, clear_composition_on_accept, res)
}

text_edit_handle_event :: proc(
	te: ^Text_Edit_State,
	window: ^sdl.Window,
	font: ^Font,
	frame: dagda.Frame,
	cfg: Editable_Text_Config,
	user_data: rawptr,
	ev: ^sdl.Event,
	targets: []dagda.Object_Id = nil,
	clipboard: Clipboard = {},
	multiline_targets: []dagda.Object_Id = nil,
	on_redo: proc(user_data: rawptr, id: dagda.Object_Id) -> bool = nil,
	tab_targets: []dagda.Object_Id = nil,
	on_before_commit: Text_Before_Commit_Handler = nil,
) -> (res: Text_Edit_Result) {
	if !cfg.enabled || !te.focused {
		return {}
	}
	if !text_edit_is_target(cfg, targets, te.active_id) {
		_ = text_edit_blur(te, window)
		return {needs_redraw = true}
	}
	el, found := dagda.find(frame, te.active_id)
	if !found {
		_ = text_edit_blur(te, window)
		return {needs_redraw = true}
	}
	is_masked := dagda.is_masked_field(frame, te.active_id)
	masked_hidden := dagda.is_masked_hidden(frame, te.active_id)
	multiline := !is_masked && text_edit_is_multiline(cfg, targets, multiline_targets, te.active_id)
	te.session.multiline = multiline

	#partial switch ev.type {
	case .TEXT_EDITING:
		// An empty preedit with no active composition is a no-op during selection.
		if te.dragging && len(ev.edit.text) == 0 && !dagda.is_composing(&te.session) {
			return {consumed = true}
		}
		text_edit_drag_end(te)
		te.has_preferred_x = false
		was_composing := dagda.is_composing(&te.session)
		preedit := ev.edit.text != nil ? string(ev.edit.text) : ""
		begin_err := dagda.begin_composition(&te.session, preedit, int(ev.edit.start), int(ev.edit.length))
		if begin_err == .None && !was_composing && dagda.is_composing(&te.session) {
			// Establish the session-owned snapshot of the
			// committed text this composition is anchored
			// against. If it cannot be established, cancel:
			// a later final must never run against stale
			// offsets with no trustworthy old text.
			if !text_edit_snapshot_set(te, el.text) {
				_ = dagda.cancel_composition(&te.session)
				text_edit_snapshot_clear(te)
			}
		}
		text_edit_update_ime_area(te, window, font, frame, cfg, targets, multiline_targets)
		res.consumed = true
		res.needs_redraw = true
		return res

	case .TEXT_INPUT:
		te.has_preferred_x = false
		text := ev.text.text != nil ? string(ev.text.text) : ""
		source := dagda.is_composing(&te.session) ? Text_Edit_Source.IME_Commit : Text_Edit_Source.Typing
		start, end := dagda.selection_bounds(&te.session)
		// Propose replacing the selection with the IME's final text without
		// clearing composition first; clear composition only if accepted so a
		// rejected proposal preserves selection and active composition for retry.
		edit := dagda.insert_text(&te.session, el.text, text)
		proposal := Text_Edit_Proposal{
			field_id       = te.active_id,
			source         = source,
			current_text   = el.text,
			range_start    = start,
			range_end      = end,
			anchor         = te.session.anchor,
			caret          = te.session.caret,
			inserted_text  = text,
			proposed_text  = edit.changed ? edit.text : el.text,
			proposed_caret = edit.caret,
		}
		text_edit_commit_proposal(te, cfg, user_data, el.text, &edit, proposal, on_before_commit, true, &res)
		if !res.needs_rebuild {
			text_edit_update_ime_area(te, window, font, frame, cfg, targets, multiline_targets)
		}
		res.consumed = true
		return res

	case .KEY_DOWN:
		key := ev.key.key
		mod := ev.key.mod
		shift := (mod & sdl.KMOD_SHIFT) != {}
		ctrl := has_primary_modifier(mod)
		alt_or_gui := (mod & (sdl.KMOD_ALT | non_primary_modifier())) != {}

		if key == sdl.K_ESCAPE {
			text_edit_drag_end(te)
			if dagda.is_composing(&te.session) {
				_ = dagda.cancel_composition(&te.session)
				text_edit_update_ime_area(te, window, font, frame, cfg, targets, multiline_targets)
				res.needs_redraw = true
			}
			res.consumed = true
			return res
		}

		// While composing, swallow Enter and editing/navigation keys so the IME
		// delivers its final committed text once via TEXT_INPUT.
		if dagda.is_composing(&te.session) {
			res.consumed = true
			return res
		}

		if key == sdl.K_TAB && !ctrl && !alt_or_gui {
			if text_edit_accepts_tab(cfg, targets, multiline_targets, tab_targets, te.active_id) {
				start, end := dagda.selection_bounds(&te.session)
				if shift {
					edit := dagda.Text_Edit{caret = te.session.caret}
					proposal := Text_Edit_Proposal{
						field_id       = te.active_id,
						source         = .Shift_Tab,
						current_text   = el.text,
						range_start    = start,
						range_end      = end,
						anchor         = te.session.anchor,
						caret          = te.session.caret,
						inserted_text  = "",
						proposed_text  = el.text,
						proposed_caret = te.session.caret,
					}
					text_edit_commit_proposal(te, cfg, user_data, el.text, &edit, proposal, on_before_commit, false, &res)
				} else {
					edit := dagda.insert_text(&te.session, el.text, "\t")
					proposal := Text_Edit_Proposal{
						field_id       = te.active_id,
						source         = .Tab,
						current_text   = el.text,
						range_start    = start,
						range_end      = end,
						anchor         = te.session.anchor,
						caret          = te.session.caret,
						inserted_text  = "\t",
						proposed_text  = edit.changed ? edit.text : el.text,
						proposed_caret = edit.caret,
					}
					text_edit_commit_proposal(te, cfg, user_data, el.text, &edit, proposal, on_before_commit, false, &res)
				}
				if !res.needs_rebuild {
					text_edit_update_ime_area(te, window, font, frame, cfg, targets, multiline_targets)
				}
				res.consumed = true
				return res
			}
		}

		if key == sdl.K_RETURN || key == sdl.K_KP_ENTER {
			if multiline && !ctrl && !alt_or_gui {
				start, end := dagda.selection_bounds(&te.session)
				edit := dagda.insert_text(&te.session, el.text, "\n")
				proposal := Text_Edit_Proposal{
					field_id       = te.active_id,
					source         = .Return,
					current_text   = el.text,
					range_start    = start,
					range_end      = end,
					anchor         = te.session.anchor,
					caret          = te.session.caret,
					inserted_text  = "\n",
					proposed_text  = edit.changed ? edit.text : el.text,
					proposed_caret = edit.caret,
				}
				text_edit_commit_proposal(te, cfg, user_data, el.text, &edit, proposal, on_before_commit, false, &res)
				if !res.needs_rebuild {
					text_edit_update_ime_area(te, window, font, frame, cfg, targets, multiline_targets)
				}
			}
			res.consumed = true
			return res
		}

		if ctrl && !shift && !alt_or_gui && key == sdl.K_A {
			te.has_preferred_x = false
			dagda.select_all(&te.session, el.text)
			text_edit_update_ime_area(te, window, font, frame, cfg, targets, multiline_targets)
			res.consumed = true
			res.needs_redraw = true
			return res
		}

		if ctrl && !shift && !alt_or_gui && key == sdl.K_C {
			if !is_masked {
				start, end := dagda.selection_bounds(&te.session)
				start = clamp(start, 0, len(el.text))
				end = clamp(end, start, len(el.text))
				if start < end {
					_ = clipboard_set(clipboard, el.text[start:end])
				}
			}
			res.consumed = true
			return res
		}

		if ctrl && !shift && !alt_or_gui && key == sdl.K_X {
			if !is_masked && !ev.key.repeat {
				start, end := dagda.selection_bounds(&te.session)
				start = clamp(start, 0, len(el.text))
				end = clamp(end, start, len(el.text))
				if start < end {
					edit := dagda.replace_range(&te.session, el.text, start, end, "")
					if edit.err == .None && edit.changed {
						proposal := Text_Edit_Proposal{
							field_id       = te.active_id,
							source         = .Cut,
							current_text   = el.text,
							range_start    = start,
							range_end      = end,
							anchor         = te.session.anchor,
							caret          = te.session.caret,
							inserted_text  = "",
							proposed_text  = edit.text,
							proposed_caret = edit.caret,
						}
						if text_edit_resolve_proposal(te, user_data, el.text, &edit, proposal, on_before_commit, false, &res) {
							if clipboard_set(clipboard, el.text[start:end]) {
								text_edit_submit_proposal(te, cfg, user_data, &edit, false, &res)
							} else {
								dagda.edit_destroy(&te.session, &edit)
							}
						}
						if !res.needs_rebuild {
							text_edit_update_ime_area(te, window, font, frame, cfg, targets, multiline_targets)
						}
					} else {
						dagda.edit_destroy(&te.session, &edit)
					}
				}
			}
			res.consumed = true
			return res
		}

		if ctrl && !shift && !alt_or_gui && key == sdl.K_V {
			clip_alloc := te.session.allocator.procedure != nil ? te.session.allocator : context.allocator
			if pasted, ok := clipboard_get(clipboard, clip_alloc); ok {
				defer delete(pasted, clip_alloc)
				if len(pasted) > 0 {
					to_insert := pasted
					normalized := ""
					if multiline {
						norm, norm_ok := dagda.normalize_multiline_newlines(pasted, clip_alloc)
						if !norm_ok {
							res.consumed = true
							return res
						}
						normalized = norm
						to_insert = normalized
					}
					defer if len(normalized) > 0 { delete(normalized, clip_alloc) }
					start, end := dagda.selection_bounds(&te.session)
					edit := dagda.insert_text(&te.session, el.text, to_insert)
					proposal := Text_Edit_Proposal{
						field_id       = te.active_id,
						source         = .Paste,
						current_text   = el.text,
						range_start    = start,
						range_end      = end,
						anchor         = te.session.anchor,
						caret          = te.session.caret,
						inserted_text  = to_insert,
						proposed_text  = edit.changed ? edit.text : el.text,
						proposed_caret = edit.caret,
					}
					text_edit_commit_proposal(te, cfg, user_data, el.text, &edit, proposal, on_before_commit, false, &res)
					if !res.needs_rebuild {
						text_edit_update_ime_area(te, window, font, frame, cfg, targets, multiline_targets)
					}
				}
			}
			res.consumed = true
			return res
		}

		undo := is_initial_ctrl_z(ev)
		if undo || is_initial_redo(ev) {
			handler := on_redo
			if undo { handler = cfg.on_undo }
			if handler != nil && handler(user_data, te.active_id) {
				te.has_preferred_x = false
				res.needs_rebuild = true
				res.needs_redraw = true
			}
			res.consumed = true
			return res
		}

		// Word movement, word deletion and text start/end (text_word.odin).
		// The field consumes these chords; App.on_key does not see them.
		if cmd, extend := text_edit_chord_command(key, mod); cmd != .None {
			switch cmd {
			case .None:
			case .Word_Left, .Word_Right:
				if masked_hidden {
					te.has_preferred_x = false
					target := cmd == .Word_Left ? 0 : len(el.text)
					dagda.set_caret(&te.session, el.text, target, extend)
					te.affinity, te.affinity_at = .Auto, target
				} else {
					text_edit_move_word(te, font, frame, el, multiline, cmd == .Word_Left ? -1 : 1, extend)
					if dagda.text_has_atomic_ranges(frame, te.active_id) {
						te.session.caret = dagda.text_snap_outside_atomic(frame, te.active_id, te.session.caret, cmd == .Word_Left ? -1 : 1)
						if !extend { te.session.anchor = te.session.caret }
					}
				}
				text_edit_update_ime_area(te, window, font, frame, cfg, targets, multiline_targets)
				res.needs_redraw = true
			case .Text_Start, .Text_End, .Paragraph_Backward, .Paragraph_Forward:
				// Paragraphs are hard-break text in logical order, the same
				// in plain, styled and single-line fields (#270).
				te.has_preferred_x = false
				target: int
				#partial switch cmd {
				case .Text_Start:         target = 0
				case .Text_End:           target = len(el.text)
				case .Paragraph_Backward: target = dagda.paragraph_backward_offset(el.text, te.session.caret)
				case .Paragraph_Forward:  target = dagda.paragraph_forward_offset(el.text, te.session.caret)
				}
				dagda.set_caret(&te.session, el.text, target, extend)
				te.affinity, te.affinity_at = .Auto, target
				text_edit_update_ime_area(te, window, font, frame, cfg, targets, multiline_targets)
				res.needs_redraw = true
			case .Delete_Word_Backward, .Delete_Word_Forward:
				// One edit, so one undo: a selection is deleted as by
				// Backspace/Delete; otherwise back to the previous word
				// start or forward to the next word end. The proposal's
				// source is Backspace or Delete with the word as its range.
				te.has_preferred_x = false
				backward := cmd == .Delete_Word_Backward
				start, end := dagda.selection_bounds(&te.session)
				if start == end {
					caret := clamp(te.session.caret, 0, len(el.text))
					if masked_hidden {
						if backward {
							start, end = 0, caret
						} else {
							start, end = caret, len(el.text)
						}
					} else if backward {
						start, end = text_prev_word_start(el.text, caret), caret
					} else {
						start, end = caret, text_next_word_end(el.text, caret)
					}
				}
				if start < end {
					edit := dagda.replace_range(&te.session, el.text, start, end, "")
					proposal := Text_Edit_Proposal{
						field_id       = te.active_id,
						source         = backward ? .Backspace : .Delete,
						current_text   = el.text,
						range_start    = start,
						range_end      = end,
						anchor         = te.session.anchor,
						caret          = te.session.caret,
						inserted_text  = "",
						proposed_text  = edit.changed ? edit.text : el.text,
						proposed_caret = edit.caret,
					}
					text_edit_commit_proposal(te, cfg, user_data, el.text, &edit, proposal, on_before_commit, false, &res)
					if !res.needs_rebuild {
						text_edit_update_ime_area(te, window, font, frame, cfg, targets, multiline_targets)
					}
				}
			}
			res.consumed = true
			return res
		}

		if !ctrl && !alt_or_gui {
			switch key {
			case sdl.K_LEFT:
				te.has_preferred_x = false
				if !text_edit_move_visual(te, font, frame, el, multiline, -1, shift) {
					dagda.move_left(&te.session, el.text, shift)
				}
				if dagda.text_has_atomic_ranges(frame, te.active_id) {
					te.session.caret = dagda.text_snap_outside_atomic(frame, te.active_id, te.session.caret, -1)
					if !shift { te.session.anchor = te.session.caret }
				}
				text_edit_update_ime_area(te, window, font, frame, cfg, targets, multiline_targets)
				res.consumed = true
				res.needs_redraw = true
				return res
			case sdl.K_RIGHT:
				te.has_preferred_x = false
				if !text_edit_move_visual(te, font, frame, el, multiline, 1, shift) {
					dagda.move_right(&te.session, el.text, shift)
				}
				if dagda.text_has_atomic_ranges(frame, te.active_id) {
					te.session.caret = dagda.text_snap_outside_atomic(frame, te.active_id, te.session.caret, 1)
					if !shift { te.session.anchor = te.session.caret }
				}
				text_edit_update_ime_area(te, window, font, frame, cfg, targets, multiline_targets)
				res.consumed = true
				res.needs_redraw = true
				return res
			case sdl.K_UP:
				if multiline || dagda.text_wraps(frame, te.active_id) {
					_ = text_edit_move_vertical(te, font, frame, el.bounds, el.text, -1, shift)
					if dagda.text_has_atomic_ranges(frame, te.active_id) {
						te.session.caret = dagda.text_snap_outside_atomic(frame, te.active_id, te.session.caret, 0)
						if !shift { te.session.anchor = te.session.caret }
					}
					text_edit_update_ime_area(te, window, font, frame, cfg, targets, multiline_targets)
					res.needs_redraw = true
				}
				res.consumed = true
				return res
			case sdl.K_DOWN:
				if multiline || dagda.text_wraps(frame, te.active_id) {
					_ = text_edit_move_vertical(te, font, frame, el.bounds, el.text, 1, shift)
					if dagda.text_has_atomic_ranges(frame, te.active_id) {
						te.session.caret = dagda.text_snap_outside_atomic(frame, te.active_id, te.session.caret, 0)
						if !shift { te.session.anchor = te.session.caret }
					}
					text_edit_update_ime_area(te, window, font, frame, cfg, targets, multiline_targets)
					res.needs_redraw = true
				}
				res.consumed = true
				return res
			case sdl.K_HOME:
				te.has_preferred_x = false
				dagda.move_line_home(&te.session, el.text, shift)
				text_edit_update_ime_area(te, window, font, frame, cfg, targets, multiline_targets)
				res.consumed = true
				res.needs_redraw = true
				return res
			case sdl.K_END:
				te.has_preferred_x = false
				dagda.move_line_end(&te.session, el.text, shift)
				text_edit_update_ime_area(te, window, font, frame, cfg, targets, multiline_targets)
				res.consumed = true
				res.needs_redraw = true
				return res
			case sdl.K_BACKSPACE:
				start, end := dagda.selection_bounds(&te.session)
				edit: dagda.Text_Edit
				if start == end && te.session.caret > 0 {
					if as, ae, aok := dagda.text_atomic_range_ending_at(frame, te.active_id, te.session.caret); aok {
						start, end = as, ae
						edit = dagda.replace_range(&te.session, el.text, as, ae, "")
					} else {
						start = dagda.prev_grapheme_boundary(el.text, te.session.caret)
						end = te.session.caret
						edit = dagda.backspace(&te.session, el.text)
					}
				} else {
					edit = dagda.backspace(&te.session, el.text)
				}
				proposal := Text_Edit_Proposal{
					field_id       = te.active_id,
					source         = .Backspace,
					current_text   = el.text,
					range_start    = start,
					range_end      = end,
					anchor         = te.session.anchor,
					caret          = te.session.caret,
					inserted_text  = "",
					proposed_text  = edit.changed ? edit.text : el.text,
					proposed_caret = edit.caret,
				}
				text_edit_commit_proposal(te, cfg, user_data, el.text, &edit, proposal, on_before_commit, false, &res)
				if !res.needs_rebuild {
					text_edit_update_ime_area(te, window, font, frame, cfg, targets, multiline_targets)
				}
				res.consumed = true
				return res
			case sdl.K_DELETE:
				start, end := dagda.selection_bounds(&te.session)
				edit: dagda.Text_Edit
				if start == end && te.session.caret < len(el.text) {
					if as, ae, aok := dagda.text_atomic_range_starting_at(frame, te.active_id, te.session.caret); aok {
						start, end = as, ae
						edit = dagda.replace_range(&te.session, el.text, as, ae, "")
					} else {
						start = te.session.caret
						end = dagda.next_grapheme_boundary(el.text, te.session.caret)
						edit = dagda.delete_forward(&te.session, el.text)
					}
				} else {
					edit = dagda.delete_forward(&te.session, el.text)
				}
				proposal := Text_Edit_Proposal{
					field_id       = te.active_id,
					source         = .Delete,
					current_text   = el.text,
					range_start    = start,
					range_end      = end,
					anchor         = te.session.anchor,
					caret          = te.session.caret,
					inserted_text  = "",
					proposed_text  = edit.changed ? edit.text : el.text,
					proposed_caret = edit.caret,
				}
				text_edit_commit_proposal(te, cfg, user_data, el.text, &edit, proposal, on_before_commit, false, &res)
				if !res.needs_rebuild {
					text_edit_update_ime_area(te, window, font, frame, cfg, targets, multiline_targets)
				}
				res.consumed = true
				return res
			}
		}

	case .WINDOW_FOCUS_LOST:
		text_edit_drag_end(te)
		if dagda.cancel_composition(&te.session) {
			text_edit_update_ime_area(te, window, font, frame, cfg, targets, multiline_targets)
			res.needs_redraw = true
		}
		return res
	}

	return {}
}

intersect_sdl_rect :: proc(a, b: sdl.Rect) -> sdl.Rect {
	x0 := max(a.x, b.x)
	y0 := max(a.y, b.y)
	x1 := min(a.x + a.w, b.x + b.w)
	y1 := min(a.y + a.h, b.y + b.h)
	return {x = x0, y = y0, w = max(x1 - x0, 0), h = max(y1 - y0, 0)}
}

// TEXT_BOX_CLIP_INSET is how far, in logical points, text painting inside a
// text box (editable field or read-only label) is inset from each edge of its
// bounds, keeping glyphs off the 1-point border.
TEXT_BOX_CLIP_INSET :: f32(2)

// text_box_push_interior_clip clips painting to the interior of a text box,
// intersected with any active clip (the fitted canvas), and returns the
// previous clip for text_box_pop_clip. Renderer scale is (1, 1), so clip
// rects are exact physical output pixels and restoring the previous clip
// preserves odd canvas edges verbatim. Editable fields and read-only labels
// share it so the same text clips identically in Edit and Present.
text_box_push_interior_clip :: proc(r: ^sdl.Renderer, bounds: dagda.Rect, scale_x, scale_y: f32, inset: f32 = TEXT_BOX_CLIP_INSET) -> (prev_clip: sdl.Rect, prev_enabled: bool) {
	prev_enabled = sdl.RenderClipEnabled(r)
	if prev_enabled {
		_ = sdl.GetRenderClipRect(r, &prev_clip)
	}
	cx0 := c.int(math.floor((bounds.x + inset) * scale_x))
	cy0 := c.int(math.floor((bounds.y + inset) * scale_y))
	cx1 := c.int(math.ceil((bounds.x + bounds.width - inset) * scale_x))
	cy1 := c.int(math.ceil((bounds.y + bounds.height - inset) * scale_y))
	inner_clip := sdl.Rect{x = cx0, y = cy0, w = max(cx1 - cx0, 0), h = max(cy1 - cy0, 0)}
	if prev_enabled {
		inner_clip = intersect_sdl_rect(prev_clip, inner_clip)
	}
	_ = sdl.SetRenderClipRect(r, &inner_clip)
	return
}

text_box_pop_clip :: proc(r: ^sdl.Renderer, prev_clip: sdl.Rect, prev_enabled: bool) {
	prev := prev_clip
	_ = sdl.SetRenderClipRect(r, prev_enabled ? &prev : nil)
}

// text_edit_draw paints an editable label using text_edit_layout and its
// per-field horizontal scroll offset (clipped to the field interior), with
// selection highlight, live IME preedit underline, and visible caret bar when focused.
text_edit_draw :: proc(
	h: ^Host,
	id: dagda.Object_Id,
	bounds: dagda.Rect,
	committed: string,
	focused: bool,
	scale_x: f32 = 1.0,
	scale_y: f32 = 1.0,
	skip_gradient := false,
	// false when the caller already synced the scroll against the window
	// frame (draw_label_with_opacity paints into a local frame, where the
	// element's window bounds lie outside the canvas).
	sync_scroll := true,
) {
	r := h.renderer
	zoomed := frame_element_zoomed(h.frame, id)
	box := sdl.FRect{x = bounds.x, y = bounds.y, w = bounds.width, h = bounds.height}
	box_px := scale_frect(box, scale_x, scale_y)

	base_bg := focused ? sdl.Color{34, 41, 56, 255} : sdl.Color{31, 36, 47, 255}
	field: Field_Editing_Colors
	for entry in h.app.field_editing_colors {
		if entry.id == id && (entry.text != nil || entry.background != nil || entry.border != nil) {
			field = entry
			break
		}
	}
	editing := host_editing_colors(h)
	palette := editing_field_palette(editing, LABEL_TEXT_COLOR, base_bg, field)
	// A backward selection paints its highlight beneath the caret. The IME
	// caret sits on the marked-text background even for a collapsed selection.
	if focused && palette.field_override && editing.caret == nil {
		if dagda.is_composing(&h.text_edit.session) {
			palette.caret = palette.preedit_text
		} else if h.text_edit.session.caret < h.text_edit.session.anchor {
			palette.caret = editing_ink(palette.text, palette.selection)
		}
	}
	box_mode, corner_radius, corner_style := field_box_style(h.frame, id)
	rclip, clip_ix, clip_iy, has_custom_inset := field_draw_box(
		h, id, box, box_px, zoomed, focused, palette, scale_x, scale_y, skip_gradient, box_mode, corner_radius, corner_style,
	)

	prev_clip, prev_clip_enabled, active_clip := field_push_interior_clip(
		r, bounds, box_px, scale_x, scale_y, clip_ix, clip_iy, has_custom_inset,
	)
	defer text_box_pop_clip(r, prev_clip, prev_clip_enabled)
	round_clips: [dynamic]sdl.Rect
	defer delete(round_clips)

	is_composing_now := focused && dagda.is_composing(&h.text_edit.session)
	// Misspelled words (#158): none while composing, and not the word being
	// typed.
	if focused {
		spell_note_caret(h)
	}
	spell_words, spell_typing := spell_marks(h, id)
	ph_entry: Text_Placeholder
	show_placeholder := false
	ph_color: sdl.Color
	if len(committed) == 0 && !is_composing_now {
		if entry, ok := text_placeholder_of(h.app.text_placeholders, id); ok {
			ph_entry = entry
			show_placeholder = true
			ph_color = text_placeholder_color(entry, palette)
		}
	}

	masked_hidden := dagda.is_masked_hidden(h.frame, id)
	is_masked := dagda.is_masked_field(h.frame, id)
	if !masked_hidden {
		if rich, has_rich := dagda.styled_text_of(h.frame, id); has_rich {
			composing := is_composing_now
			sel_s, sel_e := 0, 0
			preedit := ""
			pre_caret := 0
			if focused {
				sel_s, sel_e = dagda.selection_bounds(&h.text_edit.session)
				if composing {
					preedit = h.text_edit.session.preedit
					pre_caret = text_edit_preedit_caret_bytes(&h.text_edit.session)
				}
			}
			ts := typing_style_of(h.text_edit.typing_styles[:], id)
			layout := styled_text_layout_build(
				&h.font, h.frame, bounds, committed, rich, palette.text, composing, preedit, sel_s, sel_e, pre_caret,
				typing_style = ts,
				has_hovered_link = h.inline_text.has_hovered,
				hovered_action_id = h.inline_text.hovered_action_id,
				el_links = host_element_text_links(h, id),
				el_images = host_element_inline_images(h, id),
			)
			defer styled_text_layout_destroy(&layout)
			if show_placeholder {
				if !is_masked && text_edit_is_multiline(h.app.text_edit, h.app.editable_text_targets, h.app.multiline_text_targets, id) {
					mtx, first_line_y, mpx, line_h, _, _ := text_edit_multiline_layout(h.frame, bounds, zoomed, id)
					if rclip.active && field_rounded_clip_regions(rclip, active_clip, active_clip.y, active_clip.y + active_clip.h, &round_clips) {
						for clip in round_clips {
							cl := clip
							_ = sdl.SetRenderClipRect(r, &cl)
							text_placeholder_draw_multiline(h, ph_entry.text, mtx, first_line_y, mpx, line_h, text_edit_visible_rect(h.frame, bounds, zoomed), ph_color, scale_x, scale_y)
						}
						restore := active_clip
						_ = sdl.SetRenderClipRect(r, &restore)
					} else {
						text_placeholder_draw_multiline(h, ph_entry.text, mtx, first_line_y, mpx, line_h, text_edit_visible_rect(h.frame, bounds, zoomed), ph_color, scale_x, scale_y)
					}
				} else if len(layout.lines) > 0 {
					// A rich field uses the paragraph baseline even for one line.
					line := layout.lines[0]
					ph_y, ph_px := layout.first_line_y, layout.base_px
					ph_baseline := ph_y + line.ascender
					if rclip.active && field_rounded_clip_regions(rclip, active_clip, c.int(math.floor((ph_y - ph_px * 0.5) * scale_y)), c.int(math.ceil((ph_y + ph_px * 1.5) * scale_y)), &round_clips) {
						for clip in round_clips {
							cl := clip
							_ = sdl.SetRenderClipRect(r, &cl)
							font_draw_text_baseline_face(&h.font, r, ph_entry.text, layout.text_x, ph_baseline, ph_px, {}, ph_color, scale_x, scale_y)
						}
						restore := active_clip
						_ = sdl.SetRenderClipRect(r, &restore)
					} else {
						font_draw_text_baseline_face(&h.font, r, ph_entry.text, layout.text_x, ph_baseline, ph_px, {}, ph_color, scale_x, scale_y)
					}
				}
			}
			if focused {
				styled_layout_sync_scroll(&layout, &h.font, &h.text_edit, id)
			}
			sx, sy := styled_layout_clamped_scroll(&layout, &h.text_edit, id)
			styled_text_layout_draw(&layout, h, bounds, palette, focused, sx, sy, scale_x, scale_y, spell_words, spell_typing, rclip = rclip, base_clip = active_clip)
			return
		}
	}

	multiline := !is_masked && text_edit_is_multiline(h.app.text_edit, h.app.editable_text_targets, h.app.multiline_text_targets, id)

	if !multiline {
		tx, ty, px := text_edit_layout(h.frame, bounds, zoomed, id, &h.font, scale_y)
		m_buf: [192]u8
		drawn_text := committed
		drawn_owned := false
		if masked_hidden {
			drawn_text, drawn_owned = masked_display_buf(committed, m_buf[:])
		}
		defer if drawn_owned { delete(drawn_text) }
		if !focused {
			scroll := text_edit_clamped_scroll(&h.text_edit, &h.font, h.frame, id, bounds, committed, false)
			draw_x := tx - scroll
			if len(drawn_text) > 0 {
				asc := font_ascender_face(&h.font, px, {})
				if rclip.active && field_rounded_clip_regions(rclip, active_clip, c.int(math.floor((ty - px * 0.5) * scale_y)), c.int(math.ceil((ty + px * 1.5) * scale_y)), &round_clips) {
					for clip in round_clips {
						cl := clip
						_ = sdl.SetRenderClipRect(r, &cl)
						font_draw_text(&h.font, r, drawn_text, draw_x, ty, px, palette.text, scale_x, scale_y, device_baseline = true)
						if !is_masked {
							spell_draw_line(h, committed, 0, spell_words, spell_typing, draw_x, ty + asc, px, scale_x, scale_y)
						}
					}
					restore := active_clip
					_ = sdl.SetRenderClipRect(r, &restore)
				} else {
					font_draw_text(&h.font, r, drawn_text, draw_x, ty, px, palette.text, scale_x, scale_y, device_baseline = true)
					if !is_masked {
						spell_draw_line(h, committed, 0, spell_words, spell_typing, draw_x, ty + asc, px, scale_x, scale_y)
					}
				}
			} else if show_placeholder {
				if rclip.active && field_rounded_clip_regions(rclip, active_clip, c.int(math.floor((ty - px * 0.5) * scale_y)), c.int(math.ceil((ty + px * 1.5) * scale_y)), &round_clips) {
					for clip in round_clips {
						cl := clip
						_ = sdl.SetRenderClipRect(r, &cl)
						font_draw_text(&h.font, r, ph_entry.text, tx, ty, px, ph_color, scale_x, scale_y, device_baseline = true)
					}
					restore := active_clip
					_ = sdl.SetRenderClipRect(r, &restore)
				} else {
					font_draw_text(&h.font, r, ph_entry.text, tx, ty, px, ph_color, scale_x, scale_y, device_baseline = true)
				}
			}
			return
		}

		if sync_scroll {
			text_edit_sync_scroll(&h.text_edit, &h.font, h.frame, h.app.text_edit, h.app.editable_text_targets, h.app.multiline_text_targets)
		}
		scroll := text_edit_clamped_scroll(&h.text_edit, &h.font, h.frame, id, bounds, committed, true)
		draw_x := tx - scroll

		caret_h := px + 6

		sel_start, sel_end := dagda.selection_bounds(&h.text_edit.session)
		sel_start = clamp(sel_start, 0, len(committed))
		sel_end = clamp(sel_end, sel_start, len(committed))
		draw_sel_start := masked_hidden ? dagda.masked_byte_offset(committed, sel_start) : sel_start
		draw_sel_end := masked_hidden ? dagda.masked_byte_offset(committed, sel_end) : sel_end
		if dagda.is_composing(&h.text_edit.session) {
			preedit := h.text_edit.session.preedit
			p_buf: [192]u8
			drawn_pre := preedit
			pre_owned := false
			if masked_hidden {
				drawn_pre, pre_owned = masked_display_buf(preedit, p_buf[:])
			}
			defer if pre_owned { delete(drawn_pre) }
			display, spliced := splice_preedit(drawn_text, draw_sel_start, draw_sel_end, drawn_pre)
			defer if spliced { delete(display) }
			editing_draw_preedit_line(&h.font, r, display, draw_sel_start, spliced ? len(drawn_pre) : 0, draw_x, ty, px, caret_h, palette, scale_x, scale_y, rclip, active_clip, device_baseline = true)
		} else {
			if draw_sel_start < draw_sel_end {
				editing_draw_selection(&h.font, r, drawn_text, draw_sel_start, draw_sel_end, draw_x, ty, px, caret_h, 0, palette, scale_x, scale_y, rclip)
			}
			if len(drawn_text) > 0 {
				baseline := ty + font_ascender_face(&h.font, px, {})
				if rclip.active && field_rounded_clip_regions(rclip, active_clip, c.int(math.floor((ty - px * 0.5) * scale_y)), c.int(math.ceil((ty + px * 1.5) * scale_y)), &round_clips) {
					for clip in round_clips {
						cl := clip
						_ = sdl.SetRenderClipRect(r, &cl)
						editing_draw_run(&h.font, r, drawn_text, draw_x, baseline, px, {}, palette.text, palette, draw_sel_start, draw_sel_end, scale_x, scale_y, device_baseline = true)
						if !is_masked {
							spell_draw_line(h, committed, 0, spell_words, spell_typing, draw_x, baseline, px, scale_x, scale_y)
						}
					}
					restore := active_clip
					_ = sdl.SetRenderClipRect(r, &restore)
				} else {
					editing_draw_run(&h.font, r, drawn_text, draw_x, baseline, px, {}, palette.text, palette, draw_sel_start, draw_sel_end, scale_x, scale_y, device_baseline = true)
					if !is_masked {
						spell_draw_line(h, committed, 0, spell_words, spell_typing, draw_x, baseline, px, scale_x, scale_y)
					}
				}
			} else if show_placeholder {
				if rclip.active && field_rounded_clip_regions(rclip, active_clip, c.int(math.floor((ty - px * 0.5) * scale_y)), c.int(math.ceil((ty + px * 1.5) * scale_y)), &round_clips) {
					for clip in round_clips {
						cl := clip
						_ = sdl.SetRenderClipRect(r, &cl)
						font_draw_text(&h.font, r, ph_entry.text, draw_x, ty, px, ph_color, scale_x, scale_y, device_baseline = true)
					}
					restore := active_clip
					_ = sdl.SetRenderClipRect(r, &restore)
				} else {
					font_draw_text(&h.font, r, ph_entry.text, draw_x, ty, px, ph_color, scale_x, scale_y, device_baseline = true)
				}
			}
		}

		if h.caret_blink.hidden { return }
		caret_x := text_edit_caret_x(&h.text_edit, &h.font, h.frame, bounds, committed)
		caret_rect := scale_frect(sdl.FRect{x = caret_x, y = ty - 3, w = TEXT_EDIT_CARET_WIDTH, h = caret_h}, scale_x, scale_y)
		field_fill_rect_clipped(r, caret_rect, palette.caret, rclip)
		return
	}

	// Multiline painting: top-aligned lines clipped to the field interior,
	// sharing layout, scroll, selection, preedit, and caret coordinates.
	mtx, first_line_y, mpx, line_h, _, _ := text_edit_multiline_layout(h.frame, bounds, zoomed, id)
	vis := text_edit_visible_rect(h.frame, bounds, zoomed)
	if focused && sync_scroll {
		text_edit_sync_scroll(&h.text_edit, &h.font, h.frame, h.app.text_edit, h.app.editable_text_targets, h.app.multiline_text_targets)
	}
	sx, sy := text_edit_clamped_scroll_2d(&h.text_edit, &h.font, h.frame, id, bounds, committed, focused, true)
	draw_x := mtx - sx
	caret_h := mpx + 6

	if show_placeholder {
		if rclip.active && field_rounded_clip_regions(rclip, active_clip, active_clip.y, active_clip.y + active_clip.h, &round_clips) {
			for clip in round_clips {
				cl := clip
				_ = sdl.SetRenderClipRect(r, &cl)
				text_placeholder_draw_multiline(h, ph_entry.text, draw_x, first_line_y - sy, mpx, line_h, vis, ph_color, scale_x, scale_y)
			}
			restore := active_clip
			_ = sdl.SetRenderClipRect(r, &restore)
		} else {
			text_placeholder_draw_multiline(h, ph_entry.text, draw_x, first_line_y - sy, mpx, line_h, vis, ph_color, scale_x, scale_y)
		}
	}

	composing := is_composing_now
	sel_start, sel_end := 0, 0
	if focused {
		sel_start, sel_end = dagda.selection_bounds(&h.text_edit.session)
		sel_start = clamp(sel_start, 0, len(committed))
		sel_end = clamp(sel_end, sel_start, len(committed))
	}
	pre_start_line := composing ? text_edit_line_index_at(committed, sel_start) : -1
	pre_end_line := composing ? text_edit_line_index_at(committed, sel_end) : -1

	visual_line := 0
	line_idx := 0
	line_start := 0
	for {
		rel_nl := strings.index_byte(committed[line_start:], '\n')
		line_end := rel_nl >= 0 ? line_start + rel_nl : len(committed)

		if !(composing && line_idx > pre_start_line && line_idx <= pre_end_line) {
			line_y := first_line_y + f32(visual_line) * line_h - sy
			visual_line += 1

			// Skip offscreen lines without shaping or drawing glyphs.
			if line_y + caret_h >= vis.y && line_y - 3 <= vis.y + vis.height {
				if composing && line_idx == pre_start_line {
					end_line_end := dagda.line_end_offset(committed, sel_end)
					preedit := h.text_edit.session.preedit
					display, spliced := splice_preedit(committed[line_start:end_line_end], sel_start - line_start, sel_end - line_start, preedit)
					defer if spliced { delete(display) }
					editing_draw_preedit_line(&h.font, r, display, sel_start - line_start, spliced ? len(preedit) : 0, draw_x, line_y, mpx, caret_h, palette, scale_x, scale_y, rclip, active_clip)
				} else {
					if focused && !composing && sel_start < sel_end && sel_end > line_start && sel_start <= line_end {
						hl_s := clamp(sel_start, line_start, line_end)
						hl_e := clamp(sel_end, line_start, line_end)
						// A selection continuing past the line shows its newline.
						newline_w: f32 = sel_end > line_end ? max(mpx * 0.35, 6) : 0
						editing_draw_selection(&h.font, r, committed[line_start:line_end], hl_s - line_start, hl_e - line_start, draw_x, line_y, mpx, caret_h, newline_w, palette, scale_x, scale_y, rclip)
					}

					line_text := committed[line_start:line_end]
					if len(line_text) > 0 {
						baseline := line_y + font_ascender_face(&h.font, mpx, {})
						if rclip.active && field_rounded_clip_regions(rclip, active_clip, c.int(math.floor((line_y - mpx * 0.5) * scale_y)), c.int(math.ceil((line_y + mpx * 1.5) * scale_y)), &round_clips) {
							for clip in round_clips {
								cl := clip
								_ = sdl.SetRenderClipRect(r, &cl)
								editing_draw_run(&h.font, r, line_text, draw_x, baseline, mpx, {}, palette.text, palette, sel_start - line_start, sel_end - line_start, scale_x, scale_y)
								spell_draw_line(h, line_text, line_start, spell_words, spell_typing, draw_x, baseline, mpx, scale_x, scale_y)
							}
							restore := active_clip
							_ = sdl.SetRenderClipRect(r, &restore)
						} else {
							editing_draw_run(&h.font, r, line_text, draw_x, baseline, mpx, {}, palette.text, palette, sel_start - line_start, sel_end - line_start, scale_x, scale_y)
							spell_draw_line(h, line_text, line_start, spell_words, spell_typing, draw_x, baseline, mpx, scale_x, scale_y)
						}
					}
				}
			}
		}

		if rel_nl < 0 {
			break
		}
		line_start = line_end + 1
		line_idx += 1
	}

	if focused && !h.caret_blink.hidden {
		caret_x, caret_y, _ := text_edit_caret_pos(&h.text_edit, &h.font, h.frame, bounds, committed, true)
		caret_rect := scale_frect(sdl.FRect{x = caret_x, y = caret_y - 3, w = TEXT_EDIT_CARET_WIDTH, h = caret_h}, scale_x, scale_y)
		field_fill_rect_clipped(r, caret_rect, palette.caret, rclip)
	}
}

host_clear_control_cstrs :: proc(h: ^Host) {
	if h == nil {
		return
	}
	for cstr in h.queued_control_cstrs {
		delete(cstr)
	}
	clear(&h.queued_control_cstrs)
}

push_sdl_preedit :: proc(h: ^Host, text: string) -> bool {
	cstr, err := strings.clone_to_cstring(text)
	if err != nil || cstr == nil {
		delete(cstr)
		return false
	}
	prev_len := len(h.queued_control_cstrs)
	_, append_err := append(&h.queued_control_cstrs, cstr)
	if append_err != nil || len(h.queued_control_cstrs) != prev_len + 1 {
		delete(cstr)
		return false
	}
	ev: sdl.Event
	ev.type = .TEXT_EDITING
	ev.edit.windowID = sdl.GetWindowID(h.window)
	ev.edit.text = cstr
	ev.edit.start = 0
	ev.edit.length = c.int(utf8.rune_count_in_string(text))
	if !sdl.PushEvent(&ev) {
		_ = pop(&h.queued_control_cstrs)
		delete(cstr)
		return false
	}
	return true
}

push_sdl_text_input :: proc(h: ^Host, text: string) -> bool {
	cstr, err := strings.clone_to_cstring(text)
	if err != nil || cstr == nil {
		delete(cstr)
		return false
	}
	prev_len := len(h.queued_control_cstrs)
	_, append_err := append(&h.queued_control_cstrs, cstr)
	if append_err != nil || len(h.queued_control_cstrs) != prev_len + 1 {
		delete(cstr)
		return false
	}
	ev: sdl.Event
	ev.type = .TEXT_INPUT
	ev.text.windowID = sdl.GetWindowID(h.window)
	ev.text.text = cstr
	if !sdl.PushEvent(&ev) {
		_ = pop(&h.queued_control_cstrs)
		delete(cstr)
		return false
	}
	return true
}
