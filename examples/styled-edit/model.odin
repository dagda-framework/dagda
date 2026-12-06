package main

// App-owned rich text: committed UTF-8 text, style runs that tile it, one
// alignment per hard-break paragraph, a typing style, and undo/redo history.
// Dagda never sees this model directly. It supplies the editing session (the
// live selection, each edit's replaced range and inserted text, and the
// composition lifecycle) and the app turns those events into transactions.

import "core:strings"
import "core:unicode/utf8"
import "dagda:dagda"

Style_Flag :: enum u8 {
	Bold,
	Italic,
}
Style :: bit_set[Style_Flag;u8]

Align :: enum u8 {
	Left,
	Center,
	Right,
}

// Runs tile the text exactly: lengths are byte counts, sum to len(text), are
// positive, and adjacent runs have different styles.
Run :: struct {
	length: int,
	style:  Style,
}

Snapshot :: struct {
	text:  string,
	runs:  [dynamic]Run,
	paras: [dynamic]Align, // len == count('\n') + 1
}

Doc :: struct {
	using cur: Snapshot,
	// Style for the next insertion at a collapsed caret, set by a formatting
	// command while nothing is selected. Cleared when the caret moves.
	typing:     Style,
	has_typing: bool,
	typing_at:  int,
	undo:       [dynamic]Snapshot,
	redo:       [dynamic]Snapshot,
}

snapshot_clone :: proc(s: Snapshot) -> Snapshot {
	out := Snapshot{text = strings.clone(s.text)}
	append(&out.runs, ..s.runs[:])
	append(&out.paras, ..s.paras[:])
	return out
}

snapshot_destroy :: proc(s: ^Snapshot) {
	delete(s.text)
	delete(s.runs)
	delete(s.paras)
	s^ = {}
}

doc_init :: proc(d: ^Doc, text: string) {
	d^ = {}
	d.text = strings.clone(text)
	if len(text) > 0 {
		append(&d.runs, Run{length = len(text)})
	}
	for _ in 0 ..= strings.count(text, "\n") {
		append(&d.paras, Align.Left)
	}
}

doc_destroy :: proc(d: ^Doc) {
	snapshot_destroy(&d.cur)
	for &s in d.undo { snapshot_destroy(&s) }
	for &s in d.redo { snapshot_destroy(&s) }
	delete(d.undo)
	delete(d.redo)
	d^ = {}
}

// Merge equal neighbours and drop empty runs.
normalize :: proc(runs: ^[dynamic]Run) {
	out := 0
	for r in runs {
		if r.length <= 0 { continue }
		if out > 0 && runs[out - 1].style == r.style {
			runs[out - 1].length += r.length
			continue
		}
		runs[out] = r
		out += 1
	}
	resize(runs, out)
}

// Split so that a run boundary falls at byte offset pos.
split_at :: proc(runs: ^[dynamic]Run, pos: int) -> (index: int) {
	at := 0
	for r, i in runs {
		if pos == at { return i }
		if pos < at + r.length {
			left := pos - at
			runs[i].length = left
			inject_at(runs, i + 1, Run{length = r.length - left, style = r.style})
			return i + 1
		}
		at += r.length
	}
	return len(runs)
}

// clamp_offset maps any offset onto a grapheme boundary of the current text.
// Offsets observed before a rebuild can be stale (Backspace at the end, an
// undo to a shorter document), so every app-side use goes through this.
clamp_offset :: proc(d: ^Doc, pos: int) -> int {
	return dagda.clamp_grapheme_boundary(d.text, pos)
}

