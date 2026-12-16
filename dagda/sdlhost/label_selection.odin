package sdlhost

// Read-only label text selection and copy (#341).
//
// Apps opt individual read-only .Label elements into selection via
// App.selectable_text_targets (resolved per frame into
// Frame.selectable_text_targets, checked with dagda.text_selectable).
//
// Features:
//   - Single-label and cross-label drag selection in reading order
//     (frame.elements order over selectable read-only labels).
//   - Double-click word selection (UAX #29 segments via text_word_segments)
//     and triple-click paragraph selection, plus drag extension at those
//     granularities.
//   - Shift+click (same label or across labels) and Shift+Arrows / Home / End
//     / word chords after clicking a selectable label.
//   - Primary+C copy (joining multiple selected labels with "\n"), Primary+A
//     select all in the active label, and a context menu with Copy (standalone
//     with Copy + Select All, or prepended above an app Context_Menu).
//   - Uses the shared Styled_Text_Layout hit-test helper (text_hit.odin)
//     and palette selection colours (editing_field_palette / Palette.field_selection).
//   - Apps with no selectable_text_targets do zero per-frame work.

import "core:mem"
import "core:strings"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Label_Selection_Range is one selectable read-only label's selected UTF-8
// byte range [start, end) in reading order.
Label_Selection_Range :: struct {
	id:    dagda.Object_Id,
	start: int,
	end:   int,
}

// Label_Copy_Handler lets an app format the clipboard payload when the user
// copies a read-only label selection (Primary+C or context menu Copy), for
// example to copy selected Markdown blocks as Markdown source instead of plain
// text (#408). Allocate override_text with allocator; the host frees it after
// writing to the clipboard. Return handled = false to copy plain_text as usual.
Label_Copy_Handler :: #type proc(
	user_data: rawptr,
	ranges: []Label_Selection_Range,
	plain_text: string,
	allocator: mem.Allocator,
) -> (override_text: string, handled: bool)

// Label_Selection_Source supplies document-level reading order and text for a
// virtualized multi-block document (such as mdview.View, #408) so selection
// stays independent of which rows are currently materialized: Select All covers
// the whole document, drag selections survive scrolling, and copy includes
// unmaterialized blocks/cells in between. Leave zero-initialized when unused.
Label_Selection_Source :: struct {
	user_data: rawptr,
	index_of:  proc(user_data: rawptr, id: dagda.Object_Id) -> (doc_index: int, text_len: int, ok: bool),
	count:     proc(user_data: rawptr) -> int,
	item_at:   proc(user_data: rawptr, doc_index: int) -> (id: dagda.Object_Id, text: string, ok: bool),
}

// Label_Text_Pos is a UTF-8 byte offset on a grapheme boundary in one
// selectable read-only label.
@(private = "package")
Label_Text_Pos :: struct {
	id:     dagda.Object_Id,
	offset: int,
}

@(private = "package")
Label_Sel_Granularity :: enum u8 {
	Char,
	Word,
	Paragraph,
}

// Label_Sel_Range is an internal alias for Label_Selection_Range.
@(private = "package")
Label_Sel_Range :: Label_Selection_Range

@(private = "package")
Label_Sel_Menu_Kind :: enum u8 {
	Copy,
	Select_All,
}

@(private = "package")
Label_Sel_Menu_State :: struct {
	row_ids:   [2]dagda.Object_Id,
	row_kinds: [2]Label_Sel_Menu_Kind,
	row_count: int,
	target_id: dagda.Object_Id,
	items:     [dynamic]Menu_Item,
}

@(private = "package")
Label_Selection_State :: struct {
	active:      bool,
	anchor:      Label_Text_Pos,
	focus:       Label_Text_Pos,
	anchor_lo:   int, // initial word/paragraph bounds in anchor.id for drag extension
	anchor_hi:   int,
	granularity: Label_Sel_Granularity,
	dragging:    bool,
	has_pref_x:  bool,
	pref_x:      f32,
	menu:        Label_Sel_Menu_State,
}

@(private = "package")
label_sel_destroy :: proc(s: ^Label_Selection_State) {
	delete(s.menu.items)
	s^ = {}
}

@(private = "package")
label_sel_clear :: proc(s: ^Label_Selection_State) -> bool {
	changed := s.active || s.dragging
	menu := s.menu
	s^ = {menu = menu}
	return changed
}

@(private = "package")
label_sel_drag_end :: proc(s: ^Label_Selection_State) {
	s.dragging = false
}

// host_resolve_selectable_texts validates App.selectable_text_targets against
// the newly resolved frame, keeping only read-only Label elements present in
// the frame (excluding editable targets, window overlays, and curved text).
@(private = "package")
host_resolve_selectable_texts :: proc(h: ^Host) -> bool {
	clear(&h.selectable_text_targets)
	h.frame.selectable_text_targets = nil
	if len(h.app.selectable_text_targets) == 0 {
		return true
	}
	outer: for id in h.app.selectable_text_targets {
		for seen in h.selectable_text_targets {
			if seen == id {
				continue outer
			}
		}
		el, found := dagda.find(h.frame, id)
		if !found || el.kind != .Label || el.window_overlay {
			continue
		}
		if text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, id) {
			continue
		}
		if h.frame.has_canvas {
			for tp in h.app.text_paths {
				if tp.id == id && dagda.path_length(tp.path) > 0 {
					continue outer
				}
			}
		}
		prev_len := len(h.selectable_text_targets)
		cnt, err := append(&h.selectable_text_targets, id)
		if err != nil || cnt != 1 || len(h.selectable_text_targets) != prev_len + 1 {
			clear(&h.selectable_text_targets)
			return false
		}
	}
	h.frame.selectable_text_targets = h.selectable_text_targets[:]
	return true
}

@(private = "package")
label_sel_has_source :: proc(h: ^Host) -> bool {
	if h == nil {
		return false
	}
	s := h.app.label_selection_source
	return s.index_of != nil && s.count != nil && s.item_at != nil
}

@(private = "package")
label_sel_is_virtual_id :: proc(h: ^Host, id: dagda.Object_Id) -> bool {
	if !label_sel_has_source(h) {
		return false
	}
	s := h.app.label_selection_source
	_, _, ok := s.index_of(s.user_data, id)
	return ok
}

@(private = "file")
label_sel_virtual_endpoints :: proc(h: ^Host) -> (a_idx, f_idx: int, ok: bool) {
	if !label_sel_has_source(h) {
		return -1, -1, false
	}
	s := h.app.label_selection_source
	ai, _, aok := s.index_of(s.user_data, h.label_sel.anchor.id)
	if !aok {
		return -1, -1, false
	}
	fi, _, fok := s.index_of(s.user_data, h.label_sel.focus.id)
	if !fok {
		return -1, -1, false
	}
	return ai, fi, true
}

