package markdown

import "core:mem"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"

// CommonMark + GFM linear-time inline parser (#408).
//
// Uses pre-indexed backtick runs (O(n) code spans), the standard CommonMark
// bracket stack with the 999-character link-label limit, and a doubly-linked
// delimiter stack with CommonMark's openers_bottom optimization (O(n) emphasis,
// strong, and GFM strikethrough).
//
// Parses code spans, backslash escapes, full HTML5 character references,
// angle-bracket autolinks (<https://...>, <user@host>), GFM bare URL and www.
// autolinks, inline and reference links/images, emphasis/strong (*, _, **, __)
// with CommonMark flanking rules, GFM strikethrough (~, ~~), and hard/soft
// breaks.
//
// Raw inline HTML tags (<b>, <script>, <span>, etc.) are NEVER interpreted and
// always remain literal .Text nodes.

MAX_LINK_LABEL_BYTES :: 999
MAX_AUTOLINK_DOMAIN_BYTES :: 255

// parse_link_destination parses a CommonMark link destination at the start of s
// (either `<...>` or bare non-whitespace with balanced parentheses).
@(private = "package")
parse_link_destination :: proc(s: string) -> (dest: string, consumed: int, ok: bool) {
	if len(s) == 0 {
		return "", 0, false
	}
	if s[0] == '<' {
		i := 1
		for i < len(s) {
			c := s[i]
			if c == '\n' || c == '<' {
				return "", 0, false
			}
			if c == '\\' && i + 1 < len(s) {
				i += 2
				continue
			}
			if c == '>' {
				return s[1:i], i + 1, true
			}
			i += 1
		}
		return "", 0, false
	}

	i := 0
	parens := 0
	for i < len(s) {
		c := s[i]
		if c <= 0x20 || c == 0x7F {
			break
		}
		if c == '\\' && i + 1 < len(s) && is_ascii_punct(s[i + 1]) {
			i += 2
			continue
		}
		if c == '(' {
			parens += 1
			if parens > 32 {
				return "", 0, false
			}
			i += 1
			continue
		}
		if c == ')' {
			if parens == 0 {
				break
			}
			parens -= 1
			i += 1
			continue
		}
		i += 1
	}
	if parens != 0 || i == 0 {
		return "", 0, false
	}
	return s[:i], i, true
}

// parse_link_title parses a CommonMark link title ("...", '...', or (...)).
@(private = "package")
parse_link_title :: proc(s: string) -> (title: string, consumed: int, ok: bool) {
	if len(s) < 2 {
		return "", 0, false
	}
	open := s[0]
	close_ch: u8
	switch open {
	case '"':  close_ch = '"'
	case '\'': close_ch = '\''
	case '(':  close_ch = ')'
	case:
		return "", 0, false
	}
	i := 1
	for i < len(s) {
		c := s[i]
		if c == '\\' && i + 1 < len(s) {
			i += 2
			continue
		}
		if open == '(' && c == '(' {
			return "", 0, false
		}
		if c == close_ch {
			return s[1:i], i + 1, true
		}
		i += 1
	}
	return "", 0, false
}

// unescape_string resolves CommonMark backslash escapes and character entities.
@(private = "package")
unescape_string :: proc(s: string, allocator: mem.Allocator) -> string {
	if len(s) == 0 {
		return ""
	}
	if strings.index_byte(s, '\\') < 0 && strings.index_byte(s, '&') < 0 {
		return strings.clone(s, allocator)
	}
	b: strings.Builder
	strings.builder_init_len_cap(&b, 0, len(s), allocator)
	i := 0
	for i < len(s) {
		if s[i] == '\\' && i + 1 < len(s) && is_ascii_punct(s[i + 1]) {
			strings.write_byte(&b, s[i + 1])
			i += 2
			continue
		}
		if s[i] == '&' {
			ebuf: [8]u8
			if dec, adv, ok := decode_entity(s[i:], &ebuf); ok {
				strings.write_string(&b, dec)
				i += adv
				continue
			}
		}
		strings.write_byte(&b, s[i])
		i += 1
	}
	return strings.to_string(b)
}

// --- Pre-indexed backtick runs (O(n) code span matching) ---------------------

@(private = "file")
Backtick_Index :: struct {
	runs:    map[int][dynamic]int,
	cursors: map[int]int,
	built:   bool,
}

@(private = "file")
backtick_index_init :: proc(idx: ^Backtick_Index, raw: string, allocator: mem.Allocator) {
	if strings.index_byte(raw, '`') < 0 {
		return
	}
	idx.built = true
	idx.runs.allocator = allocator
	idx.cursors.allocator = allocator
	i := 0
	n := len(raw)
	for i < n {
		if raw[i] == '`' {
			start := i
			for i < n && raw[i] == '`' {
				i += 1
			}
			run_len := i - start
			list := idx.runs[run_len]
			if list.allocator.procedure == nil {
				list.allocator = allocator
			}
			append(&list, start)
			idx.runs[run_len] = list
		} else {
			i += 1
		}
	}
}

@(private = "file")
backtick_index_destroy :: proc(idx: ^Backtick_Index) {
	if !idx.built {
		return
	}
	for _, list in idx.runs {
		delete(list)
	}
	delete(idx.runs)
	delete(idx.cursors)
	idx^ = {}
}

@(private = "file")
backtick_index_find_close :: proc(idx: ^Backtick_Index, run_len: int, after_pos: int) -> (close_pos: int, ok: bool) {
	if !idx.built {
		return -1, false
	}
	list, found := idx.runs[run_len]
	if !found {
		return -1, false
	}
	cur := idx.cursors[run_len]
	for cur < len(list) && list[cur] < after_pos {
		cur += 1
	}
	idx.cursors[run_len] = cur
	if cur < len(list) {
		close_pos = list[cur]
		idx.cursors[run_len] = cur + 1
		return close_pos, true
	}
	return -1, false
}

// --- Inline token, bracket stack, and doubly-linked delimiter stack ----------

@(private = "file")
Inline_Span_Kind :: enum u8 {
	Text,
	Soft_Break,
	Hard_Break,
	Code,
	Delim,
	Auto_Link,
	Wrap_Open,  // resolved link / image opener
	Wrap_Close, // resolved link / image closer
}

