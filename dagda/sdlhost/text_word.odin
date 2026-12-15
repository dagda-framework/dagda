package sdlhost

// Word movement and word deletion in editable text (#218).
//
// Words are UAX #29 word segments (kb_text_shape's WORD breaks, the same
// break iterator that gives line-break opportunities): a segment counts as a
// word when it contains a letter or a number, so runs of whitespace and
// punctuation are skipped the way other editors skip them. Segments never
// split a grapheme cluster (WB4), so every result is a caret stop.
//
// A word split by a soft wrap is still one word: a step crosses all of its
// visual fragments. Once a step leaves its starting line it keeps one
// direction through the paragraph, so it always ends.
//
// Scratch arrays are owned by each call (context.allocator, freed before
// returning): the host loop never frees context.temp_allocator.
//
// Movement follows the field's Left/Right convention. With visual arrows (the
// default) word Left/Right walks the line's shaped clusters in visual order:
// it skips non-word clusters, crosses one word, and stops at that word's
// visual edge. In left-to-right text that is the previous word start and the
// next word end; in right-to-left text the mirror; in a mixed line words are
// visited in the order the eye sees them, exactly as plain Left/Right visits
// clusters. With App.text_caret_movement = .Logical, and whenever no shaped
// layout exists, Left is the previous word start and Right the next word end
// in logical order. Word deletion is always logical (Backspace removes back
// to the previous word start, Delete forward to the next word end).
//
// The chords (text_edit_chord_command) are the platform's: Ctrl on Linux and
// Windows, Option on macOS for words; Ctrl+Home/End (Command+Home/End or
// Command+Up/Down on macOS) for the start and end of the text; Ctrl+Up/Down
// (Option+Up/Down on macOS) by hard paragraph (#270). The focused
// field consumes these chords, so App.on_key does not see them. They map to
// named editing commands so a future keymap (#178) can rebind them without
// touching the editing code.

import "core:c"
import "core:slice"
import "core:unicode"
import "core:unicode/utf8"
import "dagda:dagda"
import kbts "vendor:kb_text_shape"
import sdl "vendor:sdl3"

// Text_Edit_Command is an editing command a key chord asks the focused field
// to perform.
@(private = "package")
Text_Edit_Command :: enum {
	None,
	Word_Left,
	Word_Right,
	Delete_Word_Backward,
	Delete_Word_Forward,
	Text_Start,
	Text_End,
	Paragraph_Backward,
	Paragraph_Forward,
}

// text_edit_chord_command maps a key-down to an editing command and whether
// Shift extends the selection. Word chords: Ctrl (Linux, Windows) or Option
// (macOS) with Left, Right, Backspace or Delete, and no other modifier but
// Shift for movement. Text start/end: Ctrl+Home/End, or on macOS
// Command+Home/End and Command+Up/Down, with optional Shift. Paragraphs
// (#270): Ctrl+Up/Down (Linux, Windows) or Option+Up/Down (macOS), with
// optional Shift and no other modifier.
@(private = "package")
text_edit_chord_command :: proc(key: sdl.Keycode, mod: sdl.Keymod) -> (cmd: Text_Edit_Command, extend: bool) {
	shift := (mod & sdl.KMOD_SHIFT) != {}
	ctrl := (mod & sdl.KMOD_CTRL) != {}
	alt := (mod & sdl.KMOD_ALT) != {}
	gui := (mod & sdl.KMOD_GUI) != {}
	word, whole: bool
	when ODIN_OS == .Darwin {
		word = alt && !ctrl && !gui
		whole = gui && !ctrl && !alt
	} else {
		word = ctrl && !alt && !gui
		whole = word
	}
	switch key {
	case sdl.K_LEFT:
		if word { return .Word_Left, shift }
	case sdl.K_RIGHT:
		if word { return .Word_Right, shift }
	case sdl.K_BACKSPACE:
		if word && !shift { return .Delete_Word_Backward, false }
	case sdl.K_DELETE:
		if word && !shift { return .Delete_Word_Forward, false }
	case sdl.K_HOME:
		if whole { return .Text_Start, shift }
	case sdl.K_END:
		if whole { return .Text_End, shift }
	case sdl.K_UP:
		when ODIN_OS == .Darwin {
			if whole { return .Text_Start, shift }
		}
		if word { return .Paragraph_Backward, shift }
	case sdl.K_DOWN:
		when ODIN_OS == .Darwin {
			if whole { return .Text_End, shift }
		}
		if word { return .Paragraph_Forward, shift }
	}
	return .None, false
}

