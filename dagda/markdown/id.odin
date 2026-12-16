package markdown

import "dagda:dagda"

// Deterministic, path-based stable Object_Id derivation (#408).
//
// Every Markdown block receives a stable Object_Id derived from the app's
// document ID and the block's structural tree path (never from a flat loop
// index). Sub-elements (decorative bars, code surfaces, links, table cells)
// derive deterministic IDs from their owning block ID and a Part_Tag.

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
}

// DEFAULT_RESERVED_ID is used to pad unused slots in borrowed host tables.
DEFAULT_RESERVED_ID :: dagda.Object_Id(0xDA6D_4D44_FFFF_FFFF)

@(private = "file")
ID_DOMAIN_BLOCK :: u64(0x4D44_5041_5448_0408)
@(private = "file")
ID_DOMAIN_PART :: u64(0x4D44_5041_5254_0408)

@(private = "file")
mix64 :: proc(x: u64) -> u64 {
	z := x + 0x9E37_79B9_7F4A_7C15
	z = (z ~ (z >> 30)) * 0xBF58_476D_1CE4_E5B9
	z = (z ~ (z >> 27)) * 0x94D0_49BB_1331_11EB
	return z ~ (z >> 31)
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

// block_id derives a deterministic stable Object_Id from the application's
// document ID and the block's structural tree path (each element is the child's
// 0-based ordinal inside its parent AST container).
block_id :: proc(doc_id: dagda.Object_Id, path: []u32) -> dagda.Object_Id {
	h := mix64(u64(doc_id) ~ ID_DOMAIN_BLOCK)
	h = mix64(h ~ u64(len(path)))
	for seg in path {
		h = mix64(h ~ (u64(seg) + 1))
	}
	return finalize_id(h)
}

// block_part_id derives a deterministic stable Object_Id for a visual or
// interactive sub-part of block_id (such as a quote bar, list bullet, code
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

// scroll_container_id derives a deterministic stable scroll container ID from doc_id.
scroll_container_id :: proc(doc_id: dagda.Object_Id) -> dagda.Object_Id {
	return block_part_id(doc_id, .Scroll, 0)
}
