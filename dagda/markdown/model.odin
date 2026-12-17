package markdown

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:unicode/utf8"
import "dagda:dagda"

// Flat document model for native Dagda layout, virtualization, inline styling,
// link activation, and plain-text / Markdown clipboard copy (#408).
//
// Pure Odin with zero SDL or OS imports.

ROLE_HEADING        :: "md.heading"
ROLE_PARAGRAPH      :: "md.paragraph"
ROLE_LIST_ITEM      :: "md.list_item"
ROLE_CODE           :: "md.code"
ROLE_TABLE          :: "md.table"
ROLE_LINK           :: "md.link"
ROLE_BLOCKQUOTE     :: "md.blockquote"
ROLE_THEMATIC_BREAK :: "md.thematic_break"
ROLE_IMAGE          :: "md.image"
ROLE_TABLE_HEADER   :: "md.table.header"
ROLE_TABLE_CELL     :: "md.table.cell"
ROLE_CODE_LANG      :: "md.code.lang"

Flat_Block_Kind :: enum u8 {
	Heading,
	Paragraph,
	List_Item,
	Code_Block,
	Thematic_Break,
	Table,
	Block_Image,
}

// Link_Ref is one inline link inside a block or table cell.
Link_Ref :: struct {
	owner_id:  dagda.Object_Id,
	action_id: dagda.Object_Id,
	role:      string, // "md.link"
	start:     int,    // UTF-8 byte offset in owner's plain text
	end:       int,
	url:       string,
	title:     string,
	text:      string,
}

// Inline_Image_Ref is one inline image placeholder (\uFFFC) inside a block or cell.
Inline_Image_Ref :: struct {
	owner_id: dagda.Object_Id,
	start:    int, // byte offset of U+FFFC in owner's plain text
	end:      int, // start + 3
	src:      string,
	alt:      string,
	title:    string,
}

// Inline_Markdown_Piece records how one plain-text range [plain_start, plain_end)
// maps to Markdown syntax for accurate partial Copy as Markdown.
Inline_Markdown_Piece :: struct {
	plain_start: int,
	plain_end:   int,
	md_prefix:   string, // e.g. "**", "`", "["
	md_suffix:   string, // e.g. "**", "`", "](https://...)"
	is_image:    bool,
	image_md:    string, // e.g. "![alt](src)"
}

Flat_Table_Cell :: struct {
	id:           dagda.Object_Id,
	table_id:     dagda.Object_Id,
	row:          u32,
	col:          u32,
	is_header:    bool,
	align:        Table_Align,
	text:         string,
	markdown:     string,
	span_start:   int,
	span_count:   int,
	link_start:   int,
	link_count:   int,
	img_start:    int,
	img_count:    int,
	piece_start:  int,
	piece_count:  int,
}

Flat_Table_Row :: struct {
	is_header:  bool,
	cell_start: int,
	cell_count: int,
}

Flat_Block :: struct {
	id:             dagda.Object_Id,
	kind:           Flat_Block_Kind,
	role:           string,
	ast_block:      int,

	heading_level:  u8,
	quote_depth:    int,
	list_depth:     int,
	list_ordered:   bool,
	list_number:    int,
	list_tight:     bool,
	list_delimiter: u8,
	task_state:     Task_State,

	code_fenced:    bool,
	code_lang:      string,

	text:           string, // plain display text for .Label (owned by Doc_Model)
	markdown:       string, // canonical Markdown source for this block (owned by Doc_Model)
	md_block_prefix: string, // e.g. "## ", "> ", "- [x] " for partial copy

	span_start:     int,
	span_count:     int,
	link_start:     int,
	link_count:     int,
	img_start:      int,
	img_count:      int,
	piece_start:    int,
	piece_count:    int,

	// Block_Image fields
	image_src:      string,
	image_alt:      string,
	image_title:    string,

	// Table fields
	table_cols:        int,
	table_row_start:   int,
	table_row_count:   int,
	table_align_start: int,
}

// Selectable_Item is one selectable text target (block or table cell) in
// document reading order, independent of viewport virtualization.
Selectable_Item :: struct {
	id:   dagda.Object_Id,
	text: string,
}

// Doc_Model is the flattened, virtualizable representation of a parsed Document
// styled with Theme tokens. Release with doc_model_destroy.
Doc_Model :: struct {
	allocator:         mem.Allocator,
	doc_id:            dagda.Object_Id,
	blocks:            [dynamic]Flat_Block,
	spans:             [dynamic]dagda.Text_Style_Span,
	links:             [dynamic]Link_Ref,
	inline_images:     [dynamic]Inline_Image_Ref,
	pieces:            [dynamic]Inline_Markdown_Piece,
	table_rows:        [dynamic]Flat_Table_Row,
	table_cells:       [dynamic]Flat_Table_Cell,
	table_aligns:      [dynamic]Table_Align,
	owned_strings:     [dynamic]string,
	selectable_items:  [dynamic]Selectable_Item,
	block_id_map:      map[dagda.Object_Id]int,
	cell_id_map:       map[dagda.Object_Id]int,
	link_action_map:   map[dagda.Object_Id]int,
	selectable_id_map: map[dagda.Object_Id]int,
}

doc_model_destroy :: proc(m: ^Doc_Model) {
	if m == nil {
		return
	}
	a := m.allocator
	if a.procedure == nil {
		a = context.allocator
	}
	for s in m.owned_strings {
		delete(s, a)
	}
	delete(m.owned_strings)
	delete(m.blocks)
	delete(m.spans)
	delete(m.links)
	delete(m.inline_images)
	delete(m.pieces)
	delete(m.table_rows)
	delete(m.table_cells)
	delete(m.table_aligns)
	delete(m.selectable_items)
	delete(m.block_id_map)
	delete(m.cell_id_map)
	delete(m.link_action_map)
	delete(m.selectable_id_map)
	m^ = {}
}

@(private = "file")
model_own_string :: proc(m: ^Doc_Model, s: string) -> string {
	if len(s) == 0 {
		return ""
	}
	c := strings.clone(s, m.allocator)
	append(&m.owned_strings, c)
	return c
}

@(private = "file")
model_take_string :: proc(m: ^Doc_Model, s: string) -> string {
	if len(s) == 0 {
		if raw_data(s) != nil {
			delete(s, m.allocator)
		}
		return ""
	}
	append(&m.owned_strings, s)
	return s
}