@(private = "file")
Inline_Token :: struct {
	kind:        Inline_Span_Kind,
	text:        string,
	url:         string,
	title:       string,
	wrap_kind:   Inline_Kind,
	delim_ch:    u8,
	delim_count: int,
	is_gfm_auto: bool,
	open_head:   int, // head index in wrap_nodes for emphasis/strong/strike opens (-1 = none)
	close_head:  int, // head index in wrap_nodes for emphasis/strong/strike closes (-1 = none)
	close_tail:  int, // tail index in wrap_nodes for emphasis/strong/strike closes (-1 = none)
}

@(private = "file")
Wrap_Node :: struct {
	kind: Inline_Kind,
	next: int,
}

@(private = "file")
Delim_Entry :: struct {
	token_idx: int,
	ch:        u8, // '*', '_', '~'
	count:     int,
	orig_len:  int,
	can_open:  bool,
	can_close: bool,
	prev:      int,
	next:      int,
}

@(private = "file")
Bracket_Entry :: struct {
	token_idx:    int,  // index in tokens of literal "[" or "!["
	raw_pos:      int,  // byte offset of '[' in raw
	delim_bottom: int,  // active delim_tail when bracket was pushed (-1 if empty)
	is_image:     bool,
	active:       bool, // deactivated for non-image links when an inner link closes
}

@(private = "file")
delim_unlink :: proc(delims: ^[dynamic]Delim_Entry, head, tail: ^int, idx: int) {
	p := delims[idx].prev
	nx := delims[idx].next
	if p >= 0 {
		delims[p].next = nx
	} else {
		head^ = nx
	}
	if nx >= 0 {
		delims[nx].prev = p
	} else {
		tail^ = p
	}
	delims[idx].prev = -1
	delims[idx].next = -1
}

@(private = "file")
delim_char_slot :: proc(ch: u8) -> int {
	switch ch {
	case '*': return 0
	case '_': return 1
	case '~': return 2
	}
	return 0
}

// process_emphasis resolves '*', '_', and '~' delimiters strictly above
// stack_bottom using CommonMark's doubly-linked stack and openers_bottom
// optimization (strictly O(n)).
@(private = "file")
process_emphasis :: proc(
	delims: ^[dynamic]Delim_Entry,
	delim_head, delim_tail: ^int,
	stack_bottom: int,
	tokens: ^[dynamic]Inline_Token,
	wrap_nodes: ^[dynamic]Wrap_Node,
) {
	// openers_bottom[char_slot][closer.orig_len % 3][closer.can_open ? 1 : 0]
	openers_bottom: [3][3][2]int
	for a in 0 ..< 3 {
		for b in 0 ..< 3 {
			openers_bottom[a][b][0] = stack_bottom
			openers_bottom[a][b][1] = stack_bottom
		}
	}

	// Start at the first active delimiter strictly after stack_bottom.
	closer := stack_bottom >= 0 ? delims[stack_bottom].next : delim_head^
	for closer >= 0 {
		cd := &delims[closer]
		if !cd.can_close || cd.count <= 0 {
			closer = cd.next
			continue
		}

		ch_slot := delim_char_slot(cd.ch)
		len_mod := cd.orig_len % 3
		co_slot := cd.can_open ? 1 : 0
		bottom := openers_bottom[ch_slot][len_mod][co_slot]

		// Walk backward along active delimiters while strictly above bottom and stack_bottom.
		oi := cd.prev
		found := -1
		for oi > stack_bottom && oi > bottom {
			od := &delims[oi]
			if od.can_open && od.count > 0 && od.ch == cd.ch {
				if cd.ch == '~' {
					// GFM strikethrough requires exact count match (1==1 or 2==2).
					if od.orig_len == cd.orig_len {
						found = oi
						break
					}
				} else {
					// CommonMark rule of 3 for '*' and '_'.
					if (od.can_close || cd.can_open) &&
					   (cd.orig_len % 3 != 0) &&
					   ((od.orig_len + cd.orig_len) % 3 == 0) {
						oi = od.prev
						continue
					}
					found = oi
					break
				}
			}
			oi = od.prev
		}

		if found < 0 {
			// Remember that no compatible opener exists at or below cd.prev.
			if cd.prev > openers_bottom[ch_slot][len_mod][co_slot] {
				openers_bottom[ch_slot][len_mod][co_slot] = cd.prev
			}
			next_c := cd.next
			if !cd.can_open {
				delim_unlink(delims, delim_head, delim_tail, closer)
			}
			closer = next_c
			continue
		}

		od := &delims[found]
		use_n := 1
		wkind := Inline_Kind.Emphasis
		if cd.ch == '~' {
			use_n = cd.count
			wkind = .Strikethrough
		} else if od.count >= 2 && cd.count >= 2 {
			use_n = 2
			wkind = .Strong
		}

		od.count -= use_n
		cd.count -= use_n
		tokens[od.token_idx].delim_count = od.count
		tokens[cd.token_idx].delim_count = cd.count

		// Record open on opener (push to head -> emits outermost first).
		onode_idx := len(wrap_nodes^)
		append(wrap_nodes, Wrap_Node{kind = wkind, next = tokens[od.token_idx].open_head})
		tokens[od.token_idx].open_head = onode_idx

		// Record close on closer (append to tail -> emits innermost first).
		cnode_idx := len(wrap_nodes^)
		append(wrap_nodes, Wrap_Node{kind = wkind, next = -1})
		if tokens[cd.token_idx].close_head < 0 {
			tokens[cd.token_idx].close_head = cnode_idx
			tokens[cd.token_idx].close_tail = cnode_idx
		} else {
			wrap_nodes[tokens[cd.token_idx].close_tail].next = cnode_idx
			tokens[cd.token_idx].close_tail = cnode_idx
		}

		// O(1) unlink of all intervening delimiters strictly between found and closer.
		delims[found].next = closer
		delims[closer].prev = found

		if od.count == 0 {
			delim_unlink(delims, delim_head, delim_tail, found)
		}
		if cd.count == 0 {
			next_c := delims[closer].next
			delim_unlink(delims, delim_head, delim_tail, closer)
			closer = next_c
		}
	}

	// Remove all remaining unmatched delimiters strictly above stack_bottom.
	if stack_bottom >= 0 {
		delims[stack_bottom].next = -1
		delim_tail^ = stack_bottom
	} else {
		delim_head^ = -1
		delim_tail^ = -1
	}
}

