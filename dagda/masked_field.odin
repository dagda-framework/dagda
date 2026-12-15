package dagda

import "core:unicode/utf8"

// MASK_BULLET is U+2022 BULLET, painted once per grapheme cluster in a masked
// field while revealed is false (#347).
MASK_BULLET :: "•"

// Masked_Field marks a Label element (typically an editable field) as holding
// a secret such as a password (#347). While revealed is false, the host draws
// one MASK_BULLET per grapheme cluster instead of the committed text. Setting
// revealed to true lets an app-controlled reveal toggle show the characters on
// screen while keeping all non-visual protections active: copy and cut remain
// disabled, accessibility marks the field secure, macOS enables secure input
// while focused, and driver inspect/tree, traces, audit and dagda verify never
// expose the plain text.
//
// Borrowed under the same slice-borrowing contract as Label_Style_Entry and
// Toggle_Button: keep the backing array valid until sdlhost.run returns and
// refresh entries only from the host-thread builder. Object_Id 0 is valid;
// the first entry wins for duplicate IDs.
Masked_Field :: struct {
	id:       Object_Id,
	revealed: bool,
}

// masked_field_lookup finds the first entry for id in entries.
masked_field_lookup :: proc "contextless" (entries: []Masked_Field, id: Object_Id) -> (entry: Masked_Field, ok: bool) {
	for e in entries {
		if e.id == id {
			return e, true
		}
	}
	return {}, false
}

// masked_field_of returns the resolved masked-field entry for id in frame.
// Fast-paths to false when frame has no masked fields.
masked_field_of :: proc "contextless" (frame: Frame, id: Object_Id) -> (entry: Masked_Field, ok: bool) {
	if len(frame.masked_fields) == 0 {
		return {}, false
	}
	return masked_field_lookup(frame.masked_fields, id)
}

// is_masked_field reports whether id is a masked field in frame (hidden or revealed).
is_masked_field :: proc "contextless" (frame: Frame, id: Object_Id) -> bool {
	_, ok := masked_field_of(frame, id)
	return ok
}

// is_masked_hidden reports whether id is a masked field currently showing bullets.
is_masked_hidden :: proc "contextless" (frame: Frame, id: Object_Id) -> bool {
	e, ok := masked_field_of(frame, id)
	return ok && !e.revealed
}

// grapheme_count returns the number of Unicode grapheme clusters in s.
grapheme_count :: proc(s: string) -> int {
	if len(s) == 0 {
		return 0
	}
	n := 0
	it := utf8.decode_grapheme_iterator_make(s)
	for {
		_, _, ok := utf8.decode_grapheme_iterate(&it)
		if !ok {
			break
		}
		n += 1
	}
	return n
}

// grapheme_index_at_byte returns how many grapheme clusters in s start strictly
// before byte_offset (clamped to [0, len(s)]).
grapheme_index_at_byte :: proc(s: string, byte_offset: int) -> int {
	if byte_offset <= 0 || len(s) == 0 {
		return 0
	}
	target := min(byte_offset, len(s))
	n := 0
	it := utf8.decode_grapheme_iterator_make(s)
	for {
		_, g, ok := utf8.decode_grapheme_iterate(&it)
		if !ok || g.byte_index >= target {
			break
		}
		n += 1
	}
	return n
}

// byte_offset_at_grapheme returns the UTF-8 byte offset of the grapheme_idx-th
// grapheme cluster in s, clamped to [0, len(s)].
byte_offset_at_grapheme :: proc(s: string, grapheme_idx: int) -> int {
	if grapheme_idx <= 0 || len(s) == 0 {
		return 0
	}
	n := 0
	it := utf8.decode_grapheme_iterator_make(s)
	for {
		_, g, ok := utf8.decode_grapheme_iterate(&it)
		if !ok {
			return len(s)
		}
		if n == grapheme_idx {
			return g.byte_index
		}
		n += 1
	}
	return len(s)
}

// masked_bullets builds a string of count MASK_BULLET characters. Caller owns
// the returned string when len(out) > 0.
masked_bullets :: proc(count: int, allocator := context.allocator) -> (out: string, ok: bool) {
	if count <= 0 {
		return "", true
	}
	bullet_len := len(MASK_BULLET)
	if count > max(int) / bullet_len {
		return "", false
	}
	total := count * bullet_len
	buf, err := make([]u8, total, allocator)
	if err != nil || len(buf) != total {
		delete(buf, allocator)
		return "", false
	}
	for i := 0; i < total; i += bullet_len {
		copy(buf[i:i + bullet_len], MASK_BULLET)
	}
	return string(buf), true
}

// masked_string builds a string with one MASK_BULLET per grapheme cluster of s.
// Caller owns the returned string when len(out) > 0.
masked_string :: proc(s: string, allocator := context.allocator) -> (out: string, ok: bool) {
	return masked_bullets(grapheme_count(s), allocator)
}

// masked_byte_offset maps a UTF-8 byte offset in committed to the corresponding
// byte offset in masked_string(committed).
masked_byte_offset :: proc(committed: string, byte_offset: int) -> int {
	return grapheme_index_at_byte(committed, byte_offset) * len(MASK_BULLET)
}

// committed_byte_from_masked maps a byte offset in masked_string(committed)
// back to the corresponding grapheme-boundary byte offset in committed.
committed_byte_from_masked :: proc(committed: string, masked_offset: int) -> int {
	if masked_offset <= 0 {
		return 0
	}
	return byte_offset_at_grapheme(committed, masked_offset / len(MASK_BULLET))
}
