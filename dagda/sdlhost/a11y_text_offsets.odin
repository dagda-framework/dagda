package sdlhost

// UTF-8 byte <-> UTF-16 code unit offsets. AppKit (NSRange) and UI
// Automation count text in UTF-16 units; Dagda offsets are UTF-8 bytes on
// grapheme boundaries. Platform-neutral, used by the shared accessibility
// actions. (The names avoid the Windows branch's a11y_utf16.odin, so either
// can land first; fold them together when both are on main.)

import "core:unicode/utf8"
import "dagda:dagda"

a11y_u16_len :: proc "contextless" (s: string) -> int {
	n := 0
	for r in s {
		n += r >= 0x10000 ? 2 : 1
	}
	return n
}

// a11y_u16_from_byte converts a UTF-8 byte offset to UTF-16 code units. An
// offset inside a multi-byte sequence counts from the sequence's start.
a11y_u16_from_byte :: proc "contextless" (s: string, byte_offset: int) -> int {
	target := clamp(byte_offset, 0, len(s))
	n, pos := 0, 0
	for pos < target {
		r, size := utf8.decode_rune_in_string(s[pos:])
		if size <= 0 || pos + size > target {
			break
		}
		n += r >= 0x10000 ? 2 : 1
		pos += size
	}
	return n
}

// a11y_u16_to_byte converts UTF-16 code units to a UTF-8 byte offset,
// clamping to the text. An offset between the halves of a surrogate pair maps
// to the start of that character.
a11y_u16_to_byte :: proc "contextless" (s: string, utf16_offset: int) -> int {
	if utf16_offset <= 0 {
		return 0
	}
	n, pos := 0, 0
	for pos < len(s) {
		r, size := utf8.decode_rune_in_string(s[pos:])
		if size <= 0 {
			break
		}
		units := r >= 0x10000 ? 2 : 1
		if n + units > utf16_offset {
			break
		}
		n += units
		pos += size
	}
	return pos
}

// a11y_u16_range_to_bytes converts an AppKit range to grapheme-aligned
// UTF-8 bytes: the start rounds down and the end rounds up to a boundary.
a11y_u16_range_to_bytes :: proc(s: string, location: int, length: int) -> (start: int, end: int) {
	start = dagda.clamp_grapheme_boundary(s, a11y_u16_to_byte(s, location))
	if length <= 0 {
		return start, start // a caret stays collapsed
	}
	raw_end := a11y_u16_to_byte(s, location + length)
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
