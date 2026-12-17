package markdown

import "core:strings"
import "core:unicode"
import "dagda:dagda"

// Deterministic, content-based stable Object_Id derivation (#408).
//
// Every Markdown block receives a stable Object_Id derived from the app's
// document ID, the block's kind, its normalized content (headings use their
// slug), and a 0-based occurrence counter for blocks with identical content in
// the same document (never from sibling position or flat loop index).
// Sub-elements (decorative bars, code surfaces, links, table cells, grid
// dividers) derive deterministic IDs from their owning block ID and a Part_Tag.

Part_Tag :: enum u32 {
	Block          = 1,
	Background     = 2,
	Rule           = 3,
	Quote_Bar      = 4,
	List_Marker    = 5,
	Task_Box       = 6,
	Task_Check     = 7,
	Code_Lang      = 8,
	Link           = 9,
	Table_Row_Bg   = 10,
	Table_Cell     = 11,
	Table_Grid     = 12,
	Image_Fallback = 13,
	Scroll         = 14,
	Table_Row      = 15, // virtual list row identity for GFM table rows
	Table_H_Grid   = 16, // horizontal row dividers (collision-free with Table_V_Grid)
	Table_V_Grid   = 17, // vertical column dividers (collision-free with Table_H_Grid)
}

// DEFAULT_RESERVED_ID is used to pad unused slots in borrowed host tables.
DEFAULT_RESERVED_ID :: dagda.Object_Id(0xDA6D_4D44_FFFF_FFFF)

@(private = "file")
ID_DOMAIN_BLOCK :: u64(0x4D44_434F_4E54_0408)
@(private = "file")
ID_DOMAIN_PART :: u64(0x4D44_5041_5254_0408)

@(private = "file")
FNV_OFFSET_64 :: u64(14695981039346656037)
@(private = "file")
FNV_PRIME_64 :: u64(1099511628211)

@(private = "file")
mix64 :: proc(x: u64) -> u64 {
	z := x + 0x9E37_79B9_7F4A_7C15
	z = (z ~ (z >> 30)) * 0xBF58_476D_1CE4_E5B9
	z = (z ~ (z >> 27)) * 0x94D0_49BB_1331_11EB
	return z ~ (z >> 31)
}

@(private = "file")
hash_bytes64 :: proc(seed: u64, data: string) -> u64 {
	h := seed
	for i in 0 ..< len(data) {
		h ~= u64(data[i])
		h *= FNV_PRIME_64
	}
	return mix64(h ~ u64(len(data)))
}

@(private = "file")
finalize_id :: proc(h: u64) -> dagda.Object_Id {
	id := dagda.Object_Id(h)
	if id == 0 || id == DEFAULT_RESERVED_ID {
		id = dagda.Object_Id(mix64(h ~ 0xA5A5_5A5A_1234_5678))
		if id == 0 || id == DEFAULT_RESERVED_ID {
			id = 1
		}
	}
	return id
}

// heading_slug converts heading plain text into a deterministic lowercase
// URL-style slug (letters/digits preserved, spaces/hyphens/underscores
// collapsed to single '-', other punctuation stripped). Caller owns the result.
heading_slug :: proc(text: string, allocator := context.allocator) -> string {
	b: strings.Builder
	strings.builder_init_len_cap(&b, 0, len(text), allocator)
	prev_dash := true // suppress leading '-'
	for r in text {
		lr := unicode.to_lower(r)
		if unicode.is_letter(lr) || unicode.is_digit(lr) {
			strings.write_rune(&b, lr)
			prev_dash = false
		} else if lr == ' ' || lr == '\t' || lr == '\n' || lr == '\r' || lr == '-' || lr == '_' {
			if !prev_dash {
				strings.write_byte(&b, '-')
				prev_dash = true
			}
		}
	}
	s := strings.to_string(b)
	// Strip trailing '-' if any.
	end := len(s)
	for end > 0 && s[end - 1] == '-' {
		end -= 1
	}
	if end < len(s) {
		trimmed := strings.clone(s[:end], allocator)
		delete(s, allocator)
		return trimmed
	}
	return s
}

