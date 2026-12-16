package markdown

import "core:mem"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"

// CommonMark + GFM inline parser (#408).
//
// Parses code spans, backslash escapes, HTML character references, autolinks
// (<https://...>, <user@host>, and GFM bare https:// / http:// URLs), inline
// and reference links/images, emphasis/strong (*, _, **, __) with CommonMark
// flanking rules, GFM strikethrough (~, ~~), and hard/soft breaks.
//
// Raw inline HTML tags (<b>, <script>, <span>, etc.) are NEVER interpreted and
// always remain literal .Text nodes.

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

// --- Inline token / delimiter stack parser -----------------------------------

@(private = "file")
Inline_Span_Kind :: enum u8 {
	Text,
	Soft_Break,
	Hard_Break,
	Code,
	Delim,
	Link_Start,
	Image_Start,
	Close_Bracket,
	Auto_Link,
	Wrap_Open,  // resolved emphasis/strong/strikethrough/link/image open
	Wrap_Close, // resolved close
}

@(private = "file")
Delim_Entry :: struct {
	token_idx: int,
	ch:        u8, // '*', '_', '~'
	count:     int,
	orig_len:  int,
	can_open:  bool,
	can_close: bool,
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
	can_open:    bool,
	can_close:   bool,
	active:      bool,
}

@(private = "package")
parse_inline_content :: proc(doc: ^Document, block_idx: int, raw: string, lim: Limits) {
	parse_inline_into(doc, block_idx, -1, raw, 0, false, lim)
}

