package highlight

import "core:strings"
import "core:unicode/utf8"
import "dagda:dagda"

// Table-driven, per-line syntax highlighter in pure Odin (#409).
//
// Each line is lexed from the previous line's Line_State and returns the
// outgoing Line_State, so multi-line comments (including nested /* */ in Odin
// and Rust), raw/template/triple-quoted strings, and Markdown fenced code
// blocks carry cleanly across line boundaries. An incremental Document re-lexes
// only lines whose input or incoming state changed, stopping as soon as the
// outgoing state matches the cached state.

// State_Mode is the active multi-line lexical construct carried across lines.
State_Mode :: enum u8 {
	Normal,
	Block_Comment,
	String_Backtick,
	String_Triple_Double,
	String_Triple_Single,
	String_Rust_Raw,
	Markdown_Fence,
}

// Line_State is the small value-comparable lexer state at the end of a line.
Line_State :: struct {
	mode:        State_Mode,
	depth:       u16, // nesting depth for nested block comments (Odin, Rust)
	delim_count: u8,  // '#' count for Rust raw strings, or fence length for Markdown
	delim:       u8,  // '`' or '~' for Markdown fences
}

// Token is one lexed UTF-8 byte span [start, end) within a single line.
Token :: struct {
	start: int,
	end:   int,
	kind:  Token_Kind,
}

// Lex_Profile picks the table-driven scanning rules for a language.
Lex_Profile :: enum u8 {
	Generic,  // C-like, Odin, Rust, Go, Python, JS/TS, custom languages
	JSON,
	TOML,
	YAML,
	Shell,
	Markdown,
	Diff,
}

// String_Feature enables string literal forms on a Generic language table.
String_Feature :: enum u8 {
	Double_Quoted,       // "..." with backslash escapes
	Single_Quoted,       // '...' char or string literals
	Backtick_Multiline,  // `...` multi-line raw or template strings
	Triple_Double,       // """...""" multi-line strings (Python, TOML)
	Triple_Single,       // '''...''' multi-line strings (Python, TOML)
	Rust_Raw,            // r#"..."# multi-line raw strings
	Python_Prefixes,     // f/r/b/u prefixes before quotes
	Rust_Lifetimes,      // 'a lifetime tokens without closing quote
	Backtick_Escaped,    // backslash escapes inside `...` template strings (JS/TS)
}

String_Features :: bit_set[String_Feature]

// Language is a table-driven lexical specification. Apps can build a Language
// literal and register it in a Registry (or pass it directly to lex_line).
Language :: struct {
	name:                   string,
	aliases:                []string,
	profile:                Lex_Profile,
	line_comment:           string, // e.g. "//" or "#"
	block_comment_open:     string, // e.g. "/*"
	block_comment_close:    string, // e.g. "*/"
	nested_block_comments:  bool,
	strings:                String_Features,
	attribute_prefix:       u8,     // e.g. '@' (Odin/Python) or '#' (C directives / Rust #[...])
	directive_prefix:       u8,     // secondary prefix, e.g. '#' in Odin (#config, #+test)
	case_insensitive_words: bool,
	keywords:               []string,
	types:                  []string,
	constants:              []string,
	builtins:               []string,
}

// Registry holds optional app-registered custom languages searched before the
// built-in starter set. Zero-initialized Registry is valid and empty.
Registry :: struct {
	languages: [dynamic]Language,
}

registry_destroy :: proc(reg: ^Registry) {
	if reg == nil {
		return
	}
	delete(reg.languages)
	reg^ = {}
}

// register_language adds or replaces a language in reg by canonical name.
register_language :: proc(reg: ^Registry, lang: Language) -> bool {
	if reg == nil || len(strings.trim_space(lang.name)) == 0 {
		return false
	}
	for &existing in reg.languages {
		if strings.equal_fold(existing.name, lang.name) {
			existing = lang
			return true
		}
	}
	_, err := append(&reg.languages, lang)
	return err == nil
}

@(private = "file")
language_matches_name :: proc(lang: ^Language, query: string) -> bool {
	if strings.equal_fold(lang.name, query) {
		return true
	}
	for alias in lang.aliases {
		if strings.equal_fold(alias, query) {
			return true
		}
	}
	return false
}

// find_language resolves a language name or alias (case-insensitive, trimmed),
// checking reg first (if non-nil) and then the built-in starter set. Returns
// nil for unknown or blank names, which lex_line treats as plain text.
find_language :: proc(name: string, reg: ^Registry = nil) -> ^Language {
	q := strings.trim_space(name)
	if len(q) == 0 {
		return nil
	}
	if reg != nil {
		for i in 0 ..< len(reg.languages) {
			if language_matches_name(&reg.languages[i], q) {
				return &reg.languages[i]
			}
		}
	}
	for i in 0 ..< len(BUILTIN_LANGUAGES) {
		if language_matches_name(&BUILTIN_LANGUAGES[i], q) {
			return &BUILTIN_LANGUAGES[i]
		}
	}
	return nil
}