@(private = "file")
deactivate_open_links :: proc(brackets: ^[dynamic]Bracket_Entry) {
	for k := len(brackets^) - 1; k >= 0; k -= 1 {
		if !brackets[k].is_image {
			if !brackets[k].active {
				break
			}
			brackets[k].active = false
		}
	}
}

// is_valid_link_label_raw checks CommonMark 4.7 constraints on a link label:
// at most 999 bytes, no unescaped '[' or ']', and at least one non-whitespace byte.
@(private = "file")
is_valid_link_label_raw :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > MAX_LINK_LABEL_BYTES {
		return false
	}
	has_non_ws := false
	i := 0
	for i < len(s) {
		c := s[i]
		if c == '\\' && i + 1 < len(s) {
			has_non_ws = true
			i += 2
			continue
		}
		if c == '[' || c == ']' {
			return false
		}
		if c != ' ' && c != '\t' && c != '\n' && c != '\r' {
			has_non_ws = true
		}
		i += 1
	}
	return has_non_ws
}

// scan_ref_label scans `[label]` at s[0] == '[' with the CommonMark 999-byte
// link-label limit. Returns label slice inside brackets and consumed bytes.
@(private = "file")
scan_ref_label :: proc(s: string) -> (label: string, consumed: int, ok: bool) {
	if len(s) < 2 || s[0] != '[' {
		return "", 0, false
	}
	i := 1
	limit := min(len(s), 1 + MAX_LINK_LABEL_BYTES + 1)
	for i < limit {
		c := s[i]
		if c == '\\' && i + 1 < len(s) {
			i += 2
			continue
		}
		if c == '[' {
			return "", 0, false
		}
		if c == ']' {
			if i - 1 > MAX_LINK_LABEL_BYTES {
				return "", 0, false
			}
			return s[1:i], i + 1, true
		}
		i += 1
	}
	return "", 0, false
}

// match_link_after_close_bracket attempts to match `(...)`, `[ref]`, `[]`, or
// shortcut `[label]` immediately at the closing `']'` at `raw[close_pos]`.
@(private = "file")
match_link_after_close_bracket :: proc(
	doc: ^Document,
	raw: string,
	open_bracket_pos: int,
	close_pos: int,
) -> (url, title: string, end_pos: int, ok: bool) {
	after := close_pos + 1
	n := len(raw)

	// Case 1: Inline link/image `[label](dest "title")`.
	if after < n && raw[after] == '(' {
		k := after + 1
		for k < n && (raw[k] == ' ' || raw[k] == '\t' || raw[k] == '\n') {
			k += 1
		}
		if k < n && raw[k] == ')' {
			return "", "", k + 1, true
		}
		dest_raw, dest_adv, dest_ok := parse_link_destination(raw[k:])
		if dest_ok {
			k += dest_adv
			ws_before_title := k
			for k < n && (raw[k] == ' ' || raw[k] == '\t' || raw[k] == '\n') {
				k += 1
			}
			t_raw := ""
			if k > ws_before_title && k < n && (raw[k] == '"' || raw[k] == '\'' || raw[k] == '(') {
				if tr, ta, tok := parse_link_title(raw[k:]); tok {
					t_raw = tr
					k += ta
					for k < n && (raw[k] == ' ' || raw[k] == '\t' || raw[k] == '\n') {
						k += 1
					}
				}
			}
			if k < n && raw[k] == ')' {
				u := unescape_string(dest_raw, context.temp_allocator)
				defer delete(u, context.temp_allocator)
				t := unescape_string(t_raw, context.temp_allocator)
				defer delete(t, context.temp_allocator)
				return doc_own_string(doc, u), doc_own_string(doc, t), k + 1, true
			}
		}
	}

	// Case 2: Full reference `[label][ref]` or collapsed `[label][]`.
	if after < n && raw[after] == '[' {
		if ref_raw, ref_adv, ref_ok := scan_ref_label(raw[after:]); ref_ok {
			if len(ref_raw) > 0 {
				norm := normalize_link_label(ref_raw, context.temp_allocator)
				defer delete(norm, context.temp_allocator)
				if def, dok := doc_find_link_def(doc, norm); dok {
					return def.url, def.title, after + ref_adv, true
				}
				// Valid full reference syntax `[label][ref]` that didn't match a def
				// must not fall back to shortcut reference `[label]`.
				return "", "", 0, false
			}
			// Collapsed reference `[label][]`.
			label_raw := raw[open_bracket_pos + 1:close_pos]
			if is_valid_link_label_raw(label_raw) {
				norm := normalize_link_label(label_raw, context.temp_allocator)
				defer delete(norm, context.temp_allocator)
				if def, dok := doc_find_link_def(doc, norm); dok {
					return def.url, def.title, after + ref_adv, true
				}
			}
			return "", "", 0, false
		}
	}

	// Case 3: Shortcut reference `[label]` (if not followed by valid `[ref]` or `[]`).
	label_raw := raw[open_bracket_pos + 1:close_pos]
	if is_valid_link_label_raw(label_raw) {
		norm := normalize_link_label(label_raw, context.temp_allocator)
		defer delete(norm, context.temp_allocator)
		if def, dok := doc_find_link_def(doc, norm); dok {
			return def.url, def.title, after, true
		}
	}

	return "", "", 0, false
}

