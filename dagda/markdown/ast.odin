// Package markdown implements a pure-Odin CommonMark + GitHub Flavored Markdown
// (tables, task lists, strikethrough, autolinks) parser, deterministic path-based
// stable ID derivation, light/dark theme tokens, and a flat block model ready for
// native Dagda rendering and virtualization (#408).
//
// Zero OS and zero SDL imports: safe to test standalone and cross-compile.
// Raw HTML (blocks and inline tags) is always preserved as literal text and never
// interpreted.
package markdown

import "core:mem"
import "core:strings"

// Limits bounds hostile or pathological Markdown input so parsing cannot exhaust
// the call stack or heap memory.
Limits :: struct {
	max_input_bytes:   int, // inputs longer than this are truncated at a UTF-8 boundary
	max_nesting_depth: int, // max nested container blocks or inline spans
	max_blocks:        int, // max AST block nodes
	max_inlines:       int, // max AST inline nodes
	max_table_columns: int, // max columns per GFM table
	max_link_defs:     int, // max link reference definitions
}

DEFAULT_LIMITS :: Limits{
	max_input_bytes   = 4 * 1024 * 1024, // 4 MiB
	max_nesting_depth = 32,
	max_blocks        = 65536,
	max_inlines       = 262144,
	max_table_columns = 64,
	max_link_defs     = 4096,
}

sanitize_limits :: proc(lim: Limits) -> Limits {
	out := lim
	if out.max_input_bytes <= 0 {
		out.max_input_bytes = DEFAULT_LIMITS.max_input_bytes
	}
	if out.max_nesting_depth <= 0 {
		out.max_nesting_depth = DEFAULT_LIMITS.max_nesting_depth
	}
	if out.max_blocks <= 0 {
		out.max_blocks = DEFAULT_LIMITS.max_blocks
	}
	if out.max_inlines <= 0 {
		out.max_inlines = DEFAULT_LIMITS.max_inlines
	}
	if out.max_table_columns <= 0 {
		out.max_table_columns = DEFAULT_LIMITS.max_table_columns
	}
	if out.max_link_defs <= 0 {
		out.max_link_defs = DEFAULT_LIMITS.max_link_defs
	}
	return out
}

Block_Kind :: enum u8 {
	Document,
	Heading,
	Paragraph,
	Block_Quote,
	List,
	List_Item,
	Code_Block,
	Thematic_Break,
	Table,
	Table_Row,
	Table_Cell,
	Html_Block,
}

Table_Align :: enum u8 {
	None,
	Left,
	Center,
	Right,
}

Task_State :: enum u8 {
	None,
	Unchecked,
	Checked,
}

// Block is one node in Document.blocks (index-addressed arena; -1 means none).
Block :: struct {
	kind:           Block_Kind,
	parent:         int,
	first_child:    int,
	last_child:     int,
	next_sibling:   int,
	child_index:    u32,

	// Heading (1..6)
	heading_level:  u8,

	// List
	list_ordered:   bool,
	list_start:     int,
	list_tight:     bool,
	list_delimiter: u8, // '-', '*', '+', '.', ')'

	// List_Item
	task_state:     Task_State,

	// Code_Block
	code_fenced:    bool,
	code_info:      string, // language / info string (trimmed first word or full info)
	code_text:      string,

	// Table / Table_Row / Table_Cell
	table_align_start: int,
	table_align_count: int,
	table_header:      bool,
	cell_align:        Table_Align,

	// Leaf inline content (Paragraph, Heading, Table_Cell)
	raw_inline:     string,
	first_inline:   int,
	last_inline:    int,

	// Source byte range in Document.source [src_start, src_end)
	src_start:      int,
	src_end:        int,
	child_count:    u32,
}

Inline_Kind :: enum u8 {
	Text,
	Soft_Break,
	Hard_Break,
	Code,
	Emphasis,
	Strong,
	Strikethrough,
	Link,
	Image,
}

// Inline is one node in Document.inlines (index-addressed arena; -1 means none).
Inline :: struct {
	kind:         Inline_Kind,
	parent:       int,
	first_child:  int,
	last_child:   int,
	next_sibling: int,

	text:         string, // Text, Code
	url:          string, // Link, Image
	title:        string, // Link, Image
}

Link_Def :: struct {
	label: string, // normalized lowercase collapsed whitespace
	url:   string,
	title: string,
}

// Document owns the parsed CommonMark + GFM AST and all string buffers it
// references. Release with document_destroy.
Document :: struct {
	allocator:     mem.Allocator,
	source:        string,
	blocks:        [dynamic]Block,
	inlines:       [dynamic]Inline,
	table_aligns:  [dynamic]Table_Align,
	link_defs:     [dynamic]Link_Def,
	link_def_map:  map[string]int,
	owned_strings: [dynamic]string,
	root:          int,
	truncated:     bool,
	depth_clamped: bool,
}