@(private = "file")
label_sel_virtual_text :: proc(h: ^Host, doc_idx: int) -> (text: string, ok: bool) {
	s := h.app.label_selection_source
	_, txt, found := s.item_at(s.user_data, doc_idx)
	return txt, found
}

@(private = "file")
label_sel_select_all_virtual :: proc(h: ^Host) -> bool {
	if !label_sel_has_source(h) {
		return false
	}
	s := h.app.label_selection_source
	n := s.count(s.user_data)
	if n <= 0 {
		return false
	}
	first_id, _, ok1 := s.item_at(s.user_data, 0)
	last_id, last_txt, ok2 := s.item_at(s.user_data, n - 1)
	if !ok1 || !ok2 {
		return false
	}
	h.label_sel.active = true
	h.label_sel.anchor = {id = first_id, offset = 0}
	h.label_sel.focus = {id = last_id, offset = len(last_txt)}
	h.label_sel.anchor_lo = 0
	h.label_sel.anchor_hi = 0
	h.label_sel.granularity = .Char
	h.label_sel.dragging = false
	h.label_sel.has_pref_x = false
	return true
}

// label_sel_reconcile clamps or clears an active read-only label selection
// after a frame rebuild. Does nothing when no label selection is active.
@(private = "package")
label_sel_reconcile :: proc(h: ^Host) {
	if !h.label_sel.active {
		return
	}
	if h.text_edit.focused {
		_ = label_sel_clear(&h.label_sel)
		return
	}
	// Document-level virtual selection survives scrolling even when anchor
	// and/or focus rows are currently unmaterialized.
	if a_idx, f_idx, is_virt := label_sel_virtual_endpoints(h); is_virt {
		a_txt: string
		if a_el, a_ok := dagda.find(h.frame, h.label_sel.anchor.id); a_ok {
			if !host_in_modal(h, a_el.info.id) {
				_ = label_sel_clear(&h.label_sel)
				return
			}
			a_txt = a_el.text
		} else if vt, vok := label_sel_virtual_text(h, a_idx); vok {
			a_txt = vt
		} else {
			_ = label_sel_clear(&h.label_sel)
			return
		}
		f_txt: string
		if f_el, f_ok := dagda.find(h.frame, h.label_sel.focus.id); f_ok {
			if !host_in_modal(h, f_el.info.id) {
				_ = label_sel_clear(&h.label_sel)
				return
			}
			f_txt = f_el.text
		} else if vt, vok := label_sel_virtual_text(h, f_idx); vok {
			f_txt = vt
		} else {
			_ = label_sel_clear(&h.label_sel)
			return
		}
		h.label_sel.anchor.offset = dagda.clamp_grapheme_boundary(a_txt, h.label_sel.anchor.offset)
		h.label_sel.focus.offset = dagda.clamp_grapheme_boundary(f_txt, h.label_sel.focus.offset)
		h.label_sel.anchor_lo = dagda.clamp_grapheme_boundary(a_txt, h.label_sel.anchor_lo)
		h.label_sel.anchor_hi = dagda.clamp_grapheme_boundary(a_txt, h.label_sel.anchor_hi)
		return
	}

	a_el, a_ok := dagda.find(h.frame, h.label_sel.anchor.id)
	f_el, f_ok := dagda.find(h.frame, h.label_sel.focus.id)
	if !a_ok || !f_ok ||
	   !dagda.text_selectable(h.frame, a_el.info.id) ||
	   !dagda.text_selectable(h.frame, f_el.info.id) ||
	   !host_in_modal(h, a_el.info.id) ||
	   !host_in_modal(h, f_el.info.id) {
		_ = label_sel_clear(&h.label_sel)
		return
	}
	h.label_sel.anchor.offset = dagda.clamp_grapheme_boundary(a_el.text, h.label_sel.anchor.offset)
	h.label_sel.focus.offset = dagda.clamp_grapheme_boundary(f_el.text, h.label_sel.focus.offset)
	h.label_sel.anchor_lo = dagda.clamp_grapheme_boundary(a_el.text, h.label_sel.anchor_lo)
	h.label_sel.anchor_hi = dagda.clamp_grapheme_boundary(a_el.text, h.label_sel.anchor_hi)
}

@(private = "file")
label_frame_index :: proc(frame: dagda.Frame, id: dagda.Object_Id) -> int {
	for el, i in frame.elements {
		if el.info.id == id {
			return i
		}
	}
	return -1
}

@(private = "file")
label_pos_compare_host :: proc(h: ^Host, a, b: Label_Text_Pos) -> int {
	if label_sel_has_source(h) {
		s := h.app.label_selection_source
		ia, _, oka := s.index_of(s.user_data, a.id)
		ib, _, okb := s.index_of(s.user_data, b.id)
		if oka && okb {
			if ia != ib {
				return ia < ib ? -1 : 1
			}
			if a.offset != b.offset {
				return a.offset < b.offset ? -1 : 1
			}
			return 0
		}
	}
	ia := label_frame_index(h.frame, a.id)
	ib := label_frame_index(h.frame, b.id)
	if ia != ib {
		return ia < ib ? -1 : 1
	}
	if a.offset != b.offset {
		return a.offset < b.offset ? -1 : 1
	}
	return 0
}

@(private = "file")
label_sel_ordered_ex :: proc(h: ^Host) -> (lo, hi: Label_Text_Pos, lo_idx, hi_idx: int, is_virtual: bool, ok: bool) {
	if h == nil || !h.label_sel.active {
		return {}, {}, -1, -1, false, false
	}
	if ia, if_, virt := label_sel_virtual_endpoints(h); virt {
		if ia < if_ || (ia == if_ && h.label_sel.anchor.offset <= h.label_sel.focus.offset) {
			return h.label_sel.anchor, h.label_sel.focus, ia, if_, true, true
		}
		return h.label_sel.focus, h.label_sel.anchor, if_, ia, true, true
	}
	ia := label_frame_index(h.frame, h.label_sel.anchor.id)
	if_ := label_frame_index(h.frame, h.label_sel.focus.id)
	if ia < 0 || if_ < 0 {
		return {}, {}, -1, -1, false, false
	}
	if ia < if_ || (ia == if_ && h.label_sel.anchor.offset <= h.label_sel.focus.offset) {
		return h.label_sel.anchor, h.label_sel.focus, ia, if_, false, true
	}
	return h.label_sel.focus, h.label_sel.anchor, if_, ia, false, true
}

// label_sel_ordered returns the normalized (start, end) endpoints in reading
// order along with their indices (in document order when virtual, else in
// frame.elements).
@(private = "package")
label_sel_ordered :: proc(h: ^Host) -> (lo, hi: Label_Text_Pos, lo_idx, hi_idx: int, ok: bool) {
	lo, hi, lo_idx, hi_idx, _, ok = label_sel_ordered_ex(h)
	return
}