@(private = "package")
parse_inline_content :: proc(doc: ^Document, block_idx: int, raw: string, lim: Limits) {
	if len(raw) == 0 {
		return
	}

	// Zero-allocation fast path for plain text containing no inline syntax bytes.
	has_syntax := false
	for k in 0 ..< len(raw) {
		switch raw[k] {
		case '\\', '\n', '`', '&', '<', '[', ']', '!', '*', '_', '~', ':', '.':
			has_syntax = true
		}
		if has_syntax {
			break
		}
	}
	if !has_syntax {
		emit_text_inline(doc, block_idx, -1, raw, lim)
		return
	}

	bt_idx: Backtick_Index
	backtick_index_init(&bt_idx, raw, context.temp_allocator)
	defer backtick_index_destroy(&bt_idx)

	tokens := make([dynamic]Inline_Token, 0, 16, context.temp_allocator)
	defer delete(tokens)

	wrap_nodes := make([dynamic]Wrap_Node, 0, 16, context.temp_allocator)
	defer delete(wrap_nodes)

	delims := make([dynamic]Delim_Entry, 0, 16, context.temp_allocator)
	defer delete(delims)
	delim_head := -1
	delim_tail := -1

	brackets := make([dynamic]Bracket_Entry, 0, 8, context.temp_allocator)
	defer delete(brackets)

	text_buf: strings.Builder
	strings.builder_init(&text_buf, context.temp_allocator)
	defer strings.builder_destroy(&text_buf)
	raw_seg_start := -1
	raw_seg_end := -1

	append_tok :: proc(tokens: ^[dynamic]Inline_Token, tok: Inline_Token) -> int {
		t := tok
		t.open_head = -1
		t.close_head = -1
		t.close_tail = -1
		idx := len(tokens^)
		append(tokens, t)
		return idx
	}

	materialize_buf :: proc(raw: string, tb: ^strings.Builder, seg_s, seg_e: ^int) {
		if seg_s^ >= 0 {
			strings.write_string(tb, raw[seg_s^:seg_e^])
			seg_s^ = -1
			seg_e^ = -1
		}
	}

	write_raw_slice :: proc(raw: string, tb: ^strings.Builder, seg_s, seg_e: ^int, a, b: int) {
		if a >= b {
			return
		}
		if strings.builder_len(tb^) == 0 {
			if seg_s^ < 0 {
				seg_s^ = a
				seg_e^ = b
				return
			}
			if seg_e^ == a {
				seg_e^ = b
				return
			}
		}
		materialize_buf(raw, tb, seg_s, seg_e)
		strings.write_string(tb, raw[a:b])
	}

	flush_text :: proc(doc: ^Document, raw: string, tokens: ^[dynamic]Inline_Token, tb: ^strings.Builder, seg_s, seg_e: ^int) {
		if strings.builder_len(tb^) == 0 {
			if seg_s^ >= 0 && seg_e^ > seg_s^ {
				// raw is already owned by doc (source or owned_strings): zero allocation.
				append_tok(tokens, Inline_Token{kind = .Text, text = raw[seg_s^:seg_e^]})
			}
			seg_s^ = -1
			seg_e^ = -1
			return
		}
		s := doc_own_string(doc, strings.to_string(tb^))
		strings.builder_reset(tb)
		seg_s^ = -1
		seg_e^ = -1
		append_tok(tokens, Inline_Token{kind = .Text, text = s})
	}

	i := 0
	n := len(raw)
	for i < n {
		c := raw[i]

		// 1. Backslash escape or backslash hard break.
		if c == '\\' {
			if i + 1 < n {
				nxt := raw[i + 1]
				if nxt == '\n' {
					flush_text(doc, raw, &tokens, &text_buf, &raw_seg_start, &raw_seg_end)
					append_tok(&tokens, Inline_Token{kind = .Hard_Break})
					i += 2
					for i < n && (raw[i] == ' ' || raw[i] == '\t') {
						i += 1
					}
					continue
				}
				if is_ascii_punct(nxt) {
					materialize_buf(raw, &text_buf, &raw_seg_start, &raw_seg_end)
					strings.write_byte(&text_buf, nxt)
					i += 2
					continue
				}
			}
			write_raw_slice(raw, &text_buf, &raw_seg_start, &raw_seg_end, i, i + 1)
			i += 1
			continue
		}

		// 2. Newline (hard break if >= 2 trailing spaces, else soft break).
		if c == '\n' {
			pending_s := strings.builder_len(text_buf) > 0 ? strings.to_string(text_buf) : (raw_seg_start >= 0 ? raw[raw_seg_start:raw_seg_end] : "")
			trailing_sp := 0
			for k := len(pending_s) - 1; k >= 0 && pending_s[k] == ' '; k -= 1 {
				trailing_sp += 1
			}
			if trailing_sp >= 2 {
				trim_len := len(pending_s) - trailing_sp
				if trim_len > 0 {
					s := strings.builder_len(text_buf) > 0 ? doc_own_string(doc, pending_s[:trim_len]) : pending_s[:trim_len]
					append_tok(&tokens, Inline_Token{kind = .Text, text = s})
				}
				strings.builder_reset(&text_buf)
				raw_seg_start = -1
				raw_seg_end = -1
				append_tok(&tokens, Inline_Token{kind = .Hard_Break})
			} else {
				if trailing_sp == 1 {
					trim_len := len(pending_s) - 1
					if trim_len > 0 {
						s := strings.builder_len(text_buf) > 0 ? doc_own_string(doc, pending_s[:trim_len]) : pending_s[:trim_len]
						append_tok(&tokens, Inline_Token{kind = .Text, text = s})
					}
					strings.builder_reset(&text_buf)
					raw_seg_start = -1
					raw_seg_end = -1
				} else {
					flush_text(doc, raw, &tokens, &text_buf, &raw_seg_start, &raw_seg_end)
				}
				append_tok(&tokens, Inline_Token{kind = .Soft_Break})
			}
			i += 1
			for i < n && (raw[i] == ' ' || raw[i] == '\t') {
				i += 1
			}
			continue
		}

		// 3. Code span (`...`) using pre-indexed backtick runs (O(1) amortized).
		if c == '`' {
			bt_start := i
			for i < n && raw[i] == '`' {
				i += 1
			}
			bt_len := i - bt_start
			if close_pos, found := backtick_index_find_close(&bt_idx, bt_len, i); found {
				flush_text(doc, raw, &tokens, &text_buf, &raw_seg_start, &raw_seg_end)
				code_txt := normalize_code_span(doc, raw[i:close_pos])
				append_tok(&tokens, Inline_Token{kind = .Code, text = code_txt})
				i = close_pos + bt_len
			} else {
				write_raw_slice(raw, &text_buf, &raw_seg_start, &raw_seg_end, bt_start, i)
			}
			continue
		}

		// 4. Character entity / numeric reference (&...;).
		if c == '&' {
			ebuf: [8]u8
			if dec, adv, ok := decode_entity(raw[i:], &ebuf); ok {
				materialize_buf(raw, &text_buf, &raw_seg_start, &raw_seg_end)
				strings.write_string(&text_buf, dec)
				i += adv
				continue
			}
			write_raw_slice(raw, &text_buf, &raw_seg_start, &raw_seg_end, i, i + 1)
			i += 1
			continue
		}

		// 5. Angle-bracket autolink (<https://...> or <user@host>); raw HTML stays literal text.
		if c == '<' {
			if url, label, adv, ok := match_angle_autolink(doc, raw[i:]); ok {
				flush_text(doc, raw, &tokens, &text_buf, &raw_seg_start, &raw_seg_end)
				append_tok(&tokens, Inline_Token{kind = .Auto_Link, text = label, url = url, is_gfm_auto = false})
				deactivate_open_links(&brackets)
				i += adv
				continue
			}
			write_raw_slice(raw, &text_buf, &raw_seg_start, &raw_seg_end, i, i + 1)
			i += 1
			continue
		}

		// 6. GFM bare URL autolink (https://..., http://...) and www. autolink.
		if (c == 'h' || c == 'H') && (i == 0 || is_autolink_boundary_before(raw[i - 1])) {
			if url, adv, ok := match_gfm_bare_url(doc, raw[i:]); ok {
				flush_text(doc, raw, &tokens, &text_buf, &raw_seg_start, &raw_seg_end)
				append_tok(&tokens, Inline_Token{kind = .Auto_Link, text = url, url = url, is_gfm_auto = true})
				i += adv
				continue
			}
		}
		if (c == 'w' || c == 'W') && (i == 0 || is_autolink_boundary_before(raw[i - 1])) {
			if url, label, adv, ok := match_gfm_www_url(doc, raw[i:]); ok {
				flush_text(doc, raw, &tokens, &text_buf, &raw_seg_start, &raw_seg_end)
				append_tok(&tokens, Inline_Token{kind = .Auto_Link, text = label, url = url, is_gfm_auto = true})
				i += adv
				continue
			}
		}

		// 7a. Opening '[' or '![' -> push onto CommonMark bracket stack.
		if c == '[' || (c == '!' && i + 1 < n && raw[i + 1] == '[') {
			is_img := c == '!'
			flush_text(doc, raw, &tokens, &text_buf, &raw_seg_start, &raw_seg_end)
			tok_idx := append_tok(&tokens, Inline_Token{kind = .Text, text = is_img ? "![" : "["})
			append(&brackets, Bracket_Entry{
				token_idx    = tok_idx,
				raw_pos      = is_img ? i + 1 : i,
				delim_bottom = delim_tail,
				is_image     = is_img,
				active       = true,
			})
			i += is_img ? 2 : 1
			continue
		}

		// 7b. Closing ']' -> pop CommonMark bracket stack and try to form link/image.
		if c == ']' {
			if len(brackets) == 0 {
				write_raw_slice(raw, &text_buf, &raw_seg_start, &raw_seg_end, i, i + 1)
				i += 1
				continue
			}
			opener := pop(&brackets)
			if !opener.active {
				write_raw_slice(raw, &text_buf, &raw_seg_start, &raw_seg_end, i, i + 1)
				i += 1
				continue
			}
			if url, title, end_pos, matched := match_link_after_close_bracket(doc, raw, opener.raw_pos, i); matched {
				flush_text(doc, raw, &tokens, &text_buf, &raw_seg_start, &raw_seg_end)
				process_emphasis(&delims, &delim_head, &delim_tail, opener.delim_bottom, &tokens, &wrap_nodes)
				wkind := opener.is_image ? Inline_Kind.Image : Inline_Kind.Link
				tokens[opener.token_idx].kind = .Wrap_Open
				tokens[opener.token_idx].wrap_kind = wkind
				tokens[opener.token_idx].text = ""
				tokens[opener.token_idx].url = url
				tokens[opener.token_idx].title = title
				append_tok(&tokens, Inline_Token{kind = .Wrap_Close, wrap_kind = wkind})
				if !opener.is_image {
					deactivate_open_links(&brackets)
				}
				i = end_pos
				continue
			}
			write_raw_slice(raw, &text_buf, &raw_seg_start, &raw_seg_end, i, i + 1)
			i += 1
			continue
		}

		// 8. Delimiter runs: '*', '_', '~'.
		if c == '*' || c == '_' || c == '~' {
			run_start := i
			for i < n && raw[i] == c {
				i += 1
			}
			run_len := i - run_start
			// GFM strikethrough only allows 1 or 2 tildes.
			if c == '~' && run_len > 2 {
				write_raw_slice(raw, &text_buf, &raw_seg_start, &raw_seg_end, run_start, i)
				continue
			}
			can_open, can_close := classify_delimiter_run(raw, run_start, i, c)
			if can_open || can_close {
				flush_text(doc, raw, &tokens, &text_buf, &raw_seg_start, &raw_seg_end)
				tok_idx := append_tok(&tokens, Inline_Token{
					kind        = .Delim,
					text        = raw[run_start:i],
					delim_ch    = c,
					delim_count = run_len,
				})
				d_idx := len(delims)
				append(&delims, Delim_Entry{
					token_idx = tok_idx,
					ch        = c,
					count     = run_len,
					orig_len  = run_len,
					can_open  = can_open,
					can_close = can_close,
					prev      = delim_tail,
					next      = -1,
				})
				if delim_tail >= 0 {
					delims[delim_tail].next = d_idx
				} else {
					delim_head = d_idx
				}
				delim_tail = d_idx
			} else {
				write_raw_slice(raw, &text_buf, &raw_seg_start, &raw_seg_end, run_start, i)
			}
			continue
		}

		// 9. Plain byte/rune.
		write_raw_slice(raw, &text_buf, &raw_seg_start, &raw_seg_end, i, i + 1)
		i += 1
	}
	flush_text(doc, raw, &tokens, &text_buf, &raw_seg_start, &raw_seg_end)

	// Resolve all remaining delimiters outside matched links/images.
	process_emphasis(&delims, &delim_head, &delim_tail, -1, &tokens, &wrap_nodes)

	// Emit AST inline nodes with bounded nesting depth.
	emit_inline_tokens(doc, block_idx, tokens[:], wrap_nodes[:], lim)
}