// Word_Segment is bytes [start, end) between two UAX #29 word boundaries;
// word is true when the segment contains a letter or a number.
@(private = "package")
Word_Segment :: struct {
	start, end: int,
	word:       bool,
}

when ODIN_TEST {
	// Grapheme steps taken by text_word_segments on this thread: the
	// linear-time test counts work instead of timing it (#333).
	@(private = "package", thread_local)
	text_word_grapheme_steps: int
}

// text_word_segments appends the word segments of text, covering it from 0
// to len(text), with offsets shifted by base. Returns false when memory runs
// out (out then holds what was appended).
@(private = "package")
text_word_segments :: proc(text: string, base: int, out: ^[dynamic]Word_Segment) -> bool {
	if len(text) == 0 {
		return true
	}
	// Scratch owned by this call: the host loop never frees the temp arena.
	bounds := make([dynamic]int, 0, 32)
	defer delete(bounds)
	if !text_break_offsets(text, .WORD, &bounds) {
		return false
	}
	prev := 0
	emit :: proc(text: string, base, a, b: int, out: ^[dynamic]Word_Segment) -> bool {
		if b <= a {
			return true
		}
		word := false
		for r in text[a:b] {
			if unicode.is_letter(r) || unicode.is_number(r) {
				word = true
				break
			}
		}
		_, err := append(out, Word_Segment{base + a, base + b, word})
		return err == nil
	}
	// Breaks are grapheme boundaries (WB4); snap each to the grapheme start
	// at or before it anyway. Breaks come in order, so one forward grapheme
	// walk serves them all: linear in the text, not per break.
	it := utf8.decode_grapheme_iterator_make(text)
	g_start := 0 // last grapheme start at or before the current break
	g_next := 0 // next grapheme start not yet consumed (len(text) at the end)
	advance :: proc(it: ^utf8.Grapheme_Iterator, text: string) -> int {
		when ODIN_TEST { text_word_grapheme_steps += 1 }
		if _, g, ok := utf8.decode_grapheme_iterate(it); ok {
			return g.byte_index
		}
		return len(text)
	}
	g_next = advance(&it, text) // 0
	for b in bounds {
		at := clamp(b, 0, len(text))
		if at >= len(text) {
			break
		}
		for g_next <= at && g_next < len(text) {
			g_start = g_next
			g_next = advance(&it, text)
		}
		at = g_start
		if at <= prev {
			continue
		}
		if !emit(text, base, prev, at, out) {
			return false
		}
		prev = at
	}
	return emit(text, base, prev, len(text), out)
}

// text_prev_word_start is the start of the word before offset (or the word
// offset is inside), skipping whitespace and punctuation; 0 when there is none.
@(private = "package")
text_prev_word_start :: proc(text: string, offset: int) -> int {
	off := clamp(offset, 0, len(text))
	segs := make([dynamic]Word_Segment, 0, 32)
	defer delete(segs)
	if !text_word_segments(text, 0, &segs) {
		return dagda.prev_grapheme_boundary(text, off)
	}
	#reverse for s in segs {
		if s.word && s.start < off {
			return s.start
		}
	}
	return 0
}

// text_next_word_end is the end of the word after offset (or the word offset
// is inside), skipping whitespace and punctuation; len(text) when there is none.
@(private = "package")
text_next_word_end :: proc(text: string, offset: int) -> int {
	off := clamp(offset, 0, len(text))
	segs := make([dynamic]Word_Segment, 0, 32)
	defer delete(segs)
	if !text_word_segments(text, 0, &segs) {
		return dagda.next_grapheme_boundary(text, off)
	}
	for s in segs {
		if s.word && s.end > off {
			return s.end
		}
	}
	return len(text)
}