@(private = "file")
parse_inline_into :: proc(
	doc: ^Document,
	block_idx: int,
	parent_inline: int,
	raw: string,
	depth: int,
	in_link: bool,
	lim: Limits,
) {
	if len(raw) == 0 {
		return
	}
	if depth >= lim.max_nesting_depth {
		doc.depth_clamped = true
		doc.truncated = true
		emit_text_inline(doc, block_idx, parent_inline, raw, lim)
		return
	}

	// Tokenize raw into literal text, code spans, breaks, links/images, autolinks,
	// and delimiter runs ('*', '_', '~').
	// Track unmatched backtick lengths so repeated unmatched backticks stay O(n).
	max_bt_miss: [64]bool
	tokens := make([dynamic]Inline_Token, 0, 16, context.temp_allocator)
	defer delete(tokens)

	text_buf: strings.Builder
	strings.builder_init(&text_buf, context.temp_allocator)
	defer strings.builder_destroy(&text_buf)

	flush_text :: proc(doc: ^Document, tokens: ^[dynamic]Inline_Token, tb: ^strings.Builder) {
		if strings.builder_len(tb^) == 0 {
			return
		}
		s := doc_own_string(doc, strings.to_string(tb^))
		strings.builder_reset(tb)
		append(tokens, Inline_Token{kind = .Text, text = s, active = true})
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
					flush_text(doc, &tokens, &text_buf)
					append(&tokens, Inline_Token{kind = .Hard_Break, active = true})
					i += 2
					for i < n && (raw[i] == ' ' || raw[i] == '\t') {
						i += 1
					}
					continue
				}
				if is_ascii_punct(nxt) {
					strings.write_byte(&text_buf, nxt)
					i += 2
					continue
				}
			}
			strings.write_byte(&text_buf, '\\')
			i += 1
			continue
		}

		// 2. Newline (hard break if >= 2 trailing spaces, else soft break).
		if c == '\n' {
			// Check trailing spaces in text_buf.
			tb_s := strings.to_string(text_buf)
			trailing_sp := 0
			for k := len(tb_s) - 1; k >= 0 && tb_s[k] == ' '; k -= 1 {
				trailing_sp += 1
			}
			if trailing_sp >= 2 {
				trim_len := len(tb_s) - trailing_sp
				if trim_len > 0 {
					s := doc_own_string(doc, tb_s[:trim_len])
					append(&tokens, Inline_Token{kind = .Text, text = s, active = true})
				}
				strings.builder_reset(&text_buf)
				append(&tokens, Inline_Token{kind = .Hard_Break, active = true})
			} else {
				// Strip a single trailing space before soft break per CommonMark 6.8.
				if trailing_sp == 1 {
					trim_len := len(tb_s) - 1
					if trim_len > 0 {
						s := doc_own_string(doc, tb_s[:trim_len])
						append(&tokens, Inline_Token{kind = .Text, text = s, active = true})
					}
					strings.builder_reset(&text_buf)
				} else {
					flush_text(doc, &tokens, &text_buf)
				}
				append(&tokens, Inline_Token{kind = .Soft_Break, active = true})
			}
			i += 1
			for i < n && (raw[i] == ' ' || raw[i] == '\t') {
				i += 1
			}
			continue
		}

		// 3. Code span (`...`).
		if c == '`' {
			bt_start := i
			for i < n && raw[i] == '`' {
				i += 1
			}
			bt_len := i - bt_start
			found_close := false
			if bt_len >= len(max_bt_miss) || !max_bt_miss[bt_len] {
				j := i
				for j < n {
					if raw[j] == '`' {
						cs := j
						for j < n && raw[j] == '`' {
							j += 1
						}
						if j - cs == bt_len {
							flush_text(doc, &tokens, &text_buf)
							code_txt := normalize_code_span(doc, raw[i:cs])
							append(&tokens, Inline_Token{kind = .Code, text = code_txt, active = true})
							i = j
							found_close = true
							break
						}
					} else {
						j += 1
					}
				}
				if !found_close && bt_len < len(max_bt_miss) {
					max_bt_miss[bt_len] = true
				}
			}
			if !found_close {
				strings.write_string(&text_buf, raw[bt_start:bt_start + bt_len])
			}
			continue
		}

		// 4. Character entity / numeric reference (&...;).
		if c == '&' {
			ebuf: [8]u8
			if dec, adv, ok := decode_entity(raw[i:], &ebuf); ok {
				strings.write_string(&text_buf, dec)
				i += adv
				continue
			}
			strings.write_byte(&text_buf, '&')
			i += 1
			continue
		}

		// 5. Angle-bracket autolink (<https://...> or <user@host>); raw HTML tags stay literal text!
		if c == '<' && !in_link {
			if url, label, adv, ok := match_angle_autolink(doc, raw[i:]); ok {
				flush_text(doc, &tokens, &text_buf)
				append(&tokens, Inline_Token{kind = .Auto_Link, text = label, url = url, active = true})
				i += adv
				continue
			}
			// Not an autolink -> literal '<' (raw HTML is shown as text, never interpreted).
			strings.write_byte(&text_buf, '<')
			i += 1
			continue
		}

		// 6. GFM bare URL autolink (https://... or http://...).
		if !in_link && (c == 'h' || c == 'H') && (i == 0 || is_autolink_boundary_before(raw[i - 1])) {
			if url, adv, ok := match_gfm_bare_url(doc, raw[i:]); ok {
				flush_text(doc, &tokens, &text_buf)
				append(&tokens, Inline_Token{kind = .Auto_Link, text = url, url = url, active = true})
				i += adv
				continue
			}
		}

		// 7. Image `![...]` or Link `[...]`.
		if (c == '!' && i + 1 < n && raw[i + 1] == '[') || (c == '[' && !in_link) {
			is_img := c == '!'
			bracket_pos := is_img ? i + 1 : i
			if label_slice, url, title, adv, ok := try_parse_link_or_image(doc, raw[bracket_pos:], is_img); ok {
				flush_text(doc, &tokens, &text_buf)
				// Emit directly as a marker pair with inner parsed content!
				append(&tokens, Inline_Token{
					kind      = is_img ? .Image_Start : .Link_Start,
					text      = label_slice,
					url       = url,
					title     = title,
					active    = true,
				})
				i = bracket_pos + adv
				continue
			}
			// Not a valid link/image: emit literal '[' or '!['.
			if is_img {
				strings.write_string(&text_buf, "![")
				i += 2
			} else {
				strings.write_byte(&text_buf, '[')
				i += 1
			}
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
				strings.write_string(&text_buf, raw[run_start:i])
				continue
			}
			can_open, can_close := classify_delimiter_run(raw, run_start, i, c)
			if can_open || can_close {
				flush_text(doc, &tokens, &text_buf)
				append(&tokens, Inline_Token{
					kind        = .Delim,
					text        = raw[run_start:i],
					delim_ch    = c,
					delim_count = run_len,
					can_open    = can_open,
					can_close   = can_close,
					active      = true,
				})
			} else {
				strings.write_string(&text_buf, raw[run_start:i])
			}
			continue
		}

		// 9. Plain byte/rune.
		strings.write_byte(&text_buf, c)
		i += 1
	}
	flush_text(doc, &tokens, &text_buf)

	// Resolve emphasis / strong / strikethrough delimiters with CommonMark stack.
	resolved := resolve_delimiters(&tokens, context.temp_allocator)
	defer delete(resolved)

	// Emit AST inline nodes (recursing into Link/Image labels with depth + 1).
	emit_resolved_tokens(doc, block_idx, parent_inline, resolved[:], depth, in_link, lim)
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

