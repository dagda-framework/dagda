#+test
package markdown

import "core:math"
import "core:strings"
import "core:testing"
import "core:unicode/utf8"
import "dagda:dagda"

@(test)
test_headings_and_paragraphs :: proc(t: ^testing.T) {
	src := `# Title H1
## Subtitle H2 ##
###### Level Six

Setext One
==========

Setext Two
----------

First paragraph with *italic*, **bold**, ***both***, ~~struck~~, and ` + "`inline_code`" + `.
Soft break continues here.  ` + "\n" + `Hard break here.
`
	doc := parse(src)
	defer document_destroy(&doc)

	theme := theme_tokens(.Light)
	m := build_model(&doc, 100, theme)
	defer doc_model_destroy(&m)

	testing.expect_value(t, len(m.blocks), 6)
	testing.expect_value(t, m.blocks[0].kind, Flat_Block_Kind.Heading)
	testing.expect_value(t, m.blocks[0].heading_level, u8(1))
	testing.expect_value(t, m.blocks[0].text, "Title H1")
	testing.expect_value(t, m.blocks[0].role, ROLE_HEADING)

	testing.expect_value(t, m.blocks[1].heading_level, u8(2))
	testing.expect_value(t, m.blocks[1].text, "Subtitle H2")

	testing.expect_value(t, m.blocks[2].heading_level, u8(6))
	testing.expect_value(t, m.blocks[2].text, "Level Six")

	testing.expect_value(t, m.blocks[3].kind, Flat_Block_Kind.Heading)
	testing.expect_value(t, m.blocks[3].heading_level, u8(1))
	testing.expect_value(t, m.blocks[3].text, "Setext One")

	testing.expect_value(t, m.blocks[4].kind, Flat_Block_Kind.Heading)
	testing.expect_value(t, m.blocks[4].heading_level, u8(2))
	testing.expect_value(t, m.blocks[4].text, "Setext Two")

	para := m.blocks[5]
	testing.expect_value(t, para.kind, Flat_Block_Kind.Paragraph)
	testing.expect_value(t, para.role, ROLE_PARAGRAPH)
	testing.expect(t, strings.contains(para.text, "italic, bold, both, struck, and inline_code."), para.text)
	testing.expect(t, strings.contains(para.text, "Soft break continues here.\nHard break here."), para.text)

	// Verify every generated span is valid on para.text.
	spans := block_spans(&m, para)
	testing.expect(t, len(spans) >= 5, "expected italic, bold, bold+italic, strike, code spans")
	for sp in spans {
		testing.expect(t, dagda.text_style_span_valid(para.text, sp), "span must be valid")
	}
}

@(test)
test_intraword_underscore_and_escapes_and_entities :: proc(t: ^testing.T) {
	src := `foo_bar_baz \*not italic\* &amp; &mdash; &#x1F600; &#0;`
	doc := parse(src)
	defer document_destroy(&doc)

	theme := theme_tokens(.Dark)
	m := build_model(&doc, 200, theme)
	defer doc_model_destroy(&m)

	testing.expect_value(t, len(m.blocks), 1)
	blk := m.blocks[0]
	testing.expect_value(t, blk.span_count, 0)
	testing.expect(t, strings.contains(blk.text, "foo_bar_baz"), blk.text)
	testing.expect(t, strings.contains(blk.text, "*not italic*"), blk.text)
	testing.expect(t, strings.contains(blk.text, "& \u2014 \U0001F600 \uFFFD"), blk.text)
}

