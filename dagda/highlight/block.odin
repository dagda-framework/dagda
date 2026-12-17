package highlight

import "core:mem"
import "dagda:dagda"

// Highlighted_Block is a self-contained, pure-Odin highlighted code block
// produced from (language, text) (#409). Callers such as a Markdown view (#408)
// can attach block.spans directly to a dagda.Styled_Text_Entry on a single
// .Label element, or iterate lines with dagda/codeview.emit_block.
Highlighted_Block :: struct {
	language:      string,
	recognized:    bool,
	line_count:    int,
	max_line_len:  int,
	spans:         []dagda.Text_Style_Span,
	allocator:     mem.Allocator,
}

highlighted_block_destroy :: proc(b: ^Highlighted_Block) {
	if b == nil {
		return
	}
	delete(b.spans, b.allocator)
	b^ = {}
}

// highlight_block highlights text using language (falling back to plain text
// when unknown) and returns grapheme-safe dagda.Text_Style_Span values whose
// byte offsets index directly into text. Multi-line comments and strings carry
// state across lines.
highlight_block :: proc(
	language: string,
	text: string,
	theme: Theme,
	reg: ^Registry = nil,
	allocator := context.allocator,
) -> Highlighted_Block {
	lang := find_language(language, reg)
	spans := make([dynamic]dagda.Text_Style_Span, 0, 32, allocator)
	toks := make([dynamic]Token, 0, 32, context.temp_allocator)
	defer delete(toks)

	state: Line_State
	line_count := 0
	max_len := 0
	n := len(text)
	if n > 0 {
		start := 0
		for i := 0; i <= n; i += 1 {
			if i == n || text[i] == '\n' {
				end := i
				if end > start && text[end - 1] == '\r' {
					end -= 1
				}
				if i == n && start == n && line_count > 0 {
					break
				}
				line := text[start:end]
				line_count += 1
				if len(line) > max_len {
					max_len = len(line)
				}
				if lang != nil && len(line) > 0 {
					clear(&toks)
					state = lex_line(lang, line, state, &toks)
					spans_for_tokens(line, toks[:], theme, &spans, start)
				} else if lang != nil {
					state = lex_line(lang, "", state, nil)
				}
				start = i + 1
			}
		}
	}

	return Highlighted_Block{
		language     = lang != nil ? lang.name : language,
		recognized   = lang != nil,
		line_count   = line_count,
		max_line_len = max_len,
		spans        = spans[:],
		allocator    = allocator,
	}
}
