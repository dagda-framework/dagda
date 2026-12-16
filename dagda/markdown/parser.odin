package markdown

import "core:mem"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

// Line_Slice is one line inside a block slice being parsed, carrying both its
// stripped text and its original byte range in Document.source.
@(private = "file")
Line_Slice :: struct {
	text:      string,
	src_start: int,
	src_end:   int,
}

// parse parses CommonMark + GitHub Flavored Markdown (tables, task lists,
// strikethrough, autolinks) into a Document. Raw HTML is kept as literal text
// and never interpreted. Release the returned Document with document_destroy.
parse :: proc(input: string, limits := DEFAULT_LIMITS, allocator := context.allocator) -> Document {
	lim := sanitize_limits(limits)
	doc := Document{
		allocator = allocator,
	}
	doc.blocks.allocator = allocator
	doc.inlines.allocator = allocator
	doc.table_aligns.allocator = allocator
	doc.link_defs.allocator = allocator
	doc.link_def_map.allocator = allocator
	doc.owned_strings.allocator = allocator

	doc.source = sanitize_source(input, lim.max_input_bytes, &doc.truncated, allocator)

	root, ok := doc_add_block(&doc, -1, .Document, lim)
	if !ok {
		return doc
	}
	doc.root = root
	doc.blocks[root].src_start = 0
	doc.blocks[root].src_end = len(doc.source)

	// Split normalized source into lines.
	lines := split_source_lines(doc.source, context.temp_allocator)
	defer delete(lines)

	// Phase 1: Block structure + link reference definitions.
	parse_blocks_in(&doc, root, lines[:], 0, lim)

	// Phase 2: Parse inlines for all leaf blocks (Paragraph, Heading, Table_Cell).
	// Link reference definitions from anywhere in the document are now known.
	for i in 0 ..< len(doc.blocks) {
		k := doc.blocks[i].kind
		if k == .Paragraph || k == .Heading || k == .Table_Cell {
			raw := doc.blocks[i].raw_inline
			if len(raw) > 0 {
				parse_inline_content(&doc, i, raw, lim)
			}
		}
	}

	return doc
}

// sanitize_source truncates input to max_bytes on a UTF-8 boundary, replaces
// invalid UTF-8 sequences and NUL bytes with U+FFFD, and normalizes CRLF / CR
// line endings to LF.
@(private = "file")
sanitize_source :: proc(input: string, max_bytes: int, truncated: ^bool, allocator: mem.Allocator) -> string {
	src := input
	if len(src) > max_bytes {
		truncated^ = true
		cut := max_bytes
		// Back up so we don't split a multibyte UTF-8 sequence.
		for cut > 0 && (src[cut] & 0xC0) == 0x80 {
			cut -= 1
		}
		src = src[:cut]
	}

	// Fast path check: valid UTF-8 with no '\r' and no '\x00'.
	clean := true
	if !utf8.valid_string(src) {
		clean = false
	} else {
		for i in 0 ..< len(src) {
			c := src[i]
			if c == '\r' || c == 0 {
				clean = false
				break
			}
		}
	}
	if clean {
		return strings.clone(src, allocator)
	}

	b: strings.Builder
	strings.builder_init_len_cap(&b, 0, len(src), allocator)
	i := 0
	for i < len(src) {
		c := src[i]
		if c == 0 {
			strings.write_rune(&b, utf8.RUNE_ERROR)
			i += 1
			continue
		}
		if c == '\r' {
			strings.write_byte(&b, '\n')
			if i + 1 < len(src) && src[i + 1] == '\n' {
				i += 2
			} else {
				i += 1
			}
			continue
		}
		if c < 0x80 {
			strings.write_byte(&b, c)
			i += 1
			continue
		}
		r, w := utf8.decode_rune_in_string(src[i:])
		if r == utf8.RUNE_ERROR && w == 1 {
			strings.write_rune(&b, utf8.RUNE_ERROR)
			i += 1
		} else {
			strings.write_string(&b, src[i:i + w])
			i += w
		}
	}
	return strings.to_string(b)
}

@(private = "file")
split_source_lines :: proc(source: string, allocator: mem.Allocator) -> [dynamic]Line_Slice {
	out := make([dynamic]Line_Slice, 0, 64, allocator)
	if len(source) == 0 {
		return out
	}
	start := 0
	for i := 0; i < len(source); i += 1 {
		if source[i] == '\n' {
			append(&out, Line_Slice{
				text      = source[start:i],
				src_start = start,
				src_end   = i,
			})
			start = i + 1
		}
	}
	if start < len(source) {
		append(&out, Line_Slice{
			text      = source[start:],
			src_start = start,
			src_end   = len(source),
		})
	}
	return out
}

// --- Indentation & line classification helpers -------------------------------

@(private = "file")
is_blank_line :: proc(s: string) -> bool {
	for i in 0 ..< len(s) {
		if s[i] != ' ' && s[i] != '\t' {
			return false
		}
	}
	return true
}

// count_indent returns the visual column indent (tab stop = 4) and byte offset
// of the first non-space/non-tab byte in s.
@(private = "file")
count_indent :: proc(s: string) -> (cols: int, byte_pos: int) {
	col := 0
	i := 0
	for i < len(s) {
		if s[i] == ' ' {
			col += 1
			i += 1
		} else if s[i] == '\t' {
			col = (col / 4 + 1) * 4
			i += 1
		} else {
			break
		}
	}
	return col, i
}

// strip_columns removes up to target_cols visual columns of leading whitespace.
// If a tab partially crosses target_cols, the remaining spaces are preserved in
// an allocated string owned by doc.
@(private = "file")
strip_columns :: proc(doc: ^Document, s: string, target_cols: int) -> string {
	if target_cols <= 0 || len(s) == 0 {
		return s
	}
	col := 0
	i := 0
	for i < len(s) && col < target_cols {
		if s[i] == ' ' {
			col += 1
			i += 1
		} else if s[i] == '\t' {
			next_col := (col / 4 + 1) * 4
			if next_col > target_cols {
				rem_spaces := next_col - target_cols
				b: strings.Builder
				strings.builder_init_len_cap(&b, 0, rem_spaces + len(s) - (i + 1), doc.allocator)
				for _ in 0 ..< rem_spaces {
					strings.write_byte(&b, ' ')
				}
				strings.write_string(&b, s[i + 1:])
				return doc_take_string(doc, strings.to_string(b))
			}
			col = next_col
			i += 1
		} else {
			break
		}
	}
	return s[i:]
}

@(private = "file")
trim_spaces_tabs :: proc(s: string) -> string {
	a := 0
	b := len(s)
	for a < b && (s[a] == ' ' || s[a] == '\t') {
		a += 1
	}
	for b > a && (s[b - 1] == ' ' || s[b - 1] == '\t') {
		b -= 1
	}
	return s[a:b]
}

