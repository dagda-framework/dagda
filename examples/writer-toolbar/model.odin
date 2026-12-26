package main

// App-owned rich text, adapted from examples/styled-edit/model.odin and
// extended for a word processor's toolbar: committed UTF-8 text, style runs
// that tile it, one paragraph record (alignment and paragraph style) per
// hard-break paragraph, a typing style, and undo/redo history.
//
// A run's Style is direct formatting. Bold and italic are three-valued per
// run (inherit the paragraph style, or explicitly on or off): `set` says
// which flags the run sets itself and `on` which of those are on. family and
// size are 0 to inherit. Applying a paragraph style clears the direct bold,
// italic and size of the paragraphs it touches, so a heading looks like a
// heading. The effective look of a character is effective(style, para).
//
// Dagda never sees this model. It supplies the editing session (the live
// selection, each edit's replaced range and inserted text) and the app turns
// those events into transactions.

import "core:fmt"
import "core:strings"
import "core:unicode/utf8"
import "dagda:dagda"

Style_Flag :: enum u8 {
	Bold,
	Italic,
	Underline,
	Strike,
}
Flags :: bit_set[Style_Flag;u8]

Style :: struct {
	set:       Flags, // flags this run sets directly (the rest inherit)
	on:        Flags, // of set, the ones that are on
	family:    u8, // index into FAMILIES; 0 inherits (the document font)
	size:      u8, // points; 0 inherits the paragraph style's size
	color:     dagda.Color, // alpha 0: automatic
	highlight: dagda.Color, // alpha 0: none
}

Align :: enum u8 {
	Left,
	Center,
	Right,
}

Para_Style :: enum u8 {
	Body,
	Heading_1,
	Heading_2,
	Quote,
}

Para :: struct {
	align: Align,
	style: Para_Style,
}

// What a paragraph style contributes where runs do not override it.
Para_Look :: struct {
	name:   string,
	short:  string, // for describe
	size:   u8,
	flags:  Flags,
	indent: f32, // left indent in points
	color:  dagda.Color, // alpha 0: automatic
}