// snap_runs_to_graphemes resolves run boundaries against the committed text.
// An edit can merge clusters (a combining mark typed after a base letter
// joins it), leaving a boundary inside a grapheme that the layout would
// ignore. Policy: a whole cluster takes the style of its first byte, its
// base character, so the app never reports a style the host cannot paint.
snap_runs_to_graphemes :: proc(d: ^Doc) {
	if len(d.runs) <= 1 { return }
	// One forward pass: a grapheme iterator over the text and a monotonic
	// cursor over the old runs. Each cluster takes the style of the run that
	// holds its first byte; adjacent equal styles coalesce as they are emitted.
	out := make([dynamic]Run, 0, len(d.runs))
	ri, run_end := 0, d.runs[0].length
	it := utf8.decode_grapheme_iterator_make(d.text)
	for {
		text, g, ok := utf8.decode_grapheme_iterate(&it)
		if !ok { break }
		for g.byte_index >= run_end && ri + 1 < len(d.runs) {
			ri += 1
			run_end += d.runs[ri].length
		}
		style := d.runs[ri].style
		if n := len(out); n > 0 && out[n - 1].style == style {
			out[n - 1].length += len(text)
		} else {
			append(&out, Run{length = len(text), style = style})
		}
	}
	delete(d.runs)
	d.runs = out
}

// clear_typing_if_moved drops a pending typing style once the caret leaves
// the offset where it was set, or a selection appears. Staying put (a
// repaint, or a composition starting at that caret) keeps it.
clear_typing_if_moved :: proc(d: ^Doc, active: bool, anchor, caret: int) {
	if d.has_typing && (!active || anchor != caret || caret != d.typing_at) {
		d.has_typing = false
	}
}

// first_word_end is the end of the first word (up to a space or paragraph
// break) on a grapheme boundary.
first_word_end :: proc(text: string) -> int {
	end := len(text)
	if i := strings.index_any(text, " \n"); i >= 0 { end = i }
	return dagda.clamp_grapheme_boundary(text, end)
}

style_at :: proc(d: ^Doc, pos: int) -> Style {
	at := 0
	for r in d.runs {
		if pos < at + r.length { return r.style }
		at += r.length
	}
	return {}
}

// Off, On or Mixed for flag over [lo, hi). A collapsed range reports the
// style the next insertion there would get.
Flag_State :: enum {
	Off,
	On,
	Mixed,
}

range_state :: proc(d: ^Doc, lo_in, hi_in: int, flag: Style_Flag) -> Flag_State {
	lo, hi := clamp_offset(d, lo_in), clamp_offset(d, hi_in)
	if lo >= hi {
		return flag in insertion_style(d, lo, lo) ? .On : .Off
	}
	seen_on, seen_off := false, false
	at := 0
	for r in d.runs {
		if at < hi && at + r.length > lo {
			if flag in r.style { seen_on = true } else { seen_off = true }
		}
		at += r.length
	}
	switch {
	case seen_on && seen_off: return .Mixed
	case seen_on:             return .On
	}
	return .Off
}

// Typing policy for text inserted over [lo, hi):
//   - a pending typing style set at this caret wins;
//   - a replacement takes the style of the first replaced character;
//   - an insertion takes the style of the character before it, or the one
//     after it at the start of a paragraph, so typing at the end of a bold
//     word stays bold and typing just before it does not.
insertion_style :: proc(d: ^Doc, lo_in, hi_in: int) -> Style {
	lo, hi := clamp_offset(d, lo_in), clamp_offset(d, hi_in)
	if d.has_typing && lo == hi && d.typing_at == lo {
		return d.typing
	}
	if hi > lo {
		return style_at(d, lo)
	}
	if lo > 0 && d.text[lo - 1] != '\n' {
		return style_at(d, lo - 1)
	}
	if lo < len(d.text) && d.text[lo] != '\n' {
		return style_at(d, lo)
	}
	if lo > 0 {
		return style_at(d, lo - 1)
	}
	return {}
}

paragraph_index :: proc(text: string, pos: int) -> int {
	return strings.count(text[:pos], "\n")
}

push_undo :: proc(d: ^Doc) {
	append(&d.undo, snapshot_clone(d.cur))
	for &s in d.redo { snapshot_destroy(&s) }
	clear(&d.redo)
}