// match_thematic_break checks CommonMark 4.1: 0-3 spaces indent, then >= 3
// matching '-', '*', or '_' with only optional spaces/tabs between/after.
@(private = "file")
match_thematic_break :: proc(s: string) -> bool {
	cols, pos := count_indent(s)
	if cols > 3 || pos >= len(s) {
		return false
	}
	ch := s[pos]
	if ch != '-' && ch != '*' && ch != '_' {
		return false
	}
	count := 0
	for i := pos; i < len(s); i += 1 {
		c := s[i]
		if c == ch {
			count += 1
		} else if c != ' ' && c != '\t' {
			return false
		}
	}
	return count >= 3
}

// match_atx_heading checks CommonMark 4.2: 0-3 spaces, 1..6 '#' followed by
// space/tab/EOL, optional closing '#' sequence preceded by space/tab.
@(private = "file")
match_atx_heading :: proc(s: string) -> (level: u8, content: string, ok: bool) {
	cols, pos := count_indent(s)
	if cols > 3 || pos >= len(s) || s[pos] != '#' {
		return 0, "", false
	}
	n := 0
	for pos + n < len(s) && s[pos + n] == '#' {
		n += 1
	}
	if n < 1 || n > 6 {
		return 0, "", false
	}
	after := pos + n
	if after < len(s) && s[after] != ' ' && s[after] != '\t' {
		return 0, "", false
	}
	rest := trim_spaces_tabs(s[after:])
	// Optional closing sequence of '#' preceded by space/tab (or whole line of '#').
	if len(rest) > 0 && rest[len(rest) - 1] == '#' {
		end := len(rest)
		for end > 0 && rest[end - 1] == '#' {
			end -= 1
		}
		if end == 0 {
			rest = ""
		} else if rest[end - 1] == ' ' || rest[end - 1] == '\t' {
			rest = trim_spaces_tabs(rest[:end])
		}
	}
	return u8(n), rest, true
}

// match_setext_underline checks CommonMark 4.3: 0-3 spaces, 1+ '=' (H1) or
// 1+ '-' (H2), followed only by optional spaces/tabs.
@(private = "file")
match_setext_underline :: proc(s: string) -> (level: u8, ok: bool) {
	cols, pos := count_indent(s)
	if cols > 3 || pos >= len(s) {
		return 0, false
	}
	ch := s[pos]
	if ch != '=' && ch != '-' {
		return 0, false
	}
	i := pos
	for i < len(s) && s[i] == ch {
		i += 1
	}
	for i < len(s) {
		if s[i] != ' ' && s[i] != '\t' {
			return 0, false
		}
		i += 1
	}
	return ch == '=' ? 1 : 2, true
}

// match_fence_open checks CommonMark 4.5: 0-3 spaces, >= 3 '`' or '~', info string.
// Backtick info strings cannot contain '`'.
@(private = "file")
match_fence_open :: proc(s: string) -> (fence_char: u8, fence_len: int, indent_cols: int, info: string, ok: bool) {
	cols, pos := count_indent(s)
	if cols > 3 || pos >= len(s) {
		return 0, 0, 0, "", false
	}
	ch := s[pos]
	if ch != '`' && ch != '~' {
		return 0, 0, 0, "", false
	}
	n := 0
	for pos + n < len(s) && s[pos + n] == ch {
		n += 1
	}
	if n < 3 {
		return 0, 0, 0, "", false
	}
	rest := trim_spaces_tabs(s[pos + n:])
	if ch == '`' && strings.index_byte(rest, '`') >= 0 {
		return 0, 0, 0, "", false
	}
	return ch, n, cols, rest, true
}

@(private = "file")
match_fence_close :: proc(s: string, fence_char: u8, min_len: int) -> bool {
	cols, pos := count_indent(s)
	if cols > 3 || pos >= len(s) || s[pos] != fence_char {
		return false
	}
	n := 0
	for pos + n < len(s) && s[pos + n] == fence_char {
		n += 1
	}
	if n < min_len {
		return false
	}
	for i := pos + n; i < len(s); i += 1 {
		if s[i] != ' ' && s[i] != '\t' {
			return false
		}
	}
	return true
}

// match_blockquote checks CommonMark 5.1: 0-3 spaces, '>', optional 1 space/tab.
@(private = "file")
match_blockquote :: proc(doc: ^Document, s: string) -> (rest: string, ok: bool) {
	cols, pos := count_indent(s)
	if cols > 3 || pos >= len(s) || s[pos] != '>' {
		return "", false
	}
	after := pos + 1
	if after < len(s) {
		if s[after] == ' ' {
			return s[after + 1:], true
		}
		if s[after] == '\t' {
			// A tab after '>' expands to the next multiple of 4; strip 1 column.
			col_after_gt := cols + 1
			next_tab := (col_after_gt / 4 + 1) * 4
			rem := next_tab - (col_after_gt + 1)
			if rem > 0 {
				b: strings.Builder
				strings.builder_init_len_cap(&b, 0, rem + len(s) - (after + 1), doc.allocator)
				for _ in 0 ..< rem {
					strings.write_byte(&b, ' ')
				}
				strings.write_string(&b, s[after + 1:])
				return doc_take_string(doc, strings.to_string(b)), true
			}
			return s[after + 1:], true
		}
	}
	return s[after:], true
}

List_Marker :: struct {
	ordered:      bool,
	start:        int,
	delimiter:    u8,
	content_cols: int, // visual column where item content starts
	first_line:   string,
}

// match_list_marker checks CommonMark 5.2 list markers ('-', '*', '+', or
// 1..9 digits followed by '.' or ')') with 0-3 leading spaces.
// If interrupting_paragraph is true, empty items and ordered lists with start != 1
// do not interrupt a paragraph (CommonMark 5.2).
@(private = "file")
match_list_marker :: proc(doc: ^Document, s: string, interrupting_paragraph := false) -> (m: List_Marker, ok: bool) {
	cols, pos := count_indent(s)
	if cols > 3 || pos >= len(s) {
		return {}, false
	}
	ch := s[pos]
	after_marker := pos
	ordered := false
	start := 1
	delim := ch

	if ch == '-' || ch == '*' || ch == '+' {
		after_marker = pos + 1
	} else if is_ascii_digit(ch) {
		digits := 0
		val := 0
		for pos + digits < len(s) && is_ascii_digit(s[pos + digits]) {
			if digits >= 9 {
				return {}, false
			}
			val = val * 10 + int(s[pos + digits] - '0')
			digits += 1
		}
		if pos + digits >= len(s) {
			return {}, false
		}
		d := s[pos + digits]
		if d != '.' && d != ')' {
			return {}, false
		}
		ordered = true
		start = val
		delim = d
		after_marker = pos + digits + 1
	} else {
		return {}, false
	}

	marker_width := after_marker - pos
	if after_marker < len(s) && s[after_marker] != ' ' && s[after_marker] != '\t' {
		return {}, false
	}

	rest_raw := s[after_marker:]
	if is_blank_line(rest_raw) {
		if interrupting_paragraph {
			return {}, false
		}
		return List_Marker{
			ordered      = ordered,
			start        = start,
			delimiter    = delim,
			content_cols = cols + marker_width + 1,
			first_line   = "",
		}, true
	}

	if interrupting_paragraph && ordered && start != 1 {
		return {}, false
	}

	// Count spaces after marker (tabs expand from col = cols + marker_width).
	base_col := cols + marker_width
	col := base_col
	idx := after_marker
	for idx < len(s) {
		if s[idx] == ' ' {
			col += 1
			idx += 1
		} else if s[idx] == '\t' {
			col = (col / 4 + 1) * 4
			idx += 1
		} else {
			break
		}
	}
	spaces_after := col - base_col
	if spaces_after >= 5 {
		// CommonMark 5.2: indented code block on first line -> only 1 column consumed.
		content_cols := base_col + 1
		return List_Marker{
			ordered      = ordered,
			start        = start,
			delimiter    = delim,
			content_cols = content_cols,
			first_line   = strip_columns(doc, rest_raw, 1),
		}, true
	}

	return List_Marker{
		ordered      = ordered,
		start        = start,
		delimiter    = delim,
		content_cols = base_col + spaces_after,
		first_line   = s[idx:],
	}, true
}