// lex_line lexes one line of source text (without trailing '\n') from in_state,
// appending non-empty Tokens to out (if non-nil) and returning the outgoing
// Line_State. Unknown language (lang == nil) returns {} and emits no tokens
// (plain text fallback). Every emitted token boundary is UTF-8 safe.
lex_line :: proc(lang: ^Language, line: string, in_state: Line_State = {}, out: ^[dynamic]Token = nil) -> Line_State {
	if lang == nil {
		return {}
	}
	switch lang.profile {
	case .Generic:  return lex_generic_line(lang, line, in_state, out)
	case .JSON:     return lex_json_line(line, out)
	case .TOML:     return lex_toml_line(line, in_state, out)
	case .YAML:     return lex_yaml_line(line, out)
	case .Shell:    return lex_shell_line(lang, line, in_state, out)
	case .Markdown: return lex_markdown_line(line, in_state, out)
	case .Diff:     return lex_diff_line(line, out)
	}
	return {}
}

// spans_for_tokens converts lexed line tokens into dagda.Text_Style_Span values
// offset by base_byte_offset (0 for per-line labels, or the line's byte start
// inside a full-file string). Plain tokens are omitted so labels inherit their
// default text colour cleanly.
spans_for_tokens :: proc(
	line: string,
	tokens: []Token,
	theme: Theme,
	out: ^[dynamic]dagda.Text_Style_Span,
	base_byte_offset := 0,
) {
	if len(tokens) == 0 || !utf8.valid_string(line) {
		return
	}
	for tok in tokens {
		if tok.kind == .Plain || tok.start < 0 || tok.start >= tok.end || tok.end > len(line) {
			continue
		}
		s := dagda.clamp_grapheme_boundary(line, tok.start)
		e := dagda.clamp_grapheme_boundary(line, tok.end)
		if s >= e {
			continue
		}
		append(out, dagda.Text_Style_Span{
			start = base_byte_offset + s,
			end   = base_byte_offset + e,
			style = token_style(theme, tok.kind),
		})
	}
}

// --- shared character helpers ------------------------------------------------

@(private = "file")
emit_tok :: proc(out: ^[dynamic]Token, start, end: int, kind: Token_Kind) {
	if out == nil || start >= end || kind == .Plain {
		return
	}
	// Merge adjacent tokens of the same kind.
	if n := len(out); n > 0 && out[n - 1].kind == kind && out[n - 1].end == start {
		out[n - 1].end = end
		return
	}
	append(out, Token{start = start, end = end, kind = kind})
}

@(private = "file")
is_ascii_alpha :: proc(c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
}

@(private = "file")
is_ascii_digit :: proc(c: u8) -> bool {
	return c >= '0' && c <= '9'
}

@(private = "file")
is_hex_digit :: proc(c: u8) -> bool {
	return is_ascii_digit(c) || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')
}

@(private = "file")
is_ident_start :: proc(c: u8) -> bool {
	return is_ascii_alpha(c) || c == '_' || c >= 0x80
}

@(private = "file")
is_ident_cont :: proc(c: u8) -> bool {
	return is_ascii_alpha(c) || is_ascii_digit(c) || c == '_' || c >= 0x80
}

@(private = "file")
is_space :: proc(c: u8) -> bool {
	return c == ' ' || c == '\t' || c == '\r'
}

@(private = "file")
has_prefix_at :: proc(s: string, i: int, prefix: string) -> bool {
	if len(prefix) == 0 || i + len(prefix) > len(s) {
		return false
	}
	return s[i:i + len(prefix)] == prefix
}

@(private = "file")
word_in_list :: proc(word: string, list: []string, fold: bool) -> bool {
	for w in list {
		if fold ? strings.equal_fold(word, w) : word == w {
			return true
		}
	}
	return false
}

@(private = "file")
is_upper_ident :: proc(word: string) -> bool {
	if len(word) < 2 {
		return false
	}
	has_upper := false
	for i in 0 ..< len(word) {
		c := word[i]
		if c >= 'A' && c <= 'Z' {
			has_upper = true
		} else if !is_ascii_digit(c) && c != '_' {
			return false
		}
	}
	return has_upper
}

@(private = "file")
scan_number :: proc(line: string, start: int) -> int {
	i := start
	n := len(line)
	if i + 1 < n && line[i] == '0' {
		nxt := line[i + 1]
		if nxt == 'x' || nxt == 'X' {
			i += 2
			for i < n && (is_hex_digit(line[i]) || line[i] == '_') { i += 1 }
			return scan_number_suffix(line, i)
		}
		if nxt == 'b' || nxt == 'B' {
			i += 2
			for i < n && (line[i] == '0' || line[i] == '1' || line[i] == '_') { i += 1 }
			return scan_number_suffix(line, i)
		}
		if nxt == 'o' || nxt == 'O' {
			i += 2
			for i < n && ((line[i] >= '0' && line[i] <= '7') || line[i] == '_') { i += 1 }
			return scan_number_suffix(line, i)
		}
	}
	for i < n && (is_ascii_digit(line[i]) || line[i] == '_') { i += 1 }
	if i + 1 < n && line[i] == '.' && is_ascii_digit(line[i + 1]) {
		i += 1
		for i < n && (is_ascii_digit(line[i]) || line[i] == '_') { i += 1 }
	}
	if i < n && (line[i] == 'e' || line[i] == 'E') {
		j := i + 1
		if j < n && (line[j] == '+' || line[j] == '-') { j += 1 }
		if j < n && is_ascii_digit(line[j]) {
			i = j
			for i < n && (is_ascii_digit(line[i]) || line[i] == '_') { i += 1 }
		}
	}
	return scan_number_suffix(line, i)
}