PARA_LOOKS := [Para_Style]Para_Look{
	.Body      = {"Body", "P", 15, {}, 0, {}},
	.Heading_1 = {"Heading 1", "H1", 28, {.Bold}, 0, {}},
	.Heading_2 = {"Heading 2", "H2", 20, {.Bold}, 0, {}},
	.Quote     = {"Quote", "Q", 15, {.Italic}, 28, {0x5B, 0x63, 0x70, 255}},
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
	paras: [dynamic]Para, // len == count('\n') + 1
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
		append(&d.paras, Para{})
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

// forget_history drops undo and redo, for a starting document.
forget_history :: proc(d: ^Doc) {
	for &s in d.undo { snapshot_destroy(&s) }
	for &s in d.redo { snapshot_destroy(&s) }
	clear(&d.undo)
	clear(&d.redo)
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

// snap_runs_to_graphemes resolves run boundaries against the committed text:
// a whole cluster takes the style of its first byte (see styled-edit).
snap_runs_to_graphemes :: proc(d: ^Doc) {
	if len(d.runs) <= 1 { return }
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
// the offset where it was set, or a selection appears.
clear_typing_if_moved :: proc(d: ^Doc, active: bool, anchor, caret: int) {
	if d.has_typing && (!active || anchor != caret || caret != d.typing_at) {
		d.has_typing = false
	}
}

style_at :: proc(d: ^Doc, pos: int) -> Style {
	at := 0
	for r in d.runs {
		if pos < at + r.length { return r.style }
		at += r.length
	}
	return {}
}

paragraph_index :: proc(text: string, pos: int) -> int {
	return strings.count(text[:clamp(pos, 0, len(text))], "\n")
}

// paragraph_range is [start, end) of paragraph p, excluding its '\n'.
paragraph_range :: proc(text: string, p: int) -> (start, end: int) {
	n := 0
	start = 0
	for i in 0 ..< len(text) {
		if text[i] == '\n' {
			if n == p { return start, i }
			n += 1
			start = i + 1
		}
	}
	return start, len(text)
}

// The look a character gets: the paragraph style's defaults, then the run's
// direct formatting on top.
Look :: struct {
	flags:     Flags,
	family:    u8,
	size:      u8,
	color:     dagda.Color,
	highlight: dagda.Color,
}

effective :: proc(s: Style, p: Para) -> Look {
	pl := PARA_LOOKS[p.style]
	return {
		flags     = (pl.flags - s.set) + (s.on & s.set),
		family    = s.family,
		size      = s.size != 0 ? s.size : pl.size,
		color     = s.color.a != 0 ? s.color : pl.color,
		highlight = s.highlight,
	}
}

// Piece is a stretch of text inside one run and one paragraph.
Piece :: struct {
	start, end: int,
	style:      Style,
	para:       int,
}

// pieces cuts [lo, hi) at run and paragraph boundaries ('\n' itself is left
// out). The slice is in the temp allocator.
pieces :: proc(d: ^Doc, lo, hi: int) -> []Piece {
	out := make([dynamic]Piece, 0, len(d.runs) + 4, context.temp_allocator)
	at := 0
	para := 0
	for r in d.runs {
		r_lo, r_hi := max(at, lo), min(at + r.length, hi)
		if r_lo < r_hi {
			para = paragraph_index(d.text, r_lo)
			s := r_lo
			for i in r_lo ..< r_hi {
				if d.text[i] == '\n' {
					if i > s { append(&out, Piece{s, i, r.style, para}) }
					para += 1
					s = i + 1
				}
			}
			if r_hi > s { append(&out, Piece{s, r_hi, r.style, para}) }
		}
		at += r.length
	}
	return out[:]
}

// Off, On or Mixed for flag over [lo, hi), from what the characters look
// like. A collapsed range reports the style the next insertion there gets.
Flag_State :: enum {
	Off,
	On,
	Mixed,
}

range_state :: proc(d: ^Doc, lo_in, hi_in: int, flag: Style_Flag) -> Flag_State {
	lo, hi := clamp_offset(d, lo_in), clamp_offset(d, hi_in)
	if lo >= hi {
		look := effective(insertion_style(d, lo, lo), d.paras[paragraph_index(d.text, lo)])
		return flag in look.flags ? .On : .Off
	}
	seen_on, seen_off := false, false
	for pc in pieces(d, lo, hi) {
		if flag in effective(pc.style, d.paras[pc.para]).flags { seen_on = true } else { seen_off = true }
	}
	switch {
	case seen_on && seen_off: return .Mixed
	case seen_on:             return .On
	case seen_off:            return .Off
	}
	// Only paragraph breaks selected: what typing at lo would get.
	return range_state(d, lo, lo, flag)
}

// Attr names one non-flag attribute.
Attr :: enum {
	Family,
	Size,
	Color,
	Highlight,
}

// range_look is the look over [lo, hi) and, per attribute, whether every
// character shares it (false: mixed).
range_look :: proc(d: ^Doc, lo_in, hi_in: int) -> (look: Look, uniform: [Attr]bool) {
	lo, hi := clamp_offset(d, lo_in), clamp_offset(d, hi_in)
	uniform = {.Family = true, .Size = true, .Color = true, .Highlight = true}
	ps := pieces(d, lo, hi) if lo < hi else nil
	if len(ps) == 0 {
		return effective(insertion_style(d, lo, lo), d.paras[paragraph_index(d.text, lo)]), uniform
	}
	look = effective(ps[0].style, d.paras[ps[0].para])
	for pc in ps[1:] {
		l := effective(pc.style, d.paras[pc.para])
		if l.family != look.family { uniform[.Family] = false }
		if l.size != look.size { uniform[.Size] = false }
		if l.color != look.color { uniform[.Color] = false }
		if l.highlight != look.highlight { uniform[.Highlight] = false }
	}
	return
}

// Typing policy for text inserted over [lo, hi) (as in styled-edit):
//   - a pending typing style set at this caret wins;
//   - a replacement takes the style of the first replaced character;
//   - an insertion takes the style of the character before it, or the one
//     after it at the start of a paragraph.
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

push_undo :: proc(d: ^Doc) {
	append(&d.undo, snapshot_clone(d.cur))
	for &s in d.redo { snapshot_destroy(&s) }
	clear(&d.redo)
}

// replace is one text transaction: bytes [lo, hi) become inserted. Inserted
// text takes insertion_style. A paragraph split copies the paragraph it
// splits, except that Return at the end of a heading starts a Body
// paragraph; a join keeps the first paragraph's record.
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
	para := d.paras[p]
	remove_range(&d.paras, p + 1, p + 1 + removed)
	_, p_end := paragraph_range(d.text, p + removed)
	next_para := para
	if (para.style == .Heading_1 || para.style == .Heading_2) && hi == p_end && strings.has_suffix(inserted, "\n") {
		next_para = Para{align = para.align, style = .Body}
	}
	for _ in 0 ..< added {
		inject_at(&d.paras, p + 1, next_para)
	}

	next := strings.concatenate({d.text[:lo], inserted, d.text[hi:]})
	delete(d.text)
	d.text = next
	d.has_typing = false
	snap_runs_to_graphemes(d)
}

// restyle applies fn's change to every run over [lo, hi) as one
// transaction, or to the typing style at a collapsed caret.
@(private = "file")
Restyle :: struct {
	flag:  Maybe(Style_Flag),
	on:    bool,
	attr:  Attr,
	value: Style,
}

@(private = "file")
restyle_one :: proc(s: ^Style, r: Restyle) {
	if f, ok := r.flag.?; ok {
		s.set += {f}
		if r.on { s.on += {f} } else { s.on -= {f} }
		return
	}
	switch r.attr {
	case .Family:    s.family = r.value.family
	case .Size:      s.size = r.value.size
	case .Color:     s.color = r.value.color
	case .Highlight: s.highlight = r.value.highlight
	}
}

@(private = "file")
restyle :: proc(d: ^Doc, lo_in, hi_in: int, r: Restyle) -> (changed: bool) {
	lo, hi := clamp_offset(d, lo_in), clamp_offset(d, hi_in)
	if lo >= hi {
		d.typing = insertion_style(d, lo, lo)
		restyle_one(&d.typing, r)
		d.has_typing, d.typing_at = true, lo
		return false
	}
	push_undo(d)
	a := split_at(&d.runs, lo)
	b := split_at(&d.runs, hi)
	for i in a ..< b {
		restyle_one(&d.runs[i].style, r)
	}
	normalize(&d.runs)
	return true
}

// toggle_flag is one style-only transaction over [lo, hi): Off or Mixed
// turns the flag on, On turns it off. A collapsed range only sets the
// typing style and returns false.
toggle_flag :: proc(d: ^Doc, lo, hi: int, flag: Style_Flag) -> (changed: bool) {
	on := range_state(d, lo, hi, flag) != .On
	return restyle(d, lo, hi, {flag = flag, on = on})
}

set_family :: proc(d: ^Doc, lo, hi: int, family: u8) -> bool {
	return restyle(d, lo, hi, {attr = .Family, value = {family = family}})
}

set_size :: proc(d: ^Doc, lo, hi: int, size: u8) -> bool {
	return restyle(d, lo, hi, {attr = .Size, value = {size = size}})
}

set_color :: proc(d: ^Doc, lo, hi: int, c: dagda.Color) -> bool {
	return restyle(d, lo, hi, {attr = .Color, value = {color = c}})
}

set_highlight :: proc(d: ^Doc, lo, hi: int, c: dagda.Color) -> bool {
	return restyle(d, lo, hi, {attr = .Highlight, value = {highlight = c}})
}

// set_align aligns every paragraph [lo, hi] touches, as one transaction.
set_align :: proc(d: ^Doc, lo, hi: int, align: Align) -> bool {
	p0 := paragraph_index(d.text, clamp_offset(d, lo))
	p1 := paragraph_index(d.text, clamp_offset(d, hi))
	same := true
	for p in p0 ..= p1 { if d.paras[p].align != align { same = false } }
	if same { return false }
	push_undo(d)
	for p in p0 ..= p1 { d.paras[p].align = align }
	return true
}

// set_para_style gives every paragraph [lo, hi] touches the style, and
// clears the direct bold, italic and size inside them, as one transaction.
set_para_style :: proc(d: ^Doc, lo, hi: int, style: Para_Style) -> bool {
	p0 := paragraph_index(d.text, clamp_offset(d, lo))
	p1 := paragraph_index(d.text, clamp_offset(d, hi))
	push_undo(d)
	for p in p0 ..= p1 {
		d.paras[p].style = style
		s, e := paragraph_range(d.text, p)
		if s >= e { continue }
		a := split_at(&d.runs, s)
		b := split_at(&d.runs, e)
		for i in a ..< b {
			st := &d.runs[i].style
			st.set -= {.Bold, .Italic}
			st.on -= {.Bold, .Italic}
			st.size = 0
		}
	}
	normalize(&d.runs)
	d.has_typing = false
	return true
}

// undo and redo swap the whole snapshot; the text, spans and paragraphs
// always move together.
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

// describe renders the model for inspection and tests, one paragraph per
// " | ": "[<align> <style>]" then the text with markers for what it looks
// like: *bold*, _italic_, +underline+, ~strikethrough~, and {attrs}text{}
// around text whose family, size or colour differ from the paragraph
// style's own, or that is highlighted. For example
// "[L H1] Notes | [C P] Ship *first*{s=18}big{}".
describe :: proc(d: ^Doc, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	align_name := [Align]string{.Left = "L", .Center = "C", .Right = "R"}
	ps := pieces(d, 0, len(d.text))
	pi := 0
	for para, p in d.paras {
		if p > 0 { strings.write_string(&b, " | ") }
		fmt.sbprintf(&b, "[%s %s]", align_name[para.align], PARA_LOOKS[para.style].short)
		first := true
		// Pieces of this paragraph, coalesced by look.
		for pi < len(ps) && ps[pi].para == p {
			look := effective(ps[pi].style, para)
			s, e := ps[pi].start, ps[pi].end
			pi += 1
			for pi < len(ps) && ps[pi].para == p && ps[pi].start == e && effective(ps[pi].style, para) == look {
				e = ps[pi].end
				pi += 1
			}
			if first { strings.write_byte(&b, ' '); first = false }
			write_piece(&b, d.text[s:e], look, PARA_LOOKS[para.style])
		}
	}
	return strings.to_string(b)
}

@(private = "file")
write_piece :: proc(b: ^strings.Builder, text: string, look: Look, para: Para_Look) {
	para_size := para.size
	attrs := look.family != 0 || look.size != para_size || look.color != para.color || look.highlight.a != 0
	if attrs {
		strings.write_byte(b, '{')
		sep := ""
		if look.family != 0 { fmt.sbprintf(b, "%sf=%s", sep, FAMILIES[look.family].name); sep = "," }
		if look.size != para_size { fmt.sbprintf(b, "%ss=%d", sep, look.size); sep = "," }
		if look.color != para.color { fmt.sbprintf(b, "%sc=%02X%02X%02X", sep, look.color.r, look.color.g, look.color.b); sep = "," }
		if look.highlight.a != 0 { fmt.sbprintf(b, "%sh=%02X%02X%02X", sep, look.highlight.r, look.highlight.g, look.highlight.b) }
		strings.write_byte(b, '}')
	}
	marks := [Style_Flag]u8{.Bold = '*', .Italic = '_', .Underline = '+', .Strike = '~'}
	order := [4]Style_Flag{.Strike, .Underline, .Italic, .Bold}
	for f in order { if f in look.flags { strings.write_byte(b, marks[f]) } }
	strings.write_string(b, text)
	#reverse for f in order { if f in look.flags { strings.write_byte(b, marks[f]) } }
	if attrs { strings.write_string(b, "{}") }
}