// Word_Cluster is one shaped cluster of a visual line: its logical bytes in
// the field's text, its painted horizontal extent, and its direction.
@(private = "package")
Word_Cluster :: struct {
	start, end: int,
	x0, x1:     f32,
	rtl:        bool,
}

// cluster_less orders clusters by painted x, then by text offset, so equal
// x (zero-width clusters) sort deterministically without a quadratic
// stable sort.
@(private = "file")
cluster_less :: proc(a, b: Word_Cluster) -> bool {
	if a.x0 != b.x0 {
		return a.x0 < b.x0
	}
	return a.start < b.start
}

@(private = "file")
segment_of :: proc(segs: []Word_Segment, offset: int) -> int {
	// segs are sorted and disjoint: binary search.
	lo, hi := 0, len(segs)
	for lo < hi {
		mid := (lo + hi) / 2
		switch {
		case offset < segs[mid].start: hi = mid
		case offset >= segs[mid].end:  lo = mid + 1
		case:                          return mid
		}
	}
	return -1
}

// word_visual_target finds where one word step in dir (< 0 left, > 0 right)
// from caret x cx lands on a visual line. clusters are sorted by x0. It
// skips clusters that are not part of a word, crosses one word, and returns
// that word's visual edge (left edge going left, right edge going right) with
// the affinity of that edge; found is false when no word lies that way.
// seg is the index in segs of the word crossed. With cont >= 0 the step is
// already crossing word segs[cont] (begun on another visual line of a soft
// wrap): it continues across that word's clusters from the line's edge, and
// found is false when the line does not begin with it.
@(private = "package")
word_visual_target :: proc(clusters: []Word_Cluster, segs: []Word_Segment, cx: f32, dir: int, cont := -1) -> (offset: int, aff: Caret_Affinity, found: bool, seg_index: int) {
	EPS :: f32(0.01)
	cur := -1
	last := -1
	continuing := cont >= 0
	if dir < 0 {
		#reverse for c, k in clusters {
			if c.x1 > cx + EPS {
				continue
			}
			seg := segment_of(segs, c.start)
			is_word := seg >= 0 && segs[seg].word
			if continuing {
				continuing = false
				if seg != cont {
					break
				}
				cur, last = seg, k
				continue
			}
			if cur < 0 {
				if is_word {
					cur, last = seg, k
				}
				continue
			}
			if seg != cur {
				break
			}
			last = k
		}
		if last < 0 {
			return 0, .Auto, false, -1
		}
		c := clusters[last]
		return c.rtl ? c.end : c.start, c.rtl ? .Backward : .Forward, true, cur
	}
	for c, k in clusters {
		if c.x0 < cx - EPS {
			continue
		}
		seg := segment_of(segs, c.start)
		is_word := seg >= 0 && segs[seg].word
		if continuing {
			continuing = false
			if seg != cont {
				break
			}
			cur, last = seg, k
			continue
		}
		if cur < 0 {
			if is_word {
				cur, last = seg, k
			}
			continue
		}
		if seg != cur {
			break
		}
		last = k
	}
	if last < 0 {
		return 0, .Auto, false, -1
	}
	c := clusters[last]
	return c.rtl ? c.start : c.end, c.rtl ? .Forward : .Backward, true, cur
}

// line_edge is the caret stop at the visual left (dir < 0) or right edge of
// a visual line's clusters.
@(private = "file")
line_edge :: proc(clusters: []Word_Cluster, dir: int, fallback: int) -> (int, Caret_Affinity) {
	if len(clusters) == 0 {
		return fallback, .Auto
	}
	if dir < 0 {
		c := clusters[0]
		return c.rtl ? c.end : c.start, c.rtl ? .Backward : .Forward
	}
	c := clusters[len(clusters) - 1]
	return c.rtl ? c.start : c.end, c.rtl ? .Forward : .Backward
}