// match_gfm_bare_url matches bare http:// or https:// URLs per GFM autolink extension.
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
	i := prefix_len
	for i < len(s) {
		c := s[i]
		if c <= 0x20 || c == '<' || c == '>' || c == '"' || c == '\'' || c == 0x7F {
			break
		}
		i += 1
	}
	// Trim trailing punctuation (?, !, ., ,, :, *, _, ~) and unbalanced ')'.
	for i > prefix_len {
		last := s[i - 1]
		if strings.index_byte("?!.,:*_~", last) >= 0 {
			i -= 1
			continue
		}
		if last == ')' {
			opens, closes := 0, 0
			for k in prefix_len ..< i {
				if s[k] == '(' { opens += 1 }
				if s[k] == ')' { closes += 1 }
			}
			if closes > opens {
				i -= 1
				continue
			}
		}
		break
	}
	if i <= prefix_len {
		return "", 0, false
	}
	// Require at least one '.' or 'localhost' in host.
	host_part := s[prefix_len:i]
	if sl := strings.index_byte(host_part, '/'); sl >= 0 {
		host_part = host_part[:sl]
	}
	if len(host_part) == 0 || (strings.index_byte(host_part, '.') < 0 && host_part != "localhost") {
		return "", 0, false
	}
	return doc_own_string(doc, s[:i]), i, true
}

// find_matching_bracket locates the closing ']' matching s[0] == '[', skipping
// backslash escapes and code spans.
@(private = "file")
find_matching_bracket :: proc(s: string) -> (close_idx: int, ok: bool) {
	if len(s) < 2 || s[0] != '[' {
		return -1, false
	}
	depth := 1
	i := 1
	for i < len(s) {
		c := s[i]
		if c == '\\' && i + 1 < len(s) {
			i += 2
			continue
		}
		if c == '`' {
			bt_start := i
			for i < len(s) && s[i] == '`' {
				i += 1
			}
			bt_len := i - bt_start
			// Scan for matching closing backticks.
			j := i
			closed := false
			for j < len(s) {
				if s[j] == '`' {
					cs := j
					for j < len(s) && s[j] == '`' {
						j += 1
					}
					if j - cs == bt_len {
						i = j
						closed = true
						break
					}
				} else {
					j += 1
				}
			}
			if !closed {
				// No closing backticks, continue from right after opening run.
			}
			continue
		}
		if c == '[' {
			depth += 1
		} else if c == ']' {
			depth -= 1
			if depth == 0 {
				return i, true
			}
		}
		i += 1
	}
	return -1, false
}