// label_sel_has_selection reports whether a non-empty read-only label
// selection is active.
@(private = "package")
label_sel_has_selection :: proc(h: ^Host) -> bool {
	lo, hi, _, _, _, ok := label_sel_ordered_ex(h)
	if !ok {
		return false
	}
	return lo.id != hi.id || lo.offset < hi.offset
}

// label_sel_range_for returns the selected UTF-8 byte range [start, end) of
// label id in the current frame, or (0, 0, false) if id is not selectable or
// has no selected text.
@(private = "package")
label_sel_range_for :: proc(h: ^Host, id: dagda.Object_Id) -> (start, end: int, has_sel: bool) {
	if h == nil || !h.label_sel.active || !dagda.text_selectable(h.frame, id) {
		return 0, 0, false
	}
	lo, hi, lo_idx, hi_idx, is_virtual, ok := label_sel_ordered_ex(h)
	if !ok || (lo.id == hi.id && lo.offset >= hi.offset) {
		return 0, 0, false
	}
	if !host_in_modal(h, id) {
		return 0, 0, false
	}
	idx: int
	el: dagda.Resolved_Element
	if is_virtual {
		s := h.app.label_selection_source
		doc_idx, _, in_src := s.index_of(s.user_data, id)
		if !in_src || doc_idx < lo_idx || doc_idx > hi_idx {
			return 0, 0, false
		}
		found: bool
		el, found = dagda.find(h.frame, id)
		if !found {
			return 0, 0, false
		}
		idx = doc_idx
	} else {
		idx = label_frame_index(h.frame, id)
		if idx < lo_idx || idx > hi_idx {
			return 0, 0, false
		}
		el = h.frame.elements[idx]
	}
	n := len(el.text)
	switch {
	case idx == lo_idx && idx == hi_idx:
		start = clamp(lo.offset, 0, n)
		end = clamp(hi.offset, start, n)
	case idx == lo_idx:
		start = clamp(lo.offset, 0, n)
		end = n
	case idx == hi_idx:
		start = 0
		end = clamp(hi.offset, 0, n)
	case:
		start = 0
		end = n
	}
	return start, end, start < end
}

// label_sel_ranges appends one Label_Sel_Range per selectable label covered by
// the current selection in reading order (including unmaterialized items when
// a Label_Selection_Source is active).
@(private = "package")
label_sel_ranges :: proc(h: ^Host, out: ^[dynamic]Label_Sel_Range) {
	clear(out)
	lo, hi, lo_idx, hi_idx, is_virtual, ok := label_sel_ordered_ex(h)
	if !ok || (lo.id == hi.id && lo.offset >= hi.offset) {
		return
	}
	if is_virtual {
		src := h.app.label_selection_source
		for i in lo_idx ..= hi_idx {
			id, txt, found := src.item_at(src.user_data, i)
			if !found {
				continue
			}
			n := len(txt)
			s, e: int
			switch {
			case i == lo_idx && i == hi_idx:
				s = clamp(lo.offset, 0, n)
				e = clamp(hi.offset, s, n)
			case i == lo_idx:
				s = clamp(lo.offset, 0, n)
				e = n
			case i == hi_idx:
				s = 0
				e = clamp(hi.offset, 0, n)
			case:
				s = 0
				e = n
			}
			append(out, Label_Sel_Range{id = id, start = s, end = e})
		}
		return
	}
	for i in lo_idx ..= hi_idx {
		el := h.frame.elements[i]
		if !dagda.text_selectable(h.frame, el.info.id) || !host_in_modal(h, el.info.id) {
			continue
		}
		n := len(el.text)
		s, e: int
		switch {
		case i == lo_idx && i == hi_idx:
			s = clamp(lo.offset, 0, n)
			e = clamp(hi.offset, s, n)
		case i == lo_idx:
			s = clamp(lo.offset, 0, n)
			e = n
		case i == hi_idx:
			s = 0
			e = clamp(hi.offset, 0, n)
		case:
			s = 0
			e = n
		}
		append(out, Label_Sel_Range{id = el.info.id, start = s, end = e})
	}
}

// label_sel_selected_text builds the copied string for the active read-only
// label selection, joining multiple labels in reading order with "\n".
// Caller owns the returned string (free with delete(text, allocator)).
@(private = "package")
label_sel_selected_text :: proc(h: ^Host, allocator := context.allocator) -> (text: string, ok: bool) {
	lo, hi, lo_idx, hi_idx, is_virtual, has_ord := label_sel_ordered_ex(h)
	if !has_ord || (lo.id == hi.id && lo.offset >= hi.offset) {
		return "", false
	}
	b: strings.Builder
	strings.builder_init(&b, allocator)
	first := true
	if is_virtual {
		src := h.app.label_selection_source
		for i in lo_idx ..= hi_idx {
			_, txt, found := src.item_at(src.user_data, i)
			if !found {
				continue
			}
			n := len(txt)
			s, e: int
			switch {
			case i == lo_idx && i == hi_idx:
				s = clamp(lo.offset, 0, n)
				e = clamp(hi.offset, s, n)
			case i == lo_idx:
				s = clamp(lo.offset, 0, n)
				e = n
			case i == hi_idx:
				s = 0
				e = clamp(hi.offset, 0, n)
			case:
				s = 0
				e = n
			}
			if !first {
				strings.write_byte(&b, '\n')
			}
			first = false
			if s < e {
				strings.write_string(&b, txt[s:e])
			}
		}
		if first {
			strings.builder_destroy(&b)
			return "", false
		}
		return strings.to_string(b), true
	}
	for i in lo_idx ..= hi_idx {
		el := h.frame.elements[i]
		if !dagda.text_selectable(h.frame, el.info.id) || !host_in_modal(h, el.info.id) {
			continue
		}
		n := len(el.text)
		s, e: int
		switch {
		case i == lo_idx && i == hi_idx:
			s = clamp(lo.offset, 0, n)
			e = clamp(hi.offset, s, n)
		case i == lo_idx:
			s = clamp(lo.offset, 0, n)
			e = n
		case i == hi_idx:
			s = 0
			e = clamp(hi.offset, 0, n)
		case:
			s = 0
			e = n
		}
		if !first {
			strings.write_byte(&b, '\n')
		}
		first = false
		if s < e {
			strings.write_string(&b, el.text[s:e])
		}
	}
	if first {
		strings.builder_destroy(&b)
		return "", false
	}
	return strings.to_string(b), true
}

@(private = "package")
label_sel_copy_to_clipboard :: proc(h: ^Host) -> bool {
	text, ok := label_sel_selected_text(h)
	if !ok {
		return false
	}
	defer delete(text)
	if len(text) == 0 {
		return false
	}
	if h.app.on_label_copy != nil {
		ranges := make([dynamic]Label_Selection_Range, 0, 8)
		defer delete(ranges)
		label_sel_ranges(h, &ranges)
		if override_text, handled := h.app.on_label_copy(h.app.user_data, ranges[:], text, context.allocator); handled {
			defer delete(override_text)
			if len(override_text) == 0 {
				return false
			}
			return clipboard_set(h.clipboard, override_text)
		}
	}
	return clipboard_set(h.clipboard, text)
}

