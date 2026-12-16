#+test
package mdview

import "core:fmt"
import "core:strings"
import "core:testing"
import "dagda:dagda"
import md "dagda:dagda/markdown"
import "dagda:dagda/sdlhost"

@(test)
test_view_emits_roles_links_and_copy_modes :: proc(t: ^testing.T) {
	v := new(View)
	defer {
		view_destroy(v)
		free(v)
	}
	testing.expect(t, view_init(v, 5000, .Light))

	src := `# Welcome

Visit **Dagda** at [Docs](https://dagda.dev/docs).

- [x] Parser done
- [ ] Code view hook ready

` + "```odin\nfmt.println(\"hi\")\n```" + `

| Col A | Col B |
| :--- | ---: |
| One | Two |
`
	view_set_markdown(v, src)
	view_begin(v, {800, 600})
	view_build_document(v, {0, 0, 800, 600})
	canvas := view_end(v)

	testing.expect(t, !v.overflow, "tables should not overflow")
	testing.expect(t, len(canvas.elements) > 0, "elements emitted")

	has_heading, has_para, has_list, has_code, has_table := false, false, false, false, false
	for el in canvas.elements {
		switch el.info.role {
		case md.ROLE_HEADING:   has_heading = true
		case md.ROLE_PARAGRAPH: has_para = true
		case md.ROLE_LIST_ITEM: has_list = true
		case md.ROLE_CODE:      has_code = true
		case md.ROLE_TABLE:     has_table = true
		}
	}
	testing.expect(t, has_heading, "md.heading present")
	testing.expect(t, has_para, "md.paragraph present")
	testing.expect(t, has_list, "md.list_item present")
	testing.expect(t, has_code, "md.code present")
	testing.expect(t, has_table, "md.table present")

	// Link action resolution.
	testing.expect(t, v.n_text_links == 1, "one link emitted")
	lk := v.text_links[0]
	testing.expect_value(t, lk.role, md.ROLE_LINK)
	ev, ok := view_handle_link(v, lk.action_id, .Activate)
	testing.expect(t, ok, "link event resolved")
	testing.expect_value(t, ev.url, "https://dagda.dev/docs")
	testing.expect_value(t, ev.text, "Docs")

	// Copy mode: Plain_Text returns handled=false (host uses default plain text).
	ranges := [?]sdlhost.Label_Selection_Range{
		{id = v.model.blocks[0].id, start = 0, end = len(v.model.blocks[0].text)},
		{id = v.model.blocks[1].id, start = 0, end = len(v.model.blocks[1].text)},
	}
	_, handled_plain := view_format_copy(v, ranges[:], "Welcome\nVisit Dagda at Docs.")
	testing.expect(t, !handled_plain, "plain mode delegates to default host plain copy")

	// Copy mode: Markdown returns canonical Markdown source.
	view_set_copy_mode(v, .Markdown)
	md_txt, handled_md := view_format_copy(v, ranges[:], "Welcome\nVisit Dagda at Docs.")
	defer delete(md_txt)
	testing.expect(t, handled_md, "markdown mode formats override text")
	testing.expect_value(t, md_txt, "# Welcome\n\nVisit **Dagda** at [Docs](https://dagda.dev/docs).")
}

@(test)
test_view_virtualizes_long_document :: proc(t: ^testing.T) {
	v := new(View)
	defer {
		view_destroy(v)
		free(v)
	}
	testing.expect(t, view_init(v, 7000, .Dark))

	b: strings.Builder
	strings.builder_init(&b)
	defer strings.builder_destroy(&b)
	for i in 0 ..< 500 {
		fmt.sbprintf(&b, "## Section %d\n\nParagraph number %d with **bold** text.\n\n", i, i)
	}
	view_set_markdown(v, strings.to_string(b))
	testing.expect_value(t, len(v.model.blocks), 1000)

	view_begin(v, {720, 480})
	view_build_document(v, {0, 0, 720, 480})
	canvas := view_end(v)

	testing.expect(t, !v.overflow, "virtualized long doc must not overflow fixed tables")
	testing.expect(t, v.last_vis_count > 0 && v.last_vis_count < 40, "only visible + overscan blocks built")
	testing.expect(t, len(canvas.elements) < 120, "emitted element count stays small for 1000-block doc")
}

