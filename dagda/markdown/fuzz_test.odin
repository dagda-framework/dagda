#+test
package markdown

import "core:strings"
import "core:testing"
import "core:unicode/utf8"
import "dagda:dagda"

// Deterministic seeded fuzzer for the CommonMark + GFM parser and flat model (#408).
//
// Exercises raw random bytes (including invalid UTF-8 and NUL), Markdown syntax
// soup, grammar-guided nested documents, and adversarial pathological inputs.
// Run under `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true` to guarantee zero leaks
// and zero crashes across every seed.

@(private = "file")
Fuzz_Rng :: struct {
	state: u64,
}

@(private = "file")
rng_next :: proc(r: ^Fuzz_Rng) -> u64 {
	x := r.state
	if x == 0 {
		x = 0x9E37_79B9_7F4A_7C15
	}
	x ~= x << 13
	x ~= x >> 7
	x ~= x << 17
	r.state = x
	return x
}

@(private = "file")
rng_intn :: proc(r: ^Fuzz_Rng, n: int) -> int {
	if n <= 1 {
		return 0
	}
	return int(rng_next(r) % u64(n))
}

@(private = "file")
MD_ALPHABET :: "#*_~`[]()<>|\\-:.\t\n !?@&;\"'=+123abcXYZ/<script><b>\r"

@(private = "file")
verify_fuzzed_input :: proc(t: ^testing.T, input: string, lim: Limits, theme: Theme, seed_idx: int) {
	doc := parse(input, lim)
	defer document_destroy(&doc)

	testing.expect(t, utf8.valid_string(doc.source), "doc.source must be valid UTF-8")
	testing.expect(t, len(doc.blocks) <= lim.max_blocks, "block limit respected")
	testing.expect(t, len(doc.inlines) <= lim.max_inlines, "inline limit respected")

	m := build_model(&doc, dagda.Object_Id(1000 + seed_idx), theme)
	defer doc_model_destroy(&m)

	seen_ids := make([dynamic]dagda.Object_Id, 0, len(m.blocks) + len(m.table_cells) + len(m.links))
	defer delete(seen_ids)

	// Verify every block's text, spans, links, and inline images.
	for blk in m.blocks {
		testing.expect(t, blk.id != 0, "block id must be non-zero")
		testing.expect(t, utf8.valid_string(blk.text), "block text must be valid UTF-8")
		testing.expect(t, utf8.valid_string(blk.markdown), "block markdown must be valid UTF-8")
		for sp in block_spans(&m, blk) {
			testing.expect(t, dagda.text_style_span_valid(blk.text, sp), "block span must be valid")
		}
		for lk in block_links(&m, blk) {
			testing.expect(t, lk.action_id != 0, "link action_id non-zero")
			testing.expect(t, lk.start >= 0 && lk.start < lk.end && lk.end <= len(blk.text), "link range in bounds")
			testing.expect(t, utf8.valid_string(lk.url), "link url valid UTF-8")
		}
		for img in block_inline_images(&m, blk) {
			testing.expect(t, img.start >= 0 && img.start < img.end && img.end <= len(blk.text), "inline image range in bounds")
			testing.expect(t, utf8.valid_string(img.src), "inline image src valid UTF-8")
		}
	}

	for c in m.table_cells {
		testing.expect(t, c.id != 0, "cell id must be non-zero")
		testing.expect(t, utf8.valid_string(c.text), "cell text valid UTF-8")
		for sp in cell_spans(&m, c) {
			testing.expect(t, dagda.text_style_span_valid(c.text, sp), "cell span valid")
		}
		for lk in cell_links(&m, c) {
			testing.expect(t, lk.start >= 0 && lk.start < lk.end && lk.end <= len(c.text), "cell link range in bounds")
		}
	}

	// Exercise plain and Markdown copy on a slice of blocks/cells.
	if len(m.blocks) > 0 {
		sel := make([dynamic]Selection_Slice, 0, min(len(m.blocks), 8))
		defer delete(sel)
		for i in 0 ..< min(len(m.blocks), 8) {
			b := m.blocks[i]
			if b.kind == .Table && b.table_row_count > 0 {
				row := m.table_rows[b.table_row_start]
				for ci in 0 ..< row.cell_count {
					c := m.table_cells[row.cell_start + ci]
					append(&sel, Selection_Slice{id = c.id, start = 0, end = len(c.text)})
				}
			} else {
				append(&sel, Selection_Slice{id = b.id, start = 0, end = len(b.text)})
			}
		}
		if plain, ok := copy_selection_plain(&m, sel[:]); ok {
			testing.expect(t, utf8.valid_string(plain), "plain copy valid UTF-8")
			delete(plain)
		}
		if md_out, ok := copy_selection_markdown(&m, sel[:]); ok {
			testing.expect(t, utf8.valid_string(md_out), "markdown copy valid UTF-8")
			delete(md_out)
		}
	}
}

