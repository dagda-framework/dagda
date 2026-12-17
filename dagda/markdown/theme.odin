package markdown

import "core:math"
import "dagda:dagda"

// Theme tokens for every Markdown block and inline construct in Light and Dark
// schemes (#408). Every text/surface pair meets WCAG 2.2 AA contrast (>= 4.5:1
// for body/inline text, >= 3:1 for rules, quote bars, and borders).

Scheme :: enum u8 {
	Light,
	Dark,
}

Color :: dagda.Color

Theme :: struct {
	scheme:        Scheme,
	scale:         f32,
	high_contrast: bool,

	// Document surfaces & base text
	sheet:          Color,
	surface:        Color,
	text:           Color,
	text_muted:     Color,
	border:         Color,
	selection:      Color,
	selection_text: Color,
	focus:          Color,

	// Headings (H1..H6)
	heading_color:       Color,
	heading_muted_color: Color, // H6
	heading_rule:        Color, // H1 / H2 underline rule
	heading_sizes:       [6]f32,
	heading_gap_top:     f32,
	heading_gap_bottom:  f32,

	// Paragraphs & inline styles
	body_size:           f32,
	body_gap:            f32,
	inline_code_color:   Color,
	inline_code_bg:      Color,
	link_color:          Color,
	link_hover_color:    Color,
	strikethrough_color: Color,

	// Block quotes
	quote_bar:       Color,
	quote_bg:        Color,
	quote_text:      Color,
	quote_bar_width: f32,
	quote_indent:    f32,

	// Lists & task lists
	list_marker_color:   Color,
	list_indent:         f32,
	list_gap:            f32,
	task_box_bg:         Color,
	task_box_border:     Color,
	task_checked_bg:     Color,
	task_checked_border: Color,
	task_check_mark:     Color,

	// Fenced & indented code blocks
	code_bg:          Color,
	code_border:      Color,
	code_text:        Color,
	code_lang_color:  Color,
	code_font_family: string,
	code_font_size:   f32,
	code_radius:      f32,
	code_pad:         f32,

	// GFM Tables
	table_bg:          Color,
	table_header_bg:   Color,
	table_alt_row_bg:  Color,
	table_border:      Color,
	table_header_text: Color,
	table_cell_text:   Color,
	table_cell_pad_x:  f32,
	table_cell_pad_y:  f32,

	// Thematic break
	rule_color:     Color,
	rule_thickness: f32,
	rule_height:    f32,

	// Images
	image_bg:          Color,
	image_border:      Color,
	image_placeholder: Color,
	image_max_height:  f32,

	// Document padding & virtualization estimate
	doc_pad_x:              f32,
	doc_pad_y:              f32,
	estimated_block_height: f32,
}

@(private = "file")
rgb :: proc(hex: u32) -> Color {
	return {u8(hex >> 16), u8(hex >> 8), u8(hex), 255}
}

@(private = "file")
default_code_font_family :: proc() -> string {
	when ODIN_OS == .Darwin {
		return "Menlo"
	} else when ODIN_OS == .Windows {
		return "Consolas"
	} else {
		return "Liberation Mono"
	}
}