// current_label_selection fills out with the active read-only label selection
// ranges in reading order and returns true when a non-empty selection is active.
// Permitted on the host thread during host callbacks (App.handle, App.on_key,
// App.on_action, etc.).
current_label_selection :: proc(out: ^[dynamic]Label_Selection_Range) -> bool {
	if out != nil {
		clear(out)
	}
	if dispatch_host == nil || dispatch_in_builder || out == nil {
		return false
	}
	if !label_sel_has_selection(dispatch_host) {
		return false
	}
	label_sel_ranges(dispatch_host, out)
	return len(out) > 0
}

// request_label_selection sets the read-only label selection across one or
// multiple selectable labels in the current frame (for example Select All
// across a multi-block Markdown document). Permitted on the host thread during
// host callbacks (not inside App.view or App.canvas builders).
request_label_selection :: proc(
	anchor_id: dagda.Object_Id,
	anchor_offset: int,
	focus_id: dagda.Object_Id,
	focus_offset: int,
) -> bool {
	if dispatch_host == nil || dispatch_in_builder {
		return false
	}
	return host_apply_label_selection(dispatch_host, anchor_id, anchor_offset, focus_id, focus_offset) == .Ok
}

// --- Word and paragraph ranges -----------------------------------------------

// label_word_range returns the UAX #29 word segment [lo, hi) containing
// byte_pos on its hard-break line.
@(private = "package")
label_word_range :: proc(text: string, byte_pos: int) -> (lo, hi: int) {
	if len(text) == 0 {
		return 0, 0
	}
	pos := clamp(byte_pos, 0, len(text))
	ls := dagda.line_start_offset(text, pos)
	le := dagda.line_end_offset(text, pos)
	if ls >= le {
		return ls, le
	}
	if pos >= le {
		pos = dagda.prev_grapheme_boundary(text, le)
	}
	segs := make([dynamic]Word_Segment, 0, 32)
	defer delete(segs)
	if text_word_segments(text[ls:le], ls, &segs) {
		for s in segs {
			if s.start <= pos && pos < s.end {
				return s.start, s.end
			}
		}
	}
	return pos, dagda.next_grapheme_boundary(text, pos)
}

// label_paragraph_range returns the hard-break paragraph [lo, hi) containing
// byte_pos (excluding any '\n' separator).
@(private = "package")
label_paragraph_range :: proc(text: string, byte_pos: int) -> (lo, hi: int) {
	if len(text) == 0 {
		return 0, 0
	}
	pos := clamp(byte_pos, 0, len(text))
	return dagda.line_start_offset(text, pos), dagda.line_end_offset(text, pos)
}

// --- Pointer press, drag, and cross-label target resolution ------------------

// label_sel_press handles a left mouse press inside a selectable read-only
// label. Supports single-click, Shift+click (including across labels),
// double-click word selection, and triple-click paragraph selection.
@(private = "package")
label_sel_press :: proc(h: ^Host, id: dagda.Object_Id, x, y: f32, clicks: u8, shift: bool) -> bool {
	if !dagda.text_selectable(h.frame, id) {
		return false
	}
	el, found := dagda.find(h.frame, id)
	if !found {
		return false
	}
	_, scale_y := host_render_scale(h)
	th, ok := text_hit_test_element(&h.font, h.frame, el, x, y, scale_y = scale_y)
	if !ok {
		th = {offset = 0, char_offset = 0, run_index = -1, line_index = -1}
	}
	h.label_sel.has_pref_x = false
	eff_clicks := clicks > 0 ? clicks : 1
	// 1 -> char, 2 -> word, 3 -> paragraph (4 -> char, 5 -> word, 6 -> paragraph)
	switch (eff_clicks - 1) % 3 {
	case 0:
		if shift && h.label_sel.active {
			h.label_sel.focus = {id = id, offset = th.offset}
			h.label_sel.granularity = .Char
			h.label_sel.dragging = true
		} else {
			h.label_sel.active = true
			h.label_sel.anchor = {id = id, offset = th.offset}
			h.label_sel.focus = {id = id, offset = th.offset}
			h.label_sel.anchor_lo = th.offset
			h.label_sel.anchor_hi = th.offset
			h.label_sel.granularity = .Char
			h.label_sel.dragging = true
		}
	case 1:
		pos := th.inside_run ? th.char_offset : th.offset
		w_lo, w_hi := label_word_range(el.text, pos)
		h.label_sel.active = true
		h.label_sel.anchor = {id = id, offset = w_lo}
		h.label_sel.focus = {id = id, offset = w_hi}
		h.label_sel.anchor_lo = w_lo
		h.label_sel.anchor_hi = w_hi
		h.label_sel.granularity = .Word
		h.label_sel.dragging = true
	case 2:
		pos := th.inside_run ? th.char_offset : th.offset
		p_lo, p_hi := label_paragraph_range(el.text, pos)
		h.label_sel.active = true
		h.label_sel.anchor = {id = id, offset = p_lo}
		h.label_sel.focus = {id = id, offset = p_hi}
		h.label_sel.anchor_lo = p_lo
		h.label_sel.anchor_hi = p_hi
		h.label_sel.granularity = .Paragraph
		h.label_sel.dragging = true
	}
	return true
}

@(private = "file")
horiz_dist_to_rect :: proc(r: dagda.Rect, x: f32) -> f32 {
	if x < r.x {
		return r.x - x
	}
	if x > r.x + r.width {
		return x - (r.x + r.width)
	}
	return 0
}

