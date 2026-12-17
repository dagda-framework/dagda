package highlight

import "dagda:dagda"

// Token_Kind classifies one lexed token inside a source line.
// New values are appended at the end so existing ordinals stay stable.
Token_Kind :: enum u8 {
	Plain,
	Keyword,
	Type,
	Function,
	String,
	Number,
	Comment,
	Operator,
	Punctuation,
	Constant,
	Attribute,
	Diff_Add,
	Diff_Remove,
	Diff_Hunk,
	Diff_Header,
}

// Theme supplies colours for every syntax token kind, code view chrome
// (background, gutter, current-line highlight), and diff surfaces in light and
// dark modes (#409).
Theme :: struct {
	// Surfaces and gutter.
	background:        dagda.Color,
	gutter_background: dagda.Color,
	gutter_text:       dagda.Color,
	gutter_border:     dagda.Color,
	current_line:      dagda.Color,

	// Syntax token foreground colours.
	plain:       dagda.Color,
	keyword:     dagda.Color,
	type_name:   dagda.Color,
	function:    dagda.Color,
	string_lit:  dagda.Color,
	number:      dagda.Color,
	comment:     dagda.Color,
	operator:    dagda.Color,
	punctuation: dagda.Color,
	constant:    dagda.Color,
	attribute:   dagda.Color,

	// Diff colours (unified and side-by-side).
	diff_add_bg:       dagda.Color,
	diff_add_word:     dagda.Color,
	diff_add_gutter:   dagda.Color,
	diff_remove_bg:    dagda.Color,
	diff_remove_word:  dagda.Color,
	diff_remove_gutter: dagda.Color,
	diff_hunk_bg:      dagda.Color,
	diff_hunk_text:    dagda.Color,
	diff_header_text:  dagda.Color,
	diff_empty_bg:     dagda.Color,
}

@(private = "file")
rgb :: proc(hex: u32) -> dagda.Color {
	return {u8(hex >> 16), u8(hex >> 8), u8(hex), 255}
}

// theme_dark returns the built-in dark syntax and diff colour tokens.
theme_dark :: proc(high_contrast := false) -> Theme {
	t := Theme{
		background         = rgb(0x181B22),
		gutter_background  = rgb(0x14171D),
		gutter_text        = rgb(0x7A8499),
		gutter_border      = rgb(0x2B3140),
		current_line       = rgb(0x232938),
		plain              = rgb(0xE6EAF2),
		keyword            = rgb(0xC792EA),
		type_name          = rgb(0x7DCFFF),
		function           = rgb(0x82AAFF),
		string_lit         = rgb(0xA6E3A1),
		number             = rgb(0xFAB387),
		comment            = rgb(0x8994A8),
		operator           = rgb(0x89DDFF),
		punctuation        = rgb(0xB4BECE),
		constant           = rgb(0xF38BA8),
		attribute          = rgb(0xF9E2AF),
		diff_add_bg        = rgb(0x193226),
		diff_add_word      = rgb(0x24593C),
		diff_add_gutter    = rgb(0x6EE7A8),
		diff_remove_bg     = rgb(0x3A1E24),
		diff_remove_word   = rgb(0x6E2B37),
		diff_remove_gutter = rgb(0xF87171),
		diff_hunk_bg       = rgb(0x1E2A3D),
		diff_hunk_text     = rgb(0x8AB4F8),
		diff_header_text   = rgb(0xF9E2AF),
		diff_empty_bg      = rgb(0x12151B),
	}
	if high_contrast {
		t.gutter_text = t.plain
		t.gutter_border = rgb(0x76829A)
		t.comment = rgb(0xB4BECE)
		t.punctuation = t.plain
	}
	return t
}

// theme_light returns the built-in light syntax and diff colour tokens.
theme_light :: proc(high_contrast := false) -> Theme {
	t := Theme{
		background         = rgb(0xFFFFFF),
		gutter_background  = rgb(0xF5F7FA),
		gutter_text        = rgb(0x5B6474),
		gutter_border      = rgb(0xD5D9E0),
		current_line       = rgb(0xEEF3FB),
		plain              = rgb(0x1B2230),
		keyword            = rgb(0x7C2AE8),
		type_name          = rgb(0x0B6B8A),
		function           = rgb(0x1D4ED8),
		string_lit         = rgb(0x157347),
		number             = rgb(0xB45309),
		comment            = rgb(0x5B6474),
		operator           = rgb(0x0369A1),
		punctuation        = rgb(0x475569),
		constant           = rgb(0xB91C1C),
		attribute          = rgb(0x92400E),
		diff_add_bg        = rgb(0xE6F7EC),
		diff_add_word      = rgb(0xB6E7C8),
		diff_add_gutter    = rgb(0x157347),
		diff_remove_bg     = rgb(0xFDECEF),
		diff_remove_word   = rgb(0xF8C4CD),
		diff_remove_gutter = rgb(0xB91C1C),
		diff_hunk_bg       = rgb(0xEBF2FE),
		diff_hunk_text     = rgb(0x1D4ED8),
		diff_header_text   = rgb(0x92400E),
		diff_empty_bg      = rgb(0xF3F4F6),
	}
	if high_contrast {
		t.gutter_text = t.plain
		t.gutter_border = rgb(0x5B6474)
		t.comment = rgb(0x334155)
		t.punctuation = t.plain
	}
	return t
}

// token_color maps a Token_Kind to its foreground colour in theme.
token_color :: proc(theme: Theme, kind: Token_Kind) -> dagda.Color {
	switch kind {
	case .Plain:       return theme.plain
	case .Keyword:     return theme.keyword
	case .Type:        return theme.type_name
	case .Function:    return theme.function
	case .String:      return theme.string_lit
	case .Number:      return theme.number
	case .Comment:     return theme.comment
	case .Operator:    return theme.operator
	case .Punctuation: return theme.punctuation
	case .Constant:    return theme.constant
	case .Attribute:   return theme.attribute
	case .Diff_Add:    return theme.diff_add_gutter
	case .Diff_Remove: return theme.diff_remove_gutter
	case .Diff_Hunk:   return theme.diff_hunk_text
	case .Diff_Header: return theme.diff_header_text
	}
	return theme.plain
}

// token_style maps a Token_Kind to a dagda.Text_Style for styled text spans.
token_style :: proc(theme: Theme, kind: Token_Kind) -> dagda.Text_Style {
	s := dagda.Text_Style{color = token_color(theme, kind)}
	#partial switch kind {
	case .Keyword, .Diff_Hunk:
		s.bold = true
	case .Comment:
		s.italic = true
	}
	return s
}