// --- GFM Table helpers -------------------------------------------------------

// split_table_row splits one GFM table row into cell slices (unescaping `\|`).
@(private = "file")
split_table_row :: proc(doc: ^Document, line: string, max_cols: int, allocator: mem.Allocator) -> (cells: [dynamic]string, has_pipe: bool) {
	cells = make([dynamic]string, 0, 8, allocator)
	trimmed := trim_spaces_tabs(line)
	if len(trimmed) == 0 {
		return cells, false
	}

	// Scan for unescaped pipes.
	start := 0
	end := len(trimmed)
	if trimmed[start] == '|' {
		has_pipe = true
		start += 1
	}
	// Strip unescaped trailing pipe.
	if end > start && trimmed[end - 1] == '|' {
		bs := 0
		for k := end - 2; k >= start && trimmed[k] == '\\'; k -= 1 {
			bs += 1
		}
		if bs % 2 == 0 {
			has_pipe = true
			end -= 1
		}
	}

	seg_start := start
	for i := start; i <= end; i += 1 {
		is_sep := false
		if i == end {
			is_sep = true
		} else if trimmed[i] == '|' {
			bs := 0
			for k := i - 1; k >= seg_start && trimmed[k] == '\\'; k -= 1 {
				bs += 1
			}
			if bs % 2 == 0 {
				is_sep = true
				has_pipe = true
			}
		}
		if is_sep {
			if len(cells) < max_cols {
				raw_cell := trim_spaces_tabs(trimmed[seg_start:i])
				cell := unescape_table_pipes(doc, raw_cell)
				append(&cells, cell)
			} else if has_pipe {
				break
			}
			seg_start = i + 1
		}
	}
	return cells, has_pipe
}

@(private = "file")
unescape_table_pipes :: proc(doc: ^Document, s: string) -> string {
	if strings.index(s, "\\|") < 0 {
		return s
	}
	b: strings.Builder
	strings.builder_init_len_cap(&b, 0, len(s), doc.allocator)
	for i := 0; i < len(s); i += 1 {
		if s[i] == '\\' && i + 1 < len(s) && s[i + 1] == '|' {
			strings.write_byte(&b, '|')
			i += 1
		} else {
			strings.write_byte(&b, s[i])
		}
	}
	return doc_take_string(doc, strings.to_string(b))
}

@(private = "file")
parse_table_delimiter_row :: proc(doc: ^Document, line: string, max_cols: int, allocator: mem.Allocator) -> (aligns: [dynamic]Table_Align, ok: bool) {
	cols, pos := count_indent(line)
	if cols > 3 || pos >= len(line) {
		return nil, false
	}
	// Fast reject: a GFM delimiter row only contains spaces, tabs, '|', '-', ':'.
	has_dash := false
	for k in pos ..< len(line) {
		switch line[k] {
		case '-':
			has_dash = true
		case ' ', '\t', '|', ':':
		case:
			return nil, false
		}
	}
	if !has_dash {
		return nil, false
	}
	cells, has_pipe := split_table_row(doc, line, max_cols, context.temp_allocator)
	defer delete(cells)
	if len(cells) == 0 || (!has_pipe && len(cells) < 2) {
		// Allow single-column table only when pipe is present (e.g. `| --- |`).
		if !has_pipe {
			return nil, false
		}
	}
	aligns = make([dynamic]Table_Align, 0, len(cells), allocator)
	for cell in cells {
		c := trim_spaces_tabs(cell)
		if len(c) == 0 {
			delete(aligns)
			return nil, false
		}
		left := false
		right := false
		a := 0
		b := len(c)
		if c[a] == ':' {
			left = true
			a += 1
		}
		if b > a && c[b - 1] == ':' {
			right = true
			b -= 1
		}
		if b <= a {
			delete(aligns)
			return nil, false
		}
		for k in a ..< b {
			if c[k] != '-' {
				delete(aligns)
				return nil, false
			}
		}
		al := Table_Align.None
		if left && right {
			al = .Center
		} else if left {
			al = .Left
		} else if right {
			al = .Right
		}
		append(&aligns, al)
	}
	return aligns, len(aligns) > 0
}

// --- Link reference definitions (CommonMark 4.7) -----------------------------

// normalize_link_label collapses internal whitespace and folds ASCII case.
@(private = "package")
normalize_link_label :: proc(raw: string, allocator: mem.Allocator) -> string {
	trimmed := strings.trim_space(raw)
	if len(trimmed) == 0 {
		return ""
	}
	b: strings.Builder
	strings.builder_init_len_cap(&b, 0, len(trimmed), allocator)
	in_ws := false
	for i in 0 ..< len(trimmed) {
		c := trimmed[i]
		if c == ' ' || c == '\t' || c == '\n' || c == '\r' {
			if !in_ws {
				strings.write_byte(&b, ' ')
				in_ws = true
			}
		} else {
			in_ws = false
			if c >= 'A' && c <= 'Z' {
				strings.write_byte(&b, c + ('a' - 'A'))
			} else {
				strings.write_byte(&b, c)
			}
		}
	}
	return strings.to_string(b)
}