@(private = "file")
normalize_code_span :: proc(doc: ^Document, raw_code: string) -> string {
	if len(raw_code) == 0 {
		return ""
	}
	b: strings.Builder
	strings.builder_init_len_cap(&b, 0, len(raw_code), doc.allocator)
	all_space := true
	for i in 0 ..< len(raw_code) {
		ch := raw_code[i] == '\n' ? u8(' ') : raw_code[i]
		if ch != ' ' {
			all_space = false
		}
		strings.write_byte(&b, ch)
	}
	s := strings.to_string(b)
	// CommonMark 6.1: strip one leading and one trailing space if both present and not all spaces.
	if !all_space && len(s) >= 2 && s[0] == ' ' && s[len(s) - 1] == ' ' {
		trimmed := doc_own_string(doc, s[1:len(s) - 1])
		delete(s, doc.allocator)
		return trimmed
	}
	return doc_take_string(doc, s)
}

@(private = "file")
is_autolink_boundary_before :: proc(c: u8) -> bool {
	return c == ' ' || c == '\t' || c == '\n' || c == '(' || c == '[' || c == '{' || c == '*' || c == '_' || c == '~'
}

// match_angle_autolink matches CommonMark 6.5 URI or email autolinks.
// Strictly rejects HTML tags like <div>, <script>, <a href="x">.
@(private = "file")
match_angle_autolink :: proc(doc: ^Document, s: string) -> (url, label: string, consumed: int, ok: bool) {
	if len(s) < 4 || s[0] != '<' {
		return "", "", 0, false
	}
	close := -1
	for i := 1; i < len(s); i += 1 {
		c := s[i]
		if c == '>' {
			close = i
			break
		}
		if c <= 0x20 || c == '<' || c == 0x7F {
			return "", "", 0, false
		}
	}
	if close < 3 {
		return "", "", 0, false
	}
	inner := s[1:close]

	// Check URI autolink: scheme ':' rest.
	if colon := strings.index_byte(inner, ':'); colon >= 2 && colon <= 32 {
		scheme_ok := is_ascii_alpha(inner[0])
		if scheme_ok {
			for k in 1 ..< colon {
				ch := inner[k]
				if !is_ascii_alnum(ch) && ch != '+' && ch != '.' && ch != '-' {
					scheme_ok = false
					break
				}
			}
		}
		if scheme_ok {
			u := doc_own_string(doc, inner)
			return u, u, close + 1, true
		}
	}

	// Check email autolink: local@domain.tld (must have '@' and '.' in domain).
	if at := strings.index_byte(inner, '@'); at > 0 && at + 1 < len(inner) {
		local := inner[:at]
		domain := inner[at + 1:]
		if strings.index_byte(domain, '@') < 0 && strings.index_byte(domain, '.') > 0 && domain[len(domain) - 1] != '.' {
			valid := true
			for k in 0 ..< len(local) {
				ch := local[k]
				if !is_ascii_alnum(ch) && strings.index_byte(".!#$%&'*+/=?^_`{|}~-", ch) < 0 {
					valid = false
					break
				}
			}
			for k in 0 ..< len(domain) {
				ch := domain[k]
				if !is_ascii_alnum(ch) && ch != '.' && ch != '-' {
					valid = false
					break
				}
			}
			if valid {
				lbl := doc_own_string(doc, inner)
				mb: strings.Builder
				strings.builder_init_len_cap(&mb, 0, 7 + len(inner), doc.allocator)
				strings.write_string(&mb, "mailto:")
				strings.write_string(&mb, inner)
				return doc_take_string(doc, strings.to_string(mb)), lbl, close + 1, true
			}
		}
	}
	return "", "", 0, false
}

