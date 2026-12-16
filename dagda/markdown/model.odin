package markdown

import "core:fmt"
import "core:mem"
import "core:strings"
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

// Doc_Model is the flattened, virtualizable representation of a parsed Document
// styled with Theme tokens. Release with doc_model_destroy.
Doc_Model :: struct {
	allocator:     mem.Allocator,
	doc_id:        dagda.Object_Id,
	blocks:        [dynamic]Flat_Block,
	spans:         [dynamic]dagda.Text_Style_Span,
	links:         [dynamic]Link_Ref,
	inline_images: [dynamic]Inline_Image_Ref,
	pieces:        [dynamic]Inline_Markdown_Piece,
	table_rows:    [dynamic]Flat_Table_Row,
	table_cells:   [dynamic]Flat_Table_Cell,
	table_aligns:  [dynamic]Table_Align,
	owned_strings: [dynamic]string,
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

// build_model flattens doc into a Doc_Model with path-derived stable IDs,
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

	if doc == nil || len(doc.blocks) == 0 {
		return m
	}

	path := make([dynamic]u32, 0, 16, context.temp_allocator)
	defer delete(path)

	ctx := Flatten_Ctx{
		doc   = doc,
		model = &m,
		theme = theme,
		path  = &path,
	}
	flatten_children(&ctx, doc.root)
	return m
}

@(private = "file")
Flatten_Ctx :: struct {
	doc:            ^Document,
	model:          ^Doc_Model,
	theme:          Theme,
	path:           ^[dynamic]u32,
	quote_depth:    int,
	list_depth:     int,
	list_ordered:   bool,
	list_number:    int,
	list_tight:     bool,
	list_delimiter: u8,
	pending_item:   bool,
	pending_task:   Task_State,
	pending_item_id: dagda.Object_Id,
}

@(private = "file")
flatten_children :: proc(ctx: ^Flatten_Ctx, parent_idx: int) {
	child := ctx.doc.blocks[parent_idx].first_child
	for child >= 0 {
		blk := ctx.doc.blocks[child]
		append(ctx.path, blk.child_index)
		flatten_block(ctx, child)
		pop(ctx.path)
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
build_block_prefix :: proc(m: ^Doc_Model, kind: Flat_Block_Kind, heading_level: u8, quote_depth: int, list_depth: int, list_ordered: bool, list_number: int, list_delimiter: u8, task_state: Task_State, is_list_first: bool) -> string {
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
		for _ in 0 ..< lvl {
			strings.write_byte(&b, '#')
		}
		strings.write_byte(&b, ' ')
	}
	return model_take_string(m, strings.to_string(b))
}

@(private = "file")
flatten_block :: proc(ctx: ^Flatten_Ctx, block_idx: int) {
	blk := ctx.doc.blocks[block_idx]
	m := ctx.model
	id := block_id(m.doc_id, ctx.path[:])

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
			append(ctx.path, iblk.child_index)
			flatten_list_item(ctx, item)
			pop(ctx.path)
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
		emit_text_block(ctx, block_idx, id, .Heading, ROLE_HEADING, blk.heading_level, false)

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

				md_b: strings.Builder
				strings.builder_init(&md_b, m.allocator)
				for _ in 0 ..< ctx.quote_depth {
					strings.write_string(&md_b, "> ")
				}
				strings.write_string(&md_b, "![")
				strings.write_string(&md_b, alt)
				strings.write_string(&md_b, "](")
				strings.write_string(&md_b, src)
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
		use_id := is_item ? ctx.pending_item_id : id
		kind := is_item ? Flat_Block_Kind.List_Item : Flat_Block_Kind.Paragraph
		role := is_item ? ROLE_LIST_ITEM : ROLE_PARAGRAPH
		ctx.pending_item = false
		emit_text_block(ctx, block_idx, use_id, kind, role, 0, is_item)

	case .Code_Block:
		code_txt := model_own_string(m, blk.code_text)
		lang := model_own_string(m, blk.code_info)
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
		emit_table_block(ctx, block_idx, id)

	case .Table_Row, .Table_Cell:
		// Handled by emit_table_block.
	}
}