// build_model flattens doc into a Doc_Model with content-derived stable IDs,
// Dagda Text_Style_Spans, Text_Link metadata, inline images, and Markdown copy
// reconstruction metadata.
build_model :: proc(doc: ^Document, doc_id: dagda.Object_Id, theme: Theme, allocator := context.allocator) -> Doc_Model {
	m := Doc_Model{
		allocator = allocator,
		doc_id    = doc_id,
	}
	m.blocks.allocator = allocator
	m.spans.allocator = allocator
	m.links.allocator = allocator
	m.inline_images.allocator = allocator
	m.pieces.allocator = allocator
	m.table_rows.allocator = allocator
	m.table_cells.allocator = allocator
	m.table_aligns.allocator = allocator
	m.owned_strings.allocator = allocator
	m.selectable_items.allocator = allocator
	m.block_id_map.allocator = allocator
	m.cell_id_map.allocator = allocator
	m.link_action_map.allocator = allocator
	m.selectable_id_map.allocator = allocator

	if doc == nil || len(doc.blocks) == 0 {
		return m
	}

	est_blocks := max(len(doc.blocks), 16)
	reserve(&m.blocks, est_blocks)
	occ_counts := make(map[u64]u32, min(est_blocks, 4096), context.temp_allocator)
	defer delete(occ_counts)

	ctx := Flatten_Ctx{
		doc        = doc,
		model      = &m,
		theme      = theme,
		occ_counts = &occ_counts,
	}
	flatten_children(&ctx, doc.root)

	// Build O(1) lookup maps and document-order selectable target list.
	reserve(&m.block_id_map, len(m.blocks))
	reserve(&m.selectable_items, len(m.blocks))
	reserve(&m.selectable_id_map, len(m.blocks))
	reserve(&m.link_action_map, len(m.links))
	for blk, bi in m.blocks {
		m.block_id_map[blk.id] = bi
		switch blk.kind {
		case .Heading, .Paragraph, .List_Item, .Code_Block:
			sidx := len(m.selectable_items)
			append(&m.selectable_items, Selectable_Item{id = blk.id, text = blk.text})
			m.selectable_id_map[blk.id] = sidx
		case .Table:
			for r in 0 ..< blk.table_row_count {
				row := m.table_rows[blk.table_row_start + r]
				for ci in 0 ..< row.cell_count {
					cidx := row.cell_start + ci
					cell := m.table_cells[cidx]
					m.cell_id_map[cell.id] = cidx
					sidx := len(m.selectable_items)
					append(&m.selectable_items, Selectable_Item{id = cell.id, text = cell.text})
					m.selectable_id_map[cell.id] = sidx
				}
			}
		case .Thematic_Break, .Block_Image:
		}
	}
	for lk, li in m.links {
		m.link_action_map[lk.action_id] = li
	}
	return m
}

@(private = "file")
Flatten_Ctx :: struct {
	doc:            ^Document,
	model:          ^Doc_Model,
	theme:          Theme,
	occ_counts:     ^map[u64]u32,
	quote_depth:    int,
	list_depth:     int,
	list_ordered:   bool,
	list_number:    int,
	list_tight:     bool,
	list_delimiter: u8,
	pending_item:   bool,
	pending_task:   Task_State,
}

@(private = "file")
is_normalized_block_key :: proc(s: string) -> bool {
	if len(s) == 0 {
		return true
	}
	prev_sp := false
	for i in 0 ..< len(s) {
		c := s[i]
		if c == '\t' || c == '\n' || c == '\r' {
			return false
		}
		if c == ' ' {
			if prev_sp {
				return false
			}
			prev_sp = true
		} else {
			prev_sp = false
		}
	}
	return true
}

@(private = "file")
alloc_content_block_id :: proc(ctx: ^Flatten_Ctx, kind: Flat_Block_Kind, content: string) -> dagda.Object_Id {
	base: u64
	if kind == .Heading {
		norm := heading_slug(content, context.temp_allocator)
		defer delete(norm, context.temp_allocator)
		base = block_content_hash(ctx.model.doc_id, kind, norm)
	} else {
		trimmed := strings.trim_space(content)
		if is_normalized_block_key(trimmed) {
			base = block_content_hash(ctx.model.doc_id, kind, trimmed)
		} else {
			norm := normalize_block_key(trimmed, context.temp_allocator)
			defer delete(norm, context.temp_allocator)
			base = block_content_hash(ctx.model.doc_id, kind, norm)
		}
	}
	occ := ctx.occ_counts^[base]
	ctx.occ_counts^[base] = occ + 1
	return finalize_id_from_base(base, occ)
}

// write_md_link_dest writes url as a valid CommonMark link destination,
// wrapping in `<...>` whenever url contains whitespace, control bytes, '<',
// '>', or unbalanced parentheses.
@(private = "file")
write_md_link_dest :: proc(b: ^strings.Builder, url: string) {
	needs_angles := false
	parens := 0
	for i in 0 ..< len(url) {
		c := url[i]
		if c <= 0x20 || c == 0x7F || c == '<' || c == '>' {
			needs_angles = true
			break
		}
		if c == '(' {
			parens += 1
		} else if c == ')' {
			parens -= 1
			if parens < 0 {
				needs_angles = true
				break
			}
		}
	}
	if parens != 0 {
		needs_angles = true
	}
	if !needs_angles {
		strings.write_string(b, url)
		return
	}
	strings.write_byte(b, '<')
	for i in 0 ..< len(url) {
		c := url[i]
		if c == '\\' || c == '<' || c == '>' {
			strings.write_byte(b, '\\')
		}
		strings.write_byte(b, c)
	}
	strings.write_byte(b, '>')
}

@(private = "file")
flatten_children :: proc(ctx: ^Flatten_Ctx, parent_idx: int) {
	child := ctx.doc.blocks[parent_idx].first_child
	for child >= 0 {
		blk := ctx.doc.blocks[child]
		flatten_block(ctx, child)
		child = blk.next_sibling
	}
}

// is_standalone_image_paragraph reports whether a paragraph block contains
// solely a single .Image inline (with optional surrounding whitespace text).
@(private = "file")
is_standalone_image_paragraph :: proc(doc: ^Document, block_idx: int) -> (img_idx: int, ok: bool) {
	b := doc.blocks[block_idx]
	if b.kind != .Paragraph || b.first_inline < 0 {
		return -1, false
	}
	found := -1
	cur := b.first_inline
	for cur >= 0 {
		inl := doc.inlines[cur]
		switch inl.kind {
		case .Image:
			if found >= 0 {
				return -1, false
			}
			found = cur
		case .Text:
			if len(strings.trim_space(inl.text)) > 0 {
				return -1, false
			}
		case .Soft_Break:
		case .Hard_Break, .Code, .Emphasis, .Strong, .Strikethrough, .Link:
			return -1, false
		}
		cur = inl.next_sibling
	}
	return found, found >= 0
}

@(private = "file")
collect_inline_plain_text :: proc(doc: ^Document, first_inline: int, b: ^strings.Builder, depth: int = 0) {
	if depth > 64 {
		return
	}
	cur := first_inline
	for cur >= 0 {
		inl := doc.inlines[cur]
		switch inl.kind {
		case .Text, .Code:
			strings.write_string(b, inl.text)
		case .Soft_Break:
			strings.write_byte(b, ' ')
		case .Hard_Break:
			strings.write_byte(b, '\n')
		case .Emphasis, .Strong, .Strikethrough, .Link, .Image:
			collect_inline_plain_text(doc, inl.first_child, b, depth + 1)
		}
		cur = inl.next_sibling
	}
}

@(private = "file")
HEADING_PREFIXES := [6]string{"# ", "## ", "### ", "#### ", "##### ", "###### "}