// label_sel_hit_for_drag maps a window pointer position during a drag gesture
// to a selectable read-only label and Text_Hit, handling direct hits, side
// margins, above/below-all clamping, and vertical gaps between adjacent labels.
@(private = "file")
label_sel_hit_for_drag :: proc(h: ^Host, x, y: f32) -> (target_id: dagda.Object_Id, hit: Text_Hit, ok: bool) {
	p := dagda.Point{x = x, y = y}
	if hit_id, got := dagda.hit_test(h.frame, p); got && dagda.text_selectable(h.frame, hit_id) && host_in_modal(h, hit_id) {
		if el, found := dagda.find(h.frame, hit_id); found {
			_, scale_y := host_render_scale(h)
			th, th_ok := text_hit_test_element(&h.font, h.frame, el, x, y, scale_y = scale_y)
			if !th_ok {
				th = {offset = 0, char_offset = 0, run_index = -1, line_index = -1}
			}
			return hit_id, th, true
		}
	}

	// Check selectable labels whose vertical band contains y (e.g. pointer in
	// left/right margin beside a label).
	band_idx := -1
	band_dist := max(f32)
	above_idx := -1
	above_bottom := -max(f32)
	above_hdist := max(f32)
	below_idx := -1
	below_top := max(f32)
	below_hdist := max(f32)

	for el, i in h.frame.elements {
		if !dagda.text_selectable(h.frame, el.info.id) || !host_in_modal(h, el.info.id) {
			continue
		}
		b := el.bounds
		if b.width <= 0 || b.height <= 0 {
			continue
		}
		hd := horiz_dist_to_rect(b, x)
		if y >= b.y && y < b.y + b.height {
			if hd < band_dist {
				band_dist = hd
				band_idx = i
			}
			continue
		}
		bottom := b.y + b.height
		if bottom <= y {
			if bottom > above_bottom || (bottom == above_bottom && hd < above_hdist) {
				above_bottom = bottom
				above_hdist = hd
				above_idx = i
			}
		} else if b.y > y {
			if b.y < below_top || (b.y == below_top && hd < below_hdist) {
				below_top = b.y
				below_hdist = hd
				below_idx = i
			}
		}
	}

	if band_idx >= 0 {
		el := h.frame.elements[band_idx]
		_, scale_y := host_render_scale(h)
		th, th_ok := text_hit_test_element(&h.font, h.frame, el, x, y, scale_y = scale_y)
		if !th_ok {
			th = {offset = 0, char_offset = 0, run_index = -1, line_index = -1}
		}
		return el.info.id, th, true
	}
	if above_idx < 0 && below_idx < 0 {
		return 0, {}, false
	}
	if above_idx < 0 {
		el := h.frame.elements[below_idx]
		return el.info.id, {offset = 0, char_offset = 0, run_index = -1, line_index = 0}, true
	}
	if below_idx < 0 {
		el := h.frame.elements[above_idx]
		n := len(el.text)
		return el.info.id, {offset = n, char_offset = n, run_index = -1, line_index = -1}, true
	}
	// Pointer is in the vertical gap between above_idx and below_idx.
	anchor_le_above := false
	if label_sel_has_source(h) {
		src := h.app.label_selection_source
		ai, _, oka := src.index_of(src.user_data, h.label_sel.anchor.id)
		bi, _, okb := src.index_of(src.user_data, h.frame.elements[above_idx].info.id)
		if oka && okb {
			anchor_le_above = ai <= bi
		} else {
			anchor_le_above = label_frame_index(h.frame, h.label_sel.anchor.id) <= above_idx
		}
	} else {
		anchor_le_above = label_frame_index(h.frame, h.label_sel.anchor.id) <= above_idx
	}
	if anchor_le_above {
		el := h.frame.elements[above_idx]
		n := len(el.text)
		return el.info.id, {offset = n, char_offset = n, run_index = -1, line_index = -1}, true
	}
	el := h.frame.elements[below_idx]
	return el.info.id, {offset = 0, char_offset = 0, run_index = -1, line_index = 0}, true
}

@(private = "package")
label_sel_drag_move :: proc(h: ^Host, x, y: f32) -> bool {
	if !h.label_sel.active || !h.label_sel.dragging {
		return false
	}
	target_id, th, ok := label_sel_hit_for_drag(h, x, y)
	if !ok {
		return false
	}
	target_el, found := dagda.find(h.frame, target_id)
	if !found {
		return false
	}
	h.label_sel.has_pref_x = false
	prev_anchor := h.label_sel.anchor
	prev_focus := h.label_sel.focus

	switch h.label_sel.granularity {
	case .Char:
		h.label_sel.focus = {id = target_id, offset = th.offset}
	case .Word, .Paragraph:
		pos := th.inside_run ? th.char_offset : th.offset
		r_lo, r_hi: int
		if h.label_sel.granularity == .Word {
			r_lo, r_hi = label_word_range(target_el.text, pos)
		} else {
			r_lo, r_hi = label_paragraph_range(target_el.text, pos)
		}
		anchor_id := h.label_sel.anchor.id
		origin_lo := Label_Text_Pos{id = anchor_id, offset = h.label_sel.anchor_lo}
		target_lo := Label_Text_Pos{id = target_id, offset = r_lo}
		if label_pos_compare_host(h, target_lo, origin_lo) < 0 {
			h.label_sel.anchor = {id = anchor_id, offset = h.label_sel.anchor_hi}
			h.label_sel.focus = {id = target_id, offset = r_lo}
		} else {
			h.label_sel.anchor = {id = anchor_id, offset = h.label_sel.anchor_lo}
			h.label_sel.focus = {id = target_id, offset = r_hi}
		}
	}
	return h.label_sel.anchor != prev_anchor || h.label_sel.focus != prev_focus
}

// --- Keyboard navigation & copy ----------------------------------------------

@(private = "file")
label_adjacent_selectable :: proc(h: ^Host, id: dagda.Object_Id, dir: int) -> (el: dagda.Resolved_Element, ok: bool) {
	idx := label_frame_index(h.frame, id)
	if idx < 0 {
		return {}, false
	}
	for i := idx + dir; i >= 0 && i < len(h.frame.elements); i += dir {
		cand := h.frame.elements[i]
		if dagda.text_selectable(h.frame, cand.info.id) && host_in_modal(h, cand.info.id) {
			return cand, true
		}
	}
	return {}, false
}

@(private = "file")
label_sel_step_horizontal :: proc(h: ^Host, el: dagda.Resolved_Element, dir: int) {
	cur := clamp(h.label_sel.focus.offset, 0, len(el.text))
	next := cur
	moved := false
	if h.app.text_caret_movement != .Logical && h.font.loaded {
		style := dagda.label_style_of(h.frame, el.info.id)
		_, scale_y := host_render_scale(h)
		layout := label_build_styled_layout(&h.font, h.frame, el, style, LABEL_TEXT_COLOR, scale_y = scale_y)
		defer styled_text_layout_destroy(&layout)
		if vn, ok := styled_layout_visual_move(&layout, &h.font, cur, dir); ok {
			next = vn
			moved = next != cur
		}
	}
	if !moved {
		next = dir < 0 ? dagda.prev_grapheme_boundary(el.text, cur) : dagda.next_grapheme_boundary(el.text, cur)
	}
	if next != cur {
		h.label_sel.focus.offset = next
		return
	}
	// At the boundary of this label: cross into the adjacent selectable label.
	if adj, has_adj := label_adjacent_selectable(h, el.info.id, dir); has_adj {
		h.label_sel.focus = {id = adj.info.id, offset = dir < 0 ? len(adj.text) : 0}
	}
}

@(private = "file")
label_sel_step_word :: proc(h: ^Host, el: dagda.Resolved_Element, dir: int) {
	cur := clamp(h.label_sel.focus.offset, 0, len(el.text))
	next := dir < 0 ? text_prev_word_start(el.text, cur) : text_next_word_end(el.text, cur)
	if next != cur {
		h.label_sel.focus.offset = next
		return
	}
	if adj, has_adj := label_adjacent_selectable(h, el.info.id, dir); has_adj {
		start_off := dir < 0 ? len(adj.text) : 0
		adj_next := dir < 0 ? text_prev_word_start(adj.text, start_off) : text_next_word_end(adj.text, start_off)
		h.label_sel.focus = {id = adj.info.id, offset = adj_next}
	}
}

