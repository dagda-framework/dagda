package highlight

import "core:mem"
import "core:strings"

// Default upper bound on lines re-lexed synchronously inside a single
// doc_edit_line call when an edit changes carried state without converging
// (e.g. opening an unclosed block comment near the top of a 100k-line file).
// Beyond this bound, lexed_to is pulled back to the last updated line so the
// remainder stays lazy and frame times stay strictly bounded (#409).
DEFAULT_EDIT_RELEX_BUDGET :: 256

// Owned_Line_Slot double-buffers edited line text so an edit between frames
// never rewrites or frees the buffer still borrowed by the on-screen frame.
Owned_Line_Slot :: struct {
	bufs:        [2][dynamic]u8,
	active:      u8,
	written_gen: u64,
}

// Document holds a line-indexed source buffer with per-line carried lexer
// states for O(1) incremental single-line re-lexing and lazy, bounded-chunk
// highlighting of large (100,000+ line) files (#409).
Document :: struct {
	allocator:           mem.Allocator,
	language_name:       string,
	language:            ^Language,
	backing:             string,                  // owned snapshot from doc_set_text
	lines:               [dynamic]string,         // slices into backing or owned_lines
	owned_lines:         map[int]Owned_Line_Slot, // double-buffered per-line buffers for edited/appended lines
	states:              [dynamic]Line_State,     // outgoing Line_State after line i
	lexed_to:            int,                     // states[0..<lexed_to] are valid
	max_line_len:        int,                     // longest line byte length (for horizontal scroll)
	last_relexed_lines:  int,                     // exact lines lexed during the most recent edit/append
	total_relexed_lines: int,                     // cumulative lines lexed across edits/ensures
	frame_gen:           u64,                     // advanced by doc_begin_frame on each view rebuild
	backing_gen:         u64,                     // frame_gen when backing was allocated
	retired_bufs:        [dynamic][dynamic]u8,    // oversized/replaced line buffers freed on next doc_begin_frame
	retired_strings:     [dynamic]string,         // replaced backing strings freed on next doc_begin_frame
}

@(private = "file")
doc_ensure_allocators :: proc(doc: ^Document) -> mem.Allocator {
	if doc.allocator.procedure == nil {
		doc.allocator = context.allocator
		doc.lines.allocator = doc.allocator
		doc.owned_lines.allocator = doc.allocator
		doc.states.allocator = doc.allocator
		doc.retired_bufs.allocator = doc.allocator
		doc.retired_strings.allocator = doc.allocator
	}
	if doc.frame_gen == 0 {
		doc.frame_gen = 1
	}
	return doc.allocator
}

@(private = "file")
doc_free_retired :: proc(doc: ^Document) {
	if doc == nil {
		return
	}
	a := doc.allocator
	if a.procedure == nil {
		a = context.allocator
	}
	for buf in doc.retired_bufs {
		delete(buf)
	}
	clear(&doc.retired_bufs)
	for s in doc.retired_strings {
		delete(s, a)
	}
	clear(&doc.retired_strings)
}

// doc_begin_frame marks the start of a new view/canvas build: any buffers
// retired while the previous on-screen frame was live are freed, and frame_gen
// advances so edits made after this build never overwrite or free strings
// borrowed by the frame being constructed.
doc_begin_frame :: proc(doc: ^Document) {
	if doc == nil {
		return
	}
	doc_free_retired(doc)
	if doc.frame_gen == 0 {
		doc.frame_gen = 1
	}
	doc.frame_gen += 1
}

// doc_init initializes a Document with the given language and source text.
doc_init :: proc(
	doc: ^Document,
	language_name: string,
	text: string,
	reg: ^Registry = nil,
	allocator := context.allocator,
) {
	doc^ = {allocator = allocator, frame_gen = 1}
	doc.lines.allocator = allocator
	doc.owned_lines.allocator = allocator
	doc.states.allocator = allocator
	doc.retired_bufs.allocator = allocator
	doc.retired_strings.allocator = allocator
	doc_set_text(doc, language_name, text, reg)
}