// text_edit_move_word moves the caret one word left (dir < 0) or right,
// extending the selection with shift, by the field's Left/Right convention
// (see the top of this file).
@(private = "package")
text_edit_move_word :: proc(
	te: ^Text_Edit_State,
	font: ^Font,
	frame: dagda.Frame,
	el: dagda.Resolved_Element,
	multiline: bool,
	dir: int,
	shift: bool,
) {
	te.has_preferred_x = false
	text := el.text
	caret := clamp(te.session.caret, 0, len(text))
	visual := !te.logical_arrows && font != nil && font.loaded && shaper_get(font) != nil
	if visual {
		target: int
		aff: Caret_Affinity
		ok: bool
		if rich, has_rich := dagda.styled_text_of(frame, te.active_id); has_rich {
			target, aff, ok = word_target_styled(te, font, frame, el, rich, caret, dir)
		} else {
			target, aff, ok = word_target_plain(te, font, frame, el, multiline, caret, dir)
		}
		if ok {
			te.session.caret = target
			te.affinity, te.affinity_at = aff, target
			if !shift {
				te.session.anchor = target
			}
			return
		}
	}
	target := dir < 0 ? text_prev_word_start(text, caret) : text_next_word_end(text, caret)
	dagda.set_caret(&te.session, text, target, shift)
	te.affinity, te.affinity_at = .Auto, target
}

// word_target_plain is the visual word step on the field's hard lines, each
// shaped as plain Left/Right shapes it. Past the line's edge it continues on
// the adjacent line in reading order (the next one going Right in a
// left-to-right line), entering it from the side it is reached from.
@(private = "file")
word_target_plain :: proc(
	te: ^Text_Edit_State, font: ^Font, frame: dagda.Frame, el: dagda.Resolved_Element,
	multiline: bool, caret, dir: int,
) -> (int, Caret_Affinity, bool) {
	text := el.text
	px: f32
	if multiline {
		_, _, px, _, _, _ = text_edit_multiline_layout(frame, el.bounds, el.zoomed, el.info.id)
	} else {
		_, _, px = text_edit_layout(frame, el.bounds, el.zoomed, el.info.id)
	}
	ls, le := dagda.line_start_offset(text, caret), dagda.line_end_offset(text, caret)
	cx: f32
	first := true
	forward, chose := false, false
	clusters := make([dynamic]Word_Cluster, 0, 64)
	defer delete(clusters)
	segs := make([dynamic]Word_Segment, 0, 32)
	defer delete(segs)
	for {
		line := text[ls:le]
		clear(&clusters)
		clear(&segs)
		rtl := false
		if len(line) > 0 {
			sl := shape_line(font, line, px, {})
			if sl == nil {
				return 0, .Auto, false
			}
			rtl = sl.rtl
			for c in sl.clusters {
				if _, err := append(&clusters, Word_Cluster{ls + c.start, ls + c.end, c.x0, c.x1, c.rtl}); err != nil {
					return 0, .Auto, false
				}
			}
			slice.sort_by(clusters[:], cluster_less)
			if !text_word_segments(line, ls, &segs) {
				return 0, .Auto, false
			}
			if first {
				cx = shaped_caret_x(sl, caret - ls, text_edit_affinity(te))
			}
		}
		if first && len(line) == 0 {
			cx = 0
		}
		first = false
		if off, aff, found, _ := word_visual_target(clusters[:], segs[:], cx, dir); found {
			return off, aff, true
		}
		// The paragraph direction of travel is chosen once, on the starting
		// line, and kept: lines of differing direction with no word on them
		// must not send the walk back and forth.
		if !chose {
			forward, chose = (dir > 0) != rtl, true
		}
		if forward && le < len(text) {
			ls = le + 1
			le = dagda.line_end_offset(text, ls)
		} else if !forward && ls > 0 {
			le = ls - 1
			ls = dagda.line_start_offset(text, le)
		} else {
			off, aff := line_edge(clusters[:], dir, ls)
			return off, aff, true
		}
		cx = dir < 0 ? max(f32) : -max(f32)
	}
}