@(test)
test_seeded_fuzz_markdown_parser :: proc(t: ^testing.T) {
	rng := Fuzz_Rng{state = 0x0408_D46D_A202_6001}
	theme := theme_tokens(.Dark)
	lim := Limits{
		max_input_bytes   = 8192,
		max_nesting_depth = 20,
		max_blocks        = 1024,
		max_inlines       = 4096,
		max_table_columns = 16,
		max_link_defs     = 128,
	}

	buf := make([dynamic]u8, 0, 512)
	defer delete(buf)

	// 1. 600 Markdown syntax-soup inputs.
	alpha := MD_ALPHABET
	for iter in 0 ..< 600 {
		clear(&buf)
		length := 1 + rng_intn(&rng, 320)
		for _ in 0 ..< length {
			append(&buf, alpha[rng_intn(&rng, len(alpha))])
		}
		verify_fuzzed_input(t, string(buf[:]), lim, theme, iter)
	}

	// 2. 400 raw arbitrary byte inputs (invalid UTF-8, NULs, control chars).
	for iter in 0 ..< 400 {
		clear(&buf)
		length := rng_intn(&rng, 256)
		for _ in 0 ..< length {
			append(&buf, u8(rng_next(&rng) & 0xFF))
		}
		verify_fuzzed_input(t, string(buf[:]), lim, theme, 1000 + iter)
	}

	// 3. 300 structured grammar-guided documents (tables, links, quotes, lists, fences, HTML).
	fragments := [?]string{
		"# Heading **bold** `code`\n",
		"## H2 [link](https://example.com/a_(b))\n",
		"> Quote > nested\n",
		">> Deep quote\n",
		"- [x] Done ~~old~~\n",
		"- [ ] Todo *em*\n",
		"  - Sub item ![img](pic.png)\n",
		"1. First\n2. Second\n",
		"| A | B | C |\n| :--- | :---: | ---: |\n| 1 | *2* | [3](https://x.io) |\n",
		"```odin\nx := 1\n```\n",
		"~~~\ncode\n~~~\n",
		"---\n",
		"***\n",
		"[ref]: https://ref.test \"title\"\n",
		"Use [ref][] and <https://auto.test> and <user@host.test>\n",
		"<script>alert(1)</script> <div>raw</div> &amp; &#x1F600; &#9999999;\n",
		"\n",
	}
	for iter in 0 ..< 300 {
		clear(&buf)
		nfrags := 1 + rng_intn(&rng, 16)
		for _ in 0 ..< nfrags {
			f := fragments[rng_intn(&rng, len(fragments))]
			append(&buf, ..transmute([]u8)f)
			// Occasionally mutate a random byte to create malformed syntax.
			if len(buf) > 0 && rng_intn(&rng, 3) == 0 {
				pos := rng_intn(&rng, len(buf))
				buf[pos] = alpha[rng_intn(&rng, len(alpha))]
			}
		}
		verify_fuzzed_input(t, string(buf[:]), lim, theme, 2000 + iter)
	}

	// 4. Adversarial pathological patterns (must finish fast without stack overflow or O(n^2) blowup).
	wide_hdr := strings.repeat("| a ", 200)
	defer delete(wide_hdr)
	wide_sep := strings.repeat("|---", 200)
	defer delete(wide_sep)
	img_open := strings.repeat("![", 300)
	defer delete(img_open)
	img_close := strings.repeat("](x)", 300)
	defer delete(img_close)

	adversarial := [?]string{
		strings.repeat("> ", 400),
		strings.repeat("- ", 200),
		strings.repeat("*", 500),
		strings.repeat("_a", 400),
		strings.repeat("` ", 400),
		strings.repeat("[a](", 300),
		strings.repeat("[[[", 300),
		strings.repeat("~", 500),
		strings.concatenate({wide_hdr, "\n", wide_sep}),
		strings.repeat("\\", 500),
		strings.repeat("&amp", 400),
		strings.concatenate({img_open, img_close}),
	}
	defer {
		for s in adversarial {
			delete(s)
		}
	}
	for s, idx in adversarial {
		verify_fuzzed_input(t, s, lim, theme, 3000 + idx)
	}
}