// doc_destroy frees all memory owned by doc.
doc_destroy :: proc(doc: ^Document) {
	if doc == nil {
		return
	}
	a := doc.allocator
	if a.procedure == nil {
		a = context.allocator
	}
	doc_free_retired(doc)
	delete(doc.retired_bufs)
	delete(doc.retired_strings)
	delete(doc.language_name, a)
	delete(doc.backing, a)
	for _, slot in doc.owned_lines {
		delete(slot.bufs[0])
		delete(slot.bufs[1])
	}
	delete(doc.owned_lines)
	delete(doc.lines)
	delete(doc.states)
	doc^ = {}
}

// doc_set_text replaces the document's language and text, indexing all line
// boundaries without eagerly lexing every line (states are computed lazily in
// bounded chunks up to the visible window). Any buffers still borrowed by the
// on-screen frame are retired until the next doc_begin_frame.
doc_set_text :: proc(doc: ^Document, language_name: string, text: string, reg: ^Registry = nil) {
	if doc == nil {
		return
	}
	a := doc_ensure_allocators(doc)

	delete(doc.language_name, a)
	doc.language_name = strings.clone(language_name, a)
	doc.language = find_language(language_name, reg)

	if len(doc.backing) > 0 {
		if doc.backing_gen != doc.frame_gen {
			append(&doc.retired_strings, doc.backing)
		} else {
			delete(doc.backing, a)
		}
		doc.backing = ""
	}
	for _, slot in doc.owned_lines {
		active := slot.active
		other := 1 - active
		if slot.written_gen != doc.frame_gen {
			if cap(slot.bufs[active]) > 0 {
				append(&doc.retired_bufs, slot.bufs[active])
			} else {
				delete(slot.bufs[active])
			}
			delete(slot.bufs[other])
		} else {
			delete(slot.bufs[active])
			if cap(slot.bufs[other]) > 0 {
				append(&doc.retired_bufs, slot.bufs[other])
			} else {
				delete(slot.bufs[other])
			}
		}
	}
	clear(&doc.owned_lines)
	clear(&doc.lines)
	clear(&doc.states)

	doc.backing = strings.clone(text, a)
	doc.backing_gen = doc.frame_gen
	doc.lexed_to = 0
	doc.max_line_len = 0
	doc.last_relexed_lines = 0

	s := doc.backing
	if len(s) > 0 {
		// Pre-count newlines for a single allocation on 100k-line files.
		nl_count := 1
		for i in 0 ..< len(s) {
			if s[i] == '\n' {
				nl_count += 1
			}
		}
		reserve(&doc.lines, nl_count)
		reserve(&doc.states, nl_count)

		start := 0
		for i := 0; i <= len(s); i += 1 {
			if i == len(s) || s[i] == '\n' {
				end := i
				if end > start && s[end - 1] == '\r' {
					end -= 1
				}
				// Omit trailing phantom empty line when text ends with '\n'.
				if i == len(s) && start == len(s) && len(doc.lines) > 0 {
					break
				}
				line := s[start:end]
				append(&doc.lines, line)
				append(&doc.states, Line_State{})
				if len(line) > doc.max_line_len {
					doc.max_line_len = len(line)
				}
				start = i + 1
			}
		}
	}
}

// doc_set_language changes the active language and invalidates cached states.
doc_set_language :: proc(doc: ^Document, language_name: string, reg: ^Registry = nil) {
	if doc == nil {
		return
	}
	a := doc.allocator
	if a.procedure == nil {
		a = context.allocator
	}
	delete(doc.language_name, a)
	doc.language_name = strings.clone(language_name, a)
	doc.language = find_language(language_name, reg)
	doc.lexed_to = 0
	for &st in doc.states {
		st = {}
	}
}

doc_line_count :: proc(doc: ^Document) -> int {
	return doc == nil ? 0 : len(doc.lines)
}

doc_line :: proc(doc: ^Document, index: int) -> string {
	if doc == nil || index < 0 || index >= len(doc.lines) {
		return ""
	}
	return doc.lines[index]
}

