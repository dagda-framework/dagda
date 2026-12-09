package sdlhost

import "core:os"
import "core:strconv"
import "core:strings"
import "dagda:dagda"

// The desktop's interface font in System_Appearance (#307), platform-neutral
// parts: the Pango/GNOME font description parser the Linux sources and the
// DAGDA_APPEARANCE_UI_FONT override share, and the storage that keeps the
// reported family alive in Appearance_State.

APPEARANCE_FONT_FAMILY_MAX_BYTES :: 127

// appearance_parse_font_desc splits a Pango font description, the format of
// GNOME's org.gnome.desktop.interface font-name ("Adwaita Sans 11",
// "Noto Sans CJK JP Bold Italic 11", "Cantarell, Sans 11", "Inter 14px"),
// into its first family and its size in points (0 when it has none; a px
// size is converted at 96 dpi). family is allocated with allocator.
appearance_parse_font_desc :: proc(desc: string, allocator := context.temp_allocator) -> (family: string, size_pt: f32, ok: bool) {
	tokens := strings.fields(strings.trim_space(desc), context.temp_allocator)
	end := len(tokens)
	if end == 0 {
		return "", 0, false
	}
	if sz, is_size := font_desc_size_token(tokens[end - 1]); is_size {
		size_pt = sz
		end -= 1
	}
	for end > 1 && font_desc_is_style_word(tokens[end - 1]) {
		end -= 1
	}
	if end <= 0 {
		return "", 0, false
	}
	joined := strings.join(tokens[:end], " ", context.temp_allocator)
	// Pango allows comma-separated fallback families; the first one is the font.
	if comma := strings.index_byte(joined, ','); comma >= 0 {
		joined = joined[:comma]
	}
	trimmed := strings.trim_space(joined)
	if len(trimmed) == 0 {
		return "", 0, false
	}
	out, err := strings.clone(trimmed, allocator)
	if err != nil || len(out) != len(trimmed) {
		return "", 0, false
	}
	return out, size_pt, true
}

@(private = "file")
font_desc_size_token :: proc(tok: string) -> (size_pt: f32, ok: bool) {
	t := strings.trim_space(tok)
	px := false
	if len(t) > 2 {
		suffix := strings.to_lower(t[len(t) - 2:], context.temp_allocator)
		if suffix == "px" {
			px = true
			t = t[:len(t) - 2]
		} else if suffix == "pt" {
			t = t[:len(t) - 2]
		}
	}
	f, parsed := strconv.parse_f32(t)
	if !parsed || !(f > 0) || f > 1000 {
		return 0, false
	}
	return px ? f * 72.0 / 96.0 : f, true
}

// font_desc_is_style_word reports Pango's style, weight, stretch and variant
// words, which follow the family in a description.
@(private = "file")
font_desc_is_style_word :: proc(tok: string) -> bool {
	switch strings.to_lower(tok, context.temp_allocator) {
	case "normal", "roman", "italic", "oblique",
	     "thin", "ultralight", "ultra-light", "extralight", "extra-light", "light",
	     "semilight", "semi-light", "demilight", "book", "regular", "medium",
	     "semibold", "semi-bold", "demibold", "demi-bold", "bold",
	     "ultrabold", "ultra-bold", "extrabold", "extra-bold", "heavy", "black", "ultraheavy", "ultra-heavy",
	     "condensed", "ultra-condensed", "ultracondensed", "extra-condensed", "extracondensed",
	     "semi-condensed", "semicondensed", "semi-expanded", "semiexpanded",
	     "expanded", "extra-expanded", "extraexpanded", "ultra-expanded", "ultraexpanded",
	     "small-caps", "smallcaps", "all-small-caps":
		return true
	}
	return false
}

// appearance_env_ui_font applies DAGDA_APPEARANCE_UI_FONT ("Family 11", or
// "none" to report no font), the deterministic test override for the
// desktop interface font. The family is temp-allocated.
@(private = "package")
appearance_env_ui_font :: proc(out: ^dagda.System_Appearance) {
	v, ok := os.lookup_env("DAGDA_APPEARANCE_UI_FONT", context.allocator)
	if !ok {
		return
	}
	defer delete(v)
	t := strings.trim_space(v)
	if t == "none" || t == "NONE" || t == "None" || len(t) == 0 {
		out.ui_font_family = ""
		out.ui_font_size = 0
		return
	}
	if fam, size, pok := appearance_parse_font_desc(t); pok {
		out.ui_font_family = fam
		out.ui_font_size = size
	}
}