@(test)
test_raw_html_is_literal_text_never_interpreted :: proc(t: ^testing.T) {
	src := `<script>alert("xss")</script>

Inline <b>not bold</b> and <a href="https://evil.example">not a link</a> and <!-- comment -->.`
	doc := parse(src)
	defer document_destroy(&doc)

	theme := theme_tokens(.Light)
	m := build_model(&doc, 300, theme)
	defer doc_model_destroy(&m)

	testing.expect_value(t, len(m.blocks), 2)
	testing.expect_value(t, m.blocks[0].text, `<script>alert("xss")</script>`)
	testing.expect_value(t, m.blocks[0].link_count, 0)
	testing.expect_value(t, m.blocks[0].span_count, 0)

	testing.expect_value(t, m.blocks[1].text, `Inline <b>not bold</b> and <a href="https://evil.example">not a link</a> and <!-- comment -->.`)
	testing.expect_value(t, m.blocks[1].link_count, 0)
	testing.expect_value(t, m.blocks[1].span_count, 0)
}

@(test)
test_links_reference_autolinks_and_images :: proc(t: ^testing.T) {
	src := `Read [Dagda Docs](https://dagda.dev/docs "Docs Title"), [ref link][r1], <https://auto.example>, and https://bare.example/path.

Status ![ok](badge.png) inline.

![Architecture](arch.png "Diagram")

[r1]: https://ref.example "Ref"
`
	doc := parse(src)
	defer document_destroy(&doc)

	theme := theme_tokens(.Light)
	m := build_model(&doc, 400, theme)
	defer doc_model_destroy(&m)

	testing.expect_value(t, len(m.blocks), 3)

	// Block 0: 4 links
	links := block_links(&m, m.blocks[0])
	testing.expect_value(t, len(links), 4)
	testing.expect_value(t, links[0].text, "Dagda Docs")
	testing.expect_value(t, links[0].url, "https://dagda.dev/docs")
	testing.expect_value(t, links[0].title, "Docs Title")
	testing.expect_value(t, links[0].role, ROLE_LINK)

	testing.expect_value(t, links[1].text, "ref link")
	testing.expect_value(t, links[1].url, "https://ref.example")
	testing.expect_value(t, links[1].title, "Ref")

	testing.expect_value(t, links[2].url, "https://auto.example")
	testing.expect_value(t, links[3].url, "https://bare.example/path")

	// Action ID lookup works.
	found, fok := find_link_by_action_id(&m, links[0].action_id)
	testing.expect(t, fok, "link lookup by action_id")
	testing.expect_value(t, found.url, "https://dagda.dev/docs")

	// Block 1: inline image placeholder
	imgs := block_inline_images(&m, m.blocks[1])
	testing.expect_value(t, len(imgs), 1)
	testing.expect_value(t, imgs[0].src, "badge.png")
	testing.expect_value(t, imgs[0].alt, "ok")
	testing.expect_value(t, m.blocks[1].text[imgs[0].start:imgs[0].end], "\uFFFC")

	// Block 2: standalone block image
	testing.expect_value(t, m.blocks[2].kind, Flat_Block_Kind.Block_Image)
	testing.expect_value(t, m.blocks[2].role, ROLE_IMAGE)
	testing.expect_value(t, m.blocks[2].image_src, "arch.png")
	testing.expect_value(t, m.blocks[2].image_alt, "Architecture")
	testing.expect_value(t, m.blocks[2].image_title, "Diagram")
}