// try_consume_link_def attempts to parse one link reference definition at the
// start of paragraph text s. Returns bytes consumed on success.
@(private = "file")
try_consume_link_def :: proc(doc: ^Document, s: string, lim: Limits) -> (consumed: int, ok: bool) {
	i := 0
	// Up to 3 leading spaces.
	spaces := 0
	for i < len(s) && s[i] == ' ' && spaces < 3 {
		i += 1
		spaces += 1
	}
	if i >= len(s) || s[i] != '[' {
		return 0, false
	}
	i += 1
	label_start := i
	for i < len(s) && i - label_start <= 999 {
		if s[i] == '\\' && i + 1 < len(s) {
			i += 2
			continue
		}
		if s[i] == '[' {
			return 0, false
		}
		if s[i] == ']' {
			break
		}
		i += 1
	}
	if i >= len(s) || s[i] != ']' {
		return 0, false
	}
	label_raw := s[label_start:i]
	if len(label_raw) == 0 || len(label_raw) > 999 {
		return 0, false
	}
	i += 1
	if i >= len(s) || s[i] != ':' {
		return 0, false
	}
	i += 1

	// Optional whitespace (including at most one newline).
	newlines := 0
	for i < len(s) && (s[i] == ' ' || s[i] == '\t' || s[i] == '\n') {
		if s[i] == '\n' {
			newlines += 1
			if newlines > 1 {
				return 0, false
			}
		}
		i += 1
	}
	if i >= len(s) {
		return 0, false
	}

	// Destination URL.
	dest_raw, dest_adv, dest_ok := parse_link_destination(s[i:])
	if !dest_ok || len(dest_raw) == 0 {
		return 0, false
	}
	i += dest_adv

	// Save position right after destination (title is optional).
	after_dest := i
	ws_newlines := 0
	for i < len(s) && (s[i] == ' ' || s[i] == '\t' || s[i] == '\n') {
		if s[i] == '\n' {
			ws_newlines += 1
			if ws_newlines > 1 {
				break
			}
		}
		i += 1
	}

	title_raw := ""
	end_pos := after_dest
	if i > after_dest && i < len(s) && (s[i] == '"' || s[i] == '\'' || s[i] == '(') {
		t_raw, t_adv, t_ok := parse_link_title(s[i:])
		if t_ok {
			cand_end := i + t_adv
			// Must be followed only by spaces/tabs until EOL/EOF.
			k := cand_end
			for k < len(s) && (s[k] == ' ' || s[k] == '\t') {
				k += 1
			}
			if k == len(s) || s[k] == '\n' {
				title_raw = t_raw
				end_pos = k < len(s) ? k + 1 : k
			} else if ws_newlines == 0 {
				// Trailing non-whitespace on same line invalidates whole def.
				return 0, false
			}
		}
	}

	if end_pos == after_dest {
		k := after_dest
		for k < len(s) && (s[k] == ' ' || s[k] == '\t') {
			k += 1
		}
		if k < len(s) && s[k] != '\n' {
			return 0, false
		}
		end_pos = k < len(s) ? k + 1 : k
	}

	norm_label := normalize_link_label(label_raw, context.temp_allocator)
	defer delete(norm_label, context.temp_allocator)
	if len(norm_label) == 0 {
		return 0, false
	}
	unesc_url := unescape_string(dest_raw, context.temp_allocator)
	defer delete(unesc_url, context.temp_allocator)
	unesc_title := unescape_string(title_raw, context.temp_allocator)
	defer delete(unesc_title, context.temp_allocator)

	_ = doc_add_link_def(doc, norm_label, unesc_url, unesc_title, lim)
	return end_pos, true
}

// --- CommonMark 4.6 HTML blocks (stored verbatim as literal text, never interpreted) ---

@(private = "file")
HTML_BLOCK_TYPE6_TAGS := [?]string{
	"address", "article", "aside", "base", "basefont", "blockquote", "body",
	"caption", "center", "col", "colgroup", "dd", "details", "dialog", "dir",
	"div", "dl", "dt", "fieldset", "figcaption", "figure", "footer", "form",
	"frame", "frameset", "h1", "h2", "h3", "h4", "h5", "h6", "head", "header",
	"hr", "html", "iframe", "legend", "li", "link", "main", "menu", "menuitem",
	"nav", "noframes", "ol", "optgroup", "option", "p", "param", "search",
	"section", "summary", "table", "tbody", "td", "tfoot", "th", "thead",
	"title", "tr", "track", "ul",
}

@(private = "file")
ascii_lower_eq :: proc(a, b: string) -> bool {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		ca := a[i]
		if ca >= 'A' && ca <= 'Z' {
			ca += 'a' - 'A'
		}
		if ca != b[i] {
			return false
		}
	}
	return true
}

@(private = "file")
contains_ascii_ci :: proc(s, sub: string) -> bool {
	if len(sub) == 0 || len(sub) > len(s) {
		return false
	}
	limit := len(s) - len(sub)
	for i := 0; i <= limit; i += 1 {
		if ascii_lower_eq(s[i:i + len(sub)], sub) {
			return true
		}
	}
	return false
}

@(private = "file")
match_html_type7_line :: proc(s: string) -> bool {
	// s starts at '<'. Must be a single complete open tag or closing tag
	// followed only by optional spaces/tabs to end of line.
	if len(s) < 3 || s[0] != '<' {
		return false
	}
	i := 1
	is_close := false
	if s[i] == '/' {
		is_close = true
		i += 1
	}
	if i >= len(s) || !is_ascii_alpha(s[i]) {
		return false
	}
	tag_start := i
	i += 1
	for i < len(s) && (is_ascii_alnum(s[i]) || s[i] == '-') {
		i += 1
	}
	tag := s[tag_start:i]
	if is_close {
		for i < len(s) && (s[i] == ' ' || s[i] == '\t') {
			i += 1
		}
		if i >= len(s) || s[i] != '>' {
			return false
		}
		i += 1
		return is_blank_line(s[i:])
	}

	// Type 7 open tags cannot be Type 1 tags.
	if ascii_lower_eq(tag, "pre") || ascii_lower_eq(tag, "script") ||
	   ascii_lower_eq(tag, "style") || ascii_lower_eq(tag, "textarea") {
		return false
	}

	// Zero or more attributes.
	for i < len(s) {
		ws_start := i
		for i < len(s) && (s[i] == ' ' || s[i] == '\t') {
			i += 1
		}
		if i >= len(s) {
			return false
		}
		if s[i] == '>' {
			return is_blank_line(s[i + 1:])
		}
		if s[i] == '/' && i + 1 < len(s) && s[i + 1] == '>' {
			return is_blank_line(s[i + 2:])
		}
		if i == ws_start {
			return false
		}
		// Attribute name: [A-Za-z_:][A-Za-z0-9_.:-]*
		c := s[i]
		if !is_ascii_alpha(c) && c != '_' && c != ':' {
			return false
		}
		i += 1
		for i < len(s) {
			ch := s[i]
			if is_ascii_alnum(ch) || ch == '_' || ch == '.' || ch == ':' || ch == '-' {
				i += 1
			} else {
				break
			}
		}
		// Optional attribute value: ws '=' ws value
		save := i
		for i < len(s) && (s[i] == ' ' || s[i] == '\t') {
			i += 1
		}
		if i < len(s) && s[i] == '=' {
			i += 1
			for i < len(s) && (s[i] == ' ' || s[i] == '\t') {
				i += 1
			}
			if i >= len(s) {
				return false
			}
			if s[i] == '\'' || s[i] == '"' {
				q := s[i]
				i += 1
				for i < len(s) && s[i] != q {
					i += 1
				}
				if i >= len(s) {
					return false
				}
				i += 1
			} else {
				v_start := i
				for i < len(s) {
					vc := s[i]
					if vc <= 0x20 || vc == '"' || vc == '\'' || vc == '=' || vc == '<' || vc == '>' || vc == '`' {
						break
					}
					i += 1
				}
				if i == v_start {
					return false
				}
			}
		} else {
			i = save
		}
	}
	return false
}