@(private = "file")
flatten_list_item :: proc(ctx: ^Flatten_Ctx, item_idx: int) {
	iblk := ctx.doc.blocks[item_idx]
	item_id := block_id(ctx.model.doc_id, ctx.path[:])

	if iblk.first_child < 0 {
		// Empty list item: still emit one Flat_Block with role md.list_item.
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
	prev_id := ctx.pending_item_id

	ctx.pending_item = true
	ctx.pending_task = iblk.task_state
	ctx.pending_item_id = item_id

	child := iblk.first_child
	first := true
	for child >= 0 {
		cblk := ctx.doc.blocks[child]
		if first && cblk.kind != .Paragraph {
			// List item starts with a non-paragraph (e.g. code block or nested list).
			// Emit the list item header block if it has a task checkbox or just let
			// the child render indented.
			ctx.pending_item = false
		}
		append(ctx.path, cblk.child_index)
		flatten_block(ctx, child)
		pop(ctx.path)
		ctx.pending_item = false
		first = false
		child = cblk.next_sibling
	}

	ctx.pending_item = prev_pending
	ctx.pending_task = prev_task
	ctx.pending_item_id = prev_id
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
			strings.write_string(&acc.md, inl.url)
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
				strings.write_string(&suf_b, url_owned)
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
			strings.write_string(&img_md_b, src)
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

@(private = "file")
sanitize_text_ranges :: proc(m: ^Doc_Model, text: string, span_start, link_start, img_start: int) {
	// Filter any spans that split a grapheme cluster (e.g. combining mark across
	// a Markdown delimiter boundary in adversarial input).
	w := span_start
	for i in span_start ..< len(m.spans) {
		sp := m.spans[i]
		if dagda.text_style_span_valid(text, sp) {
			m.spans[w] = sp
			w += 1
		}
	}
	resize(&m.spans, w)

	// Filter links that split a grapheme boundary or are empty.
	lw := link_start
	for i in link_start ..< len(m.links) {
		lk := m.links[i]
		if lk.start >= 0 && lk.start < lk.end && lk.end <= len(text) &&
		   dagda.clamp_grapheme_boundary(text, lk.start) == lk.start &&
		   dagda.clamp_grapheme_boundary(text, lk.end) == lk.end {
			m.links[lw] = lk
			lw += 1
		}
	}
	resize(&m.links, lw)

	// Filter inline images that split a grapheme boundary or cross newlines.
	iw := img_start
	for i in img_start ..< len(m.inline_images) {
		im := m.inline_images[i]
		if dagda.inline_image_valid(text, {id = im.owner_id, start = im.start, end = im.end}) {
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
	id: dagda.Object_Id,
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
	// We emit the base bold span first (later spans override field-by-field).
	base_bold_idx := -1
	if kind == .Heading {
		base_bold_idx = len(m.spans)
		append(&m.spans, dagda.Text_Style_Span{
			start = 0,
			end   = 0,
			style = {bold = true},
		})
	}

	acc := Inline_Accum{
		doc      = ctx.doc,
		model    = m,
		theme    = ctx.theme,
		owner_id = id,
	}
	strings.builder_init(&acc.plain, m.allocator)
	strings.builder_init(&acc.md, m.allocator)

	task := is_list_item ? ctx.pending_task : Task_State.None
	prefix := build_block_prefix(
		m, kind, heading_level, ctx.quote_depth, ctx.list_depth,
		ctx.list_ordered, ctx.list_number, ctx.list_delimiter, task, is_list_item,
	)
	strings.write_string(&acc.md, prefix)

	emit_inlines_rec(&acc, ctx.doc.blocks[block_idx].first_inline)

	plain_txt := model_take_string(m, strings.to_string(acc.plain))
	md_txt := model_take_string(m, strings.to_string(acc.md))

	if base_bold_idx >= 0 {
		if len(plain_txt) > 0 {
			m.spans[base_bold_idx].end = len(plain_txt)
		} else {
			ordered_remove(&m.spans, base_bold_idx)
		}
	}
	sanitize_text_ranges(m, plain_txt, span_start, link_start, img_start)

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
emit_table_block :: proc(ctx: ^Flatten_Ctx, block_idx: int, table_id: dagda.Object_Id) {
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
			cid := table_cell_id(table_id, r_ord, c_ord)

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
				owner_id = cid,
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
				id          = cid,
				table_id    = table_id,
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

	append(&m.blocks, Flat_Block{
		id                = table_id,
		kind              = .Table,
		role              = ROLE_TABLE,
		ast_block         = block_idx,
		quote_depth       = ctx.quote_depth,
		list_depth        = ctx.list_depth,
		text              = model_take_string(m, strings.to_string(plain_b)),
		markdown          = model_take_string(m, strings.to_string(md_b)),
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
	for l in m.links {
		if l.action_id == action_id {
			return l, true
		}
	}
	return {}, false
}

find_block_by_id :: proc(m: ^Doc_Model, id: dagda.Object_Id) -> (idx: int, ok: bool) {
	if m == nil {
		return -1, false
	}
	for b, i in m.blocks {
		if b.id == id {
			return i, true
		}
	}
	return -1, false
}

find_table_cell_by_id :: proc(m: ^Doc_Model, id: dagda.Object_Id) -> (cell_idx: int, ok: bool) {
	if m == nil {
		return -1, false
	}
	for c, i in m.table_cells {
		if c.id == id {
			return i, true
		}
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