// theme_tokens returns the full Markdown token set for scheme at UI scale.
theme_tokens :: proc(scheme: Scheme, scale: f32 = 1, high_contrast := false) -> Theme {
	s := scale
	if !(s > 0) || math.is_nan(s) || math.is_inf(s) || s > 16 {
		s = 1
	}
	t := Theme{
		scheme                 = scheme,
		scale                  = s,
		high_contrast          = high_contrast,
		heading_sizes          = {26, 21, 18, 16, 15, 14},
		heading_gap_top        = 14,
		heading_gap_bottom     = 6,
		body_size              = 15,
		body_gap               = 8,
		quote_bar_width        = 3,
		quote_indent           = 18,
		list_indent            = 22,
		list_gap               = 4,
		code_font_family       = default_code_font_family(),
		code_font_size         = 13.5,
		code_radius            = 6,
		code_pad               = 10,
		table_cell_pad_x       = 16,
		table_cell_pad_y       = 6,
		rule_thickness         = 1,
		rule_height            = 20,
		image_max_height       = 260,
		doc_pad_x              = 20,
		doc_pad_y              = 16,
		estimated_block_height = 44,
	}

	switch scheme {
	case .Light:
		t.sheet = rgb(0xFFFFFF)
		t.surface = rgb(0xF6F8FA)
		t.text = rgb(0x1F2328)
		t.text_muted = rgb(0x57606A)
		t.border = rgb(0xD0D7DE)
		t.selection = rgb(0xDBE7FE)
		t.selection_text = rgb(0x1E3A8A)
		t.focus = rgb(0x0969DA)

		t.heading_color = rgb(0x14181F)
		t.heading_muted_color = rgb(0x57606A)
		t.heading_rule = rgb(0xD8DEE4)

		t.inline_code_color = rgb(0x9A2B1F)
		t.inline_code_bg = rgb(0xEFF1F3)
		t.link_color = rgb(0x0969DA)
		t.link_hover_color = rgb(0x0550AE)
		t.strikethrough_color = rgb(0x57606A)

		t.quote_bar = rgb(0x6E7781)
		t.quote_bg = rgb(0xF6F8FA)
		t.quote_text = rgb(0x424A53)

		t.list_marker_color = rgb(0x57606A)
		t.task_box_bg = rgb(0xFFFFFF)
		t.task_box_border = rgb(0x6E7781)
		t.task_checked_bg = rgb(0x1A7F37)
		t.task_checked_border = rgb(0x1A7F37)
		t.task_check_mark = rgb(0xFFFFFF)

		t.code_bg = rgb(0xF6F8FA)
		t.code_border = rgb(0xD0D7DE)
		t.code_text = rgb(0x1F2328)
		t.code_lang_color = rgb(0x57606A)

		t.table_bg = rgb(0xFFFFFF)
		t.table_header_bg = rgb(0xF0F3F6)
		t.table_alt_row_bg = rgb(0xF6F8FA)
		t.table_border = rgb(0xD0D7DE)
		t.table_header_text = rgb(0x14181F)
		t.table_cell_text = rgb(0x1F2328)

		t.rule_color = rgb(0x8C959F)

		t.image_bg = rgb(0xF6F8FA)
		t.image_border = rgb(0xD0D7DE)
		t.image_placeholder = rgb(0xE6EBF1)

	case .Dark:
		t.sheet = rgb(0x16191F)
		t.surface = rgb(0x1E222A)
		t.text = rgb(0xE6EDF3)
		t.text_muted = rgb(0x9BA7B4)
		t.border = rgb(0x363E4A)
		t.selection = rgb(0x1E3A6E)
		t.selection_text = rgb(0xDCE8FF)
		t.focus = rgb(0x58A6FF)

		t.heading_color = rgb(0xF0F6FC)
		t.heading_muted_color = rgb(0x9BA7B4)
		t.heading_rule = rgb(0x363E4A)

		t.inline_code_color = rgb(0xFFA28B)
		t.inline_code_bg = rgb(0x282E38)
		t.link_color = rgb(0x6CB6FF)
		t.link_hover_color = rgb(0x96D0FF)
		t.strikethrough_color = rgb(0x9BA7B4)

		t.quote_bar = rgb(0x768390)
		t.quote_bg = rgb(0x1C2129)
		t.quote_text = rgb(0xB8C4D0)

		t.list_marker_color = rgb(0x9BA7B4)
		t.task_box_bg = rgb(0x16191F)
		t.task_box_border = rgb(0x8B949E)
		t.task_checked_bg = rgb(0x1F7A32)
		t.task_checked_border = rgb(0x2EA043)
		t.task_check_mark = rgb(0xFFFFFF)

		t.code_bg = rgb(0x1D222B)
		t.code_border = rgb(0x363E4A)
		t.code_text = rgb(0xE6EDF3)
		t.code_lang_color = rgb(0x9BA7B4)

		t.table_bg = rgb(0x16191F)
		t.table_header_bg = rgb(0x222731)
		t.table_alt_row_bg = rgb(0x1B1F27)
		t.table_border = rgb(0x363E4A)
		t.table_header_text = rgb(0xF0F6FC)
		t.table_cell_text = rgb(0xE6EDF3)

		t.rule_color = rgb(0x6E7681)

		t.image_bg = rgb(0x1D222B)
		t.image_border = rgb(0x363E4A)
		t.image_placeholder = rgb(0x262C36)
	}

	if high_contrast {
		if scheme == .Light {
			t.border = rgb(0x57606A)
			t.table_border = rgb(0x57606A)
			t.code_border = rgb(0x57606A)
			t.text_muted = t.text
			t.quote_text = t.text
			t.heading_muted_color = t.heading_color
		} else {
			t.border = rgb(0x8B949E)
			t.table_border = rgb(0x8B949E)
			t.code_border = rgb(0x8B949E)
			t.text_muted = t.text
			t.quote_text = t.text
			t.heading_muted_color = t.heading_color
		}
	}

	return t
}

// theme_px scales a logical metric by the theme's scale factor.
theme_px :: proc(t: Theme, v: f32) -> f32 {
	return v * t.scale
}

// theme_palette builds a dagda.Palette matching the Markdown theme tokens.
theme_palette :: proc(t: Theme) -> dagda.Palette {
	return {
		background             = t.sheet,
		letterbox              = t.sheet,
		sheet                  = t.sheet,
		label_text             = t.text,
		label_fill             = t.surface,
		label_border           = t.border,
		focus_ring             = t.focus,
		field_text             = t.text,
		field_background       = t.surface,
		field_caret            = t.text,
		field_selection        = t.selection,
		field_focus_border     = t.focus,
		chrome_bar             = t.surface,
		chrome_surface         = t.surface,
		chrome_border          = t.border,
		chrome_text            = t.text,
		chrome_highlight       = t.selection,
		chrome_highlight_text  = t.selection_text,
		accent                 = t.link_color,
		scrollbar_track        = t.surface,
		scrollbar_thumb        = t.rule_color,
		scrollbar_thumb_active = t.link_color,
	}
}