// is_valid_gfm_domain validates a GFM extended autolink domain (segments of
// alphanumeric, '-', '_' separated by '.', at least one '.', no empty segments,
// and no '_' in the last two segments).
@(private = "file")
is_valid_gfm_domain :: proc(domain: string) -> bool {
	if len(domain) == 0 || len(domain) > MAX_AUTOLINK_DOMAIN_BYTES {
		return false
	}
	// Strip optional :port suffix on host for http(s) URLs.
	host := domain
	if colon := strings.index_byte(host, ':'); colon >= 0 {
		port := host[colon + 1:]
		if len(port) == 0 || len(port) > 5 {
			return false
		}
		for k in 0 ..< len(port) {
			if !is_ascii_digit(port[k]) {
				return false
			}
		}
		host = host[:colon]
	}
	if len(host) == 0 || host[0] == '.' || host[len(host) - 1] == '.' {
		return false
	}
	dots := 0
	seg_len := 0
	seg_has_us := false
	prev_seg_has_us := false
	for k in 0 ..< len(host) {
		c := host[k]
		if c == '.' {
			if seg_len == 0 {
				return false
			}
			dots += 1
			prev_seg_has_us = seg_has_us
			seg_has_us = false
			seg_len = 0
		} else if is_ascii_alnum(c) || c == '-' {
			seg_len += 1
		} else if c == '_' {
			seg_has_us = true
			seg_len += 1
		} else {
			return false
		}
	}
	if seg_len == 0 {
		return false
	}
	if dots == 0 {
		return host == "localhost"
	}
	if seg_has_us || prev_seg_has_us {
		return false
	}
	return true
}

// trim_gfm_url_end trims trailing punctuation (?, !, ., ,, :, *, _, ~),
// unbalanced ')', and trailing entity ';' per GFM 6.9 in O(trimmed_len).
@(private = "file")
trim_gfm_url_end :: proc(s: string, prefix_len, end_in, opens_in, closes_in: int) -> int {
	i := end_in
	opens := opens_in
	closes := closes_in
	for i > prefix_len {
		last := s[i - 1]
		if strings.index_byte("?!.,:*_~", last) >= 0 {
			i -= 1
			continue
		}
		if last == ')' {
			if closes > opens {
				closes -= 1
				i -= 1
				continue
			}
		}
		if last == ';' {
			k := i - 2
			for k >= prefix_len && is_ascii_alnum(s[k]) {
				k -= 1
			}
			if k >= prefix_len && s[k] == '&' && k < i - 2 {
				i = k
				continue
			}
		}
		break
	}
	return i
}