// doc_has_state reports whether line index's incoming lexer state is already
// computed (so doc_lex_line can highlight it in O(1) without advancing the
// frontier across prior lines).
doc_has_state :: proc(doc: ^Document, index: int) -> bool {
	if doc == nil || doc.language == nil || index <= 0 {
		return true
	}
	return index <= doc.lexed_to
}

// doc_lex_chunk advances the lazy lexer state frontier toward target_line by
// at most max_lines lines (or all the way when max_lines <= 0). Returns the
// exact number of lines lexed and whether the frontier now covers target_line.
doc_lex_chunk :: proc(doc: ^Document, target_line: int, max_lines: int) -> (lexed: int, reached: bool) {
	if doc == nil || len(doc.lines) == 0 || target_line < 0 {
		return 0, true
	}
	limit := min(target_line + 1, len(doc.lines))
	if doc.lexed_to >= limit {
		return 0, true
	}
	if doc.language == nil {
		doc.lexed_to = limit
		return 0, true
	}
	stop := limit
	if max_lines > 0 && doc.lexed_to + max_lines < stop {
		stop = doc.lexed_to + max_lines
	}
	state: Line_State
	if doc.lexed_to > 0 {
		state = doc.states[doc.lexed_to - 1]
	}
	for i := doc.lexed_to; i < stop; i += 1 {
		state = lex_line(doc.language, doc.lines[i], state, nil)
		doc.states[i] = state
		lexed += 1
	}
	doc.lexed_to = stop
	doc.total_relexed_lines += lexed
	return lexed, doc.lexed_to >= limit
}

// doc_ensure_states_to advances the lazy lexer state frontier so states[0..=target_line]
// are up to date. Returns the exact number of lines lexed during this call.
doc_ensure_states_to :: proc(doc: ^Document, target_line: int) -> int {
	lexed, _ := doc_lex_chunk(doc, target_line, 0)
	return lexed
}

// doc_in_state returns the incoming Line_State for line index (computing the
// lazy frontier up to index - 1 if needed).
doc_in_state :: proc(doc: ^Document, index: int) -> Line_State {
	if doc == nil || index <= 0 || index > len(doc.lines) {
		return {}
	}
	_ = doc_ensure_states_to(doc, index - 1)
	return doc.states[index - 1]
}

// doc_lex_line lexes line index into out (clearing out first) using the cached
// incoming Line_State, and records the outgoing state if at the frontier.
doc_lex_line :: proc(doc: ^Document, index: int, out: ^[dynamic]Token) -> Line_State {
	if out != nil {
		clear(out)
	}
	if doc == nil || index < 0 || index >= len(doc.lines) || doc.language == nil {
		return {}
	}
	in_state := doc_in_state(doc, index)
	out_state := lex_line(doc.language, doc.lines[index], in_state, out)
	if index == doc.lexed_to {
		doc.states[index] = out_state
		doc.lexed_to = index + 1
	}
	return out_state
}

@(private = "file")
doc_store_owned_line :: proc(doc: ^Document, index: int, clean: string) -> string {
	a := doc_ensure_allocators(doc)
	if slot, exists := &doc.owned_lines[index]; exists {
		side := slot.active
		if slot.written_gen != doc.frame_gen {
			// The active buffer may still be borrowed by the on-screen frame.
			// Never rewrite or free it before the next doc_begin_frame: retire
			// it if oversized, and write into the alternate buffer instead.
			old_buf := &slot.bufs[side]
			if cap(old_buf^) > 4096 && len(clean) * 4 < cap(old_buf^) {
				append(&doc.retired_bufs, old_buf^)
				old_buf^ = {}
			}
			side = 1 - side
		}
		buf := &slot.bufs[side]
		if cap(buf^) > 4096 && len(clean) * 4 < cap(buf^) {
			delete(buf^)
			buf^ = make([dynamic]u8, 0, len(clean), a)
		} else if buf.allocator.procedure == nil {
			buf^ = make([dynamic]u8, 0, len(clean), a)
		} else {
			clear(buf)
		}
		append(buf, clean)
		slot.active = side
		slot.written_gen = doc.frame_gen
		return string(buf[:])
	}
	buf := make([dynamic]u8, 0, len(clean), a)
	append(&buf, clean)
	doc.owned_lines[index] = Owned_Line_Slot{
		bufs        = {0 = buf},
		active      = 0,
		written_gen = doc.frame_gen,
	}
	return string(doc.owned_lines[index].bufs[0][:])
}