@(private = "file")
build_block_prefix :: proc(m: ^Doc_Model, kind: Flat_Block_Kind, heading_level: u8, quote_depth: int, list_depth: int, list_ordered: bool, list_number: int, list_delimiter: u8, task_state: Task_State, is_list_first: bool) -> string {
	if quote_depth == 0 && !is_list_first {
		if kind == .Heading {
			lvl := clamp(int(heading_level), 1, 6)
			return HEADING_PREFIXES[lvl - 1]
		}
		return ""
	}
	b: strings.Builder
	strings.builder_init(&b, m.allocator)
	for _ in 0 ..< quote_depth {
		strings.write_string(&b, "> ")
	}
	if is_list_first {
		for _ in 1 ..< list_depth {
			strings.write_string(&b, "  ")
		}
		if list_ordered {
			delim := list_delimiter == ')' ? ')' : '.'
			fmt.sbprintf(&b, "%d%c ", list_number, delim)
		} else {
			delim := list_delimiter != 0 ? list_delimiter : '-'
			fmt.sbprintf(&b, "%c ", delim)
		}
		switch task_state {
		case .None:
		case .Unchecked: strings.write_string(&b, "[ ] ")
		case .Checked:   strings.write_string(&b, "[x] ")
		}
	}
	if kind == .Heading {
		lvl := clamp(int(heading_level), 1, 6)
		strings.write_string(&b, HEADING_PREFIXES[lvl - 1])
	}
	return model_take_string(m, strings.to_string(b))
}

@(private = "file")
flatten_block :: proc(ctx: ^Flatten_Ctx, block_idx: int) {
	blk := ctx.doc.blocks[block_idx]
	m := ctx.model

	switch blk.kind {
	case .Document:
		flatten_children(ctx, block_idx)

	case .Block_Quote:
		prev_q := ctx.quote_depth
		ctx.quote_depth += 1
		flatten_children(ctx, block_idx)
		ctx.quote_depth = prev_q

	case .List:
		prev_depth := ctx.list_depth
		prev_ord := ctx.list_ordered
		prev_num := ctx.list_number
		prev_tight := ctx.list_tight
		prev_delim := ctx.list_delimiter

		ctx.list_depth += 1
		ctx.list_ordered = blk.list_ordered
		ctx.list_number = blk.list_start
		ctx.list_tight = blk.list_tight
		ctx.list_delimiter = blk.list_delimiter

		item := blk.first_child
		for item >= 0 {
			iblk := ctx.doc.blocks[item]
			flatten_list_item(ctx, item)
			ctx.list_number += 1
			item = iblk.next_sibling
		}

		ctx.list_depth = prev_depth
		ctx.list_ordered = prev_ord
		ctx.list_number = prev_num
		ctx.list_tight = prev_tight
		ctx.list_delimiter = prev_delim

	case .List_Item:
		flatten_list_item(ctx, block_idx)

	case .Heading:
		emit_text_block(ctx, block_idx, .Heading, ROLE_HEADING, blk.heading_level, false)

	case .Paragraph:
		// If this paragraph is a standalone image (and not the header of a list item),
		// emit a Block_Image so it renders at full size through Dagda's image loader.
		if !ctx.pending_item {
			if img_idx, is_img := is_standalone_image_paragraph(ctx.doc, block_idx); is_img {
				inl := ctx.doc.inlines[img_idx]
				alt_b: strings.Builder
				strings.builder_init(&alt_b, m.allocator)
				collect_inline_plain_text(ctx.doc, inl.first_child, &alt_b)
				alt := model_take_string(m, strings.to_string(alt_b))
				src := model_own_string(m, inl.url)
				title := model_own_string(m, inl.title)

				key_b: strings.Builder
				strings.builder_init(&key_b, context.temp_allocator)
				defer strings.builder_destroy(&key_b)
				strings.write_string(&key_b, src)
				strings.write_byte(&key_b, 0)
				strings.write_string(&key_b, alt)
				id := alloc_content_block_id(ctx, .Block_Image, strings.to_string(key_b))

				md_b: strings.Builder
				strings.builder_init(&md_b, m.allocator)
				for _ in 0 ..< ctx.quote_depth {
					strings.write_string(&md_b, "> ")
				}
				strings.write_string(&md_b, "![")
				strings.write_string(&md_b, alt)
				strings.write_string(&md_b, "](")
				write_md_link_dest(&md_b, src)
				if len(title) > 0 {
					strings.write_string(&md_b, " \"")
					strings.write_string(&md_b, title)
					strings.write_byte(&md_b, '"')
				}
				strings.write_byte(&md_b, ')')

				append(&m.blocks, Flat_Block{
					id          = id,
					kind        = .Block_Image,
					role        = ROLE_IMAGE,
					ast_block   = block_idx,
					quote_depth = ctx.quote_depth,
					list_depth  = ctx.list_depth,
					text        = alt,
					markdown    = model_take_string(m, strings.to_string(md_b)),
					image_src   = src,
					image_alt   = alt,
					image_title = title,
				})
				return
			}
		}

		is_item := ctx.pending_item
		kind := is_item ? Flat_Block_Kind.List_Item : Flat_Block_Kind.Paragraph
		role := is_item ? ROLE_LIST_ITEM : ROLE_PARAGRAPH
		ctx.pending_item = false
		emit_text_block(ctx, block_idx, kind, role, 0, is_item)

	case .Html_Block:
		// Raw HTML block: stored verbatim as literal paragraph text, never inline-parsed.
		raw_txt := model_own_string(m, blk.raw_inline)
		id := alloc_content_block_id(ctx, .Paragraph, raw_txt)
		md_txt := raw_txt
		if ctx.quote_depth > 0 {
			mb: strings.Builder
			strings.builder_init(&mb, m.allocator)
			for _ in 0 ..< ctx.quote_depth {
				strings.write_string(&mb, "> ")
			}
			strings.write_string(&mb, raw_txt)
			md_txt = model_take_string(m, strings.to_string(mb))
		}
		append(&m.blocks, Flat_Block{
			id          = id,
			kind        = .Paragraph,
			role        = ROLE_PARAGRAPH,
			ast_block   = block_idx,
			quote_depth = ctx.quote_depth,
			list_depth  = ctx.list_depth,
			text        = raw_txt,
			markdown    = md_txt,
		})

	case .Code_Block:
		code_txt := model_own_string(m, blk.code_text)
		lang := model_own_string(m, blk.code_info)

		key_b: strings.Builder
		strings.builder_init(&key_b, context.temp_allocator)
		defer strings.builder_destroy(&key_b)
		strings.write_string(&key_b, lang)
		strings.write_byte(&key_b, 0)
		strings.write_string(&key_b, code_txt)
		id := alloc_content_block_id(ctx, .Code_Block, strings.to_string(key_b))

		md_b: strings.Builder
		strings.builder_init(&md_b, m.allocator)
		for _ in 0 ..< ctx.quote_depth {
			strings.write_string(&md_b, "> ")
		}
		strings.write_string(&md_b, "```")
		strings.write_string(&md_b, lang)
		strings.write_byte(&md_b, '\n')
		strings.write_string(&md_b, code_txt)
		strings.write_string(&md_b, "\n```")

		append(&m.blocks, Flat_Block{
			id          = id,
			kind        = .Code_Block,
			role        = ROLE_CODE,
			ast_block   = block_idx,
			quote_depth = ctx.quote_depth,
			list_depth  = ctx.list_depth,
			code_fenced = blk.code_fenced,
			code_lang   = lang,
			text        = code_txt,
			markdown    = model_take_string(m, strings.to_string(md_b)),
		})

	case .Thematic_Break:
		id := alloc_content_block_id(ctx, .Thematic_Break, "")
		append(&m.blocks, Flat_Block{
			id          = id,
			kind        = .Thematic_Break,
			role        = ROLE_THEMATIC_BREAK,
			ast_block   = block_idx,
			quote_depth = ctx.quote_depth,
			list_depth  = ctx.list_depth,
			markdown    = model_own_string(m, "---"),
		})

	case .Table:
		emit_table_block(ctx, block_idx)

	case .Table_Row, .Table_Cell:
		// Handled by emit_table_block.
	}
}