@(private = "file")
scan_number_suffix :: proc(line: string, pos: int) -> int {
	i := pos
	n := len(line)
	for i < n && (is_ascii_alpha(line[i]) || is_ascii_digit(line[i]) || line[i] == '_') {
		i += 1
	}
	return i
}

@(private = "file")
scan_quoted :: proc(line: string, start: int, quote: u8, allow_escape: bool) -> int {
	i := start + 1
	n := len(line)
	for i < n {
		c := line[i]
		if allow_escape && c == '\\' && i + 1 < n {
			i += 2
			continue
		}
		if c == quote {
			return i + 1
		}
		i += 1
	}
	return n
}

@(private = "file")
scan_triple_quoted :: proc(line: string, start: int, quote: u8) -> (end: int, closed: bool) {
	i := start
	n := len(line)
	for i < n {
		if line[i] == '\\' && i + 1 < n {
			i += 2
			continue
		}
		if i + 2 < n && line[i] == quote && line[i + 1] == quote && line[i + 2] == quote {
			return i + 3, true
		}
		i += 1
	}
	return n, false
}

@(private = "file")
scan_backtick :: proc(line: string, start: int, allow_escape: bool) -> (end: int, closed: bool) {
	i := start
	n := len(line)
	for i < n {
		if allow_escape && line[i] == '\\' && i + 1 < n {
			i += 2
			continue
		}
		if line[i] == '`' {
			return i + 1, true
		}
		i += 1
	}
	return n, false
}

@(private = "file")
scan_block_comment :: proc(lang: ^Language, line: string, start: int, depth: u16) -> (end: int, out_depth: u16) {
	i := start
	n := len(line)
	d := depth
	open := lang.block_comment_open
	close := lang.block_comment_close
	for i < n && d > 0 {
		if lang.nested_block_comments && len(open) > 0 && has_prefix_at(line, i, open) {
			if d < max(u16) {
				d += 1
			}
			i += len(open)
			continue
		}
		if len(close) > 0 && has_prefix_at(line, i, close) {
			d -= 1
			i += len(close)
			continue
		}
		i += 1
	}
	return i, d
}

@(private = "file")
scan_rust_raw_close :: proc(line: string, start: int, hashes: u8) -> (end: int, closed: bool) {
	i := start
	n := len(line)
	need := int(hashes)
	for i < n {
		if line[i] == '"' {
			j := i + 1
			matched := 0
			for matched < need && j < n && line[j] == '#' {
				matched += 1
				j += 1
			}
			if matched == need {
				return j, true
			}
		}
		i += 1
	}
	return n, false
}

@(private = "file")
is_operator_byte :: proc(c: u8) -> bool {
	switch c {
	case '+', '-', '*', '/', '%', '=', '!', '<', '>', '&', '|', '^', '~', '?', ':':
		return true
	}
	return false
}

@(private = "file")
is_punct_byte :: proc(c: u8) -> bool {
	switch c {
	case '(', ')', '[', ']', '{', '}', ',', ';', '.':
		return true
	}
	return false
}

@(private = "file")
next_non_space :: proc(line: string, pos: int) -> (u8, bool) {
	for i := pos; i < len(line); i += 1 {
		if !is_space(line[i]) {
			return line[i], true
		}
	}
	return 0, false
}

// --- Generic table-driven lexer (Odin, C, Rust, Go, Python, JS/TS, custom) ---