// match_gfm_bare_url matches bare http:// or https:// URLs per GFM 6.9 in O(len).
@(private = "file")
match_gfm_bare_url :: proc(doc: ^Document, s: string) -> (url: string, consumed: int, ok: bool) {
	prefix_len := 0
	if len(s) > 8 && strings.equal_fold(s[:8], "https://") {
		prefix_len = 8
	} else if len(s) > 7 && strings.equal_fold(s[:7], "http://") {
		prefix_len = 7
	} else {
		return "", 0, false
	}

	// Scan host first (bounded by MAX_AUTOLINK_DOMAIN_BYTES to prevent O(n^2) on invalid hosts).
	host_end := prefix_len
	for host_end < len(s) && host_end - prefix_len <= MAX_AUTOLINK_DOMAIN_BYTES {
		c := s[host_end]
		if c <= 0x20 || c == '/' || c == '?' || c == '#' || c == '<' || c == '>' || c == '"' || c == '\'' || c == 0x7F {
			break
		}
		host_end += 1
	}
	if host_end == prefix_len || host_end - prefix_len > MAX_AUTOLINK_DOMAIN_BYTES {
		return "", 0, false
	}
	// Quick domain pre-check before scanning a potentially long path (prevents O(n^2) on invalid hosts).
	pre_end := host_end
	if host_end == len(s) || s[host_end] <= 0x20 || s[host_end] == '<' || s[host_end] == '>' || s[host_end] == '"' || s[host_end] == '\'' {
		for pre_end > prefix_len && strings.index_byte("?!.,:*_~)", s[pre_end - 1]) >= 0 {
			pre_end -= 1
		}
	}
	if pre_end <= prefix_len || !is_valid_gfm_domain(s[prefix_len:pre_end]) {
		return "", 0, false
	}

	// Scan remainder of URL while counting parens once.
	i := prefix_len
	opens, closes := 0, 0
	for i < len(s) {
		c := s[i]
		if c <= 0x20 || c == '<' || c == '>' || c == '"' || c == '\'' || c == 0x7F {
			break
		}
		if c == '(' { opens += 1 }
		if c == ')' { closes += 1 }
		i += 1
	}
	i = trim_gfm_url_end(s, prefix_len, i, opens, closes)
	if i <= prefix_len {
		return "", 0, false
	}
	eff_host_end := min(host_end, i)
	if !is_valid_gfm_domain(s[prefix_len:eff_host_end]) {
		return "", 0, false
	}
	return doc_own_string(doc, s[:i]), i, true
}

// match_gfm_www_url matches GFM 6.9 extended `www.` autolinks in O(len).
@(private = "file")
match_gfm_www_url :: proc(doc: ^Document, s: string) -> (url, label: string, consumed: int, ok: bool) {
	if len(s) <= 4 || !strings.equal_fold(s[:4], "www.") {
		return "", "", 0, false
	}
	prefix_len := 4

	// Scan domain after "www." (bounded by MAX_AUTOLINK_DOMAIN_BYTES).
	host_end := prefix_len
	for host_end < len(s) && host_end - prefix_len <= MAX_AUTOLINK_DOMAIN_BYTES {
		c := s[host_end]
		if c <= 0x20 || c == '/' || c == '?' || c == '#' || c == '<' || c == '>' || c == '"' || c == '\'' || c == 0x7F {
			break
		}
		host_end += 1
	}
	if host_end == prefix_len || host_end - prefix_len > MAX_AUTOLINK_DOMAIN_BYTES {
		return "", "", 0, false
	}
	// Quick domain check before scanning a potentially long path.
	raw_host := s[prefix_len:host_end]
	// Strip trailing punctuation from raw_host for the pre-check if there is no path.
	pre_end := host_end
	if host_end == len(s) || s[host_end] <= 0x20 || s[host_end] == '<' || s[host_end] == '>' || s[host_end] == '"' || s[host_end] == '\'' {
		for pre_end > prefix_len && strings.index_byte("?!.,:*_~)", s[pre_end - 1]) >= 0 {
			pre_end -= 1
		}
	}
	_ = raw_host
	if pre_end <= prefix_len || strings.index_byte(s[prefix_len:pre_end], '.') < 0 {
		return "", "", 0, false
	}
	if !is_valid_gfm_domain(s[prefix_len:pre_end]) {
		return "", "", 0, false
	}

	i := prefix_len
	opens, closes := 0, 0
	for i < len(s) {
		c := s[i]
		if c <= 0x20 || c == '<' || c == '>' || c == '"' || c == '\'' || c == 0x7F {
			break
		}
		if c == '(' { opens += 1 }
		if c == ')' { closes += 1 }
		i += 1
	}
	i = trim_gfm_url_end(s, prefix_len, i, opens, closes)
	if i <= prefix_len {
		return "", "", 0, false
	}
	eff_host_end := min(host_end, i)
	if strings.index_byte(s[prefix_len:eff_host_end], '.') < 0 || !is_valid_gfm_domain(s[prefix_len:eff_host_end]) {
		return "", "", 0, false
	}

	lbl := doc_own_string(doc, s[:i])
	ub: strings.Builder
	strings.builder_init_len_cap(&ub, 0, 7 + i, doc.allocator)
	strings.write_string(&ub, "http://")
	strings.write_string(&ub, s[:i])
	return doc_take_string(doc, strings.to_string(ub)), lbl, i, true
}

// --- CommonMark flanking delimiter rules (Section 6.2) -----------------------

@(private = "file")
rune_before :: proc(s: string, pos: int) -> rune {
	if pos <= 0 {
		return ' '
	}
	r, _ := utf8.decode_last_rune_in_string(s[:pos])
	return r
}