// replace is one text transaction: bytes [lo, hi) become inserted. Styles of
// untouched text keep their positions relative to it; inserted text takes
// insertion_style. A paragraph split copies the alignment of the paragraph it
// splits; a join keeps the first paragraph's alignment.
replace :: proc(d: ^Doc, lo, hi: int, inserted: string) {
	style := insertion_style(d, lo, hi)
	push_undo(d)

	a := split_at(&d.runs, lo)
	b := split_at(&d.runs, hi)
	remove_range(&d.runs, a, b)
	inject_at(&d.runs, a, Run{length = len(inserted), style = style})
	normalize(&d.runs)

	p := paragraph_index(d.text, lo)
	removed := strings.count(d.text[lo:hi], "\n")
	added := strings.count(inserted, "\n")
	align := d.paras[p]
	remove_range(&d.paras, p + 1, p + 1 + removed)
	for _ in 0 ..< added {
		inject_at(&d.paras, p + 1, align)
	}

	next := strings.concatenate({d.text[:lo], inserted, d.text[hi:]})
	delete(d.text)
	d.text = next
	d.has_typing = false
	snap_runs_to_graphemes(d)
}

// set_flag is one style-only transaction over [lo, hi): Off or Mixed turns
// the flag on, On turns it off. A collapsed range only sets the typing style.
toggle_flag :: proc(d: ^Doc, lo_in, hi_in: int, flag: Style_Flag) -> (changed_spans: bool) {
	lo, hi := clamp_offset(d, lo_in), clamp_offset(d, hi_in)
	on := range_state(d, lo, hi, flag) != .On
	if lo >= hi {
		d.typing = insertion_style(d, lo, lo)
		if on { d.typing += {flag} } else { d.typing -= {flag} }
		d.has_typing, d.typing_at = true, lo
		return false
	}
	push_undo(d)
	a := split_at(&d.runs, lo)
	b := split_at(&d.runs, hi)
	for i in a ..< b {
		if on { d.runs[i].style += {flag} } else { d.runs[i].style -= {flag} }
	}
	normalize(&d.runs)
	return true
}

set_align :: proc(d: ^Doc, pos: int, align: Align) {
	p := paragraph_index(d.text, clamp_offset(d, pos))
	if d.paras[p] == align { return }
	push_undo(d)
	d.paras[p] = align
}

// undo and redo swap the whole snapshot; the text, spans and paragraph
// alignment always move together.
undo :: proc(d: ^Doc) -> bool {
	if len(d.undo) == 0 { return false }
	append(&d.redo, d.cur)
	d.cur = pop(&d.undo)
	d.has_typing = false
	return true
}

redo :: proc(d: ^Doc) -> bool {
	if len(d.redo) == 0 { return false }
	append(&d.undo, d.cur)
	d.cur = pop(&d.redo)
	d.has_typing = false
	return true
}

// describe renders the model for inspection: one bracketed alignment per
// paragraph, *bold*, _italic_, and "\n" as " | ". For example
// "[L] Sales grew *20%*".
describe :: proc(d: ^Doc, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	align_name := [Align]string{.Left = "L", .Center = "C", .Right = "R"}
	strings.write_string(&b, "[")
	strings.write_string(&b, align_name[d.paras[0]])
	strings.write_string(&b, "] ")
	at, para := 0, 0
	for r in d.runs {
		piece := d.text[at:at + r.length]
		at += r.length
		for len(piece) > 0 {
			nl := strings.index_byte(piece, '\n')
			chunk := nl < 0 ? piece : piece[:nl]
			if len(chunk) > 0 {
				if .Italic in r.style { strings.write_byte(&b, '_') }
				if .Bold in r.style { strings.write_byte(&b, '*') }
				strings.write_string(&b, chunk)
				if .Bold in r.style { strings.write_byte(&b, '*') }
				if .Italic in r.style { strings.write_byte(&b, '_') }
			}
			if nl < 0 { break }
			para += 1
			strings.write_string(&b, " | [")
			strings.write_string(&b, align_name[d.paras[para]])
			strings.write_string(&b, "] ")
			piece = piece[nl + 1:]
		}
	}
	return strings.to_string(b)
}