// match_html_block_open checks CommonMark 4.6 HTML block start conditions (types 1..7).
// When allow_type7 is false (interrupting a paragraph), Type 7 is ignored.
@(private = "file")
match_html_block_open :: proc(s: string, allow_type7 := true) -> (html_type: u8, ok: bool) {
	cols, pos := count_indent(s)
	if cols > 3 || pos >= len(s) || s[pos] != '<' {
		return 0, false
	}
	rest := s[pos:]
	if len(rest) < 2 {
		return 0, false
	}

	// Type 2: <!--
	if strings.has_prefix(rest, "<!--") {
		return 2, true
	}
	// Type 3: <?
	if strings.has_prefix(rest, "<?") {
		return 3, true
	}
	// Type 5: <![CDATA[
	if strings.has_prefix(rest, "<![CDATA[") {
		return 5, true
	}
	// Type 4: <![A-Z]
	if len(rest) >= 3 && rest[1] == '!' && rest[2] >= 'A' && rest[2] <= 'Z' {
		return 4, true
	}

	// Parse tag name after '<' or '</'.
	ti := 1
	is_close := false
	if rest[ti] == '/' {
		is_close = true
		ti += 1
	}
	if ti < len(rest) && is_ascii_alpha(rest[ti]) {
		tstart := ti
		for ti < len(rest) && (is_ascii_alnum(rest[ti]) || rest[ti] == '-') {
			ti += 1
		}
		tag := rest[tstart:ti]
		// Type 1: <pre, <script, <style, <textarea followed by space, tab, EOL, or '>'.
		if !is_close &&
		   (ascii_lower_eq(tag, "pre") || ascii_lower_eq(tag, "script") ||
		    ascii_lower_eq(tag, "style") || ascii_lower_eq(tag, "textarea")) {
			if ti == len(rest) || rest[ti] == ' ' || rest[ti] == '\t' || rest[ti] == '>' {
				return 1, true
			}
		}
		// Type 6: known block tag followed by space, tab, EOL, '>', or '/>'.
		if ti == len(rest) || rest[ti] == ' ' || rest[ti] == '\t' || rest[ti] == '>' ||
		   (ti + 1 < len(rest) && rest[ti] == '/' && rest[ti + 1] == '>') {
			for known in HTML_BLOCK_TYPE6_TAGS {
				if ascii_lower_eq(tag, known) {
					return 6, true
				}
			}
		}
	}

	// Type 7: complete open/close tag alone on the line (cannot interrupt paragraph).
	if allow_type7 && match_html_type7_line(rest) {
		return 7, true
	}
	return 0, false
}

@(private = "file")
match_html_block_end :: proc(s: string, html_type: u8) -> bool {
	switch html_type {
	case 1:
		return contains_ascii_ci(s, "</pre>") || contains_ascii_ci(s, "</script>") ||
		       contains_ascii_ci(s, "</style>") || contains_ascii_ci(s, "</textarea>")
	case 2:
		return strings.index(s, "-->") >= 0
	case 3:
		return strings.index(s, "?>") >= 0
	case 4:
		return strings.index_byte(s, '>') >= 0
	case 5:
		return strings.index(s, "]]>") >= 0
	case 6, 7:
		return false // types 6 & 7 terminate on a blank line
	}
	return false
}

// --- Lazy continuation open-paragraph tracker (O(1) per line) ----------------

@(private = "file")
Lazy_State :: struct {
	in_paragraph: bool,
	in_fence:     bool,
	fence_char:   u8,
	fence_len:    int,
	in_html:      bool,
	html_type:    u8,
}

@(private = "file")
lazy_state_update :: proc(st: ^Lazy_State, doc: ^Document, line_text: string, max_depth: int) {
	cur := line_text
	// Unwrap nested blockquote / list-item prefixes only when not already inside
	// a leaf fence or HTML block at this container level.
	if !st.in_fence && !st.in_html {
		for step := 0; step < max_depth; step += 1 {
			if rest, ok := match_blockquote(doc, cur); ok {
				cur = rest
				continue
			}
			if !st.in_paragraph {
				if lm, ok := match_list_marker(doc, cur, interrupting_paragraph = false); ok {
					cur = lm.first_line
					continue
				}
			}
			break
		}
	}

	if st.in_fence {
		if match_fence_close(cur, st.fence_char, st.fence_len) {
			st.in_fence = false
		}
		st.in_paragraph = false
		return
	}
	if st.in_html {
		if is_blank_line(cur) && (st.html_type == 6 || st.html_type == 7) {
			st.in_html = false
		} else if match_html_block_end(cur, st.html_type) {
			st.in_html = false
		}
		st.in_paragraph = false
		return
	}
	if is_blank_line(cur) {
		st.in_paragraph = false
		return
	}
	if !st.in_paragraph {
		if cols, _ := count_indent(cur); cols >= 4 {
			st.in_paragraph = false
			return
		}
	}
	if fch, flen, _, _, ok := match_fence_open(cur); ok {
		st.in_fence = true
		st.fence_char = fch
		st.fence_len = flen
		st.in_paragraph = false
		return
	}
	if _, _, ok := match_atx_heading(cur); ok {
		st.in_paragraph = false
		return
	}
	if match_thematic_break(cur) {
		st.in_paragraph = false
		return
	}
	if htype, hok := match_html_block_open(cur, allow_type7 = !st.in_paragraph); hok {
		st.in_paragraph = false
		if !match_html_block_end(cur, htype) {
			st.in_html = true
			st.html_type = htype
		}
		return
	}
	st.in_paragraph = true
}

@(private = "file")
lazy_state_can_continue :: proc(st: ^Lazy_State) -> bool {
	return st.in_paragraph && !st.in_fence && !st.in_html
}

// --- Core recursive block parser ---------------------------------------------

@(private = "file")
line_interrupts_paragraph :: proc(doc: ^Document, line: string, next_line: string, has_next: bool, lim: Limits) -> bool {
	if is_blank_line(line) {
		return true
	}
	if _, _, ok := match_atx_heading(line); ok {
		return true
	}
	if _, _, _, _, ok := match_fence_open(line); ok {
		return true
	}
	if match_thematic_break(line) {
		return true
	}
	if _, ok := match_html_block_open(line, allow_type7 = false); ok {
		return true
	}
	if _, ok := match_blockquote(doc, line); ok {
		return true
	}
	if _, ok := match_list_marker(doc, line, interrupting_paragraph = true); ok {
		return true
	}
	// GFM table can interrupt a paragraph if the next line is a matching delimiter row.
	if has_next {
		if aligns, aok := parse_table_delimiter_row(doc, next_line, lim.max_table_columns, context.temp_allocator); aok {
			defer delete(aligns)
			hdr, _ := split_table_row(doc, line, lim.max_table_columns, context.temp_allocator)
			defer delete(hdr)
			if len(hdr) == len(aligns) {
				return true
			}
		}
	}
	return false
}