// word_target_styled is the visual word step on a styled field's visual
// lines (rich text or soft wraps), from the same runs the field paints.
@(private = "file")
word_target_styled :: proc(
	te: ^Text_Edit_State, font: ^Font, frame: dagda.Frame, el: dagda.Resolved_Element,
	rich: dagda.Styled_Text_Entry, caret, dir: int,
) -> (int, Caret_Affinity, bool) {
	text := el.text
	layout := styled_text_layout_build(font, frame, el.bounds, text, rich, LABEL_TEXT_COLOR)
	defer styled_text_layout_destroy(&layout)
	if len(layout.lines) == 0 {
		return 0, .Auto, false
	}
	cx, _, _, _, li := styled_layout_caret(&layout, font, caret)
	clusters := make([dynamic]Word_Cluster, 0, 64)
	defer delete(clusters)
	segs := make([dynamic]Word_Segment, 0, 32)
	defer delete(segs)
	forward, chose := false, false
	// A word split by a soft wrap: the step continues across its fragments on
	// the following visual lines (pending is where it stops if it cannot).
	cont_start := -1 // start offset of the word being crossed, or -1
	pending: int
	pending_aff: Caret_Affinity
	for {
		ln := layout.lines[li]
		clear(&clusters)
		clear(&segs)
		for run in layout.runs[ln.run_start:ln.run_end] {
			if run.is_preedit || run.byte_end <= run.byte_start {
				continue
			}
			sl := styled_run_line(font, ln, run)
			if sl == nil {
				return 0, .Auto, false
			}
			base := ln.origin_x + run.x
			for c in sl.clusters {
				wc := Word_Cluster{run.byte_start + c.start, run.byte_start + c.end, base + c.x0, base + c.x1, c.rtl}
				if _, err := append(&clusters, wc); err != nil {
					return 0, .Auto, false
				}
			}
		}
		slice.sort_by(clusters[:], cluster_less)
		// Segments come from the whole hard line, so a soft wrap does not
		// make a word boundary.
		ps := dagda.line_start_offset(text, ln.byte_start)
		pe := dagda.line_end_offset(text, ln.byte_start)
		if !text_word_segments(text[ps:pe], ps, &segs) {
			return 0, .Auto, false
		}
		cont := -1
		if cont_start >= 0 {
			cont = segment_of(segs[:], cont_start)
			if cont < 0 || segs[cont].start != cont_start {
				return pending, pending_aff, true
			}
		}
		off, aff, found, seg := word_visual_target(clusters[:], segs[:], cx, dir, cont)
		if cont >= 0 && !found {
			return pending, pending_aff, true
		}
		if !chose {
			forward, chose = (dir > 0) != styled_line_rtl(&layout, font, li), true
		}
		to := li + (forward ? 1 : -1)
		if found {
			w := segs[seg]
			// Stopped inside the word, at this visual line's edge: the rest of
			// it is on the adjacent visual line.
			if off > w.start && off < w.end && to >= 0 && to < len(layout.lines) {
				cont_start, pending, pending_aff = w.start, off, aff
				li = to
				cx = dir < 0 ? max(f32) : -max(f32)
				continue
			}
			return off, aff, true
		}
		if to < 0 || to >= len(layout.lines) {
			edge, edge_aff := line_edge(clusters[:], dir, ln.byte_start)
			return edge, edge_aff, true
		}
		li = to
		cx = dir < 0 ? max(f32) : -max(f32)
	}
}

// text_break_offsets appends, in order, the byte offsets in [0, len(text)]
// where kb_text_shape reports a break with flag (UAX #14 line breaks, UAX #29
// word boundaries, ...).
@(private = "package")
text_break_offsets :: proc(text: string, flag: kbts.break_flag, out: ^[dynamic]int) -> (ok: bool) {
	ok = true
	if len(text) == 0 {
		return
	}
	state: kbts.break_state
	kbts.BreakBegin(&state, .DONT_KNOW, .NORMAL, {})
	collect :: proc(state: ^kbts.break_state, flag: kbts.break_flag, out: ^[dynamic]int, ok: ^bool) {
		for brk in kbts.Break(state) {
			if flag in brk.Flags {
				if _, err := append(out, int(brk.Position)); err != nil {
					ok^ = false
				}
			}
		}
	}
	for r, idx in text {
		size := utf8.rune_size(r)
		kbts.BreakAddCodepoint(&state, r, c.int(size), b32(idx + size == len(text)))
		collect(&state, flag, out, &ok)
	}
	kbts.BreakEnd(&state)
	collect(&state, flag, out, &ok)
	return
}