// normalize_block_key trims outer whitespace and collapses internal ASCII
// whitespace runs to a single space. Caller owns the returned string.
normalize_block_key :: proc(text: string, allocator := context.allocator) -> string {
	trimmed := strings.trim_space(text)
	if len(trimmed) == 0 {
		return ""
	}
	b: strings.Builder
	strings.builder_init_len_cap(&b, 0, len(trimmed), allocator)
	in_ws := false
	for i in 0 ..< len(trimmed) {
		c := trimmed[i]
		if c == ' ' || c == '\t' || c == '\n' || c == '\r' {
			if !in_ws {
				strings.write_byte(&b, ' ')
				in_ws = true
			}
		} else {
			in_ws = false
			strings.write_byte(&b, c)
		}
	}
	return strings.to_string(b)
}

// block_content_hash computes the occurrence-independent content key hash for a
// block of the given kind and normalized text (or slug for headings).
@(private = "package")
block_content_hash :: proc(doc_id: dagda.Object_Id, kind: Flat_Block_Kind, normalized_content: string) -> u64 {
	h := mix64(u64(doc_id) ~ ID_DOMAIN_BLOCK)
	h = mix64(h ~ (u64(kind) + 1))
	return hash_bytes64(h ~ FNV_OFFSET_64, normalized_content)
}

@(private = "package")
finalize_id_from_base :: proc(base: u64, occurrence: u32) -> dagda.Object_Id {
	return finalize_id(mix64(base ~ (u64(occurrence) + 1)))
}

// block_id derives a deterministic content-based Object_Id from the app's
// document ID, block kind, normalized content (heading slug for .Heading), and
// 0-based occurrence index for identical blocks within the same document.
block_id :: proc(
	doc_id: dagda.Object_Id,
	kind: Flat_Block_Kind,
	normalized_content: string,
	occurrence: u32 = 0,
) -> dagda.Object_Id {
	base := block_content_hash(doc_id, kind, normalized_content)
	return finalize_id_from_base(base, occurrence)
}

// block_part_id derives a deterministic stable Object_Id for a visual or
// interactive sub-part of owner_id (such as a quote bar, list bullet, code
// background, or table grid line).
block_part_id :: proc(owner_id: dagda.Object_Id, part: Part_Tag, sub_index: u32 = 0) -> dagda.Object_Id {
	h := mix64(u64(owner_id) ~ ID_DOMAIN_PART)
	h = mix64(h ~ u64(part))
	h = mix64(h ~ (u64(sub_index) + 1))
	return finalize_id(h)
}

// link_action_id derives a deterministic stable action_id for the k-th inline
// link inside owner_id.
link_action_id :: proc(owner_id: dagda.Object_Id, link_index: u32) -> dagda.Object_Id {
	return block_part_id(owner_id, .Link, link_index)
}

// table_cell_id derives a deterministic stable Object_Id for cell (row, col) of
// a table element.
table_cell_id :: proc(table_id: dagda.Object_Id, row, col: u32) -> dagda.Object_Id {
	h := mix64(u64(table_id) ~ ID_DOMAIN_PART)
	h = mix64(h ~ u64(Part_Tag.Table_Cell))
	h = mix64(h ~ ((u64(row) << 32) | u64(col)))
	return finalize_id(h)
}

// table_h_grid_id derives a collision-free Object_Id for the horizontal divider
// after row r of table_id.
table_h_grid_id :: proc(table_id: dagda.Object_Id, row: u32) -> dagda.Object_Id {
	return block_part_id(table_id, .Table_H_Grid, row)
}

// table_v_grid_id derives a collision-free Object_Id for the vertical column
// divider before column c of table_id.
table_v_grid_id :: proc(table_id: dagda.Object_Id, col: u32) -> dagda.Object_Id {
	return block_part_id(table_id, .Table_V_Grid, col)
}

// table_row_id derives a deterministic Object_Id for the r-th virtualized row of
// table_id.
table_row_id :: proc(table_id: dagda.Object_Id, row: u32) -> dagda.Object_Id {
	return block_part_id(table_id, .Table_Row, row)
}

// scroll_container_id derives a deterministic stable scroll container ID from doc_id.
scroll_container_id :: proc(doc_id: dagda.Object_Id) -> dagda.Object_Id {
	return block_part_id(doc_id, .Scroll, 0)
}