@(private = "file")
label_sel_step_vertical :: proc(h: ^Host, el: dagda.Resolved_Element, dir: int) {
	if !h.font.loaded {
		h.label_sel.focus.offset = dir < 0 ? 0 : len(el.text)
		return
	}
	style := dagda.label_style_of(h.frame, el.info.id)
	_, scale_y := host_render_scale(h)
	layout := label_build_styled_layout(&h.font, h.frame, el, style, LABEL_TEXT_COLOR, scale_y = scale_y)
	defer styled_text_layout_destroy(&layout)
	if len(layout.lines) == 0 {
		return
	}
	cur := clamp(h.label_sel.focus.offset, 0, len(el.text))
	cx, _, _, _, li := styled_layout_caret(&layout, &h.font, cur)
	if !h.label_sel.has_pref_x {
		h.label_sel.pref_x = layout.text_x + cx
		h.label_sel.has_pref_x = true
	}
	next_li := li + dir
	if next_li >= 0 && next_li < len(layout.lines) {
		th := styled_layout_hit_test_line_detail(&layout, &h.font, next_li, h.label_sel.pref_x - layout.text_x)
		h.label_sel.focus.offset = th.offset
		return
	}
	if adj, has_adj := label_adjacent_selectable(h, el.info.id, dir); has_adj {
		adj_style := dagda.label_style_of(h.frame, adj.info.id)
		adj_layout := label_build_styled_layout(&h.font, h.frame, adj, adj_style, LABEL_TEXT_COLOR, scale_y = scale_y)
		defer styled_text_layout_destroy(&adj_layout)
		if len(adj_layout.lines) > 0 {
			adj_li := dir < 0 ? len(adj_layout.lines) - 1 : 0
			th := styled_layout_hit_test_line_detail(&adj_layout, &h.font, adj_li, h.label_sel.pref_x - adj_layout.text_x)
			h.label_sel.focus = {id = adj.info.id, offset = th.offset}
			return
		}
		h.label_sel.focus = {id = adj.info.id, offset = dir < 0 ? len(adj.text) : 0}
		return
	}
	h.label_sel.focus.offset = dir < 0 ? 0 : len(el.text)
}

// label_sel_handle_key_event handles keyboard selection extension (Shift+arrows,
// Shift+Home/End, Shift+word/paragraph chords), Primary+C copy, and Primary+A
// select-all while a selectable read-only label is active and no editable field
// has focus.
@(private = "package")
label_sel_handle_key_event :: proc(h: ^Host, ev: ^sdl.Event) -> (consumed: bool, needs_redraw: bool) {
	if h.text_edit.focused || ev.type != .KEY_DOWN {
		return false, false
	}

	key := ev.key.key
	mod := ev.key.mod
	shift := (mod & sdl.KMOD_SHIFT) != {}
	ctrl := has_primary_modifier(mod)
	alt_or_gui := (mod & (sdl.KMOD_ALT | non_primary_modifier())) != {}

	// Document-level Primary+A selects the entire virtual document even if no
	// label has been clicked yet or the current focus scrolled offscreen.
	if ctrl && !shift && !alt_or_gui && key == sdl.K_A {
		if label_sel_has_source(h) && (!h.label_sel.active || label_sel_is_virtual_id(h, h.label_sel.focus.id)) {
			if label_sel_select_all_virtual(h) {
				return true, true
			}
		}
	}

	if !h.label_sel.active {
		return false, false
	}

	// Primary+C works even when anchor/focus scrolled out of the current viewport.
	if ctrl && !shift && !alt_or_gui && key == sdl.K_C {
		if label_sel_has_selection(h) {
			_ = label_sel_copy_to_clipboard(h)
			return true, false
		}
		return false, false
	}

	el, found := dagda.find(h.frame, h.label_sel.focus.id)
	if !found || !dagda.text_selectable(h.frame, el.info.id) {
		if label_sel_is_virtual_id(h, h.label_sel.focus.id) {
			return false, false
		}
		_ = label_sel_clear(&h.label_sel)
		return false, true
	}

	if ctrl && !shift && !alt_or_gui && key == sdl.K_A {
		h.label_sel.anchor = {id = el.info.id, offset = 0}
		h.label_sel.focus = {id = el.info.id, offset = len(el.text)}
		h.label_sel.granularity = .Char
		h.label_sel.has_pref_x = false
		return true, true
	}

	if cmd, extend := text_edit_chord_command(key, mod); cmd != .None && extend {
		prev := h.label_sel.focus
		switch cmd {
		case .Word_Left:
			h.label_sel.has_pref_x = false
			label_sel_step_word(h, el, -1)
		case .Word_Right:
			h.label_sel.has_pref_x = false
			label_sel_step_word(h, el, 1)
		case .Text_Start:
			h.label_sel.has_pref_x = false
			h.label_sel.focus.offset = 0
		case .Text_End:
			h.label_sel.has_pref_x = false
			h.label_sel.focus.offset = len(el.text)
		case .Paragraph_Backward:
			h.label_sel.has_pref_x = false
			h.label_sel.focus.offset = dagda.line_start_offset(el.text, h.label_sel.focus.offset)
		case .Paragraph_Forward:
			h.label_sel.has_pref_x = false
			h.label_sel.focus.offset = dagda.line_end_offset(el.text, h.label_sel.focus.offset)
		case .None, .Delete_Word_Backward, .Delete_Word_Forward:
			return false, false
		}
		h.label_sel.granularity = .Char
		return true, h.label_sel.focus != prev
	}

	if shift && !ctrl && !alt_or_gui {
		prev := h.label_sel.focus
		switch key {
		case sdl.K_LEFT:
			h.label_sel.has_pref_x = false
			label_sel_step_horizontal(h, el, -1)
			h.label_sel.granularity = .Char
			return true, h.label_sel.focus != prev
		case sdl.K_RIGHT:
			h.label_sel.has_pref_x = false
			label_sel_step_horizontal(h, el, 1)
			h.label_sel.granularity = .Char
			return true, h.label_sel.focus != prev
		case sdl.K_UP:
			label_sel_step_vertical(h, el, -1)
			h.label_sel.granularity = .Char
			return true, h.label_sel.focus != prev
		case sdl.K_DOWN:
			label_sel_step_vertical(h, el, 1)
			h.label_sel.granularity = .Char
			return true, h.label_sel.focus != prev
		case sdl.K_HOME, sdl.K_END:
			h.label_sel.has_pref_x = false
			if h.font.loaded {
				style := dagda.label_style_of(h.frame, el.info.id)
				_, scale_y := host_render_scale(h)
				layout := label_build_styled_layout(&h.font, h.frame, el, style, LABEL_TEXT_COLOR, scale_y = scale_y)
				defer styled_text_layout_destroy(&layout)
				if len(layout.lines) > 0 {
					_, _, _, _, li := styled_layout_caret(&layout, &h.font, h.label_sel.focus.offset)
					ln := layout.lines[li]
					if key == sdl.K_HOME {
						h.label_sel.focus.offset = ln.byte_start
					} else if ln.soft_end && ln.byte_end > ln.byte_start {
						h.label_sel.focus.offset = dagda.prev_grapheme_boundary(el.text, ln.byte_end)
					} else {
						h.label_sel.focus.offset = ln.byte_end
					}
				}
			} else {
				h.label_sel.focus.offset = key == sdl.K_HOME ? dagda.line_start_offset(el.text, h.label_sel.focus.offset) : dagda.line_end_offset(el.text, h.label_sel.focus.offset)
			}
			h.label_sel.granularity = .Char
			return true, h.label_sel.focus != prev
		}
	}

	return false, false
}