@(private = "file")
rune_after :: proc(s: string, pos: int) -> rune {
	if pos >= len(s) {
		return ' '
	}
	r, _ := utf8.decode_rune_in_string(s[pos:])
	return r
}

@(private = "file")
is_md_whitespace :: proc(r: rune) -> bool {
	return r == ' ' || r == '\t' || r == '\n' || r == '\r' || unicode.is_white_space(r)
}

@(private = "file")
is_md_punct :: proc(r: rune) -> bool {
	if r < 128 {
		return is_ascii_punct(u8(r))
	}
	return unicode.is_punct(r) || unicode.is_symbol(r)
}

@(private = "file")
classify_delimiter_run :: proc(s: string, start, end: int, ch: u8) -> (can_open, can_close: bool) {
	before := rune_before(s, start)
	after := rune_after(s, end)

	before_ws := is_md_whitespace(before)
	after_ws := is_md_whitespace(after)
	before_p := is_md_punct(before)
	after_p := is_md_punct(after)

	left_flanking := !after_ws && (!after_p || before_ws || before_p)
	right_flanking := !before_ws && (!before_p || after_ws || after_p)

	if ch == '_' {
		// CommonMark 6.2: '_' cannot open/close intraword emphasis.
		can_open = left_flanking && (!right_flanking || before_p)
		can_close = right_flanking && (!left_flanking || after_p)
	} else {
		// '*' and '~'
		can_open = left_flanking
		can_close = right_flanking
	}
	return
}

// --- AST inline emitter ------------------------------------------------------

@(private = "file")
emit_text_inline :: proc(doc: ^Document, block_idx, parent_inline: int, txt: string, lim: Limits) {
	if len(txt) == 0 {
		return
	}
	if idx, ok := doc_add_inline(doc, block_idx, parent_inline, .Text, lim); ok {
		doc.inlines[idx].text = txt
	}
}

@(private = "file")
Parent_Frame :: struct {
	inline_idx: int,
	is_link:    bool,
}

@(private = "file")
emit_inline_tokens :: proc(
	doc: ^Document,
	block_idx: int,
	tokens: []Inline_Token,
	wrap_nodes: []Wrap_Node,
	lim: Limits,
) {
	parent_stack := make([dynamic]Parent_Frame, 0, 8, context.temp_allocator)
	defer delete(parent_stack)
	append(&parent_stack, Parent_Frame{inline_idx = -1, is_link = false})
	in_link_depth := 0

	cur_parent :: proc(ps: ^[dynamic]Parent_Frame) -> int {
		return ps[len(ps) - 1].inline_idx
	}

	push_wrapper :: proc(
		doc: ^Document,
		block_idx: int,
		ps: ^[dynamic]Parent_Frame,
		in_link_depth: ^int,
		wkind: Inline_Kind,
		url, title: string,
		lim: Limits,
	) {
		is_lk := wkind == .Link
		if len(ps^) >= lim.max_nesting_depth {
			doc.depth_clamped = true
			doc.truncated = true
			append(ps, Parent_Frame{inline_idx = cur_parent(ps), is_link = is_lk})
			if is_lk {
				in_link_depth^ += 1
			}
			return
		}
		if idx, ok := doc_add_inline(doc, block_idx, cur_parent(ps), wkind, lim); ok {
			if wkind == .Link || wkind == .Image {
				doc.inlines[idx].url = url
				doc.inlines[idx].title = title
			}
			append(ps, Parent_Frame{inline_idx = idx, is_link = is_lk})
			if is_lk {
				in_link_depth^ += 1
			}
		} else {
			append(ps, Parent_Frame{inline_idx = cur_parent(ps), is_link = is_lk})
			if is_lk {
				in_link_depth^ += 1
			}
		}
	}

	pop_wrapper :: proc(ps: ^[dynamic]Parent_Frame, in_link_depth: ^int) {
		if len(ps^) > 1 {
			top := pop(ps)
			if top.is_link && in_link_depth^ > 0 {
				in_link_depth^ -= 1
			}
		}
	}

	for tok in tokens {
		if len(doc.inlines) >= lim.max_inlines {
			doc.truncated = true
			return
		}

		// 1. Emit delimiter closes on this token first (innermost first).
		for ci := tok.close_head; ci >= 0; ci = wrap_nodes[ci].next {
			pop_wrapper(&parent_stack, &in_link_depth)
		}

		// 2. Emit token payload.
		switch tok.kind {
		case .Text:
			emit_text_inline(doc, block_idx, cur_parent(&parent_stack), tok.text, lim)
		case .Soft_Break:
			_, _ = doc_add_inline(doc, block_idx, cur_parent(&parent_stack), .Soft_Break, lim)
		case .Hard_Break:
			_, _ = doc_add_inline(doc, block_idx, cur_parent(&parent_stack), .Hard_Break, lim)
		case .Code:
			if idx, ok := doc_add_inline(doc, block_idx, cur_parent(&parent_stack), .Code, lim); ok {
				doc.inlines[idx].text = tok.text
			}
		case .Delim:
			if tok.delim_count > 0 {
				emit_text_inline(doc, block_idx, cur_parent(&parent_stack), tok.text[:tok.delim_count], lim)
			}
		case .Auto_Link:
			if in_link_depth > 0 {
				// Never nest a GFM autolink inside an explicit Markdown link.
				emit_text_inline(doc, block_idx, cur_parent(&parent_stack), tok.text, lim)
			} else if idx, ok := doc_add_inline(doc, block_idx, cur_parent(&parent_stack), .Link, lim); ok {
				doc.inlines[idx].url = tok.url
				emit_text_inline(doc, block_idx, idx, tok.text, lim)
			}
		case .Wrap_Open:
			push_wrapper(doc, block_idx, &parent_stack, &in_link_depth, tok.wrap_kind, tok.url, tok.title, lim)
		case .Wrap_Close:
			pop_wrapper(&parent_stack, &in_link_depth)
		}

		// 3. Emit delimiter opens on this token after any remaining literal chars (outermost first).
		for oi := tok.open_head; oi >= 0; oi = wrap_nodes[oi].next {
			push_wrapper(doc, block_idx, &parent_stack, &in_link_depth, wrap_nodes[oi].kind, "", "", lim)
		}
	}
}