@(test)
test_lists_nested_task_lists_quotes_code_and_rules :: proc(t: ^testing.T) {
	src := `> Outer quote
>> Nested quote

- Unordered one
  - Nested bullet
- [x] Completed task
- [ ] Open task

3. Ordered three
4. Ordered four

` + "```odin\nmain :: proc() {\n    // hello\n}\n```" + `

---

    indented_code()
`
	doc := parse(src)
	defer document_destroy(&doc)

	theme := theme_tokens(.Dark)
	m := build_model(&doc, 500, theme)
	defer doc_model_destroy(&m)

	// Check block quotes
	testing.expect_value(t, m.blocks[0].quote_depth, 1)
	testing.expect_value(t, m.blocks[0].text, "Outer quote")
	testing.expect_value(t, m.blocks[1].quote_depth, 2)
	testing.expect_value(t, m.blocks[1].text, "Nested quote")

	// Check lists & task lists
	testing.expect_value(t, m.blocks[2].kind, Flat_Block_Kind.List_Item)
	testing.expect_value(t, m.blocks[2].role, ROLE_LIST_ITEM)
	testing.expect_value(t, m.blocks[2].list_depth, 1)
	testing.expect_value(t, m.blocks[2].text, "Unordered one")

	testing.expect_value(t, m.blocks[3].list_depth, 2)
	testing.expect_value(t, m.blocks[3].text, "Nested bullet")

	testing.expect_value(t, m.blocks[4].task_state, Task_State.Checked)
	testing.expect_value(t, m.blocks[4].text, "Completed task")

	testing.expect_value(t, m.blocks[5].task_state, Task_State.Unchecked)
	testing.expect_value(t, m.blocks[5].text, "Open task")

	testing.expect(t, m.blocks[6].list_ordered, "ordered list")
	testing.expect_value(t, m.blocks[6].list_number, 3)
	testing.expect_value(t, m.blocks[7].list_number, 4)

	// Check fenced code block
	testing.expect_value(t, m.blocks[8].kind, Flat_Block_Kind.Code_Block)
	testing.expect_value(t, m.blocks[8].role, ROLE_CODE)
	testing.expect(t, m.blocks[8].code_fenced, "fenced")
	testing.expect_value(t, m.blocks[8].code_lang, "odin")
	testing.expect(t, strings.contains(m.blocks[8].text, "main :: proc()"), m.blocks[8].text)

	// Check thematic break
	testing.expect_value(t, m.blocks[9].kind, Flat_Block_Kind.Thematic_Break)
	testing.expect_value(t, m.blocks[9].role, ROLE_THEMATIC_BREAK)

	// Check indented code block
	testing.expect_value(t, m.blocks[10].kind, Flat_Block_Kind.Code_Block)
	testing.expect(t, !m.blocks[10].code_fenced, "indented")
	testing.expect_value(t, m.blocks[10].text, "indented_code()")
}

@(test)
test_gfm_table :: proc(t: ^testing.T) {
	src := `| Feature | Status | Link |
| :--- | :---: | ---: |
| Parser | **Done** | [Spec](https://commonmark.org) |
| Pipe \| test | Ready | 100% |
`
	doc := parse(src)
	defer document_destroy(&doc)

	theme := theme_tokens(.Light)
	m := build_model(&doc, 600, theme)
	defer doc_model_destroy(&m)

	testing.expect_value(t, len(m.blocks), 1)
	tbl := m.blocks[0]
	testing.expect_value(t, tbl.kind, Flat_Block_Kind.Table)
	testing.expect_value(t, tbl.role, ROLE_TABLE)
	testing.expect_value(t, tbl.table_cols, 3)
	testing.expect_value(t, tbl.table_row_count, 3)

	aligns := m.table_aligns[tbl.table_align_start:tbl.table_align_start + tbl.table_cols]
	testing.expect_value(t, aligns[0], Table_Align.Left)
	testing.expect_value(t, aligns[1], Table_Align.Center)
	testing.expect_value(t, aligns[2], Table_Align.Right)

	// Check cells & link inside cell.
	row1 := m.table_rows[tbl.table_row_start + 1]
	c0 := m.table_cells[row1.cell_start + 0]
	c1 := m.table_cells[row1.cell_start + 1]
	c2 := m.table_cells[row1.cell_start + 2]
	testing.expect_value(t, c0.text, "Parser")
	testing.expect_value(t, c1.text, "Done")
	testing.expect_value(t, c2.text, "Spec")
	testing.expect_value(t, c2.link_count, 1)
	testing.expect_value(t, cell_links(&m, c2)[0].url, "https://commonmark.org")

	row2 := m.table_rows[tbl.table_row_start + 2]
	testing.expect_value(t, m.table_cells[row2.cell_start + 0].text, "Pipe | test")
}