@(private = "file")
flatten_list_item :: proc(ctx: ^Flatten_Ctx, item_idx: int) {
	iblk := ctx.doc.blocks[item_idx]

	if iblk.first_child < 0 {
		// Empty list item: still emit one Flat_Block with role md.list_item.
		item_id := alloc_content_block_id(ctx, .List_Item, "")
		prefix := build_block_prefix(
			ctx.model, .List_Item, 0, ctx.quote_depth, ctx.list_depth,
			ctx.list_ordered, ctx.list_number, ctx.list_delimiter, iblk.task_state, true,
		)
		append(&ctx.model.blocks, Flat_Block{
			id              = item_id,
			kind            = .List_Item,
			role            = ROLE_LIST_ITEM,
			ast_block       = item_idx,
			quote_depth     = ctx.quote_depth,
			list_depth      = ctx.list_depth,
			list_ordered    = ctx.list_ordered,
			list_number     = ctx.list_number,
			list_tight      = ctx.list_tight,
			list_delimiter  = ctx.list_delimiter,
			task_state      = iblk.task_state,
			text            = "",
			markdown        = prefix,
			md_block_prefix = prefix,
		})
		return
	}

	prev_pending := ctx.pending_item
	prev_task := ctx.pending_task

	ctx.pending_item = true
	ctx.pending_task = iblk.task_state

	child := iblk.first_child
	first := true
	for child >= 0 {
		cblk := ctx.doc.blocks[child]
		if first && cblk.kind != .Paragraph {
			// List item starts with a non-paragraph (e.g. code block or nested list).
			ctx.pending_item = false
		}
		flatten_block(ctx, child)
		ctx.pending_item = false
		first = false
		child = cblk.next_sibling
	}

	ctx.pending_item = prev_pending
	ctx.pending_task = prev_task
}

// Inline_Accum collects plain text, Text_Style_Spans, Link_Refs, Inline_Image_Refs,
// and Markdown pieces for one leaf text element (Heading, Paragraph, List_Item, or Table_Cell).
@(private = "file")
Inline_Accum :: struct {
	doc:        ^Document,
	model:      ^Doc_Model,
	theme:      Theme,
	owner_id:   dagda.Object_Id,
	plain:      strings.Builder,
	md:         strings.Builder,
	link_count: u32,
}

@(private = "file")
emit_inlines_rec :: proc(acc: ^Inline_Accum, first_inline: int, depth: int = 0) {
	if depth > 64 {
		return
	}
	m := acc.model
	t := acc.theme
	cur := first_inline
	for cur >= 0 {
		inl := acc.doc.inlines[cur]
		switch inl.kind {
		case .Text:
			strings.write_string(&acc.plain, inl.text)
			strings.write_string(&acc.md, inl.text)

		case .Soft_Break:
			strings.write_byte(&acc.plain, ' ')
			strings.write_byte(&acc.md, ' ')

		case .Hard_Break:
			strings.write_byte(&acc.plain, '\n')
			strings.write_string(&acc.md, "  \n")

		case .Code:
			start := strings.builder_len(acc.plain)
			strings.write_string(&acc.plain, inl.text)
			end := strings.builder_len(acc.plain)
			if end > start {
				append(&m.spans, dagda.Text_Style_Span{
					start = start,
					end   = end,
					style = {
						font_family = t.code_font_family,
						color       = t.inline_code_color,
						background  = t.inline_code_bg,
					},
				})
				append(&m.pieces, Inline_Markdown_Piece{
					plain_start = start,
					plain_end   = end,
					md_prefix   = "`",
					md_suffix   = "`",
				})
			}
			// Fence with double backticks if code contains backtick.
			if strings.index_byte(inl.text, '`') >= 0 {
				strings.write_string(&acc.md, "`` ")
				strings.write_string(&acc.md, inl.text)
				strings.write_string(&acc.md, " ``")
			} else {
				strings.write_byte(&acc.md, '`')
				strings.write_string(&acc.md, inl.text)
				strings.write_byte(&acc.md, '`')
			}

		case .Emphasis:
			start := strings.builder_len(acc.plain)
			strings.write_byte(&acc.md, '*')
			emit_inlines_rec(acc, inl.first_child, depth + 1)
			strings.write_byte(&acc.md, '*')
			end := strings.builder_len(acc.plain)
			if end > start {
				append(&m.spans, dagda.Text_Style_Span{
					start = start,
					end   = end,
					style = {italic = true},
				})
				append(&m.pieces, Inline_Markdown_Piece{
					plain_start = start,
					plain_end   = end,
					md_prefix   = "*",
					md_suffix   = "*",
				})
			}

		case .Strong:
			start := strings.builder_len(acc.plain)
			strings.write_string(&acc.md, "**")
			emit_inlines_rec(acc, inl.first_child, depth + 1)
			strings.write_string(&acc.md, "**")
			end := strings.builder_len(acc.plain)
			if end > start {
				append(&m.spans, dagda.Text_Style_Span{
					start = start,
					end   = end,
					style = {bold = true},
				})
				append(&m.pieces, Inline_Markdown_Piece{
					plain_start = start,
					plain_end   = end,
					md_prefix   = "**",
					md_suffix   = "**",
				})
			}

		case .Strikethrough:
			start := strings.builder_len(acc.plain)
			strings.write_string(&acc.md, "~~")
			emit_inlines_rec(acc, inl.first_child, depth + 1)
			strings.write_string(&acc.md, "~~")
			end := strings.builder_len(acc.plain)
			if end > start {
				append(&m.spans, dagda.Text_Style_Span{
					start = start,
					end   = end,
					style = {strikethrough = true, color = t.strikethrough_color},
				})
				append(&m.pieces, Inline_Markdown_Piece{
					plain_start = start,
					plain_end   = end,
					md_prefix   = "~~",
					md_suffix   = "~~",
				})
			}

		case .Link:
			start := strings.builder_len(acc.plain)
			strings.write_byte(&acc.md, '[')
			emit_inlines_rec(acc, inl.first_child, depth + 1)
			strings.write_string(&acc.md, "](")
			write_md_link_dest(&acc.md, inl.url)
			if len(inl.title) > 0 {
				strings.write_string(&acc.md, " \"")
				strings.write_string(&acc.md, inl.title)
				strings.write_byte(&acc.md, '"')
			}
			strings.write_byte(&acc.md, ')')
			end := strings.builder_len(acc.plain)
			if end > start {
				aid := link_action_id(acc.owner_id, acc.link_count)
				acc.link_count += 1
				url_owned := model_own_string(m, inl.url)
				title_owned := model_own_string(m, inl.title)
				plain_now := strings.to_string(acc.plain)
				ltext := model_own_string(m, plain_now[start:end])

				append(&m.links, Link_Ref{
					owner_id  = acc.owner_id,
					action_id = aid,
					role      = ROLE_LINK,
					start     = start,
					end       = end,
					url       = url_owned,
					title     = title_owned,
					text      = ltext,
				})

				suf_b: strings.Builder
				strings.builder_init(&suf_b, m.allocator)
				strings.write_string(&suf_b, "](")
				write_md_link_dest(&suf_b, url_owned)
				if len(title_owned) > 0 {
					strings.write_string(&suf_b, " \"")
					strings.write_string(&suf_b, title_owned)
					strings.write_byte(&suf_b, '"')
				}
				strings.write_byte(&suf_b, ')')
				append(&m.pieces, Inline_Markdown_Piece{
					plain_start = start,
					plain_end   = end,
					md_prefix   = "[",
					md_suffix   = model_take_string(m, strings.to_string(suf_b)),
				})
			}

		case .Image:
			alt_b: strings.Builder
			strings.builder_init(&alt_b, m.allocator)
			collect_inline_plain_text(acc.doc, inl.first_child, &alt_b)
			alt := model_take_string(m, strings.to_string(alt_b))
			src := model_own_string(m, inl.url)
			title := model_own_string(m, inl.title)

			start := strings.builder_len(acc.plain)
			strings.write_string(&acc.plain, "\uFFFC")
			end := strings.builder_len(acc.plain)

			append(&m.inline_images, Inline_Image_Ref{
				owner_id = acc.owner_id,
				start    = start,
				end      = end,
				src      = src,
				alt      = alt,
				title    = title,
			})

			img_md_b: strings.Builder
			strings.builder_init(&img_md_b, m.allocator)
			strings.write_string(&img_md_b, "![")
			strings.write_string(&img_md_b, alt)
			strings.write_string(&img_md_b, "](")
			write_md_link_dest(&img_md_b, src)
			if len(title) > 0 {
				strings.write_string(&img_md_b, " \"")
				strings.write_string(&img_md_b, title)
				strings.write_byte(&img_md_b, '"')
			}
			strings.write_byte(&img_md_b, ')')
			img_md := model_take_string(m, strings.to_string(img_md_b))
			strings.write_string(&acc.md, img_md)
			append(&m.pieces, Inline_Markdown_Piece{
				plain_start = start,
				plain_end   = end,
				is_image    = true,
				image_md    = img_md,
			})
		}
		cur = inl.next_sibling
	}
}