@(private = "file")
parse_blocks_in :: proc(doc: ^Document, parent: int, lines: []Line_Slice, depth: int, lim: Limits) {
	i := 0
	n := len(lines)
	for i < n {
		if len(doc.blocks) >= lim.max_blocks {
			doc.truncated = true
			return
		}
		line := lines[i]
		if is_blank_line(line.text) {
			i += 1
			continue
		}

		// 1. Indented code block (4+ columns indent).
		indent_cols, _ := count_indent(line.text)
		if indent_cols >= 4 {
			code_start := i
			code_end := i
			j := i
			for j < n {
				if is_blank_line(lines[j].text) {
					j += 1
					continue
				}
				c, _ := count_indent(lines[j].text)
				if c >= 4 {
					code_end = j
					j += 1
				} else {
					break
				}
			}
			b: strings.Builder
			strings.builder_init(&b, doc.allocator)
			for k in code_start ..= code_end {
				if k > code_start {
					strings.write_byte(&b, '\n')
				}
				if !is_blank_line(lines[k].text) {
					strings.write_string(&b, strip_columns(doc, lines[k].text, 4))
				} else {
					// Preserve blank lines inside indented code block (stripped of 4 cols).
					strings.write_string(&b, strip_columns(doc, lines[k].text, 4))
				}
			}
			blk, ok := doc_add_block(doc, parent, .Code_Block, lim)
			if !ok {
				strings.builder_destroy(&b)
				return
			}
			doc.blocks[blk].code_fenced = false
			doc.blocks[blk].code_text = doc_take_string(doc, strings.to_string(b))
			doc.blocks[blk].src_start = lines[code_start].src_start
			doc.blocks[blk].src_end = lines[code_end].src_end
			i = code_end + 1
			continue
		}

		// 2. Fenced code block (``` or ~~~).
		if fch, flen, findent, info_raw, ok := match_fence_open(line.text); ok {
			start_i := i
			i += 1
			b: strings.Builder
			strings.builder_init(&b, doc.allocator)
			first_line := true
			end_i := start_i
			for i < n {
				if match_fence_close(lines[i].text, fch, flen) {
					end_i = i
					i += 1
					break
				}
				if !first_line {
					strings.write_byte(&b, '\n')
				}
				first_line = false
				strings.write_string(&b, strip_columns(doc, lines[i].text, findent))
				end_i = i
				i += 1
			}
			blk, bok := doc_add_block(doc, parent, .Code_Block, lim)
			if !bok {
				strings.builder_destroy(&b)
				return
			}
			doc.blocks[blk].code_fenced = true
			// Extract first whitespace-delimited word of info string as language tag.
			lang := info_raw
			if sp := strings.index_any(lang, " \t"); sp >= 0 {
				lang = lang[:sp]
			}
			unesc_lang := unescape_string(lang, context.temp_allocator)
			defer delete(unesc_lang, context.temp_allocator)
			doc.blocks[blk].code_info = doc_own_string(doc, unesc_lang)
			doc.blocks[blk].code_text = doc_take_string(doc, strings.to_string(b))
			doc.blocks[blk].src_start = lines[start_i].src_start
			doc.blocks[blk].src_end = lines[end_i].src_end
			continue
		}

		// 3. ATX heading.
		if lvl, content, ok := match_atx_heading(line.text); ok {
			blk, bok := doc_add_block(doc, parent, .Heading, lim)
			if !bok {
				return
			}
			doc.blocks[blk].heading_level = lvl
			doc.blocks[blk].raw_inline = content
			doc.blocks[blk].src_start = line.src_start
			doc.blocks[blk].src_end = line.src_end
			i += 1
			continue
		}

		// 4. Thematic break (---, ***, ___).
		if match_thematic_break(line.text) {
			blk, bok := doc_add_block(doc, parent, .Thematic_Break, lim)
			if !bok {
				return
			}
			doc.blocks[blk].src_start = line.src_start
			doc.blocks[blk].src_end = line.src_end
			i += 1
			continue
		}

		// 4b. CommonMark 4.6 HTML block (kept verbatim as literal text, never inline-parsed).
		if htype, hok := match_html_block_open(line.text, allow_type7 = true); hok {
			start_i := i
			end_i := i
			hb: strings.Builder
			strings.builder_init(&hb, doc.allocator)
			strings.write_string(&hb, line.text)
			closed := match_html_block_end(line.text, htype)
			i += 1
			for !closed && i < n {
				if (htype == 6 || htype == 7) && is_blank_line(lines[i].text) {
					break
				}
				strings.write_byte(&hb, '\n')
				strings.write_string(&hb, lines[i].text)
				end_i = i
				if match_html_block_end(lines[i].text, htype) {
					i += 1
					break
				}
				i += 1
			}
			blk, bok := doc_add_block(doc, parent, .Html_Block, lim)
			if !bok {
				strings.builder_destroy(&hb)
				return
			}
			doc.blocks[blk].raw_inline = doc_take_string(doc, strings.to_string(hb))
			doc.blocks[blk].src_start = lines[start_i].src_start
			doc.blocks[blk].src_end = lines[end_i].src_end
			continue
		}

		// 5. Block quote (>, guarded by max_nesting_depth).
		if first_rest, ok := match_blockquote(doc, line.text); ok {
			if depth + 1 >= lim.max_nesting_depth {
				doc.depth_clamped = true
				doc.truncated = true
				// Flatten remaining line as plain paragraph text.
				blk, bok := doc_add_block(doc, parent, .Paragraph, lim)
				if !bok {
					return
				}
				doc.blocks[blk].raw_inline = trim_spaces_tabs(first_rest)
				doc.blocks[blk].src_start = line.src_start
				doc.blocks[blk].src_end = line.src_end
				i += 1
				continue
			}
			start_i := i
			inner := make([dynamic]Line_Slice, 0, 8, context.temp_allocator)
			defer delete(inner)
			append(&inner, Line_Slice{text = first_rest, src_start = line.src_start, src_end = line.src_end})
			lazy: Lazy_State
			lazy_state_update(&lazy, doc, first_rest, lim.max_nesting_depth)
			i += 1
			for i < n {
				if rest, qok := match_blockquote(doc, lines[i].text); qok {
					append(&inner, Line_Slice{text = rest, src_start = lines[i].src_start, src_end = lines[i].src_end})
					lazy_state_update(&lazy, doc, rest, lim.max_nesting_depth)
					i += 1
				} else if lazy_state_can_continue(&lazy) && !is_blank_line(lines[i].text) &&
				          !line_interrupts_paragraph(doc, lines[i].text, i + 1 < n ? lines[i + 1].text : "", i + 1 < n, lim) {
					// Lazy continuation line of an open paragraph inside the blockquote.
					append(&inner, lines[i])
					lazy_state_update(&lazy, doc, lines[i].text, lim.max_nesting_depth)
					i += 1
				} else {
					break
				}
			}
			blk, bok := doc_add_block(doc, parent, .Block_Quote, lim)
			if !bok {
				return
			}
			doc.blocks[blk].src_start = lines[start_i].src_start
			doc.blocks[blk].src_end = lines[i - 1].src_end
			parse_blocks_in(doc, blk, inner[:], depth + 1, lim)
			continue
		}

		// 6. List (ordered or unordered, guarded by max_nesting_depth).
		if first_marker, ok := match_list_marker(doc, line.text, interrupting_paragraph = false); ok {
			if depth + 1 >= lim.max_nesting_depth {
				doc.depth_clamped = true
				doc.truncated = true
				blk, bok := doc_add_block(doc, parent, .Paragraph, lim)
				if !bok {
					return
				}
				doc.blocks[blk].raw_inline = trim_spaces_tabs(first_marker.first_line)
				doc.blocks[blk].src_start = line.src_start
				doc.blocks[blk].src_end = line.src_end
				i += 1
				continue
			}
			i = parse_list(doc, parent, lines, i, first_marker, depth, lim)
			continue
		}

		// 7. GFM Table (header row + delimiter row + optional body rows).
		if i + 1 < n {
			if aligns, aok := parse_table_delimiter_row(doc, lines[i + 1].text, lim.max_table_columns, context.temp_allocator); aok {
				hdr_cells, _ := split_table_row(doc, line.text, lim.max_table_columns, context.temp_allocator)
				if len(hdr_cells) == len(aligns) && len(hdr_cells) > 0 {
					i = parse_table(doc, parent, lines, i, hdr_cells[:], aligns[:], lim)
					delete(hdr_cells)
					delete(aligns)
					continue
				}
				delete(hdr_cells)
				delete(aligns)
			}
		}

		// 8. Paragraph (may become Setext heading or link reference definition(s)).
		para_start := i
		para_lines := make([dynamic]Line_Slice, 0, 4, context.temp_allocator)
		defer delete(para_lines)
		append(&para_lines, line)
		i += 1

		setext_level: u8 = 0
		for i < n {
			// Check Setext heading underline first (note: `---` after paragraph is H2!).
			if slvl, sok := match_setext_underline(lines[i].text); sok {
				setext_level = slvl
				i += 1
				break
			}
			next_txt := i + 1 < n ? lines[i + 1].text : ""
			if line_interrupts_paragraph(doc, lines[i].text, next_txt, i + 1 < n, lim) {
				break
			}
			append(&para_lines, lines[i])
			i += 1
		}

		// Assemble paragraph lines joined by '\n'.
		pb: strings.Builder
		strings.builder_init(&pb, doc.allocator)
		for pl, idx in para_lines {
			if idx > 0 {
				strings.write_byte(&pb, '\n')
			}
			strings.write_string(&pb, trim_leading_spaces_tabs(pl.text))
		}
		joined := doc_take_string(doc, strings.to_string(pb))

		// Strip leading link reference definitions (CommonMark 4.7).
		rest := joined
		for len(rest) > 0 {
			adv, dok := try_consume_link_def(doc, rest, lim)
			if !dok || adv <= 0 {
				break
			}
			rest = rest[adv:]
		}
		rest = trim_spaces_tabs_and_newlines(rest)

		if len(rest) == 0 {
			// All lines were link reference definitions. If we saw a Setext underline
			// (e.g. `---` after only link defs), emit a thematic break if it was `---`.
			if setext_level == 2 && i > para_start && match_thematic_break(lines[i - 1].text) {
				tb, tok := doc_add_block(doc, parent, .Thematic_Break, lim)
				if tok {
					doc.blocks[tb].src_start = lines[i - 1].src_start
					doc.blocks[tb].src_end = lines[i - 1].src_end
				}
			}
			continue
		}

		if setext_level > 0 {
			blk, bok := doc_add_block(doc, parent, .Heading, lim)
			if !bok {
				return
			}
			doc.blocks[blk].heading_level = setext_level
			doc.blocks[blk].raw_inline = rest
			doc.blocks[blk].src_start = lines[para_start].src_start
			doc.blocks[blk].src_end = lines[i - 1].src_end
		} else {
			blk, bok := doc_add_block(doc, parent, .Paragraph, lim)
			if !bok {
				return
			}
			doc.blocks[blk].raw_inline = rest
			doc.blocks[blk].src_start = lines[para_start].src_start
			doc.blocks[blk].src_end = lines[i - 1].src_end
		}
	}
}