@(test)
test_limits_nesting_and_size :: proc(t: ^testing.T) {
	// Deeply nested block quotes must clamp instead of overflowing the stack.
	qb: strings.Builder
	strings.builder_init(&qb)
	defer strings.builder_destroy(&qb)
	for _ in 0 ..< 256 {
		strings.write_string(&qb, "> ")
	}
	strings.write_string(&qb, "deep text")

	lim := DEFAULT_LIMITS
	lim.max_nesting_depth = 16
	doc := parse(strings.to_string(qb), lim)
	defer document_destroy(&doc)
	testing.expect(t, doc.depth_clamped, "deep quotes should clamp depth")
	testing.expect(t, doc.truncated, "depth clamp marks truncated")

	// Input size truncation must keep valid UTF-8.
	utf8_src := strings.repeat("héllo ", 200)
	defer delete(utf8_src)
	lim2 := DEFAULT_LIMITS
	lim2.max_input_bytes = 25
	doc2 := parse(utf8_src, lim2)
	defer document_destroy(&doc2)
	testing.expect(t, doc2.truncated, "oversize input truncated")
	testing.expect(t, utf8.valid_string(doc2.source), "truncated source must be valid UTF-8")
	testing.expect(t, len(doc2.source) <= 25, "truncated length respected")
}

@(test)
test_stable_path_ids :: proc(t: ^testing.T) {
	src := `# Heading

Paragraph one.

- Item A
  - Nested B
`
	doc1 := parse(src)
	defer document_destroy(&doc1)
	doc2 := parse(src)
	defer document_destroy(&doc2)

	theme := theme_tokens(.Light)
	m1 := build_model(&doc1, 9001, theme)
	defer doc_model_destroy(&m1)
	m2 := build_model(&doc2, 9001, theme)
	defer doc_model_destroy(&m2)
	m3 := build_model(&doc2, 9002, theme)
	defer doc_model_destroy(&m3)

	testing.expect_value(t, len(m1.blocks), len(m2.blocks))
	for i in 0 ..< len(m1.blocks) {
		// Deterministic across parses of same doc_id.
		testing.expect_value(t, m1.blocks[i].id, m2.blocks[i].id)
		// Distinct across different doc_ids.
		testing.expect(t, m1.blocks[i].id != m3.blocks[i].id, "different doc_id must yield different block ID")
		// Never equal to loop index.
		testing.expect(t, u64(m1.blocks[i].id) != u64(i), "ID must never be loop index")
	}

	// Verify uniqueness of all block IDs in m1.
	for i in 0 ..< len(m1.blocks) {
		for j in i + 1 ..< len(m1.blocks) {
			testing.expect(t, m1.blocks[i].id != m1.blocks[j].id, "block IDs must be unique")
		}
	}
}

@(test)
test_copy_plain_and_markdown :: proc(t: ^testing.T) {
	src := `# Hello

Visit **Dagda** at [site](https://dagda.dev).

- [x] Ship it
- [ ] Celebrate
`
	doc := parse(src)
	defer document_destroy(&doc)

	theme := theme_tokens(.Light)
	m := build_model(&doc, 777, theme)
	defer doc_model_destroy(&m)

	testing.expect_value(t, len(m.blocks), 4)

	// Full cross-block selection.
	ranges := [?]Selection_Slice{
		{id = m.blocks[0].id, start = 0, end = len(m.blocks[0].text)},
		{id = m.blocks[1].id, start = 0, end = len(m.blocks[1].text)},
		{id = m.blocks[2].id, start = 0, end = len(m.blocks[2].text)},
		{id = m.blocks[3].id, start = 0, end = len(m.blocks[3].text)},
	}

	plain, pok := copy_selection_plain(&m, ranges[:])
	defer delete(plain)
	testing.expect(t, pok)
	testing.expect_value(t, plain, "Hello\nVisit Dagda at site.\nShip it\nCelebrate")

	md_txt, mok := copy_selection_markdown(&m, ranges[:])
	defer delete(md_txt)
	testing.expect(t, mok)
	testing.expect_value(t, md_txt, "# Hello\n\nVisit **Dagda** at [site](https://dagda.dev).\n\n- [x] Ship it\n- [ ] Celebrate")

	// Partial selection inside paragraph covering bold + link.
	p_txt := m.blocks[1].text
	p_start := strings.index(p_txt, "Dagda")
	p_end := strings.index(p_txt, "site") + len("site")
	part_ranges := [?]Selection_Slice{
		{id = m.blocks[1].id, start = p_start, end = p_end},
	}
	part_md, pmok := copy_selection_markdown(&m, part_ranges[:])
	defer delete(part_md)
	testing.expect(t, pmok)
	testing.expect_value(t, part_md, "**Dagda** at [site](https://dagda.dev)")
}