// --- Context menu (Copy / Select All) ----------------------------------------

@(private = "package")
LABEL_SEL_MENU_ROLES := [Label_Sel_Menu_Kind]string{
	.Copy       = "label.copy",
	.Select_All = "label.select_all",
}

@(private = "package")
LABEL_SEL_MENU_TEXTS := [Label_Sel_Menu_Kind]string{
	.Copy       = "Copy",
	.Select_All = "Select All",
}

@(private = "package")
label_sel_menu_active :: proc(h: ^Host) -> bool {
	return h.menu.kind == .Context && h.menu.label_sel_rows > 0
}

@(private = "package")
label_sel_menu_row :: proc(h: ^Host, id: dagda.Object_Id) -> int {
	if !label_sel_menu_active(h) {
		return -1
	}
	m := &h.label_sel.menu
	for i in 0 ..< min(h.menu.label_sel_rows, m.row_count) {
		if m.row_ids[i] == id {
			return i
		}
	}
	return -1
}

@(private = "package")
label_sel_menu_clear :: proc(h: ^Host) {
	h.menu.label_sel_rows = 0
	h.label_sel.menu.row_count = 0
	h.label_sel.menu.row_ids = {}
	h.label_sel.menu.target_id = 0
	clear(&h.label_sel.menu.items)
}

@(private = "package")
label_sel_menu_set_row_id :: proc(h: ^Host, row_idx: int, id: dagda.Object_Id) {
	if row_idx < 0 || row_idx >= h.label_sel.menu.row_count {
		return
	}
	h.label_sel.menu.row_ids[row_idx] = id
	if row_idx < len(h.label_sel.menu.items) {
		h.label_sel.menu.items[row_idx].info.id = id
	}
}

// label_sel_menu_build_items builds level 0 of the context menu for a
// selectable read-only label: Copy (and Select All when standalone), followed
// by any app-defined Context_Menu items for that label.
@(private = "package")
label_sel_menu_build_items :: proc(h: ^Host) -> bool {
	m := &h.label_sel.menu
	ctx := menu_active_context_items(h)
	clear(&m.items)
	want := m.row_count + len(ctx)
	if err := reserve(&m.items, want); err != nil || cap(m.items) < want {
		return false
	}
	has_sel := label_sel_has_selection(h)
	has_text := false
	if el, found := dagda.find(h.frame, m.target_id); found {
		has_text = len(el.text) > 0
	}
	for i in 0 ..< m.row_count {
		kind := m.row_kinds[i]
		enabled := kind == .Copy ? has_sel : has_text
		_, _ = append(&m.items, Menu_Item{
			info    = {id = m.row_ids[i], role = LABEL_SEL_MENU_ROLES[kind]},
			text    = LABEL_SEL_MENU_TEXTS[kind],
			enabled = enabled,
		})
	}
	for item in ctx {
		_, _ = append(&m.items, item)
	}
	return len(m.items) == want
}

@(private = "file")
label_sel_menu_open :: proc(h: ^Host, id: dagda.Object_Id, anchor: dagda.Point, highlight_first: bool) -> bool {
	if !dagda.text_selectable(h.frame, id) {
		return false
	}
	if _, found := dagda.find(h.frame, id); !found {
		return false
	}
	_ = control_popup_close(h)
	_ = menu_close(h)

	ctx_idx := menu_find_context(h.app.context_menus, id)
	m := &h.label_sel.menu
	m.target_id = id
	m.row_ids = {}
	if ctx_idx >= 0 {
		m.row_count = 1
		m.row_kinds[0] = .Copy
	} else {
		m.row_count = 2
		m.row_kinds[0] = .Copy
		m.row_kinds[1] = .Select_All
	}

	h.menu.kind = .Context
	h.menu.depth = 0
	h.menu.context_index = ctx_idx
	h.menu.context_id = id
	h.menu.anchor = anchor
	h.menu.opened_by_keyboard = highlight_first
	h.menu.label_sel_rows = m.row_count

	if !label_sel_menu_build_items(h) {
		_ = menu_close(h)
		return false
	}
	host_sync_driver_frame(h) // assigns unique synthetic row_ids
	items := menu_active_items(h)
	menu_set_highlight(h, items, highlight_first ? menu_first_enabled(items) : -1)
	h.needs_redraw = true
	return true
}

// label_sel_menu_choose executes a host-owned row (Copy or Select All) of the
// open label context menu and closes the menu.
@(private = "package")
label_sel_menu_choose :: proc(h: ^Host, row_idx: int) -> bool {
	if !label_sel_menu_active(h) || row_idx < 0 || row_idx >= h.label_sel.menu.row_count {
		return false
	}
	kind := h.label_sel.menu.row_kinds[row_idx]
	target_id := h.label_sel.menu.target_id
	_ = menu_close(h)
	switch kind {
	case .Copy:
		return label_sel_copy_to_clipboard(h)
	case .Select_All:
		if label_sel_is_virtual_id(h, target_id) {
			if h.text_edit.focused {
				_ = text_edit_blur(&h.text_edit, h.ime_window)
			}
			_ = focus_clear(&h.focus)
			if label_sel_select_all_virtual(h) {
				h.needs_redraw = true
				a11y_sync(h)
				return true
			}
		}
		if el, found := dagda.find(h.frame, target_id); found && dagda.text_selectable(h.frame, target_id) && len(el.text) > 0 {
			if h.text_edit.focused {
				_ = text_edit_blur(&h.text_edit, h.ime_window)
			}
			_ = focus_clear(&h.focus)
			h.label_sel.active = true
			h.label_sel.anchor = {id = target_id, offset = 0}
			h.label_sel.focus = {id = target_id, offset = len(el.text)}
			h.label_sel.granularity = .Char
			h.label_sel.dragging = false
			h.label_sel.has_pref_x = false
			h.needs_redraw = true
			a11y_sync(h)
			return true
		}
	}
	return false
}