@(private = "file")
lex_generic_line :: proc(lang: ^Language, line: string, in_state: Line_State, out: ^[dynamic]Token) -> Line_State {
	n := len(line)
	i := 0
	state := in_state

	// Continue any active multi-line construct from the previous line.
	#partial switch state.mode {
	case .Block_Comment:
		end, rem := scan_block_comment(lang, line, 0, max(state.depth, 1))
		emit_tok(out, 0, end, .Comment)
		i = end
		if rem == 0 {
			state = {}
		} else {
			state.depth = rem
			return state
		}
	case .String_Backtick:
		end, closed := scan_backtick(line, 0, .Backtick_Escaped in lang.strings)
		emit_tok(out, 0, end, .String)
		i = end
		if closed {
			state = {}
		} else {
			return state
		}
	case .String_Triple_Double:
		end, closed := scan_triple_quoted(line, 0, '"')
		emit_tok(out, 0, end, .String)
		i = end
		if closed {
			state = {}
		} else {
			return state
		}
	case .String_Triple_Single:
		end, closed := scan_triple_quoted(line, 0, '\'')
		emit_tok(out, 0, end, .String)
		i = end
		if closed {
			state = {}
		} else {
			return state
		}
	case .String_Rust_Raw:
		end, closed := scan_rust_raw_close(line, 0, state.delim_count)
		emit_tok(out, 0, end, .String)
		i = end
		if closed {
			state = {}
		} else {
			return state
		}
	}

	for i < n {
		c := line[i]
		if is_space(c) {
			i += 1
			continue
		}

		// Line comment.
		if len(lang.line_comment) > 0 && has_prefix_at(line, i, lang.line_comment) {
			emit_tok(out, i, n, .Comment)
			return state
		}

		// Block comment.
		if len(lang.block_comment_open) > 0 && has_prefix_at(line, i, lang.block_comment_open) {
			start := i
			end, rem := scan_block_comment(lang, line, i + len(lang.block_comment_open), 1)
			emit_tok(out, start, end, .Comment)
			i = end
			if rem > 0 {
				return Line_State{mode = .Block_Comment, depth = rem}
			}
			continue
		}

		// Triple-quoted strings (Python).
		if .Triple_Double in lang.strings && i + 2 < n && line[i] == '"' && line[i + 1] == '"' && line[i + 2] == '"' {
			start := i
			end, closed := scan_triple_quoted(line, i + 3, '"')
			emit_tok(out, start, end, .String)
			i = end
			if !closed {
				return Line_State{mode = .String_Triple_Double}
			}
			continue
		}
		if .Triple_Single in lang.strings && i + 2 < n && line[i] == '\'' && line[i + 1] == '\'' && line[i + 2] == '\'' {
			start := i
			end, closed := scan_triple_quoted(line, i + 3, '\'')
			emit_tok(out, start, end, .String)
			i = end
			if !closed {
				return Line_State{mode = .String_Triple_Single}
			}
			continue
		}

		// Python string prefixes (f"...", r'...', rb"""...""").
		if .Python_Prefixes in lang.strings && (c == 'f' || c == 'F' || c == 'r' || c == 'R' || c == 'b' || c == 'B' || c == 'u' || c == 'U') {
			j := i + 1
			if j < n && (line[j] == 'f' || line[j] == 'F' || line[j] == 'r' || line[j] == 'R' || line[j] == 'b' || line[j] == 'B') {
				j += 1
			}
			if j < n && (line[j] == '"' || line[j] == '\'') {
				q := line[j]
				if j + 2 < n && line[j + 1] == q && line[j + 2] == q {
					end, closed := scan_triple_quoted(line, j + 3, q)
					emit_tok(out, i, end, .String)
					i = end
					if !closed {
						return Line_State{mode = q == '"' ? .String_Triple_Double : .String_Triple_Single}
					}
					continue
				}
				end := scan_quoted(line, j, q, true)
				emit_tok(out, i, end, .String)
				i = end
				continue
			}
		}

		// Rust raw strings: r"...", r#"..."#, br#"..."#.
		if .Rust_Raw in lang.strings && (c == 'r' || (c == 'b' && i + 1 < n && line[i + 1] == 'r')) {
			j := c == 'b' ? i + 2 : i + 1
			hashes: u8 = 0
			for j < n && line[j] == '#' && hashes < 255 {
				hashes += 1
				j += 1
			}
			if j < n && line[j] == '"' {
				end, closed := scan_rust_raw_close(line, j + 1, hashes)
				emit_tok(out, i, end, .String)
				i = end
				if !closed {
					return Line_State{mode = .String_Rust_Raw, delim_count = hashes}
				}
				continue
			}
		}

		// Backtick raw / template strings (Odin, Go, JS/TS).
		if .Backtick_Multiline in lang.strings && c == '`' {
			start := i
			end, closed := scan_backtick(line, i + 1, .Backtick_Escaped in lang.strings)
			emit_tok(out, start, end, .String)
			i = end
			if !closed {
				return Line_State{mode = .String_Backtick}
			}
			continue
		}

		// Double-quoted strings.
		if .Double_Quoted in lang.strings && c == '"' {
			end := scan_quoted(line, i, '"', true)
			emit_tok(out, i, end, .String)
			i = end
			continue
		}

		// Single-quoted char/string literals (or Rust lifetimes).
		if .Single_Quoted in lang.strings && c == '\'' {
			if .Rust_Lifetimes in lang.strings {
				// Lifetime 'ident when not closed like 'a'.
				if i + 1 < n && is_ident_start(line[i + 1]) {
					j := i + 2
					for j < n && is_ident_cont(line[j]) { j += 1 }
					if j >= n || line[j] != '\'' {
						emit_tok(out, i, j, .Attribute)
						i = j
						continue
					}
				}
			}
			end := scan_quoted(line, i, '\'', true)
			emit_tok(out, i, end, .String)
			i = end
			continue
		}

		// Attribute / preprocessor / directive prefix (@attr, #include, #config, #[derive]).
		if (lang.attribute_prefix != 0 && c == lang.attribute_prefix) || (lang.directive_prefix != 0 && c == lang.directive_prefix) {
			start := i
			if c == '#' && i + 1 < n && (line[i + 1] == '[' || (line[i + 1] == '!' && i + 2 < n && line[i + 2] == '[')) {
				// Rust #[...] or #![...]
				j := i + 1
				for j < n && line[j] != ']' { j += 1 }
				if j < n { j += 1 }
				emit_tok(out, start, j, .Attribute)
				i = j
				continue
			}
			if c == '#' && i + 1 < n && line[i + 1] == '+' {
				// Odin build tag #+test / #+build
				j := i + 2
				for j < n && is_ident_cont(line[j]) { j += 1 }
				emit_tok(out, start, j, .Attribute)
				i = j
				continue
			}
			j := i + 1
			for j < n && is_space(line[j]) && c == '#' { j += 1 }
			if j < n && is_ident_start(line[j]) {
				for j < n && is_ident_cont(line[j]) { j += 1 }
				emit_tok(out, start, j, .Attribute)
				i = j
				continue
			}
			if c == '@' && j < n && line[j] == '(' {
				emit_tok(out, start, j, .Attribute)
				i = j
				continue
			}
		}

		// Numbers.
		if is_ascii_digit(c) || (c == '.' && i + 1 < n && is_ascii_digit(line[i + 1])) {
			end := scan_number(line, i)
			emit_tok(out, i, end, .Number)
			i = end
			continue
		}

		// Identifiers, keywords, types, constants, builtins, and calls.
		if is_ident_start(c) {
			start := i
			i += 1
			for i < n && is_ident_cont(line[i]) {
				i += 1
			}
			word := line[start:i]
			kind := Token_Kind.Plain
			switch {
			case word_in_list(word, lang.keywords, lang.case_insensitive_words):
				kind = .Keyword
			case word_in_list(word, lang.types, lang.case_insensitive_words):
				kind = .Type
			case word_in_list(word, lang.constants, lang.case_insensitive_words):
				kind = .Constant
			case word_in_list(word, lang.builtins, lang.case_insensitive_words):
				kind = .Function
			case is_upper_ident(word):
				kind = .Constant
			case:
				if nxt, ok := next_non_space(line, i); ok && nxt == '(' {
					kind = .Function
				} else if nxt_c, ok_c := next_non_space(line, i); ok_c && nxt_c == ':' && i + 1 < n && has_prefix_at(line, i, " :: proc") {
					kind = .Function
				} else if c >= 'A' && c <= 'Z' && len(word) > 1 {
					// PascalCase / Type_Name heuristic when not ALL_CAPS.
					kind = .Type
				}
			}
			emit_tok(out, start, i, kind)
			continue
		}

		// Operators and punctuation.
		if is_operator_byte(c) {
			start := i
			i += 1
			for i < n && is_operator_byte(line[i]) {
				// Stop before comment opener.
				if (len(lang.line_comment) > 0 && has_prefix_at(line, i, lang.line_comment)) ||
				   (len(lang.block_comment_open) > 0 && has_prefix_at(line, i, lang.block_comment_open)) {
					break
				}
				i += 1
			}
			emit_tok(out, start, i, .Operator)
			continue
		}
		if is_punct_byte(c) {
			emit_tok(out, i, i + 1, .Punctuation)
			i += 1
			continue
		}

		// Advance one UTF-8 rune safely.
		_, sz := utf8.decode_rune_in_string(line[i:])
		i += max(sz, 1)
	}
	return state
}