// doc_edit_line replaces a single line, reusing/freeing any previous owned
// line buffer, and incrementally re-lexes ONLY the edited line plus subsequent
// already-lexed lines until outgoing state converges back to the cached state
// or max_relex lines have been lexed.
//
// - If index > doc.lexed_to (past the lazy frontier), no cached state is
//   invalidated: 0 lines are lexed and the document stays lazy.
// - If the edit does not converge within max_relex lines (when max_relex > 0,
//   default DEFAULT_EDIT_RELEX_BUDGET), doc.lexed_to is pulled back to the
//   last updated line + 1 so subsequent lines remain lazy.
// - Returns the exact number of lines lexed and records it in
//   doc.last_relexed_lines.
doc_edit_line :: proc(
	doc: ^Document,
	index: int,
	new_line: string,
	max_relex := DEFAULT_EDIT_RELEX_BUDGET,
) -> int {
	if doc == nil || index < 0 || index >= len(doc.lines) {
		return 0
	}
	clean := strings.trim_right(new_line, "\r\n")
	owned := doc_store_owned_line(doc, index, clean)
	doc.lines[index] = owned
	if len(owned) > doc.max_line_len {
		doc.max_line_len = len(owned)
	}

	if doc.language == nil {
		doc.last_relexed_lines = 0
		return 0
	}

	// Past the already-lexed frontier: no cached state is invalidated, so
	// stay lazy and report the true relexed count (0).
	if index > doc.lexed_to {
		doc.last_relexed_lines = 0
		return 0
	}

	// Right at the frontier: incoming state is already cached, so lex just
	// this 1 line and advance lexed_to by 1.
	if index == doc.lexed_to {
		in_state := index > 0 ? doc.states[index - 1] : Line_State{}
		doc.states[index] = lex_line(doc.language, doc.lines[index], in_state, nil)
		doc.lexed_to = index + 1
		doc.last_relexed_lines = 1
		doc.total_relexed_lines += 1
		return 1
	}

	in_state := index > 0 ? doc.states[index - 1] : Line_State{}
	relexed := 0
	converged := false
	last_i := index
	for i := index; i < doc.lexed_to; i += 1 {
		new_state := lex_line(doc.language, doc.lines[i], in_state, nil)
		relexed += 1
		last_i = i
		old_state := doc.states[i]
		doc.states[i] = new_state
		in_state = new_state
		if new_state == old_state {
			converged = true
			break
		}
		if max_relex > 0 && relexed >= max_relex {
			break
		}
	}
	// If state did not converge back to the cached states before stopping,
	// invalidate the stale suffix by pulling lexed_to back to last_i + 1.
	if !converged && last_i + 1 < doc.lexed_to {
		doc.lexed_to = last_i + 1
	}
	doc.last_relexed_lines = relexed
	doc.total_relexed_lines += relexed
	return relexed
}

// doc_append_line appends one line at the end of doc. When the state frontier
// is already at the end of the document, it lexes only the newly appended line.
doc_append_line :: proc(doc: ^Document, new_line: string) -> int {
	if doc == nil {
		return 0
	}
	clean := strings.trim_right(new_line, "\r\n")
	old_n := len(doc.lines)
	owned := doc_store_owned_line(doc, old_n, clean)
	append(&doc.lines, owned)
	append(&doc.states, Line_State{})
	if len(owned) > doc.max_line_len {
		doc.max_line_len = len(owned)
	}

	if doc.language == nil {
		doc.last_relexed_lines = 0
		return 0
	}
	if doc.lexed_to == old_n {
		in_state := old_n > 0 ? doc.states[old_n - 1] : Line_State{}
		doc.states[old_n] = lex_line(doc.language, owned, in_state, nil)
		doc.lexed_to = old_n + 1
		doc.last_relexed_lines = 1
		doc.total_relexed_lines += 1
		return 1
	}
	doc.last_relexed_lines = 0
	return 0
}
