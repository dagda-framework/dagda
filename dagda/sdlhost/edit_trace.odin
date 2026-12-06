package sdlhost

import "core:fmt"
import "core:os"
import "core:strings"
import "core:unicode/utf8"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Edit trace for native IME acceptance (#183). When DAGDA_EDIT_TRACE names a
// file ("-" for stdout), every presented frame whose editing state differs
// from the previous one appends one line:
//
//   EDIT seq=<n> field=<id> focused=<bool> composing=<bool>
//        text_hex=<committed UTF-8> caret=<byte> anchor=<byte>
//        preedit_hex=<UTF-8> preedit_sel_start=<rune> preedit_sel_len=<runes>
//        preedit_caret=<rune> caret_x=<window points> ime=<x>,<y>,<w>,<h>
//        ime_cursor=<x offset> preedit_clusters=<x0:x1,...|-> preedit_sel_x=<x0:x1|->
//        caret_y=<window points> line=<visual line> line_range=<start>:<end>
//
// preedit_sel_start/len are SDL_TextEditingEvent start/length: the range the
// input method selected inside the preedit (the clause being converted), or
// -1 when unset. preedit_caret is the rune index the host draws the caret and
// anchors the IME at: start + length (the end of the selected clause), or the
// preedit's end when start is unset. preedit_clusters gives, in window
// points, the visual extent of each preedit grapheme (logical order), and
// preedit_sel_x the extent of the selected clause, both measured on the same
// shaped line that paints the preedit, in plain and styled fields alike.
//
// caret_y is the top of the caret's line, and line its visual line index
// counted from the field's first line: a hard line in a plain field, a
// soft-wrapped line in a field listed in App.wrap_text_targets. line_range is
// that line's committed bytes; at a soft wrap one line's end is the next
// line's start, and the caret there is drawn at the start of the next line.
//
// The ime values are what SDL_GetTextInputArea reports: the rectangle and
// caret offset the host gave the OS input method, so a candidate window is
// expected at ime.x + ime_cursor. The trace reads state only; it works with
// --socket alone, so the native IME subscription stays active.

@(private = "package")
Edit_Trace :: struct {
	path: string,
	buf:  [dynamic]u8,
	last: [dynamic]u8,
	seq:  int,
}

@(private = "package")
edit_trace_init :: proc(t: ^Edit_Trace) {
	if p, ok := os.lookup_env("DAGDA_EDIT_TRACE", context.allocator); ok && len(p) > 0 {
		t.path = p
	}
}

@(private = "package")
edit_trace_destroy :: proc(t: ^Edit_Trace) {
	delete(t.path)
	delete(t.buf)
	delete(t.last)
	t^ = {}
}

@(private = "file")
hex_into :: proc(b: ^strings.Builder, s: string) {
	for c in transmute([]u8)s {
		fmt.sbprintf(b, "%02x", c)
	}
	if len(s) == 0 {
		strings.write_string(b, "-")
	}
}

@(private = "package")
edit_trace_frame :: proc(h: ^Host) {
	t := &h.edit_trace
	if len(t.path) == 0 {
		return
	}
	te := &h.text_edit
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	text := ""
	caret_x, caret_y: f32 = -1, -1
	vline, range_start, range_end := -1, -1, -1
	if el, found := dagda.find(h.frame, te.active_id); found && te.focused {
		text = el.text
		caret_x, caret_y, _ = text_edit_caret_pos(te, &h.font, h.frame, el.bounds, el.text, te.session.multiline)
		at := clamp(te.session.caret, 0, len(el.text))
		vline = strings.count(el.text[:at], "\n")
		range_start, range_end = dagda.line_start_offset(el.text, at), dagda.line_end_offset(el.text, at)
	}
	area: sdl.Rect
	cursor: i32
	if h.window != nil {
		_ = sdl.GetTextInputArea(h.window, &area, (^type_of(cursor))(&cursor))
	}
	fmt.sbprintf(&b, "field=%d focused=%v composing=%v text_hex=", u64(te.active_id), te.focused, dagda.is_composing(&te.session))
	hex_into(&b, text)
	fmt.sbprintf(&b, " caret=%d anchor=%d preedit_hex=", te.session.caret, te.session.anchor)
	hex_into(&b, te.session.preedit)
	caret_rune := -1
	if dagda.is_composing(&te.session) {
		caret_rune = utf8.rune_count_in_string(te.session.preedit[:text_edit_preedit_caret_bytes(&te.session)])
	}
	fmt.sbprintf(&b, " preedit_sel_start=%d preedit_sel_len=%d preedit_caret=%d caret_x=%.2f ime=%d,%d,%d,%d ime_cursor=%d",
		te.session.preedit_start, te.session.preedit_length, caret_rune, caret_x, area.x, area.y, area.w, area.h, cursor)
	if _, rich := dagda.styled_text_of(h.frame, te.active_id); rich && te.focused {
		vline, range_start, range_end = edit_trace_styled(&b, h, vline, range_start, range_end)
	} else {
		edit_trace_preedit_geometry(&b, h, text, caret_x)
	}
	fmt.sbprintf(&b, " caret_y=%.2f line=%d line_range=%d:%d", caret_y, vline, range_start, range_end)
	state := strings.to_string(b)
	if state == string(t.last[:]) {
		return
	}
	clear(&t.last)
	append(&t.last, state)
	t.seq += 1
	line := fmt.tprintf("EDIT seq=%d %s\n", t.seq, state)
	if t.path == "-" {
		fmt.print(line)
		_ = os.flush(os.stdout)
		return
	}
	append(&t.buf, line)
	_ = os.write_entire_file(t.path, t.buf[:])
}

// edit_trace_styled appends preedit_clusters and preedit_sel_x for a styled
// (rich or soft-wrapped) field from the same layout that paints it, so the
// extents are on the visual line holding the preedit, and returns the
// caret's visual line (line when the layout is unavailable).
@(private = "file")
edit_trace_styled :: proc(b: ^strings.Builder, h: ^Host, line, range_start, range_end: int) -> (vline, line_start, line_end: int) {
	vline, line_start, line_end = line, range_start, range_end
	te := &h.text_edit
	el, found := dagda.find(h.frame, te.active_id)
	rich, has_rich := dagda.styled_text_of(h.frame, te.active_id)
	if !found || !has_rich || !h.font.loaded {
		strings.write_string(b, " preedit_clusters=- preedit_sel_x=-")
		return
	}
	composing := dagda.is_composing(&te.session)
	sel_s, sel_e := dagda.selection_bounds(&te.session)
	preedit := composing ? te.session.preedit : ""
	pre_caret := composing ? text_edit_preedit_caret_bytes(&te.session) : 0
	ts := typing_style_of(te.typing_styles[:], te.active_id)
	layout := styled_text_layout_build(&h.font, h.frame, el.bounds, el.text, rich, LABEL_TEXT_COLOR, composing, preedit, sel_s, sel_e, pre_caret, typing_style = ts)
	defer styled_text_layout_destroy(&layout)
	_, _, _, _, caret_line := styled_layout_caret(&layout, &h.font, te.session.caret)
	if caret_line >= 0 && caret_line < len(layout.lines) {
		vline = caret_line
		line_start, line_end = layout.lines[caret_line].byte_start, layout.lines[caret_line].byte_end
	}
	if !composing || len(preedit) == 0 {
		strings.write_string(b, " preedit_clusters=- preedit_sel_x=-")
		return
	}
	sx, _ := styled_layout_clamped_scroll(&layout, te, te.active_id)
	for ln in layout.lines {
		if !ln.has_preedit {
			continue
		}
		for run in layout.runs[ln.run_start:ln.run_end] {
			if !run.is_preedit {
				continue
			}
			sl := styled_run_line(&h.font, ln, run)
			if sl == nil {
				break
			}
			origin := layout.text_x - sx + ln.origin_x + run.x
			strings.write_string(b, " preedit_clusters=")
			for c, i in sl.clusters {
				fmt.sbprintf(b, "%s%.2f:%.2f", i == 0 ? "" : ",", origin + c.x0, origin + c.x1)
			}
			ss, sn := te.session.preedit_start, te.session.preedit_length
			spans := make([dynamic]Shaped_Span, 0, 4)
			defer delete(spans)
			if ss >= 0 && sn > 0 {
				shaped_selection_spans(sl, rune_offset_to_bytes(preedit, ss), rune_offset_to_bytes(preedit, ss + sn), &spans)
			}
			if len(spans) > 0 {
				x0, x1 := max(f32), min(f32)
				for sp in spans {
					x0, x1 = min(x0, sp.x0), max(x1, sp.x1)
				}
				fmt.sbprintf(b, " preedit_sel_x=%.2f:%.2f", origin + x0, origin + x1)
			} else {
				strings.write_string(b, " preedit_sel_x=-")
			}
			return
		}
	}
	strings.write_string(b, " preedit_clusters=- preedit_sel_x=-")
	return
}

// edit_trace_preedit_geometry appends preedit_clusters and preedit_sel_x for a
// plain (non-rich) field: the preedit line is spliced and shaped exactly as
// painting does, and placed so that its caret lands on caret_x.
@(private = "file")
edit_trace_preedit_geometry :: proc(b: ^strings.Builder, h: ^Host, text: string, caret_x: f32) {
	te := &h.text_edit
	if !dagda.is_composing(&te.session) || len(te.session.preedit) == 0 {
		strings.write_string(b, " preedit_clusters=- preedit_sel_x=-")
		return
	}
	el, found := dagda.find(h.frame, te.active_id)
	if !found {
		strings.write_string(b, " preedit_clusters=- preedit_sel_x=-")
		return
	}
	_, _, px := text_edit_caret_pos(te, &h.font, h.frame, el.bounds, text, te.session.multiline)
	s := clamp(min(te.session.caret, te.session.anchor), 0, len(text))
	e := clamp(max(te.session.caret, te.session.anchor), 0, len(text))
	ls := s
	for ls > 0 && text[ls - 1] != '\n' {
		ls -= 1
	}
	le := e
	for le < len(text) && text[le] != '\n' {
		le += 1
	}
	preedit := te.session.preedit
	display, owned := splice_preedit(text[ls:le], s - ls, e - ls, preedit)
	defer if owned { delete(display) }
	if !owned {
		strings.write_string(b, " preedit_clusters=- preedit_sel_x=-")
		return
	}
	at := s - ls
	origin := caret_x - text_caret_x(&h.font, display, px, .Regular, at + text_edit_preedit_caret_bytes(&te.session), .Backward)
	spans := make([dynamic]Shaped_Span, 0, 4)
	defer delete(spans)
	extent :: proc(font: ^Font, display: string, px: f32, a, b: int, spans: ^[dynamic]Shaped_Span) -> (f32, f32) {
		clear(spans)
		text_spans(font, display, px, .Regular, a, b, spans)
		x0, x1 := max(f32), min(f32)
		for sp in spans {
			x0, x1 = min(x0, sp.x0), max(x1, sp.x1)
		}
		return x0, x1
	}
	strings.write_string(b, " preedit_clusters=")
	it := utf8.decode_grapheme_iterator_make(preedit)
	first := true
	for {
		cluster, g, ok := utf8.decode_grapheme_iterate(&it)
		if !ok {
			break
		}
		x0, x1 := extent(&h.font, display, px, at + g.byte_index, at + g.byte_index + len(cluster), &spans)
		fmt.sbprintf(b, "%s%.2f:%.2f", first ? "" : ",", origin + x0, origin + x1)
		first = false
	}
	ss, sl := te.session.preedit_start, te.session.preedit_length
	if ss >= 0 && sl > 0 {
		a := rune_offset_to_bytes(preedit, ss)
		z := rune_offset_to_bytes(preedit, ss + sl)
		x0, x1 := extent(&h.font, display, px, at + a, at + z, &spans)
		fmt.sbprintf(b, " preedit_sel_x=%.2f:%.2f", origin + x0, origin + x1)
	} else {
		strings.write_string(b, " preedit_sel_x=-")
	}
}