// --- JSON lexer --------------------------------------------------------------

@(private = "file")
lex_json_line :: proc(line: string, out: ^[dynamic]Token) -> Line_State {
	n := len(line)
	i := 0
	for i < n {
		c := line[i]
		if is_space(c) {
			i += 1
			continue
		}
		if has_prefix_at(line, i, "//") {
			emit_tok(out, i, n, .Comment)
			return {}
		}
		if c == '"' {
			end := scan_quoted(line, i, '"', true)
			nxt, ok := next_non_space(line, end)
			kind := (ok && nxt == ':') ? Token_Kind.Attribute : Token_Kind.String
			emit_tok(out, i, end, kind)
			i = end
			continue
		}
		if is_ascii_digit(c) || (c == '-' && i + 1 < n && is_ascii_digit(line[i + 1])) {
			start := i
			if c == '-' { i += 1 }
			end := scan_number(line, i)
			emit_tok(out, start, end, .Number)
			i = end
			continue
		}
		if is_ident_start(c) {
			start := i
			for i < n && is_ident_cont(line[i]) { i += 1 }
			w := line[start:i]
			if w == "true" || w == "false" || w == "null" {
				emit_tok(out, start, i, .Constant)
			}
			continue
		}
		if c == ':' {
			emit_tok(out, i, i + 1, .Operator)
			i += 1
			continue
		}
		if is_punct_byte(c) {
			emit_tok(out, i, i + 1, .Punctuation)
			i += 1
			continue
		}
		_, sz := utf8.decode_rune_in_string(line[i:])
		i += max(sz, 1)
	}
	return {}
}

// --- TOML lexer --------------------------------------------------------------

