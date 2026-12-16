package markdown

import "core:unicode/utf8"

// HTML character entity & numeric character reference decoding for CommonMark.
// Note: this decodes character references like &amp;, &lt;, &#123;, &#x1F600;
// into plain UTF-8 text; raw HTML tags (<div>, <script>, etc.) are NEVER parsed
// or interpreted as HTML anywhere in this package.

@(private = "file")
Named_Entity :: struct {
	name: string,
	text: string,
}

// Common HTML5 named character references encountered in Markdown documents.
@(private = "file")
NAMED_ENTITIES := [?]Named_Entity{
	{"amp", "&"},
	{"AMP", "&"},
	{"lt", "<"},
	{"LT", "<"},
	{"gt", ">"},
	{"GT", ">"},
	{"quot", "\""},
	{"QUOT", "\""},
	{"apos", "'"},
	{"nbsp", "\u00A0"},
	{"copy", "\u00A9"},
	{"COPY", "\u00A9"},
	{"reg", "\u00AE"},
	{"REG", "\u00AE"},
	{"trade", "\u2122"},
	{"ndash", "\u2013"},
	{"mdash", "\u2014"},
	{"lsquo", "\u2018"},
	{"rsquo", "\u2019"},
	{"ldquo", "\u201C"},
	{"rdquo", "\u201D"},
	{"hellip", "\u2026"},
	{"bull", "\u2022"},
	{"middot", "\u00B7"},
	{"times", "\u00D7"},
	{"divide", "\u00F7"},
	{"plusmn", "\u00B1"},
	{"deg", "\u00B0"},
	{"sect", "\u00A7"},
	{"para", "\u00B6"},
	{"euro", "\u20AC"},
	{"pound", "\u00A3"},
	{"yen", "\u00A5"},
	{"cent", "\u00A2"},
	{"laquo", "\u00AB"},
	{"raquo", "\u00BB"},
	{"larr", "\u2190"},
	{"uarr", "\u2191"},
	{"rarr", "\u2192"},
	{"darr", "\u2193"},
	{"harr", "\u2194"},
	{"le", "\u2264"},
	{"ge", "\u2265"},
	{"ne", "\u2260"},
	{"approx", "\u2248"},
	{"infin", "\u221E"},
	{"check", "\u2713"},
	{"cross", "\u2717"},
	{"star", "\u2606"},
	{"starf", "\u2605"},
	{"ouml", "\u00F6"},
	{"Ouml", "\u00D6"},
	{"auml", "\u00E4"},
	{"Auml", "\u00C4"},
	{"uuml", "\u00FC"},
	{"Uuml", "\u00DC"},
	{"eacute", "\u00E9"},
	{"Eacute", "\u00C9"},
	{"egrave", "\u00E8"},
	{"aacute", "\u00E1"},
	{"agrave", "\u00E0"},
	{"ntilde", "\u00F1"},
	{"ccedil", "\u00E7"},
	{"szlig", "\u00DF"},
}

// decode_entity tries to decode a CommonMark character reference starting at
// s[0] == '&'. Returns the decoded UTF-8 bytes (into buf if needed) and how
// many bytes of s were consumed.
@(private = "package")
decode_entity :: proc(s: string, buf: ^[8]u8) -> (decoded: string, consumed: int, ok: bool) {
	if len(s) < 3 || s[0] != '&' {
		return "", 0, false
	}
	// Numeric reference: &#123; or &#x1F600;
	if s[1] == '#' {
		if len(s) < 4 {
			return "", 0, false
		}
		if s[2] == 'x' || s[2] == 'X' {
			val: u32 = 0
			digits := 0
			i := 3
			hex_loop: for i < len(s) && digits < 7 {
				c := s[i]
				d: u32
				switch {
				case c >= '0' && c <= '9': d = u32(c - '0')
				case c >= 'a' && c <= 'f': d = u32(c - 'a' + 10)
				case c >= 'A' && c <= 'F': d = u32(c - 'A' + 10)
				case:
					break hex_loop
				}
				val = (val << 4) | d
				digits += 1
				i += 1
			}
			if digits == 0 || digits > 6 || i >= len(s) || s[i] != ';' {
				return "", 0, false
			}
			r := numeric_ref_rune(val)
			enc, n := utf8.encode_rune(r)
			for k in 0 ..< n {
				buf[k] = enc[k]
			}
			return string(buf[:n]), i + 1, true
		}
		val: u32 = 0
		digits := 0
		i := 2
		for i < len(s) && digits < 8 {
			c := s[i]
			if c < '0' || c > '9' {
				break
			}
			val = val * 10 + u32(c - '0')
			digits += 1
			i += 1
		}
		if digits == 0 || digits > 7 || i >= len(s) || s[i] != ';' {
			return "", 0, false
		}
		r := numeric_ref_rune(val)
		enc, n := utf8.encode_rune(r)
		for k in 0 ..< n {
			buf[k] = enc[k]
		}
		return string(buf[:n]), i + 1, true
	}

	// Named reference: &[A-Za-z][A-Za-z0-9]{1,31};
	if !is_ascii_alpha(s[1]) {
		return "", 0, false
	}
	i := 2
	for i < len(s) && i <= 33 && is_ascii_alnum(s[i]) {
		i += 1
	}
	if i >= len(s) || s[i] != ';' {
		return "", 0, false
	}
	name := s[1:i]
	for e in NAMED_ENTITIES {
		if e.name == name {
			return e.text, i + 1, true
		}
	}
	return "", 0, false
}

@(private = "file")
numeric_ref_rune :: proc(val: u32) -> rune {
	// CommonMark 2.5: 0, surrogates, and > 0x10FFFF map to U+FFFD.
	if val == 0 || val > 0x10FFFF || (val >= 0xD800 && val <= 0xDFFF) {
		return utf8.RUNE_ERROR
	}
	return rune(val)
}

@(private = "package")
is_ascii_alpha :: proc(c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
}

@(private = "package")
is_ascii_digit :: proc(c: u8) -> bool {
	return c >= '0' && c <= '9'
}

@(private = "package")
is_ascii_alnum :: proc(c: u8) -> bool {
	return is_ascii_alpha(c) || is_ascii_digit(c)
}

// CommonMark 2.1 ASCII punctuation characters.
@(private = "package")
is_ascii_punct :: proc(c: u8) -> bool {
	switch c {
	case '!', '"', '#', '$', '%', '&', '\'', '(', ')', '*', '+', ',', '-', '.', '/',
	     ':', ';', '<', '=', '>', '?', '@', '[', '\\', ']', '^', '_', '`', '{', '|', '}', '~':
		return true
	}
	return false
}
