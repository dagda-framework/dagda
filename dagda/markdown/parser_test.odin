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