// label_sel_menu_driver_choose intercepts driver invoke activate on a
// label-selection context menu row (Copy / Select All).
@(private = "package")
label_sel_menu_driver_choose :: proc(h: ^Host, id: dagda.Object_Id) -> (handled: bool, accepted: bool) {
	row := label_sel_menu_row(h, id)
	if row < 0 {
		return false, false
	}
	return true, label_sel_menu_choose(h, row)
}

// label_sel_menu_handle_press opens the context menu on a right-click over a
// selectable read-only label, preserving any active selection.
@(private = "package")
label_sel_menu_handle_press :: proc(h: ^Host, ev: ^sdl.Event) -> (consumed: bool, needs_rebuild: bool) {
	if ev.type != .MOUSE_BUTTON_DOWN || ev.button.button != sdl.BUTTON_RIGHT ||
	   control_popup_is_open(h) || h.menu.kind == .Menu_Bar {
		return false, false
	}
	p := dagda.Point{x = ev.button.x, y = ev.button.y}
	id, hit := dagda.hit_test(h.frame, p)
	if !hit || !dagda.text_selectable(h.frame, id) || !host_in_modal(h, id) {
		return false, false
	}
	if h.pointer.active {
		if pres := host_handle_pointer_cancel_event(h, ev); pres.changed {
			needs_rebuild = true
		}
	}
	h.menu.mouse_pos, h.menu.has_mouse = p, true
	if label_sel_menu_open(h, id, p, false) {
		h.menu.swallow_up = true
		return true, needs_rebuild
	}
	return false, needs_rebuild
}

// label_sel_menu_handle_key_event opens the selectable label's context menu on
// Shift+F10 or the Menu key while a label selection is active.
@(private = "package")
label_sel_menu_handle_key_event :: proc(h: ^Host, ev: ^sdl.Event) -> (consumed: bool, needs_rebuild: bool) {
	if ev.type != .KEY_DOWN || ev.key.repeat || menu_is_open(&h.menu) || control_popup_is_open(h) ||
	   menu_is_composing(h) || h.file_dialog.pending || h.text_edit.focused || !h.label_sel.active {
		return false, false
	}
	mod := ev.key.mod
	shift := (mod & sdl.KMOD_SHIFT) != {}
	others := (mod & (sdl.KMOD_ALT | sdl.KMOD_CTRL | sdl.KMOD_GUI)) != {}
	key := ev.key.key
	if !((key == sdl.K_F10 && shift && !others) || (key == sdl.K_APPLICATION && !others)) {
		return false, false
	}
	id := h.label_sel.focus.id
	el, found := dagda.find(h.frame, id)
	if !found || !dagda.text_selectable(h.frame, id) {
		return false, false
	}
	anchor := dagda.Point{x = el.bounds.x, y = el.bounds.y + el.bounds.height}
	return label_sel_menu_open(h, id, anchor, true), false
}

// --- Driver programmatic selection -------------------------------------------

// host_apply_label_selection sets the read-only label selection from the driver
// (text-select), clamping offsets to grapheme boundaries and clearing any
// editable field focus. Supports both single-label (anchor_id == focus_id) and
// cross-label (anchor_id != focus_id) selection.
@(private = "package")
host_apply_label_selection :: proc(
	h: ^Host,
	anchor_id: dagda.Object_Id,
	anchor_off: int,
	focus_id: dagda.Object_Id,
	focus_off: int,
) -> Text_Select_Result {
	if dagda.is_composing(&h.text_edit.session) {
		return .Composing
	}
	if label_sel_has_source(h) {
		src := h.app.label_selection_source
		ia, _, oka := src.index_of(src.user_data, anchor_id)
		if_, _, okf := src.index_of(src.user_data, focus_id)
		if oka && okf {
			_, a_txt, a_ok := src.item_at(src.user_data, ia)
			_, f_txt, f_ok := src.item_at(src.user_data, if_)
			if !a_ok || !f_ok {
				return .Not_Found
			}
			if _, found := dagda.find(h.frame, anchor_id); found && !host_in_modal(h, anchor_id) {
				return .Modal
			}
			if _, found := dagda.find(h.frame, focus_id); found && !host_in_modal(h, focus_id) {
				return .Modal
			}
			if h.text_edit.focused {
				_ = text_edit_blur(&h.text_edit, h.ime_window)
			}
			_ = focus_clear(&h.focus)
			a, c: int
			if anchor_id == focus_id {
				a, c = text_selection_clamp(a_txt, anchor_off, focus_off)
			} else if ia <= if_ {
				a = dagda.clamp_grapheme_boundary(a_txt, anchor_off)
				c = text_grapheme_ceil(f_txt, focus_off)
			} else {
				a = text_grapheme_ceil(a_txt, anchor_off)
				c = dagda.clamp_grapheme_boundary(f_txt, focus_off)
			}
			h.label_sel.active = true
			h.label_sel.anchor = {id = anchor_id, offset = a}
			h.label_sel.focus = {id = focus_id, offset = c}
			h.label_sel.anchor_lo = a
			h.label_sel.anchor_hi = c
			h.label_sel.granularity = .Char
			h.label_sel.dragging = false
			h.label_sel.has_pref_x = false
			h.needs_redraw = true
			a11y_sync(h)
			return .Ok
		}
	}

	a_el, a_found := dagda.find(h.frame, anchor_id)
	f_el, f_found := dagda.find(h.frame, focus_id)
	if !a_found || !f_found {
		return .Not_Found
	}
	if !dagda.text_selectable(h.frame, anchor_id) || !dagda.text_selectable(h.frame, focus_id) {
		return .Not_Editable
	}
	if !host_in_modal(h, anchor_id) || !host_in_modal(h, focus_id) {
		return .Modal
	}
	if h.text_edit.focused {
		_ = text_edit_blur(&h.text_edit, h.ime_window)
	}
	_ = focus_clear(&h.focus)
	a, c: int
	if anchor_id == focus_id {
		a, c = text_selection_clamp(a_el.text, anchor_off, focus_off)
	} else {
		// Cross-label: round the earlier endpoint down and the later endpoint
		// up so partially covered graphemes are selected whole.
		ia := label_frame_index(h.frame, anchor_id)
		if_ := label_frame_index(h.frame, focus_id)
		if ia <= if_ {
			a = dagda.clamp_grapheme_boundary(a_el.text, anchor_off)
			c = text_grapheme_ceil(f_el.text, focus_off)
		} else {
			a = text_grapheme_ceil(a_el.text, anchor_off)
			c = dagda.clamp_grapheme_boundary(f_el.text, focus_off)
		}
	}
	h.label_sel.active = true
	h.label_sel.anchor = {id = anchor_id, offset = a}
	h.label_sel.focus = {id = focus_id, offset = c}
	h.label_sel.anchor_lo = a
	h.label_sel.anchor_hi = c
	h.label_sel.granularity = .Char
	h.label_sel.dragging = false
	h.label_sel.has_pref_x = false
	h.needs_redraw = true
	a11y_sync(h)
	return .Ok
}
