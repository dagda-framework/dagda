package markdown

import "core:unicode/utf8"

// HTML character entity & numeric character reference decoding for CommonMark.
// Note: this decodes character references like &amp;, &lt;, &#123;, &#x1F600;
// into plain UTF-8 text; raw HTML tags (<div>, <script>, etc.) are NEVER parsed
// or interpreted as HTML anywhere in this package.

// Lookup in the sorted full WHATWG HTML5 named entity table (entities_table.odin).
@(private = "file")
lookup_named_entity :: proc(name: string) -> (text: string, ok: bool) {
	lo := 0
	hi := len(NAMED_ENTITIES)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		e := NAMED_ENTITIES[mid]
		if e.name == name {
			return e.text, true
		}
		if e.name < name {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return "", false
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
	if text, found := lookup_named_entity(name); found {
		return text, i + 1, true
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