@(private = "file")
lex_toml_line :: proc(line: string, in_state: Line_State, out: ^[dynamic]Token) -> Line_State {
	n := len(line)
	i := 0
	state := in_state

	#partial switch state.mode {
	case .String_Triple_Double:
		end, closed := scan_triple_quoted(line, 0, '"')
		emit_tok(out, 0, end, .String)
		i = end
		if closed { state = {} } else { return state }
	case .String_Triple_Single:
		end, closed := scan_triple_quoted(line, 0, '\'')
		emit_tok(out, 0, end, .String)
		i = end
		if closed { state = {} } else { return state }
	}

	// Leading whitespace.
	for i < n && is_space(line[i]) { i += 1 }
	if i >= n { return state }

	// Section header [table] or [[array_table]].
	if i == 0 || is_space(line[0]) {
		if line[i] == '[' {
			end := i + 1
			for end < n && line[end] != '#' {
				end += 1
			}
			trim_end := end
			for trim_end > i && is_space(line[trim_end - 1]) { trim_end -= 1 }
			emit_tok(out, i, trim_end, .Attribute)
			if end < n && line[end] == '#' {
				emit_tok(out, end, n, .Comment)
			}
			return state
		}
	}

	seen_eq := false
	for i < n {
		c := line[i]
		if is_space(c) { i += 1; continue }
		if c == '#' {
			emit_tok(out, i, n, .Comment)
			return state
		}
		if i + 2 < n && line[i] == '"' && line[i + 1] == '"' && line[i + 2] == '"' {
			end, closed := scan_triple_quoted(line, i + 3, '"')
			emit_tok(out, i, end, .String)
			i = end
			if !closed { return Line_State{mode = .String_Triple_Double} }
			continue
		}
		if i + 2 < n && line[i] == '\'' && line[i + 1] == '\'' && line[i + 2] == '\'' {
			end, closed := scan_triple_quoted(line, i + 3, '\'')
			emit_tok(out, i, end, .String)
			i = end
			if !closed { return Line_State{mode = .String_Triple_Single} }
			continue
		}
		if c == '"' {
			end := scan_quoted(line, i, '"', true)
			emit_tok(out, i, end, seen_eq ? .String : .Attribute)
			i = end
			continue
		}
		if c == '\'' {
			end := scan_quoted(line, i, '\'', false)
			emit_tok(out, i, end, seen_eq ? .String : .Attribute)
			i = end
			continue
		}
		if c == '=' {
			seen_eq = true
			emit_tok(out, i, i + 1, .Operator)
			i += 1
			continue
		}
		if seen_eq && (is_ascii_digit(c) || ((c == '+' || c == '-') && i + 1 < n && is_ascii_digit(line[i + 1]))) {
			start := i
			if c == '+' || c == '-' { i += 1 }
			end := scan_number(line, i)
			// Allow ISO-8601 date/time suffixes in TOML.
			for end < n && (is_ascii_digit(line[end]) || line[end] == '-' || line[end] == ':' || line[end] == 'T' || line[end] == 'Z' || line[end] == '.') {
				end += 1
			}
			emit_tok(out, start, end, .Number)
			i = end
			continue
		}
		if is_ident_start(c) || (!seen_eq && (is_ascii_digit(c) || c == '-')) {
			start := i
			for i < n && (is_ident_cont(line[i]) || line[i] == '-') { i += 1 }
			w := line[start:i]
			if !seen_eq {
				emit_tok(out, start, i, .Attribute)
			} else if w == "true" || w == "false" || w == "inf" || w == "nan" {
				emit_tok(out, start, i, .Constant)
			}
			continue
		}
		if is_punct_byte(c) {
			emit_tok(out, i, i + 1, .Punctuation)
			i += 1
			continue
		}
		_, sz := utf8.decode_rune_in_string(line[i:])
		i += max(sz, 1)
	}
	return state
}

// --- YAML lexer --------------------------------------------------------------