@(private = "file")
srgb_channel :: proc(v: u8) -> f64 {
	c := f64(v) / 255.0
	if c <= 0.03928 {
		return c / 12.92
	}
	return math.pow((c + 0.055) / 1.055, 2.4)
}

@(private = "file")
contrast_ratio :: proc(a, b: Color) -> f64 {
	la := 0.2126 * srgb_channel(a.r) + 0.7152 * srgb_channel(a.g) + 0.0722 * srgb_channel(a.b)
	lb := 0.2126 * srgb_channel(b.r) + 0.7152 * srgb_channel(b.g) + 0.0722 * srgb_channel(b.b)
	hi := max(la, lb)
	lo := min(la, lb)
	return (hi + 0.05) / (lo + 0.05)
}

@(test)
test_theme_tokens_meet_wcag_aa_contrast :: proc(t: ^testing.T) {
	for scheme in ([?]Scheme{.Light, .Dark}) {
		for hc in ([?]bool{false, true}) {
			th := theme_tokens(scheme, 1.0, hc)
			testing.expect(t, contrast_ratio(th.text, th.sheet) >= 4.5, "body text on sheet >= 4.5:1")
			testing.expect(t, contrast_ratio(th.text_muted, th.sheet) >= 4.5, "muted text on sheet >= 4.5:1")
			testing.expect(t, contrast_ratio(th.heading_color, th.sheet) >= 4.5, "heading on sheet >= 4.5:1")
			testing.expect(t, contrast_ratio(th.heading_muted_color, th.sheet) >= 4.5, "h6 on sheet >= 4.5:1")
			testing.expect(t, contrast_ratio(th.link_color, th.sheet) >= 4.5, "link on sheet >= 4.5:1")
			testing.expect(t, contrast_ratio(th.link_hover_color, th.sheet) >= 4.5, "link hover on sheet >= 4.5:1")
			testing.expect(t, contrast_ratio(th.inline_code_color, th.inline_code_bg) >= 4.5, "inline code on inline code bg >= 4.5:1")
			testing.expect(t, contrast_ratio(th.quote_text, th.quote_bg) >= 4.5, "quote text on quote bg >= 4.5:1")
			testing.expect(t, contrast_ratio(th.quote_bar, th.sheet) >= 3.0, "quote bar on sheet >= 3.0:1")
			testing.expect(t, contrast_ratio(th.code_text, th.code_bg) >= 4.5, "code text on code bg >= 4.5:1")
			testing.expect(t, contrast_ratio(th.code_lang_color, th.code_bg) >= 4.5, "code lang on code bg >= 4.5:1")
			testing.expect(t, contrast_ratio(th.table_header_text, th.table_header_bg) >= 4.5, "table header text >= 4.5:1")
			testing.expect(t, contrast_ratio(th.table_cell_text, th.table_bg) >= 4.5, "table cell text >= 4.5:1")
			testing.expect(t, contrast_ratio(th.table_cell_text, th.table_alt_row_bg) >= 4.5, "table alt row text >= 4.5:1")
			testing.expect(t, contrast_ratio(th.task_check_mark, th.task_checked_bg) >= 4.5, "task check on checked bg >= 4.5:1")
			testing.expect(t, contrast_ratio(th.task_box_border, th.sheet) >= 3.0, "task box border >= 3.0:1")
			testing.expect(t, contrast_ratio(th.rule_color, th.sheet) >= 3.0, "thematic break rule >= 3.0:1")
		}
	}
}

