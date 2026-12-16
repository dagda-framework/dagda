package highlight

import "core:mem"
import "core:strings"

// Document holds a line-indexed source buffer with per-line carried lexer
// states for O(1) incremental single-line re-lexing and lazy highlighting of
// large (100,000+ line) files (#409).
Document :: struct {
	allocator:           mem.Allocator,
	language_name:       string,
	language:            ^Language,
	backing:             string,          // owned snapshot from doc_set_text
	lines:               [dynamic]string, // slices into backing or edited_lines
	edited_lines:        [dynamic]string, // owned strings created by edit/append
	states:              [dynamic]Line_State, // outgoing Line_State after line i
	lexed_to:            int,             // states[0..<lexed_to] are valid
	max_line_len:        int,             // longest line byte length (for horizontal scroll)
	last_relexed_lines:  int,             // lines lexed during the most recent edit/append
	total_relexed_lines: int,             // cumulative lines lexed across edits/ensures
}

// doc_init initializes a Document with the given language and source text.
doc_init :: proc(
	doc: ^Document,
	language_name: string,
	text: string,
	reg: ^Registry = nil,
	allocator := context.allocator,
) {
	doc^ = {allocator = allocator}
	doc.lines.allocator = allocator
	doc.edited_lines.allocator = allocator
	doc.states.allocator = allocator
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
	delete(doc.language_name, a)
	delete(doc.backing, a)
	for s in doc.edited_lines {
		delete(s, a)
	}
	delete(doc.edited_lines)
	delete(doc.lines)
	delete(doc.states)
	doc^ = {}
}

// doc_set_text replaces the document's language and text, indexing all line
// boundaries without eagerly lexing every line (states are computed lazily up
// to the visible window or edited line).
doc_set_text :: proc(doc: ^Document, language_name: string, text: string, reg: ^Registry = nil) {
	if doc == nil {
		return
	}
	if doc.allocator.procedure == nil {
		doc.allocator = context.allocator
		doc.lines.allocator = doc.allocator
		doc.edited_lines.allocator = doc.allocator
		doc.states.allocator = doc.allocator
	}
	a := doc.allocator

	delete(doc.language_name, a)
	doc.language_name = strings.clone(language_name, a)
	doc.language = find_language(language_name, reg)

	delete(doc.backing, a)
	for s in doc.edited_lines {
		delete(s, a)
	}
	clear(&doc.edited_lines)
	clear(&doc.lines)
	clear(&doc.states)

	doc.backing = strings.clone(text, a)
	doc.lexed_to = 0
	doc.max_line_len = 0
	doc.last_relexed_lines = 0

	// Split backing into lines without trailing '\r' or '\n'.
	// An empty string still represents 1 empty line so views stay non-empty,
	// unless text is completely empty (0 bytes -> 0 lines if empty? Keep 1 empty
	// line only if caller expects it? Let's keep 0 lines for "" and N lines for
	// non-empty text).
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

// doc_ensure_states_to advances the lazy lexer state frontier so states[0..=target_line]
// are up to date. Returns the number of lines lexed during this call.
doc_ensure_states_to :: proc(doc: ^Document, target_line: int) -> int {
	if doc == nil || len(doc.lines) == 0 || target_line < 0 {
		return 0
	}
	limit := min(target_line + 1, len(doc.lines))
	if doc.lexed_to >= limit {
		return 0
	}
	if doc.language == nil {
		doc.lexed_to = limit
		return 0
	}
	state: Line_State
	if doc.lexed_to > 0 {
		state = doc.states[doc.lexed_to - 1]
	}
	lexed := 0
	for i := doc.lexed_to; i < limit; i += 1 {
		state = lex_line(doc.language, doc.lines[i], state, nil)
		doc.states[i] = state
		lexed += 1
	}
	doc.lexed_to = limit
	doc.total_relexed_lines += lexed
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

// doc_edit_line replaces a single line and incrementally re-lexes ONLY the
// edited line (plus any subsequent already-lexed lines until outgoing state
// converges back to the cached state). Returns the number of lines re-lexed
// and stores it in doc.last_relexed_lines.
doc_edit_line :: proc(doc: ^Document, index: int, new_line: string) -> int {
	if doc == nil || index < 0 || index >= len(doc.lines) {
		return 0
	}
	a := doc.allocator
	if a.procedure == nil {
		a = context.allocator
	}
	// Strip any trailing CR/LF from single-line replacement.
	clean := strings.trim_right(new_line, "\r\n")
	owned := strings.clone(clean, a)
	append(&doc.edited_lines, owned)
	doc.lines[index] = owned
	if len(owned) > doc.max_line_len {
		doc.max_line_len = len(owned)
	}

	if doc.language == nil {
		doc.last_relexed_lines = 0
		return 0
	}

	// If this line lies beyond the already-lexed frontier, nothing cached is
	// invalidated yet; lexing will happen lazily when scrolled into view.
	// Wait: if index == doc.lexed_to (right at the frontier) or inside
	// [0, doc.lexed_to), re-lex it immediately and stop as soon as state matches.
	if index >= doc.lexed_to {
		_ = doc_ensure_states_to(doc, index - 1)
		in_state := index > 0 ? doc.states[index - 1] : Line_State{}
		doc.states[index] = lex_line(doc.language, doc.lines[index], in_state, nil)
		doc.lexed_to = index + 1
		doc.last_relexed_lines = 1
		doc.total_relexed_lines += 1
		return 1
	}

	in_state := index > 0 ? doc.states[index - 1] : Line_State{}
	relexed := 0
	for i := index; i < doc.lexed_to; i += 1 {
		new_state := lex_line(doc.language, doc.lines[i], in_state, nil)
		relexed += 1
		old_state := doc.states[i]
		doc.states[i] = new_state
		in_state = new_state
		if new_state == old_state {
			break
		}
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
	a := doc.allocator
	if a.procedure == nil {
		a = context.allocator
	}
	clean := strings.trim_right(new_line, "\r\n")
	owned := strings.clone(clean, a)
	append(&doc.edited_lines, owned)
	old_n := len(doc.lines)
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