// sanitize_text_ranges validates spans, links, and inline images in O(len(text) + num_ranges):
// validates UTF-8 once and precomputes grapheme boundaries in a single forward pass.
@(private = "file")
sanitize_text_ranges :: proc(m: ^Doc_Model, text: string, span_start, link_start, img_start: int) {
	if len(m.spans) == span_start && len(m.links) == link_start && len(m.inline_images) == img_start {
		return
	}
	if !utf8.valid_string(text) {
		resize(&m.spans, span_start)
		resize(&m.links, link_start)
		resize(&m.inline_images, img_start)
		return
	}

	n := len(text)
	// Fast path: pure ASCII without '\r' has a grapheme boundary at every byte index.
	ascii_no_cr := true
	for i in 0 ..< n {
		c := text[i]
		if c >= 0x80 || c == '\r' {
			ascii_no_cr = false
			break
		}
	}

	boundaries: []bool
	if !ascii_no_cr {
		boundaries = make([]bool, n + 1, context.temp_allocator)
		boundaries[0] = true
		boundaries[n] = true
		it := utf8.decode_grapheme_iterator_make(text)
		for {
			_, g, ok := utf8.decode_grapheme_iterate(&it)
			if !ok {
				break
			}
			if g.byte_index >= 0 && g.byte_index <= n {
				boundaries[g.byte_index] = true
			}
		}
	}
	defer if len(boundaries) > 0 { delete(boundaries, context.temp_allocator) }

	is_boundary :: proc(ascii: bool, bounds: []bool, n, pos: int) -> bool {
		if pos < 0 || pos > n {
			return false
		}
		if ascii {
			return true
		}
		return bounds[pos]
	}

	// Filter spans that split a grapheme cluster or carry no valid style field.
	w := span_start
	for i in span_start ..< len(m.spans) {
		sp := m.spans[i]
		if sp.start >= 0 && sp.start < sp.end && sp.end <= n &&
		   is_boundary(ascii_no_cr, boundaries, n, sp.start) &&
		   is_boundary(ascii_no_cr, boundaries, n, sp.end) &&
		   dagda.text_style_is_set(dagda.text_style_sanitize(sp.style)) {
			m.spans[w] = sp
			w += 1
		}
	}
	resize(&m.spans, w)

	// Filter links that split a grapheme boundary or are empty.
	lw := link_start
	for i in link_start ..< len(m.links) {
		lk := m.links[i]
		if lk.start >= 0 && lk.start < lk.end && lk.end <= n &&
		   is_boundary(ascii_no_cr, boundaries, n, lk.start) &&
		   is_boundary(ascii_no_cr, boundaries, n, lk.end) {
			m.links[lw] = lk
			lw += 1
		}
	}
	resize(&m.links, lw)

	// Filter inline images that split a grapheme boundary or cross newlines.
	iw := img_start
	for i in img_start ..< len(m.inline_images) {
		im := m.inline_images[i]
		valid := im.start >= 0 && im.start < im.end && im.end <= n &&
		         is_boundary(ascii_no_cr, boundaries, n, im.start) &&
		         is_boundary(ascii_no_cr, boundaries, n, im.end)
		if valid {
			for k in im.start ..< im.end {
				if text[k] == '\n' || text[k] == '\r' {
					valid = false
					break
				}
			}
		}
		if valid {
			m.inline_images[iw] = im
			iw += 1
		}
	}
	resize(&m.inline_images, iw)
}