@(test)
test_code_block_hook_409_override :: proc(t: ^testing.T) {
	Hook_State :: struct {
		measured: int,
		built:    int,
		last_lang: string,
	}
	hs: Hook_State

	measure_cb :: proc(ud: rawptr, block_id: dagda.Object_Id, lang, code: string, width: f32, theme: md.Theme) -> (f32, bool) {
		_ = block_id
		_ = code
		_ = width
		_ = theme
		s := (^Hook_State)(ud)
		s.measured += 1
		s.last_lang = lang
		return 120, true
	}
	build_cb :: proc(ud: rawptr, v: ^View, block_id: dagda.Object_Id, lang, code: string, rect: dagda.Rect, theme: md.Theme) -> bool {
		_ = theme
		s := (^Hook_State)(ud)
		s.built += 1
		s.last_lang = lang
		return view_emit_scroll_element(v, {
			info   = {id = block_id, role = "md.code.custom409"},
			kind   = .Label,
			text   = code,
			bounds = rect,
		})
	}

	v := new(View)
	defer {
		view_destroy(v)
		free(v)
	}
	testing.expect(t, view_init(v, 8000, .Dark))
	view_set_code_block_hook(v, {user_data = &hs, measure = measure_cb, build = build_cb})
	view_set_markdown(v, "```rust\nfn main() {}\n```")

	h := measure_flat_block(v, 0, 600)
	testing.expect(t, hs.measured == 1, "custom measure called")
	testing.expect_value(t, hs.last_lang, "rust")
	testing.expect(t, h >= 120, "custom height applied")

	view_begin(v, {640, 400})
	view_build_document(v, {0, 0, 640, 400})
	canvas := view_end(v)

	testing.expect_value(t, hs.built, 1)
	found_custom := false
	for el in canvas.elements {
		if el.info.role == "md.code.custom409" {
			found_custom = true
		}
	}
	testing.expect(t, found_custom, "custom #409 code block element emitted")
}

@(test)
test_borrowed_storage_deferred_free_until_view_begin :: proc(t: ^testing.T) {
	v := new(View)
	defer {
		view_destroy(v)
		free(v)
	}
	testing.expect(t, view_init(v, 8100, .Dark))
	view_set_markdown(v, "# Initial Heading\n\nBody paragraph text.")

	view_begin(v, {720, 480})
	view_build_document(v, {0, 0, 720, 480})
	canvas := view_end(v)

	// Find the heading text slice borrowed by the current frame.
	borrowed_heading := ""
	for el in canvas.elements {
		if el.info.role == md.ROLE_HEADING {
			borrowed_heading = el.text
			break
		}
	}
	testing.expect_value(t, borrowed_heading, "Initial Heading")

	// Simulating App.handle calling view_set_scheme and view_set_markdown while
	// the current frame still borrows `borrowed_heading`.
	view_set_scheme(v, .Light)
	view_set_markdown(v, "# Replaced Heading\n\nDifferent content.")
	testing.expect(t, len(v.retired_models) >= 2, "old models must stay alive until next view_begin")
	testing.expect_value(t, borrowed_heading, "Initial Heading")

	// Next view_begin releases all retired models cleanly (zero leaks verified by test runner).
	view_begin(v, {720, 480})
	testing.expect_value(t, len(v.retired_models), 0)
	testing.expect_value(t, len(v.retired_docs), 0)
	view_build_document(v, {0, 0, 720, 480})
	canvas2 := view_end(v)
	new_heading := ""
	for el in canvas2.elements {
		if el.info.role == md.ROLE_HEADING {
			new_heading = el.text
			break
		}
	}
	testing.expect_value(t, new_heading, "Replaced Heading")
}