@(private = "file")
lex_yaml_line :: proc(line: string, out: ^[dynamic]Token) -> Line_State {
	n := len(line)
	i := 0
	for i < n && is_space(line[i]) { i += 1 }
	if i >= n { return {} }

	// Comment line.
	if line[i] == '#' {
		emit_tok(out, i, n, .Comment)
		return {}
	}
	// Document markers --- or ...
	if i == 0 && (line == "---" || line == "..." || has_prefix_at(line, 0, "--- ") || has_prefix_at(line, 0, "... ")) {
		emit_tok(out, 0, 3, .Keyword)
		i = 3
	}
	// Leading list dash "- ".
	if i < n && line[i] == '-' && (i + 1 == n || is_space(line[i + 1])) {
		emit_tok(out, i, i + 1, .Operator)
		i += 1
		for i < n && is_space(line[i]) { i += 1 }
	}

	// Check for mapping key before ':' followed by space or EOL.
	key_start := i
	colon := -1
	if i < n && line[i] != '"' && line[i] != '\'' && line[i] != '#' {
		for j := i; j < n; j += 1 {
			if line[j] == ':' && (j + 1 == n || is_space(line[j + 1])) {
				colon = j
				break
			}
			if line[j] == '#' && j > i && is_space(line[j - 1]) {
				break
			}
		}
	}
	if colon > key_start {
		emit_tok(out, key_start, colon, .Attribute)
		emit_tok(out, colon, colon + 1, .Operator)
		i = colon + 1
	}

	for i < n {
		c := line[i]
		if is_space(c) { i += 1; continue }
		if c == '#' && (i == 0 || is_space(line[i - 1])) {
			emit_tok(out, i, n, .Comment)
			return {}
		}
		if c == '"' {
			end := scan_quoted(line, i, '"', true)
			emit_tok(out, i, end, .String)
			i = end
			continue
		}
		if c == '\'' {
			end := scan_quoted(line, i, '\'', false)
			emit_tok(out, i, end, .String)
			i = end
			continue
		}
		if c == '&' || c == '*' || c == '!' {
			start := i
			i += 1
			for i < n && !is_space(line[i]) && !is_punct_byte(line[i]) { i += 1 }
			emit_tok(out, start, i, .Type)
			continue
		}
		if is_ascii_digit(c) || (c == '-' && i + 1 < n && is_ascii_digit(line[i + 1])) {
			start := i
			if c == '-' { i += 1 }
			end := scan_number(line, i)
			if end == n || is_space(line[end]) || is_punct_byte(line[end]) {
				emit_tok(out, start, end, .Number)
				i = end
				continue
			}
			i = start
		}
		if is_ident_start(c) {
			start := i
			for i < n && (is_ident_cont(line[i]) || line[i] == '-') { i += 1 }
			w := line[start:i]
			if w == "true" || w == "false" || w == "null" || w == "yes" || w == "no" || w == "~" {
				emit_tok(out, start, i, .Constant)
			} else if colon >= 0 {
				emit_tok(out, start, i, .String)
			}
			continue
		}
		if is_punct_byte(c) {
			emit_tok(out, i, i + 1, .Punctuation)
			i += 1
			continue
		}
		if c == '|' || c == '>' {
			emit_tok(out, i, i + 1, .Operator)
			i += 1
			continue
		}
		_, sz := utf8.decode_rune_in_string(line[i:])
		i += max(sz, 1)
	}
	return {}
}

// --- Shell lexer -------------------------------------------------------------

@(private = "file")
lex_shell_line :: proc(lang: ^Language, line: string, in_state: Line_State, out: ^[dynamic]Token) -> Line_State {
	n := len(line)
	i := 0
	state := in_state

	if state.mode == .String_Backtick {
		for i < n && line[i] != '`' { i += 1 }
		if i < n {
			i += 1
			emit_tok(out, 0, i, .String)
			state = {}
		} else {
			emit_tok(out, 0, n, .String)
			return state
		}
	}

	// Shebang.
	if has_prefix_at(line, 0, "#!") {
		emit_tok(out, 0, n, .Attribute)
		return state
	}

	for i < n {
		c := line[i]
		if is_space(c) { i += 1; continue }
		if c == '#' && (i == 0 || is_space(line[i - 1]) || line[i - 1] == ';') {
			emit_tok(out, i, n, .Comment)
			return state
		}
		if c == '"' {
			end := scan_quoted(line, i, '"', true)
			emit_tok(out, i, end, .String)
			i = end
			continue
		}
		if c == '\'' {
			end := scan_quoted(line, i, '\'', false)
			emit_tok(out, i, end, .String)
			i = end
			continue
		}
		if c == '`' {
			start := i
			i += 1
			for i < n && line[i] != '`' { i += 1 }
			if i < n {
				i += 1
				emit_tok(out, start, i, .String)
			} else {
				emit_tok(out, start, n, .String)
				return Line_State{mode = .String_Backtick}
			}
			continue
		}
		// Variables $VAR, ${VAR}, $1, $?.
		if c == '$' {
			start := i
			i += 1
			if i < n && line[i] == '{' {
				for i < n && line[i] != '}' { i += 1 }
				if i < n { i += 1 }
			} else if i < n && (is_ident_start(line[i]) || is_ascii_digit(line[i]) || line[i] == '?' || line[i] == '@' || line[i] == '*' || line[i] == '#' || line[i] == '$') {
				i += 1
				for i < n && is_ident_cont(line[i]) { i += 1 }
			}
			emit_tok(out, start, i, .Attribute)
			continue
		}
		// Flags like --verbose or -f.
		if c == '-' && (i == 0 || is_space(line[i - 1])) && i + 1 < n && (is_ascii_alpha(line[i + 1]) || line[i + 1] == '-') {
			start := i
			for i < n && !is_space(line[i]) && line[i] != '=' && line[i] != ';' { i += 1 }
			emit_tok(out, start, i, .Constant)
			continue
		}
		if is_ascii_digit(c) {
			end := scan_number(line, i)
			emit_tok(out, i, end, .Number)
			i = end
			continue
		}
		if is_ident_start(c) {
			start := i
			for i < n && (is_ident_cont(line[i]) || line[i] == '-') { i += 1 }
			w := line[start:i]
			if i < n && line[i] == '=' {
				emit_tok(out, start, i, .Attribute)
			} else if word_in_list(w, lang.keywords, false) {
				emit_tok(out, start, i, .Keyword)
			} else if word_in_list(w, lang.builtins, false) {
				emit_tok(out, start, i, .Function)
			} else if word_in_list(w, lang.constants, false) {
				emit_tok(out, start, i, .Constant)
			}
			continue
		}
		if is_operator_byte(c) {
			start := i
			for i < n && is_operator_byte(line[i]) { i += 1 }
			emit_tok(out, start, i, .Operator)
			continue
		}
		if is_punct_byte(c) {
			emit_tok(out, i, i + 1, .Punctuation)
			i += 1
			continue
		}
		_, sz := utf8.decode_rune_in_string(line[i:])
		i += max(sz, 1)
	}
	return state
}