// try_parse_link_or_image parses `[label](url "title")`, `[label][ref]`,
// `[label][]`, or `[label]` starting at s[0] == '['.
@(private = "file")
try_parse_link_or_image :: proc(doc: ^Document, s: string, is_image: bool) -> (label_raw, url, title: string, consumed: int, ok: bool) {
	close_idx, found := find_matching_bracket(s)
	if !found {
		return "", "", "", 0, false
	}
	label := s[1:close_idx]
	after := close_idx + 1

	// Case 1: Inline link/image `[label](url "title")`.
	if after < len(s) && s[after] == '(' {
		k := after + 1
		for k < len(s) && (s[k] == ' ' || s[k] == '\t' || s[k] == '\n') {
			k += 1
		}
		if k < len(s) && s[k] == ')' {
			return label, "", "", k + 1, true
		}
		dest_raw, dest_adv, dest_ok := parse_link_destination(s[k:])
		if dest_ok {
			k += dest_adv
			ws_before_title := k
			for k < len(s) && (s[k] == ' ' || s[k] == '\t' || s[k] == '\n') {
				k += 1
			}
			t_raw := ""
			if k > ws_before_title && k < len(s) && (s[k] == '"' || s[k] == '\'' || s[k] == '(') {
				if tr, ta, tok := parse_link_title(s[k:]); tok {
					t_raw = tr
					k += ta
					for k < len(s) && (s[k] == ' ' || s[k] == '\t' || s[k] == '\n') {
						k += 1
					}
				}
			}
			if k < len(s) && s[k] == ')' {
				u := unescape_string(dest_raw, context.temp_allocator)
				defer delete(u, context.temp_allocator)
				t := unescape_string(t_raw, context.temp_allocator)
				defer delete(t, context.temp_allocator)
				return label, doc_own_string(doc, u), doc_own_string(doc, t), k + 1, true
			}
		}
	}

	// Case 2: Full reference `[label][ref]` or collapsed `[label][]`.
	if after < len(s) && s[after] == '[' {
		if ref_close, rfound := find_matching_bracket(s[after:]); rfound {
			ref_raw := s[after + 1:after + ref_close]
			lookup_raw := len(ref_raw) > 0 ? ref_raw : label
			norm := normalize_link_label(lookup_raw, context.temp_allocator)
			defer delete(norm, context.temp_allocator)
			if def, dok := doc_find_link_def(doc, norm); dok {
				return label, def.url, def.title, after + ref_close + 1, true
			}
		}
	}

	// Case 3: Shortcut reference `[label]` (only if not followed by '[').
	if after >= len(s) || s[after] != '[' {
		norm := normalize_link_label(label, context.temp_allocator)
		defer delete(norm, context.temp_allocator)
		if def, dok := doc_find_link_def(doc, norm); dok {
			_ = is_image
			return label, def.url, def.title, after, true
		}
	}

	return "", "", "", 0, false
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

// Resolved_Op is one flat output operation from delimiter resolution.
@(private = "file")
Resolved_Op :: struct {
	kind:      Inline_Span_Kind,
	text:      string,
	url:       string,
	title:     string,
	wrap_kind: Inline_Kind,
}

// resolve_delimiters matches '*', '_', and '~' delimiter runs into paired
// Wrap_Open / Wrap_Close markers (CommonMark section 6.2 algorithm).
@(private = "file")
resolve_delimiters :: proc(tokens: ^[dynamic]Inline_Token, allocator: mem.Allocator) -> [dynamic]Resolved_Op {
	n := len(tokens^)
	// Per-token lists of wrapper opens (applied after remaining text) and closes
	// (applied before remaining text).
	opens := make([][dynamic]Inline_Kind, n, context.temp_allocator)
	closes := make([][dynamic]Inline_Kind, n, context.temp_allocator)
	defer {
		for k in 0 ..< n {
			delete(opens[k])
			delete(closes[k])
		}
		delete(opens, context.temp_allocator)
		delete(closes, context.temp_allocator)
	}

	// Collect delimiter stack.
	stack := make([dynamic]Delim_Entry, 0, 16, context.temp_allocator)
	defer delete(stack)
	for tok, idx in tokens^ {
		if tok.kind == .Delim {
			append(&stack, Delim_Entry{
				token_idx = idx,
				ch        = tok.delim_ch,
				count     = tok.delim_count,
				orig_len  = tok.delim_count,
				can_open  = tok.can_open,
				can_close = tok.can_close,
			})
		}
	}

	// Match closer runs against nearest compatible opener runs on the stack.
	ci := 0
	for ci < len(stack) {
		closer := &stack[ci]
		if !closer.can_close || closer.count <= 0 {
			ci += 1
			continue
		}

		// Search backward for matching opener.
		oi := ci - 1
		found := -1
		for oi >= 0 {
			opener := &stack[oi]
			if opener.can_open && opener.count > 0 && opener.ch == closer.ch {
				// GFM strikethrough requires exact count match (1==1 or 2==2).
				if closer.ch == '~' {
					if opener.orig_len == closer.orig_len {
						found = oi
						break
					}
				} else {
					// CommonMark rule of 3 for '*' and '_'.
					if (opener.can_close || closer.can_open) &&
					   (closer.orig_len % 3 != 0) &&
					   ((opener.orig_len + closer.orig_len) % 3 == 0) {
						oi -= 1
						continue
					}
					found = oi
					break
				}
			}
			oi -= 1
		}

		if found < 0 {
			ci += 1
			continue
		}

		opener := &stack[found]
		use_n := 1
		wkind := Inline_Kind.Emphasis
		if closer.ch == '~' {
			use_n = closer.count
			wkind = .Strikethrough
		} else if opener.count >= 2 && closer.count >= 2 {
			use_n = 2
			wkind = .Strong
		}

		opener.count -= use_n
		closer.count -= use_n
		tokens[opener.token_idx].delim_count = opener.count
		tokens[closer.token_idx].delim_count = closer.count

		// Innermost wrappers open last on opener and close first on closer.
		if opens[opener.token_idx] == nil {
			opens[opener.token_idx] = make([dynamic]Inline_Kind, 0, 2, context.temp_allocator)
		}
		if closes[closer.token_idx] == nil {
			closes[closer.token_idx] = make([dynamic]Inline_Kind, 0, 2, context.temp_allocator)
		}
		append(&opens[opener.token_idx], wkind)
		append(&closes[closer.token_idx], wkind)

		// Cancel any intervening unmatched delimiters between found and ci so
		// wrappers stay strictly nested!
		for mid := found + 1; mid < ci; mid += 1 {
			stack[mid].can_open = false
			stack[mid].can_close = false
		}

		if closer.count == 0 {
			ci += 1
		}
	}

	// Build flat op stream.
	out := make([dynamic]Resolved_Op, 0, n + 8, allocator)
	for tok, idx in tokens^ {
		// Emit closes on this token first (in order recorded: innermost first).
		if closes[idx] != nil {
			for wk in closes[idx] {
				append(&out, Resolved_Op{kind = .Wrap_Close, wrap_kind = wk})
			}
		}

		switch tok.kind {
		case .Delim:
			if tok.delim_count > 0 {
				append(&out, Resolved_Op{kind = .Text, text = tok.text[:tok.delim_count]})
			}
		case .Text, .Code, .Soft_Break, .Hard_Break, .Auto_Link, .Link_Start, .Image_Start:
			append(&out, Resolved_Op{
				kind  = tok.kind,
				text  = tok.text,
				url   = tok.url,
				title = tok.title,
			})
		case .Close_Bracket, .Wrap_Open, .Wrap_Close:
		}

		// Emit opens on this token after any remaining literal delimiters,
		// reversed so outermost opens first!
		if opens[idx] != nil {
			for k := len(opens[idx]) - 1; k >= 0; k -= 1 {
				append(&out, Resolved_Op{kind = .Wrap_Open, wrap_kind = opens[idx][k]})
			}
		}
	}
	return out
}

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
emit_resolved_tokens :: proc(
	doc: ^Document,
	block_idx: int,
	parent_inline: int,
	ops: []Resolved_Op,
	depth: int,
	in_link: bool,
	lim: Limits,
) {
	// Maintain a bounded stack of open inline wrappers.
	parent_stack := make([dynamic]int, 0, 8, context.temp_allocator)
	defer delete(parent_stack)
	append(&parent_stack, parent_inline)

	cur_parent :: proc(ps: ^[dynamic]int) -> int {
		return ps[len(ps) - 1]
	}

	for op in ops {
		if len(doc.inlines) >= lim.max_inlines {
			doc.truncated = true
			return
		}
		switch op.kind {
		case .Text:
			emit_text_inline(doc, block_idx, cur_parent(&parent_stack), op.text, lim)
		case .Soft_Break:
			_, _ = doc_add_inline(doc, block_idx, cur_parent(&parent_stack), .Soft_Break, lim)
		case .Hard_Break:
			_, _ = doc_add_inline(doc, block_idx, cur_parent(&parent_stack), .Hard_Break, lim)
		case .Code:
			if idx, ok := doc_add_inline(doc, block_idx, cur_parent(&parent_stack), .Code, lim); ok {
				doc.inlines[idx].text = op.text
			}
		case .Auto_Link:
			if idx, ok := doc_add_inline(doc, block_idx, cur_parent(&parent_stack), .Link, lim); ok {
				doc.inlines[idx].url = op.url
				emit_text_inline(doc, block_idx, idx, op.text, lim)
			}
		case .Link_Start:
			if idx, ok := doc_add_inline(doc, block_idx, cur_parent(&parent_stack), .Link, lim); ok {
				doc.inlines[idx].url = op.url
				doc.inlines[idx].title = op.title
				parse_inline_into(doc, block_idx, idx, op.text, depth + 1, true, lim)
			}
		case .Image_Start:
			if idx, ok := doc_add_inline(doc, block_idx, cur_parent(&parent_stack), .Image, lim); ok {
				doc.inlines[idx].url = op.url
				doc.inlines[idx].title = op.title
				parse_inline_into(doc, block_idx, idx, op.text, depth + 1, in_link, lim)
			}
		case .Wrap_Open:
			if depth + len(parent_stack) >= lim.max_nesting_depth {
				doc.depth_clamped = true
				doc.truncated = true
				append(&parent_stack, cur_parent(&parent_stack))
			} else if idx, ok := doc_add_inline(doc, block_idx, cur_parent(&parent_stack), op.wrap_kind, lim); ok {
				append(&parent_stack, idx)
			} else {
				append(&parent_stack, cur_parent(&parent_stack))
			}
		case .Wrap_Close:
			if len(parent_stack) > 1 {
				pop(&parent_stack)
			}
		case .Delim, .Close_Bracket:
		}
	}
}