@(test)
test_large_gfm_table_row_virtualization_and_dynamic_growth :: proc(t: ^testing.T) {
	v := new(View)
	defer {
		view_destroy(v)
		free(v)
	}
	// Intentionally tiny initial capacity hints to prove dynamic growth never drops content.
	tiny := Capacity{
		elements      = 4,
		graphics      = 4,
		label_styles  = 4,
		styled_texts  = 4,
		text_links    = 2,
		inline_images = 2,
		selectable    = 4,
		wrap          = 4,
		text_families = 2,
		a11y          = 4,
		scroll_kids   = 4,
		text_bytes    = 16,
	}
	testing.expect(t, view_init(v, 8200, .Dark, capacity = tiny))

	// 1. Tall 500-row x 6-column table with a link in every row.
	b: strings.Builder
	strings.builder_init(&b)
	defer strings.builder_destroy(&b)
	strings.write_string(&b, "| C0 | C1 | C2 | C3 | C4 | C5 |\n| --- | --- | --- | --- | --- | --- |\n")
	for r in 0 ..< 500 {
		fmt.sbprintf(&b, "| r%d | [lnk%d](https://example.com/%d) | a | b | c | d |\n", r, r, r)
	}
	view_set_markdown(v, strings.to_string(b))
	testing.expect_value(t, len(v.model.blocks), 1)
	testing.expect_value(t, len(v.virtual_rows), 501) // header + 500 body rows

	view_begin(v, {800, 480})
	view_build_document(v, {0, 0, 800, 480})
	canvas := view_end(v)

	testing.expect(t, !v.overflow, "dynamic tables must never overflow")
	testing.expect(t, v.last_vis_count > 0 && v.last_vis_count < 40, "large table must virtualize rows")

	// Every materialized row's 6 cells and links must be present (zero dropped cells/links).
	emitted_cells := 0
	for el in canvas.elements {
		if el.info.role == md.ROLE_TABLE_HEADER || el.info.role == md.ROLE_TABLE_CELL {
			emitted_cells += 1
		}
	}
	testing.expect_value(t, emitted_cells, v.last_vis_count * 6)
	// Every body row (all materialized rows except header row 0) has 1 link.
	testing.expect_value(t, v.n_text_links, max(v.last_vis_count - 1, 0))
}

@(test)
test_view_document_selection_source_covers_unmaterialized_blocks :: proc(t: ^testing.T) {
	v := new(View)
	defer {
		view_destroy(v)
		free(v)
	}
	testing.expect(t, view_init(v, 8300, .Dark))

	b: strings.Builder
	strings.builder_init(&b)
	defer strings.builder_destroy(&b)
	for i in 0 ..< 80 {
		fmt.sbprintf(&b, "## Heading %d\n\nParagraph **%d** text.\n\n", i, i)
	}
	view_set_markdown(v, strings.to_string(b))

	view_begin(v, {720, 400})
	view_build_document(v, {0, 0, 720, 400})
	_ = view_end(v)

	// Only a small slice is materialized in the viewport...
	testing.expect(t, v.last_vis_count < 30, "only small viewport slice materialized")
	// ...yet the document selection source exposes ALL 160 selectable blocks!
	src := view_selection_source(v)
	testing.expect_value(t, src.count(src.user_data), 160)

	full_plain, pok := view_full_plain_text(v)
	defer delete(full_plain)
	testing.expect(t, pok)
	testing.expect(t, strings.has_prefix(full_plain, "Heading 0\nParagraph 0 text."), full_plain)
	testing.expect(t, strings.has_suffix(full_plain, "Heading 79\nParagraph 79 text."), full_plain)

	full_md, mok := view_full_markdown(v)
	defer delete(full_md)
	testing.expect(t, mok)
	testing.expect(t, strings.has_prefix(full_md, "## Heading 0\n\nParagraph **0** text."), full_md)
	testing.expect(t, strings.has_suffix(full_md, "## Heading 79\n\nParagraph **79** text."), full_md)
}