@(private = "file")
parse_list :: proc(doc: ^Document, parent: int, lines: []Line_Slice, start_i: int, first_m: List_Marker, depth: int, lim: Limits) -> int {
	list_blk, lok := doc_add_block(doc, parent, .List, lim)
	if !lok {
		return len(lines)
	}
	doc.blocks[list_blk].list_ordered = first_m.ordered
	doc.blocks[list_blk].list_start = first_m.start
	doc.blocks[list_blk].list_delimiter = first_m.delimiter
	doc.blocks[list_blk].list_tight = true
	doc.blocks[list_blk].src_start = lines[start_i].src_start

	i := start_i
	n := len(lines)
	cur_m := first_m
	loose := false

	for i < n {
		if len(doc.blocks) >= lim.max_blocks {
			doc.truncated = true
			break
		}
		item_start := i
		item_lines := make([dynamic]Line_Slice, 0, 4, context.temp_allocator)
		defer delete(item_lines)
		append(&item_lines, Line_Slice{
			text      = cur_m.first_line,
			src_start = lines[i].src_start,
			src_end   = lines[i].src_end,
		})
		lazy: Lazy_State
		lazy_state_update(&lazy, doc, cur_m.first_line, lim.max_nesting_depth)
		i += 1

		saw_blank_in_item := false
		had_blank_between_items := false

		for i < n {
			if is_blank_line(lines[i].text) {
				// Look ahead past consecutive blank lines.
				j := i
				for j < n && is_blank_line(lines[j].text) {
					j += 1
				}
				if j >= n {
					i = j
					break
				}
				c_cols, _ := count_indent(lines[j].text)
				if c_cols >= cur_m.content_cols {
					// Blank line followed by indented continuation inside this item!
					saw_blank_in_item = true
					for k in i ..< j {
						append(&item_lines, Line_Slice{text = "", src_start = lines[k].src_start, src_end = lines[k].src_end})
						lazy_state_update(&lazy, doc, "", lim.max_nesting_depth)
					}
					i = j
					continue
				}
				// Check if next non-blank line is another item of the same list.
				if !match_thematic_break(lines[j].text) {
					if nm, nok := match_list_marker(doc, lines[j].text, interrupting_paragraph = false); nok &&
					   nm.ordered == first_m.ordered && nm.delimiter == first_m.delimiter {
						had_blank_between_items = true
						i = j
						break
					}
				}
				// List ends here.
				i = j
				break
			}

			c_cols, _ := count_indent(lines[i].text)
			if c_cols >= cur_m.content_cols {
				stripped := strip_columns(doc, lines[i].text, cur_m.content_cols)
				append(&item_lines, Line_Slice{
					text      = stripped,
					src_start = lines[i].src_start,
					src_end   = lines[i].src_end,
				})
				lazy_state_update(&lazy, doc, stripped, lim.max_nesting_depth)
				i += 1
				continue
			}

			// Not indented enough: check if it's a thematic break or new sibling list item.
			if match_thematic_break(lines[i].text) {
				break
			}
			if _, nok := match_list_marker(doc, lines[i].text, interrupting_paragraph = false); nok {
				break
			}
			// Lazy continuation line ONLY if item ends in an open paragraph (never a fenced code block or HTML block).
			next_txt := i + 1 < n ? lines[i + 1].text : ""
			if lazy_state_can_continue(&lazy) &&
			   !line_interrupts_paragraph(doc, lines[i].text, next_txt, i + 1 < n, lim) {
				append(&item_lines, lines[i])
				lazy_state_update(&lazy, doc, lines[i].text, lim.max_nesting_depth)
				i += 1
				continue
			}
			break
		}

		if saw_blank_in_item || had_blank_between_items {
			loose = true
		}

		item_blk, iok := doc_add_block(doc, list_blk, .List_Item, lim)
		if !iok {
			break
		}
		doc.blocks[item_blk].src_start = lines[item_start].src_start
		doc.blocks[item_blk].src_end = item_lines[len(item_lines) - 1].src_end
		parse_blocks_in(doc, item_blk, item_lines[:], depth + 1, lim)

		// Detect GFM task list checkbox at the start of the item's first paragraph.
		first_child := doc.blocks[item_blk].first_child
		if first_child >= 0 && doc.blocks[first_child].kind == .Paragraph {
			raw := doc.blocks[first_child].raw_inline
			if len(raw) >= 3 && raw[0] == '[' && raw[2] == ']' &&
			   (raw[1] == ' ' || raw[1] == 'x' || raw[1] == 'X') &&
			   (len(raw) == 3 || raw[3] == ' ' || raw[3] == '\t' || raw[3] == '\n') {
				doc.blocks[item_blk].task_state = (raw[1] == ' ') ? .Unchecked : .Checked
				if len(raw) > 3 {
					doc.blocks[first_child].raw_inline = trim_leading_spaces_tabs(raw[4:])
				} else {
					doc.blocks[first_child].raw_inline = ""
				}
			}
		}

		// Continue list if the next line is a matching list item.
		if i < n && !is_blank_line(lines[i].text) && !match_thematic_break(lines[i].text) {
			if nm, nok := match_list_marker(doc, lines[i].text, interrupting_paragraph = false); nok &&
			   nm.ordered == first_m.ordered && nm.delimiter == first_m.delimiter {
				cur_m = nm
				continue
			}
		}
		break
	}

	doc.blocks[list_blk].list_tight = !loose
	if i > start_i {
		doc.blocks[list_blk].src_end = lines[i - 1].src_end
	}
	return i
}

