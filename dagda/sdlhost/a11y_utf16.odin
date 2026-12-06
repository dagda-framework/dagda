package sdlhost

import "core:unicode/utf16"
import "core:unicode/utf8"
import "dagda:dagda"

// UTF-8 byte offset <-> UTF-16 code unit offset mapping for Windows UI Automation
// (ITextProvider / ITextRangeProvider / BSTR). Supplementary Unicode scalars
// (> 0xFFFF, e.g. emoji) occupy 4 UTF-8 bytes and 2 UTF-16 code units (a surrogate pair).

a11y_utf16_len :: proc "contextless" (s: string) -> int {
	units := 0
	pos := 0
	for pos < len(s) {
		r, size := utf8.decode_rune_in_string(s[pos:])
		if size <= 0 {
			break
		}
		units += r > 0xFFFF ? 2 : 1
		pos += size
	}
	return units
}

a11y_utf8_byte_to_utf16_offset :: proc "contextless" (s: string, byte_offset: int) -> int {
	if byte_offset <= 0 {
		return 0
	}
	target := min(byte_offset, len(s))
	units := 0
	pos := 0
	for pos < target {
		r, size := utf8.decode_rune_in_string(s[pos:])
		if size <= 0 || pos + size > target {
			break
		}
		units += r > 0xFFFF ? 2 : 1
		pos += size
	}
	return units
}

// a11y_utf16_offset_to_utf8_byte converts a UTF-16 code unit offset to a valid
// UTF-8 rune boundary byte offset. An offset landing on the trailing (low)
// surrogate of a surrogate pair floors to the start of that supplementary rune
// so surrogate pairs are never split.
a11y_utf16_offset_to_utf8_byte :: proc "contextless" (s: string, utf16_offset: int) -> int {
	if utf16_offset <= 0 {
		return 0
	}
	units := 0
	pos := 0
	for pos < len(s) {
		r, size := utf8.decode_rune_in_string(s[pos:])
		if size <= 0 {
			break
		}
		w := r > 0xFFFF ? 2 : 1
		if units + w > utf16_offset {
			break
		}
		units += w
		pos += size
	}
	return pos
}

a11y_utf16_offset_to_grapheme_byte :: proc(s: string, utf16_offset: int) -> int {
	return dagda.clamp_grapheme_boundary(s, a11y_utf16_offset_to_utf8_byte(s, utf16_offset))
}

// a11y_utf8_to_utf16_checked encodes a UTF-8 string into a newly allocated UTF-16
// slice (without a trailing NUL), returning ok=false on allocation failure.
a11y_utf8_to_utf16_checked :: proc(s: string, allocator := context.allocator) -> (units: []u16, ok: bool) {
	n := a11y_utf16_len(s)
	if n == 0 {
		return nil, true
	}
	buf, err := make([]u16, n, allocator)
	if err != nil {
		return nil, false
	}
	written := utf16.encode_string(buf, s)
	return buf[:written], true
}

// a11y_utf8_to_utf16 encodes a UTF-8 string into a newly allocated UTF-16 slice
// (without a trailing NUL). Caller owns the returned slice.
a11y_utf8_to_utf16 :: proc(s: string, allocator := context.allocator) -> []u16 {
	units, _ := a11y_utf8_to_utf16_checked(s, allocator)
	return units
}

// a11y_utf16_to_utf8_checked decodes a UTF-16 code unit slice into a newly
// allocated UTF-8 string, returning ok=false on allocation failure.
a11y_utf16_to_utf8_checked :: proc(units: []u16, allocator := context.allocator) -> (s: string, ok: bool) {
	if len(units) == 0 {
		return "", true
	}
	// Worst-case UTF-8 expansion from UTF-16 is 3 bytes per code unit.
	buf, err1 := make([]u8, len(units) * 3, allocator)
	if err1 != nil {
		return "", false
	}
	n := utf16.decode_to_utf8(buf, units)
	if n == 0 {
		delete(buf, allocator)
		return "", true
	}
	// Shrink/clone to exact size so caller can delete(str) cleanly with tracking allocator.
	res, err2 := make([]u8, n, allocator)
	if err2 != nil {
		delete(buf, allocator)
		return "", false
	}
	copy(res, buf[:n])
	delete(buf, allocator)
	return string(res), true
}

// a11y_utf16_to_utf8 decodes a UTF-16 code unit slice into a newly allocated
// UTF-8 string. Caller owns the returned string.
a11y_utf16_to_utf8 :: proc(units: []u16, allocator := context.allocator) -> string {
	s, _ := a11y_utf16_to_utf8_checked(units, allocator)
	return s
}

// a11y_utf16_step_char moves a UTF-16 offset by delta Unicode scalar values
// (treating surrogate pairs as one character), clamping to [0, len(units)].
// Returns the new offset and the actual signed number of characters moved.
a11y_utf16_step_char :: proc(units: []u16, offset: int, delta: int) -> (new_offset: int, moved: int) {
	n := len(units)
	pos := clamp(offset, 0, n)
	if delta == 0 || n == 0 {
		return pos, 0
	}
	if delta > 0 {
		for moved < delta && pos < n {
			u := units[pos]
			if u >= 0xD800 && u <= 0xDBFF && pos + 1 < n && units[pos + 1] >= 0xDC00 && units[pos + 1] <= 0xDFFF {
				pos += 2
			} else {
				pos += 1
			}
			moved += 1
		}
	} else {
		target := -delta
		for moved < target && pos > 0 {
			pos -= 1
			u := units[pos]
			if u >= 0xDC00 && u <= 0xDFFF && pos > 0 && units[pos - 1] >= 0xD800 && units[pos - 1] <= 0xDBFF {
				pos -= 1
			}
			moved += 1
		}
		moved = -moved
	}
	return pos, moved
}

// a11y_utf16_range_to_grapheme_bytes converts an AppKit range to grapheme-aligned
// UTF-8 bytes: the start rounds down and the end rounds up to a boundary.
a11y_utf16_range_to_grapheme_bytes :: proc(s: string, location: int, length: int) -> (start: int, end: int) {
	start = dagda.clamp_grapheme_boundary(s, a11y_utf16_offset_to_utf8_byte(s, location))
	if length <= 0 {
		return start, start // a caret stays collapsed
	}
	raw_end := a11y_utf16_offset_to_utf8_byte(s, location + length)
	end = dagda.clamp_grapheme_boundary(s, raw_end)
	if end < raw_end {
		for end < len(s) {
			_, size := utf8.decode_rune_in_string(s[end:])
			if size <= 0 {break}
			next := end + size
			if dagda.clamp_grapheme_boundary(s, next) == next {
				end = next
				break
			}
			end = next
		}
	}
	return start, max(start, end)
}