@(private = "file")
emit_text_block :: proc(
	ctx: ^Flatten_Ctx,
	block_idx: int,
	kind: Flat_Block_Kind,
	role: string,
	heading_level: u8,
	is_list_item: bool,
) {
	m := ctx.model
	span_start := len(m.spans)
	link_start := len(m.links)
	img_start := len(m.inline_images)
	piece_start := len(m.pieces)

	// Headings start with an explicit base bold span so inner spans inherit bold.
	base_bold_idx := -1
	if kind == .Heading {
		base_bold_idx = len(m.spans)
		append(&m.spans, dagda.Text_Style_Span{
			start = 0,
			end   = 0,
			style = {bold = true},
		})
	}

	task := is_list_item ? ctx.pending_task : Task_State.None
	prefix := build_block_prefix(
		m, kind, heading_level, ctx.quote_depth, ctx.list_depth,
		ctx.list_ordered, ctx.list_number, ctx.list_delimiter, task, is_list_item,
	)

	first_inl := ctx.doc.blocks[block_idx].first_inline
	plain_txt: string
	md_txt: string
	if first_inl >= 0 && ctx.doc.inlines[first_inl].kind == .Text && ctx.doc.inlines[first_inl].next_sibling < 0 {
		plain_txt = model_own_string(m, ctx.doc.inlines[first_inl].text)
		if len(prefix) == 0 {
			md_txt = plain_txt
		} else {
			mb: strings.Builder
			strings.builder_init_len_cap(&mb, 0, len(prefix) + len(plain_txt), m.allocator)
			strings.write_string(&mb, prefix)
			strings.write_string(&mb, plain_txt)
			md_txt = model_take_string(m, strings.to_string(mb))
		}
	} else {
		acc := Inline_Accum{
			doc      = ctx.doc,
			model    = m,
			theme    = ctx.theme,
			owner_id = 0,
		}
		strings.builder_init(&acc.plain, m.allocator)
		strings.builder_init(&acc.md, m.allocator)
		strings.write_string(&acc.md, prefix)
		emit_inlines_rec(&acc, first_inl)
		plain_txt = model_take_string(m, strings.to_string(acc.plain))
		md_txt = model_take_string(m, strings.to_string(acc.md))
	}

	// Derive content-based stable ID from block kind and plain text (or heading slug).
	id := alloc_content_block_id(ctx, kind, plain_txt)

	if base_bold_idx >= 0 {
		if len(plain_txt) > 0 {
			m.spans[base_bold_idx].end = len(plain_txt)
		} else {
			ordered_remove(&m.spans, base_bold_idx)
		}
	}
	sanitize_text_ranges(m, plain_txt, span_start, link_start, img_start)

	// Patch owner_id and action_id now that content-derived block ID is known.
	for i in link_start ..< len(m.links) {
		m.links[i].owner_id = id
		m.links[i].action_id = link_action_id(id, u32(i - link_start))
	}
	for i in img_start ..< len(m.inline_images) {
		m.inline_images[i].owner_id = id
	}

	append(&m.blocks, Flat_Block{
		id              = id,
		kind            = kind,
		role            = role,
		ast_block       = block_idx,
		heading_level   = heading_level,
		quote_depth     = ctx.quote_depth,
		list_depth      = ctx.list_depth,
		list_ordered    = ctx.list_ordered,
		list_number     = ctx.list_number,
		list_tight      = ctx.list_tight,
		list_delimiter  = ctx.list_delimiter,
		task_state      = task,
		text            = plain_txt,
		markdown        = md_txt,
		md_block_prefix = prefix,
		span_start      = span_start,
		span_count      = len(m.spans) - span_start,
		link_start      = link_start,
		link_count      = len(m.links) - link_start,
		img_start       = img_start,
		img_count       = len(m.inline_images) - img_start,
		piece_start     = piece_start,
		piece_count     = len(m.pieces) - piece_start,
	})
}

@(private = "file")
emit_table_block :: proc(ctx: ^Flatten_Ctx, block_idx: int) {
	m := ctx.model
	aligns := table_alignments(ctx.doc, block_idx)
	col_count := len(aligns)
	if col_count == 0 {
		return
	}

	align_start := len(m.table_aligns)
	for al in aligns {
		append(&m.table_aligns, al)
	}
	row_start := len(m.table_rows)
	cells_base := len(m.table_cells)

	md_b: strings.Builder
	strings.builder_init(&md_b, m.allocator)
	plain_b: strings.Builder
	strings.builder_init(&plain_b, m.allocator)

	row_idx := ctx.doc.blocks[block_idx].first_child
	r_ord: u32 = 0
	for row_idx >= 0 {
		rblk := ctx.doc.blocks[row_idx]
		cell_start := len(m.table_cells)
		if r_ord > 0 {
			strings.write_byte(&plain_b, '\n')
			strings.write_byte(&md_b, '\n')
		}
		strings.write_byte(&md_b, '|')

		cell_idx := rblk.first_child
		c_ord: u32 = 0
		for cell_idx >= 0 && int(c_ord) < col_count {
			cblk := ctx.doc.blocks[cell_idx]

			sp_s := len(m.spans)
			lk_s := len(m.links)
			im_s := len(m.inline_images)
			pc_s := len(m.pieces)

			bold_idx := -1
			if rblk.table_header {
				bold_idx = len(m.spans)
				append(&m.spans, dagda.Text_Style_Span{start = 0, end = 0, style = {bold = true}})
			}

			acc := Inline_Accum{
				doc      = ctx.doc,
				model    = m,
				theme    = ctx.theme,
				owner_id = 0,
			}
			strings.builder_init(&acc.plain, m.allocator)
			strings.builder_init(&acc.md, m.allocator)
			emit_inlines_rec(&acc, cblk.first_inline)
			ctxt := model_take_string(m, strings.to_string(acc.plain))
			cmd := model_take_string(m, strings.to_string(acc.md))

			if bold_idx >= 0 {
				if len(ctxt) > 0 {
					m.spans[bold_idx].end = len(ctxt)
				} else {
					ordered_remove(&m.spans, bold_idx)
				}
			}
			sanitize_text_ranges(m, ctxt, sp_s, lk_s, im_s)

			if c_ord > 0 {
				strings.write_byte(&plain_b, '\t')
			}
			strings.write_string(&plain_b, ctxt)
			strings.write_byte(&md_b, ' ')
			strings.write_string(&md_b, cmd)
			strings.write_string(&md_b, " |")

			append(&m.table_cells, Flat_Table_Cell{
				id          = 0,
				table_id    = 0,
				row         = r_ord,
				col         = c_ord,
				is_header   = rblk.table_header,
				align       = cblk.cell_align,
				text        = ctxt,
				markdown    = cmd,
				span_start  = sp_s,
				span_count  = len(m.spans) - sp_s,
				link_start  = lk_s,
				link_count  = len(m.links) - lk_s,
				img_start   = im_s,
				img_count   = len(m.inline_images) - im_s,
				piece_start = pc_s,
				piece_count = len(m.pieces) - pc_s,
			})
			c_ord += 1
			cell_idx = cblk.next_sibling
		}

		append(&m.table_rows, Flat_Table_Row{
			is_header  = rblk.table_header,
			cell_start = cell_start,
			cell_count = len(m.table_cells) - cell_start,
		})

		// After header row, emit Markdown alignment delimiter row.
		if rblk.table_header {
			strings.write_string(&md_b, "\n|")
			for al in aligns {
				switch al {
				case .None:   strings.write_string(&md_b, " --- |")
				case .Left:   strings.write_string(&md_b, " :--- |")
				case .Center: strings.write_string(&md_b, " :---: |")
				case .Right:  strings.write_string(&md_b, " ---: |")
				}
			}
		}

		r_ord += 1
		row_idx = rblk.next_sibling
	}

	table_plain := model_take_string(m, strings.to_string(plain_b))
	table_md := model_take_string(m, strings.to_string(md_b))
	table_id := alloc_content_block_id(ctx, .Table, table_plain)

	// Patch table_id, cell IDs, and per-cell link/image IDs now that table_id is known.
	for ci in cells_base ..< len(m.table_cells) {
		cell := &m.table_cells[ci]
		cid := table_cell_id(table_id, cell.row, cell.col)
		cell.table_id = table_id
		cell.id = cid
		for li in 0 ..< cell.link_count {
			idx := cell.link_start + li
			m.links[idx].owner_id = cid
			m.links[idx].action_id = link_action_id(cid, u32(li))
		}
		for ii in 0 ..< cell.img_count {
			m.inline_images[cell.img_start + ii].owner_id = cid
		}
	}

	append(&m.blocks, Flat_Block{
		id                = table_id,
		kind              = .Table,
		role              = ROLE_TABLE,
		ast_block         = block_idx,
		quote_depth       = ctx.quote_depth,
		list_depth        = ctx.list_depth,
		text              = table_plain,
		markdown          = table_md,
		table_cols        = col_count,
		table_row_start   = row_start,
		table_row_count   = len(m.table_rows) - row_start,
		table_align_start = align_start,
	})
}

// --- Lookup & slice helpers on Doc_Model -------------------------------------