@(private = "file")
parse_table :: proc(
	doc: ^Document,
	parent: int,
	lines: []Line_Slice,
	start_i: int,
	hdr_cells: []string,
	aligns: []Table_Align,
	lim: Limits,
) -> int {
	tbl_blk, tok := doc_add_block(doc, parent, .Table, lim)
	if !tok {
		return start_i + 2
	}
	align_start := len(doc.table_aligns)
	for al in aligns {
		append(&doc.table_aligns, al)
	}
	doc.blocks[tbl_blk].table_align_start = align_start
	doc.blocks[tbl_blk].table_align_count = len(aligns)
	doc.blocks[tbl_blk].src_start = lines[start_i].src_start

	// Header row.
	if hrow, hok := doc_add_block(doc, tbl_blk, .Table_Row, lim); hok {
		doc.blocks[hrow].table_header = true
		doc.blocks[hrow].src_start = lines[start_i].src_start
		doc.blocks[hrow].src_end = lines[start_i].src_end
		for col in 0 ..< len(aligns) {
			if cblk, cok := doc_add_block(doc, hrow, .Table_Cell, lim); cok {
				doc.blocks[cblk].cell_align = aligns[col]
				doc.blocks[cblk].raw_inline = col < len(hdr_cells) ? hdr_cells[col] : ""
				doc.blocks[cblk].src_start = lines[start_i].src_start
				doc.blocks[cblk].src_end = lines[start_i].src_end
			}
		}
	}

	// Body rows start after delimiter row (start_i + 2).
	i := start_i + 2
	n := len(lines)
	for i < n {
		if len(doc.blocks) >= lim.max_blocks {
			doc.truncated = true
			break
		}
		if is_blank_line(lines[i].text) {
			break
		}
		if _, _, ok := match_atx_heading(lines[i].text); ok {
			break
		}
		if _, _, _, _, ok := match_fence_open(lines[i].text); ok {
			break
		}
		if match_thematic_break(lines[i].text) {
			break
		}
		if _, ok := match_html_block_open(lines[i].text, allow_type7 = false); ok {
			break
		}
		if _, ok := match_blockquote(doc, lines[i].text); ok {
			break
		}
		if _, ok := match_list_marker(doc, lines[i].text, interrupting_paragraph = true); ok {
			break
		}
		row_cells, has_pipe := split_table_row(doc, lines[i].text, lim.max_table_columns, context.temp_allocator)
		if !has_pipe && len(row_cells) == 0 {
			delete(row_cells)
			break
		}
		if !has_pipe && len(aligns) > 1 {
			delete(row_cells)
			break
		}
		if rblk, rok := doc_add_block(doc, tbl_blk, .Table_Row, lim); rok {
			doc.blocks[rblk].table_header = false
			doc.blocks[rblk].src_start = lines[i].src_start
			doc.blocks[rblk].src_end = lines[i].src_end
			for col in 0 ..< len(aligns) {
				if cblk, cok := doc_add_block(doc, rblk, .Table_Cell, lim); cok {
					doc.blocks[cblk].cell_align = aligns[col]
					doc.blocks[cblk].raw_inline = col < len(row_cells) ? row_cells[col] : ""
					doc.blocks[cblk].src_start = lines[i].src_start
					doc.blocks[cblk].src_end = lines[i].src_end
				}
			}
		}
		delete(row_cells)
		i += 1
	}

	doc.blocks[tbl_blk].src_end = lines[i - 1].src_end
	return i
}

@(private = "file")
trim_leading_spaces_tabs :: proc(s: string) -> string {
	i := 0
	for i < len(s) && (s[i] == ' ' || s[i] == '\t') {
		i += 1
	}
	return s[i:]
}

@(private = "file")
trim_spaces_tabs_and_newlines :: proc(s: string) -> string {
	a := 0
	b := len(s)
	for a < b && (s[a] == ' ' || s[a] == '\t' || s[a] == '\n') {
		a += 1
	}
	for b > a && (s[b - 1] == ' ' || s[b - 1] == '\t' || s[b - 1] == '\n') {
		b -= 1
	}
	return s[a:b]
}