@(test)
test_content_based_id_stability_under_edits :: proc(t: ^testing.T) {
	theme := theme_tokens(.Dark)

	build :: proc(src: string, theme: Theme) -> (Document, Doc_Model) {
		d := parse(src)
		m := build_model(&d, 4080, theme)
		return d, m
	}

	id_by_text :: proc(m: ^Doc_Model, text: string) -> (dagda.Object_Id, bool) {
		for b in m.blocks {
			if b.text == text {
				return b.id, true
			}
		}
		return 0, false
	}

	base_src := `# Title

Para one

Para two

- item a
- item b

| Col 1 | Col 2 |
| --- | --- |
| x | y |
`
	d0, m0 := build(base_src, theme)
	defer { doc_model_destroy(&m0); document_destroy(&d0) }

	title_id, ok0 := id_by_text(&m0, "Title")
	p1_id, ok1 := id_by_text(&m0, "Para one")
	p2_id, ok2 := id_by_text(&m0, "Para two")
	ia_id, ok3 := id_by_text(&m0, "item a")
	ib_id, ok4 := id_by_text(&m0, "item b")
	tbl_id := m0.blocks[len(m0.blocks) - 1].id
	testing.expect(t, ok0 && ok1 && ok2 && ok3 && ok4 && tbl_id != 0)

	// 1. Insert paragraph at top & list item above: every untouched block keeps its ID.
	ins_src := `New first paragraph

# Title

Para one

Para two

- inserted item
- item a
- item b

| Col 1 | Col 2 |
| --- | --- |
| x | y |
`
	d1, m1 := build(ins_src, theme)
	defer { doc_model_destroy(&m1); document_destroy(&d1) }

	t1, _ := id_by_text(&m1, "Title")
	q1, _ := id_by_text(&m1, "Para one")
	q2, _ := id_by_text(&m1, "Para two")
	qa, _ := id_by_text(&m1, "item a")
	qb, _ := id_by_text(&m1, "item b")
	testing.expect_value(t, t1, title_id)
	testing.expect_value(t, q1, p1_id)
	testing.expect_value(t, q2, p2_id)
	testing.expect_value(t, qa, ia_id)
	testing.expect_value(t, qb, ib_id)
	testing.expect_value(t, m1.blocks[len(m1.blocks) - 1].id, tbl_id)

	// 2. Delete blocks above: remaining untouched blocks keep their IDs.
	del_src := `Para two

- item b

| Col 1 | Col 2 |
| --- | --- |
| x | y |
`
	d2, m2 := build(del_src, theme)
	defer { doc_model_destroy(&m2); document_destroy(&d2) }

	r2, _ := id_by_text(&m2, "Para two")
	rb, _ := id_by_text(&m2, "item b")
	testing.expect_value(t, r2, p2_id)
	testing.expect_value(t, rb, ib_id)
	testing.expect_value(t, m2.blocks[len(m2.blocks) - 1].id, tbl_id)

	// 3. Reorder blocks: every untouched unique block keeps its exact ID.
	reord_src := `- item b
- item a

Para two

Para one

# Title
`
	d3, m3 := build(reord_src, theme)
	defer { doc_model_destroy(&m3); document_destroy(&d3) }

	st, _ := id_by_text(&m3, "Title")
	s1, _ := id_by_text(&m3, "Para one")
	s2, _ := id_by_text(&m3, "Para two")
	sa, _ := id_by_text(&m3, "item a")
	sb, _ := id_by_text(&m3, "item b")
	testing.expect_value(t, st, title_id)
	testing.expect_value(t, s1, p1_id)
	testing.expect_value(t, s2, p2_id)
	testing.expect_value(t, sa, ia_id)
	testing.expect_value(t, sb, ib_id)

	// 4. Duplicate blocks get distinct IDs via occurrence counter, and remain stable
	//    when a different block is inserted above.
	dup_a := "Same\n\nSame"
	dup_b := "Prefix\n\nSame\n\nSame"
	da, ma := build(dup_a, theme)
	defer { doc_model_destroy(&ma); document_destroy(&da) }
	db, mb := build(dup_b, theme)
	defer { doc_model_destroy(&mb); document_destroy(&db) }
	testing.expect(t, ma.blocks[0].id != ma.blocks[1].id, "identical blocks must have distinct IDs")
	testing.expect_value(t, mb.blocks[1].id, ma.blocks[0].id)
	testing.expect_value(t, mb.blocks[2].id, ma.blocks[1].id)

	// 5. Editing a block's own text produces a new ID for that block only.
	edit_src := "# Title\n\nPara one edited\n\nPara two"
	de, me := build(edit_src, theme)
	defer { doc_model_destroy(&me); document_destroy(&de) }
	testing.expect_value(t, me.blocks[0].id, title_id)
	testing.expect(t, me.blocks[1].id != p1_id, "edited block receives a new ID")
	testing.expect_value(t, me.blocks[2].id, p2_id)

	// 6. Headings use slug normalization (case/punctuation).
	dh, mh := build("## title!", theme)
	defer { doc_model_destroy(&mh); document_destroy(&dh) }
	testing.expect_value(t, mh.blocks[0].id, title_id)
}