block_spans :: proc(m: ^Doc_Model, blk: Flat_Block) -> []dagda.Text_Style_Span {
	if blk.span_count <= 0 { return nil }
	return m.spans[blk.span_start:blk.span_start + blk.span_count]
}

block_links :: proc(m: ^Doc_Model, blk: Flat_Block) -> []Link_Ref {
	if blk.link_count <= 0 { return nil }
	return m.links[blk.link_start:blk.link_start + blk.link_count]
}

block_inline_images :: proc(m: ^Doc_Model, blk: Flat_Block) -> []Inline_Image_Ref {
	if blk.img_count <= 0 { return nil }
	return m.inline_images[blk.img_start:blk.img_start + blk.img_count]
}

cell_spans :: proc(m: ^Doc_Model, c: Flat_Table_Cell) -> []dagda.Text_Style_Span {
	if c.span_count <= 0 { return nil }
	return m.spans[c.span_start:c.span_start + c.span_count]
}

cell_links :: proc(m: ^Doc_Model, c: Flat_Table_Cell) -> []Link_Ref {
	if c.link_count <= 0 { return nil }
	return m.links[c.link_start:c.link_start + c.link_count]
}

cell_inline_images :: proc(m: ^Doc_Model, c: Flat_Table_Cell) -> []Inline_Image_Ref {
	if c.img_count <= 0 { return nil }
	return m.inline_images[c.img_start:c.img_start + c.img_count]
}

find_link_by_action_id :: proc(m: ^Doc_Model, action_id: dagda.Object_Id) -> (ref: Link_Ref, ok: bool) {
	if m == nil {
		return {}, false
	}
	if idx, found := m.link_action_map[action_id]; found && idx >= 0 && idx < len(m.links) {
		return m.links[idx], true
	}
	return {}, false
}

find_block_by_id :: proc(m: ^Doc_Model, id: dagda.Object_Id) -> (idx: int, ok: bool) {
	if m == nil {
		return -1, false
	}
	if i, found := m.block_id_map[id]; found && i >= 0 && i < len(m.blocks) {
		return i, true
	}
	return -1, false
}

find_table_cell_by_id :: proc(m: ^Doc_Model, id: dagda.Object_Id) -> (cell_idx: int, ok: bool) {
	if m == nil {
		return -1, false
	}
	if i, found := m.cell_id_map[id]; found && i >= 0 && i < len(m.table_cells) {
		return i, true
	}
	return -1, false
}

find_selectable_item_by_id :: proc(m: ^Doc_Model, id: dagda.Object_Id) -> (idx: int, ok: bool) {
	if m == nil {
		return -1, false
	}
	if i, found := m.selectable_id_map[id]; found && i >= 0 && i < len(m.selectable_items) {
		return i, true
	}
	return -1, false
}

// --- Plain text & Markdown copy extraction -----------------------------------

Selection_Slice :: struct {
	id:    dagda.Object_Id,
	start: int,
	end:   int,
}

// reconstruct_inline_md reconstructs Markdown for UTF-8 byte slice [lo, hi) of
// plain_text using recorded Inline_Markdown_Pieces.
@(private = "file")
reconstruct_inline_md :: proc(plain_text: string, pieces: []Inline_Markdown_Piece, lo, hi: int, b: ^strings.Builder) {
	s := clamp(lo, 0, len(plain_text))
	e := clamp(hi, s, len(plain_text))
	if s >= e {
		return
	}

	// Collect pieces that overlap [s, e), split into atomic images and wrappers.
	// Emit byte-by-byte boundaries cleanly using open/close events at exact
	// clamped endpoints.
	pos := s
	for pos < e {
		// Emit prefixes of non-image pieces starting at pos (outermost first = larger range first).
		for p in pieces {
			if p.is_image {
				continue
			}
			ps := max(p.plain_start, s)
			pe := min(p.plain_end, e)
			if ps < pe && ps == pos {
				strings.write_string(b, p.md_prefix)
			}
		}

		// Check if pos is an inline image placeholder.
		handled_img := false
		for p in pieces {
			if p.is_image && p.plain_start == pos && p.plain_end <= e {
				strings.write_string(b, p.image_md)
				pos = p.plain_end
				handled_img = true
				break
			}
		}
		if !handled_img {
			// Advance to next boundary (start or end of any piece inside (pos, e]).
			next := e
			for p in pieces {
				ps := max(p.plain_start, s)
				pe := min(p.plain_end, e)
				if ps > pos && ps < next {
					next = ps
				}
				if pe > pos && pe < next {
					next = pe
				}
			}
			strings.write_string(b, plain_text[pos:next])
			pos = next
		}

		// Emit suffixes of non-image pieces ending at pos (innermost first = reverse order).
		for k := len(pieces) - 1; k >= 0; k -= 1 {
			p := pieces[k]
			if p.is_image {
				continue
			}
			ps := max(p.plain_start, s)
			pe := min(p.plain_end, e)
			if ps < pe && pe == pos {
				strings.write_string(b, p.md_suffix)
			}
		}
	}
}