// --- Markdown lexer ----------------------------------------------------------

@(private = "file")
count_fence :: proc(line: string, start: int) -> (ch: u8, count: int) {
	if start >= len(line) {
		return 0, 0
	}
	c := line[start]
	if c != '`' && c != '~' {
		return 0, 0
	}
	j := start
	for j < len(line) && line[j] == c {
		j += 1
	}
	if j - start >= 3 {
		return c, j - start
	}
	return 0, 0
}

@(private = "file")
lex_markdown_line :: proc(line: string, in_state: Line_State, out: ^[dynamic]Token) -> Line_State {
	n := len(line)
	i := 0
	for i < n && is_space(line[i]) { i += 1 }

	if in_state.mode == .Markdown_Fence {
		ch, cnt := count_fence(line, i)
		if ch == in_state.delim && cnt >= int(in_state.delim_count) {
			only_ws := true
			for j := i + cnt; j < n; j += 1 {
				if !is_space(line[j]) {
					only_ws = false
					break
				}
			}
			if only_ws {
				emit_tok(out, 0, n, .Attribute)
				return {}
			}
		}
		emit_tok(out, 0, n, .String)
		return in_state
	}

	if i >= n {
		return {}
	}

	// Opening fenced code block.
	if ch, cnt := count_fence(line, i); cnt >= 3 {
		emit_tok(out, i, n, .Attribute)
		return Line_State{mode = .Markdown_Fence, delim = ch, delim_count = u8(min(cnt, 255))}
	}

	// Headings: # Heading
	if line[i] == '#' {
		j := i
		for j < n && line[j] == '#' { j += 1 }
		if j < n && is_space(line[j]) {
			emit_tok(out, i, n, .Keyword)
			return {}
		}
	}

	// Block quote: > quote
	if line[i] == '>' {
		emit_tok(out, i, n, .Comment)
		return {}
	}

	// List marker: -, *, +, or 1.
	if (line[i] == '-' || line[i] == '*' || line[i] == '+') && i + 1 < n && is_space(line[i + 1]) {
		emit_tok(out, i, i + 1, .Operator)
		i += 2
	} else if is_ascii_digit(line[i]) {
		j := i
		for j < n && is_ascii_digit(line[j]) { j += 1 }
		if j + 1 < n && (line[j] == '.' || line[j] == ')') && is_space(line[j + 1]) {
			emit_tok(out, i, j + 1, .Number)
			i = j + 2
		}
	}

	// Inline code `...`, bold **...**, links [label](url).
	for i < n {
		c := line[i]
		if c == '`' {
			start := i
			i += 1
			for i < n && line[i] != '`' { i += 1 }
			if i < n { i += 1 }
			emit_tok(out, start, i, .String)
			continue
		}
		if c == '*' && i + 1 < n && line[i + 1] == '*' {
			start := i
			j := i + 2
			for j + 1 < n && !(line[j] == '*' && line[j + 1] == '*') { j += 1 }
			if j + 1 < n {
				emit_tok(out, start, j + 2, .Keyword)
				i = j + 2
				continue
			}
		}
		if c == '[' {
			j := i + 1
			for j < n && line[j] != ']' { j += 1 }
			if j + 1 < n && line[j] == ']' && line[j + 1] == '(' {
				k := j + 2
				for k < n && line[k] != ')' { k += 1 }
				if k < n {
					emit_tok(out, i, j + 1, .Function)
					emit_tok(out, j + 1, k + 1, .Attribute)
					i = k + 1
					continue
				}
			}
		}
		_, sz := utf8.decode_rune_in_string(line[i:])
		i += max(sz, 1)
	}
	return {}
}

// --- Diff lexer --------------------------------------------------------------

@(private = "file")
lex_diff_line :: proc(line: string, out: ^[dynamic]Token) -> Line_State {
	n := len(line)
	if n == 0 {
		return {}
	}
	switch {
	case has_prefix_at(line, 0, "diff "), has_prefix_at(line, 0, "index "),
	     has_prefix_at(line, 0, "--- "), has_prefix_at(line, 0, "+++ "),
	     line == "---", line == "+++":
		emit_tok(out, 0, n, .Diff_Header)
	case has_prefix_at(line, 0, "@@"):
		emit_tok(out, 0, n, .Diff_Hunk)
	case line[0] == '+':
		emit_tok(out, 0, n, .Diff_Add)
	case line[0] == '-':
		emit_tok(out, 0, n, .Diff_Remove)
	}
	return {}
}