@(test)
test_table_grid_ids_collision_free :: proc(t: ^testing.T) {
	tid := block_id(100, .Table, "big table", 0)
	// Historically horizontal divider r collided with vertical divider 10000+c.
	for c in u32(1) ..< 64 {
		v_id := table_v_grid_id(tid, c)
		h_id_old_collision := table_h_grid_id(tid, 10000 + c)
		testing.expect(t, v_id != h_id_old_collision, "horizontal and vertical grid IDs must never collide")
		testing.expect(t, v_id != table_h_grid_id(tid, c), "same-index H and V grid IDs must differ")
	}
}

@(test)
test_commonmark_gfm_and_html5_entity_fixes :: proc(t: ^testing.T) {
	theme := theme_tokens(.Dark)

	// 1. Lazy continuation must not pull "not code" into a fenced block in a list item or blockquote.
	{
		doc := parse("- ```\n  code\nnot code")
		defer document_destroy(&doc)
		m := build_model(&doc, 1, theme)
		defer doc_model_destroy(&m)
		testing.expect_value(t, len(m.blocks), 2)
		testing.expect_value(t, m.blocks[0].kind, Flat_Block_Kind.Code_Block)
		testing.expect_value(t, m.blocks[0].text, "code")
		testing.expect_value(t, m.blocks[1].kind, Flat_Block_Kind.Paragraph)
		testing.expect_value(t, m.blocks[1].text, "not code")
	}
	{
		doc := parse("> ```\n> code\nnot code")
		defer document_destroy(&doc)
		m := build_model(&doc, 2, theme)
		defer doc_model_destroy(&m)
		testing.expect_value(t, len(m.blocks), 2)
		testing.expect_value(t, m.blocks[0].kind, Flat_Block_Kind.Code_Block)
		testing.expect_value(t, m.blocks[0].text, "code")
		testing.expect_value(t, m.blocks[1].kind, Flat_Block_Kind.Paragraph)
		testing.expect_value(t, m.blocks[1].text, "not code")
	}

	// 2. GFM www. autolinks (with trailing paren/punct trimming) + invalid www. rejected.
	{
		doc := parse("www.example.com/x) and https://a.b/c. Also www. and www.foo and www.a_b.c_d.")
		defer document_destroy(&doc)
		m := build_model(&doc, 3, theme)
		defer doc_model_destroy(&m)
		testing.expect_value(t, len(m.blocks), 1)
		links := block_links(&m, m.blocks[0])
		testing.expect_value(t, len(links), 2)
		testing.expect_value(t, links[0].text, "www.example.com/x")
		testing.expect_value(t, links[0].url, "http://www.example.com/x")
		testing.expect_value(t, links[1].text, "https://a.b/c")
		testing.expect_value(t, links[1].url, "https://a.b/c")
	}

	// 3. Copy as Markdown preserves <...> link destinations containing spaces.
	{
		doc := parse("See [link](</my uri>) and [img](</path with spaces.png>)")
		defer document_destroy(&doc)
		m := build_model(&doc, 4, theme)
		defer doc_model_destroy(&m)
		testing.expect_value(t, len(m.blocks), 1)
		testing.expect_value(t, m.blocks[0].markdown, "See [link](</my uri>) and [img](</path with spaces.png>)")
		// Partial selection covering the first link must also keep <...>.
		lo := strings.index(m.blocks[0].text, "link")
		part_md, ok := copy_selection_markdown(&m, []Selection_Slice{{id = m.blocks[0].id, start = lo, end = lo + len("link")}})
		defer delete(part_md)
		testing.expect(t, ok)
		testing.expect_value(t, part_md, "[link](</my uri>)")
	}

	// 4. Text inside an HTML block must not be inline-parsed.
	{
		doc := parse("<div>\n*hi*\n</div>")
		defer document_destroy(&doc)
		m := build_model(&doc, 5, theme)
		defer doc_model_destroy(&m)
		testing.expect_value(t, len(m.blocks), 1)
		testing.expect_value(t, m.blocks[0].text, "<div>\n*hi*\n</div>")
		testing.expect_value(t, m.blocks[0].span_count, 0)
		testing.expect_value(t, m.blocks[0].link_count, 0)
	}

	// 5. Full HTML5 named entity table (including rare, case-sensitive, and multi-codepoint entities).
	{
		doc := parse("&copy; &AElig; &aelig; &NotEqualTilde; &CounterClockwiseContourIntegral; &RightArrow; &bogus;")
		defer document_destroy(&doc)
		m := build_model(&doc, 6, theme)
		defer doc_model_destroy(&m)
		testing.expect_value(t, len(m.blocks), 1)
		testing.expect_value(t, m.blocks[0].text, "\u00A9 \u00C6 \u00E6 \u2242\u0338 \u2233 \u2192 &bogus;")
	}
}