// copy_selection_markdown formats the selected ranges of Doc_Model as Markdown
// source (preserving headings, emphasis, links, inline code, fenced code blocks,
// lists, task checkboxes, block quotes, and tables). Caller owns the returned
// string (free with delete).
copy_selection_markdown :: proc(m: ^Doc_Model, ranges: []Selection_Slice, allocator := context.allocator) -> (text: string, ok: bool) {
	if m == nil || len(ranges) == 0 {
		return "", false
	}
	b: strings.Builder
	strings.builder_init(&b, allocator)
	wrote := false
	in_table_id: dagda.Object_Id = 0
	in_table_row: u32 = max(u32)
	prev_was_header_row := false
	prev_table_id: dagda.Object_Id = 0

	close_table_row :: proc(m: ^Doc_Model, b: ^strings.Builder, in_table_id: ^dagda.Object_Id, in_table_row: ^u32, prev_was_header_row: ^bool, prev_table_id: ^dagda.Object_Id, next_is_same_table: bool) {
		if in_table_id^ == 0 {
			return
		}
		if prev_was_header_row^ && next_is_same_table {
			if bi, found := find_block_by_id(m, in_table_id^); found {
				tbl := m.blocks[bi]
				aligns := m.table_aligns[tbl.table_align_start:tbl.table_align_start + tbl.table_cols]
				strings.write_string(b, "\n|")
				for al in aligns {
					switch al {
					case .None:   strings.write_string(b, " --- |")
					case .Left:   strings.write_string(b, " :--- |")
					case .Center: strings.write_string(b, " :---: |")
					case .Right:  strings.write_string(b, " ---: |")
					}
				}
			}
		}
		prev_table_id^ = in_table_id^
		in_table_id^ = 0
		in_table_row^ = max(u32)
		prev_was_header_row^ = false
	}

	prev_tight_list := false

	for r in ranges {
		if bidx, found := find_block_by_id(m, r.id); found {
			close_table_row(m, &b, &in_table_id, &in_table_row, &prev_was_header_row, &prev_table_id, false)
			blk := m.blocks[bidx]
			lo := clamp(r.start, 0, len(blk.text))
			hi := clamp(r.end, lo, len(blk.text))
			if lo >= hi && len(blk.text) > 0 {
				continue
			}
			if wrote {
				if prev_tight_list && blk.kind == .List_Item && blk.list_tight {
					strings.write_byte(&b, '\n')
				} else {
					strings.write_string(&b, "\n\n")
				}
			}
			wrote = true
			prev_tight_list = blk.kind == .List_Item && blk.list_tight

			full := lo == 0 && hi == len(blk.text)
			if full {
				strings.write_string(&b, blk.markdown)
			} else if blk.kind == .Code_Block {
				strings.write_string(&b, "```")
				strings.write_string(&b, blk.code_lang)
				strings.write_byte(&b, '\n')
				strings.write_string(&b, blk.text[lo:hi])
				strings.write_string(&b, "\n```")
			} else {
				if lo == 0 && len(blk.md_block_prefix) > 0 {
					strings.write_string(&b, blk.md_block_prefix)
				}
				pcs := blk.piece_count > 0 ? m.pieces[blk.piece_start:blk.piece_start + blk.piece_count] : nil
				reconstruct_inline_md(blk.text, pcs, lo, hi, &b)
			}
			continue
		}

		if cidx, found := find_table_cell_by_id(m, r.id); found {
			cell := m.table_cells[cidx]
			lo := clamp(r.start, 0, len(cell.text))
			hi := clamp(r.end, lo, len(cell.text))
			if lo >= hi && len(cell.text) > 0 {
				continue
			}

			same_row := in_table_id == cell.table_id && in_table_row == cell.row
			if !same_row {
				same_tbl := in_table_id == cell.table_id
				close_table_row(m, &b, &in_table_id, &in_table_row, &prev_was_header_row, &prev_table_id, same_tbl)
				if wrote {
					if same_tbl || prev_table_id == cell.table_id {
						strings.write_byte(&b, '\n')
					} else {
						strings.write_string(&b, "\n\n")
					}
				}
				strings.write_byte(&b, '|')
				in_table_id = cell.table_id
				in_table_row = cell.row
				prev_was_header_row = cell.is_header
				wrote = true
				prev_tight_list = false
			}

			strings.write_byte(&b, ' ')
			if lo == 0 && hi == len(cell.text) {
				strings.write_string(&b, cell.markdown)
			} else {
				pcs := cell.piece_count > 0 ? m.pieces[cell.piece_start:cell.piece_start + cell.piece_count] : nil
				reconstruct_inline_md(cell.text, pcs, lo, hi, &b)
			}
			strings.write_string(&b, " |")
		}
	}

	if !wrote {
		strings.builder_destroy(&b)
		return "", false
	}
	return strings.to_string(b), true
}

// Document-level selection model independent of viewport materialization.
Doc_Pos :: struct {
	id:     dagda.Object_Id,
	offset: int,
}

Doc_Selection :: struct {
	active: bool,
	anchor: Doc_Pos,
	focus:  Doc_Pos,
}

// doc_select_all returns a Doc_Selection spanning every selectable block and
// table cell in the document in reading order.
doc_select_all :: proc(m: ^Doc_Model) -> Doc_Selection {
	if m == nil || len(m.selectable_items) == 0 {
		return {}
	}
	first := m.selectable_items[0]
	last := m.selectable_items[len(m.selectable_items) - 1]
	return Doc_Selection{
		active = true,
		anchor = {id = first.id, offset = 0},
		focus  = {id = last.id, offset = len(last.text)},
	}
}

// doc_selection_ranges expands a document-level Doc_Selection into per-item
// Selection_Slices in reading order across the full document (including
// unmaterialized blocks and table rows).
doc_selection_ranges :: proc(m: ^Doc_Model, sel: Doc_Selection, out: ^[dynamic]Selection_Slice) -> bool {
	if out != nil {
		clear(out)
	}
	if m == nil || out == nil || !sel.active {
		return false
	}
	ia, oka := find_selectable_item_by_id(m, sel.anchor.id)
	if_, okf := find_selectable_item_by_id(m, sel.focus.id)
	if !oka || !okf {
		return false
	}
	lo_idx, hi_idx: int
	lo_off, hi_off: int
	if ia < if_ || (ia == if_ && sel.anchor.offset <= sel.focus.offset) {
		lo_idx, hi_idx = ia, if_
		lo_off, hi_off = sel.anchor.offset, sel.focus.offset
	} else {
		lo_idx, hi_idx = if_, ia
		lo_off, hi_off = sel.focus.offset, sel.anchor.offset
	}
	if lo_idx == hi_idx && lo_off >= hi_off {
		return false
	}
	for idx in lo_idx ..= hi_idx {
		it := m.selectable_items[idx]
		n := len(it.text)
		s, e: int
		switch {
		case idx == lo_idx && idx == hi_idx:
			s = clamp(lo_off, 0, n)
			e = clamp(hi_off, s, n)
		case idx == lo_idx:
			s = clamp(lo_off, 0, n)
			e = n
		case idx == hi_idx:
			s = 0
			e = clamp(hi_off, 0, n)
		case:
			s = 0
			e = n
		}
		append(out, Selection_Slice{id = it.id, start = s, end = e})
	}
	return len(out^) > 0
}

// doc_selection_plain formats a document-level selection as plain text across
// the full document, regardless of which blocks are currently materialized.
doc_selection_plain :: proc(m: ^Doc_Model, sel: Doc_Selection, allocator := context.allocator) -> (text: string, ok: bool) {
	ranges := make([dynamic]Selection_Slice, 0, 16, context.temp_allocator)
	defer delete(ranges)
	if !doc_selection_ranges(m, sel, &ranges) {
		return "", false
	}
	return copy_selection_plain(m, ranges[:], allocator)
}

// doc_selection_markdown formats a document-level selection as canonical
// Markdown source across the full document, regardless of materialization.
doc_selection_markdown :: proc(m: ^Doc_Model, sel: Doc_Selection, allocator := context.allocator) -> (text: string, ok: bool) {
	ranges := make([dynamic]Selection_Slice, 0, 16, context.temp_allocator)
	defer delete(ranges)
	if !doc_selection_ranges(m, sel, &ranges) {
		return "", false
	}
	return copy_selection_markdown(m, ranges[:], allocator)
}

// copy_selection_plain formats the selected ranges of Doc_Model as plain text,
// matching Dagda's default cross-label plain-text copy. Caller owns the result.
copy_selection_plain :: proc(m: ^Doc_Model, ranges: []Selection_Slice, allocator := context.allocator) -> (text: string, ok: bool) {
	if m == nil || len(ranges) == 0 {
		return "", false
	}
	b: strings.Builder
	strings.builder_init(&b, allocator)
	first := true
	for r in ranges {
		src_txt: string
		found := false
		if bidx, ok_b := find_block_by_id(m, r.id); ok_b {
			src_txt = m.blocks[bidx].text
			found = true
		} else if cidx, ok_c := find_table_cell_by_id(m, r.id); ok_c {
			src_txt = m.table_cells[cidx].text
			found = true
		}
		if !found {
			continue
		}
		lo := clamp(r.start, 0, len(src_txt))
		hi := clamp(r.end, lo, len(src_txt))
		if !first {
			strings.write_byte(&b, '\n')
		}
		first = false
		if lo < hi {
			strings.write_string(&b, src_txt[lo:hi])
		}
	}
	if first {
		strings.builder_destroy(&b)
		return "", false
	}
	return strings.to_string(b), true
}