// document_destroy frees all memory owned by doc.
document_destroy :: proc(doc: ^Document) {
	if doc == nil {
		return
	}
	a := doc.allocator
	if a.procedure == nil {
		a = context.allocator
	}
	delete(doc.source, a)
	for s in doc.owned_strings {
		delete(s, a)
	}
	delete(doc.owned_strings)
	delete(doc.blocks)
	delete(doc.inlines)
	delete(doc.table_aligns)
	delete(doc.link_defs)
	delete(doc.link_def_map)
	doc^ = {}
}

// table_alignments returns the column alignment slice for a .Table block.
table_alignments :: proc(doc: ^Document, block_idx: int) -> []Table_Align {
	if doc == nil || block_idx < 0 || block_idx >= len(doc.blocks) {
		return nil
	}
	b := doc.blocks[block_idx]
	if b.kind != .Table || b.table_align_count <= 0 {
		return nil
	}
	s := b.table_align_start
	e := s + b.table_align_count
	if s < 0 || e > len(doc.table_aligns) {
		return nil
	}
	return doc.table_aligns[s:e]
}

@(private = "package")
doc_own_string :: proc(doc: ^Document, s: string) -> string {
	if len(s) == 0 {
		return ""
	}
	cloned := strings.clone(s, doc.allocator)
	append(&doc.owned_strings, cloned)
	return cloned
}

@(private = "package")
doc_take_string :: proc(doc: ^Document, owned: string) -> string {
	if len(owned) == 0 {
		if raw_data(owned) != nil {
			delete(owned, doc.allocator)
		}
		return ""
	}
	append(&doc.owned_strings, owned)
	return owned
}

@(private = "package")
doc_add_block :: proc(doc: ^Document, parent: int, kind: Block_Kind, lim: Limits) -> (idx: int, ok: bool) {
	if len(doc.blocks) >= lim.max_blocks {
		doc.truncated = true
		return -1, false
	}
	child_ord: u32 = 0
	if parent >= 0 && parent < len(doc.blocks) {
		child_ord = doc.blocks[parent].child_count
	}
	idx = len(doc.blocks)
	append(&doc.blocks, Block{
		kind         = kind,
		parent       = parent,
		first_child  = -1,
		last_child   = -1,
		next_sibling = -1,
		child_index  = child_ord,
		first_inline = -1,
		last_inline  = -1,
	})
	if parent >= 0 && parent < len(doc.blocks) {
		p := &doc.blocks[parent]
		if p.first_child < 0 {
			p.first_child = idx
			p.last_child = idx
		} else {
			doc.blocks[p.last_child].next_sibling = idx
			p.last_child = idx
		}
		p.child_count += 1
	}
	return idx, true
}

@(private = "package")
doc_add_inline :: proc(doc: ^Document, block_idx: int, parent_inline: int, kind: Inline_Kind, lim: Limits) -> (idx: int, ok: bool) {
	if len(doc.inlines) >= lim.max_inlines {
		doc.truncated = true
		return -1, false
	}
	idx = len(doc.inlines)
	append(&doc.inlines, Inline{
		kind         = kind,
		parent       = parent_inline,
		first_child  = -1,
		last_child   = -1,
		next_sibling = -1,
	})
	if parent_inline >= 0 {
		p := &doc.inlines[parent_inline]
		if p.first_child < 0 {
			p.first_child = idx
			p.last_child = idx
		} else {
			doc.inlines[p.last_child].next_sibling = idx
			p.last_child = idx
		}
	} else if block_idx >= 0 && block_idx < len(doc.blocks) {
		b := &doc.blocks[block_idx]
		if b.first_inline < 0 {
			b.first_inline = idx
			b.last_inline = idx
		} else {
			doc.inlines[b.last_inline].next_sibling = idx
			b.last_inline = idx
		}
	}
	return idx, true
}

@(private = "package")
doc_find_link_def :: proc(doc: ^Document, norm_label: string) -> (def: Link_Def, ok: bool) {
	if len(norm_label) == 0 {
		return {}, false
	}
	if idx, found := doc.link_def_map[norm_label]; found && idx >= 0 && idx < len(doc.link_defs) {
		return doc.link_defs[idx], true
	}
	return {}, false
}

@(private = "package")
doc_add_link_def :: proc(doc: ^Document, norm_label, url, title: string, lim: Limits) -> bool {
	if len(norm_label) == 0 {
		return false
	}
	if _, exists := doc.link_def_map[norm_label]; exists {
		// CommonMark: first definition wins.
		return false
	}
	if len(doc.link_defs) >= lim.max_link_defs {
		doc.truncated = true
		return false
	}
	owned_label := doc_own_string(doc, norm_label)
	idx := len(doc.link_defs)
	append(&doc.link_defs, Link_Def{
		label = owned_label,
		url   = doc_own_string(doc, url),
		title = doc_own_string(doc, title),
	})
	doc.link_def_map[owned_label] = idx
	return true
}