@(test)
test_document_level_selection_model :: proc(t: ^testing.T) {
	src := `# First

Middle **bold** text.

| A | B |
| --- | --- |
| 1 | 2 |

Final paragraph.
`
	doc := parse(src)
	defer document_destroy(&doc)
	m := build_model(&doc, 888, theme_tokens(.Light))
	defer doc_model_destroy(&m)

	// Full document selection covers heading, paragraph, all 4 table cells, and final paragraph.
	sel := doc_select_all(&m)
	testing.expect(t, sel.active)
	testing.expect_value(t, len(m.selectable_items), 7)

	plain, pok := doc_selection_plain(&m, sel)
	defer delete(plain)
	testing.expect(t, pok)
	testing.expect_value(t, plain, "First\nMiddle bold text.\nA\nB\n1\n2\nFinal paragraph.")

	md_out, mok := doc_selection_markdown(&m, sel)
	defer delete(md_out)
	testing.expect(t, mok)
	testing.expect(t, strings.has_prefix(md_out, "# First\n\nMiddle **bold** text."), md_out)
	testing.expect(t, strings.contains(md_out, "| A | B |\n| --- | --- |\n| 1 | 2 |"), md_out)
	testing.expect(t, strings.has_suffix(md_out, "\n\nFinal paragraph."), md_out)

	// Reversed selection (anchor after focus) produces the exact same output.
	rev := Doc_Selection{active = true, anchor = sel.focus, focus = sel.anchor}
	plain_rev, prok := doc_selection_plain(&m, rev)
	defer delete(plain_rev)
	testing.expect(t, prok)
	testing.expect_value(t, plain_rev, plain)
}
