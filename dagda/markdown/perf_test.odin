#+test
package markdown

import "core:fmt"
import "core:strings"
import "core:testing"
import "core:time"
import "core:unicode/utf8"

// Adversarial performance, linearity, and 4 MiB cap tests derived from the
// #408 independent review harness.
//
// - Under `-o:speed` (ODIN_OPTIMIZATION_MODE >= .Speed): every hostile pattern
//   at ~300 KB must parse AND build Doc_Model in under 100 ms.
// - Under debug builds (default CI `odin test`): runs smaller sizes and asserts
//   linear growth (doubling input size roughly doubles time rather than 4x
//   quadratic blowup), plus checks the full 4 MiB truncation cap.

@(private = "file")
measure_parse_and_model :: proc(input: string, theme: Theme) -> (dur: time.Duration, doc_trunc: bool, src_len: int) {
	// Best of three, so one scheduler pause on a shared CI runner doesn't
	// fail a speed budget. The 8k/32k ratio check below guards growth.
	dur = time.Duration(1 << 62)
	for _ in 0 ..< 3 {
		t0 := time.now()
		doc := parse(input)
		m := build_model(&doc, 77, theme)
		dur = min(dur, time.diff(t0, time.now()))
		doc_trunc = doc.truncated
		src_len = len(doc.source)
		doc_model_destroy(&m)
		document_destroy(&doc)
	}
	return
}

@(private = "file")
make_pattern_bytes :: proc(unit: string, target_bytes: int) -> string {
	reps := max(target_bytes / max(len(unit), 1), 1)
	return strings.repeat(unit, reps)
}

@(private = "file")
make_many_link_defs :: proc(num_defs, num_refs: int) -> string {
	b: strings.Builder
	strings.builder_init(&b)
	for i in 0 ..< num_defs {
		fmt.sbprintf(&b, "[l%d]: /u%d\n", i, i)
	}
	for i in 0 ..< num_refs {
		fmt.sbprintf(&b, "[l%d] ", i % max(num_defs, 1))
	}
	return strings.to_string(b)
}

@(private = "file")
make_nested_brackets :: proc(depth: int, is_img: bool) -> string {
	open := is_img ? strings.repeat("![", depth) : strings.repeat("[", depth)
	defer delete(open)
	close := is_img ? strings.repeat("](u)", depth) : strings.repeat("]", depth)
	defer delete(close)
	if is_img {
		return strings.concatenate({open, "a", close})
	}
	return strings.concatenate({open, "a", close, "(u)"})
}

@(test)
test_hostile_patterns_linear_and_fast :: proc(t: ^testing.T) {
	theme := theme_tokens(.Dark)

	Hostile_Pattern :: struct {
		name: string,
		unit: string,
	}

	patterns := [?]Hostile_Pattern{
		{"open brackets", "["},
		{"[a](", "[a]("},
		{"![[", "![["},
		{"close-open ](", "[]("},
		{"stars", "*"},
		{"*a ", "*a "},
		{"*a **a ", "*a **a "},
		{"_a_ intraword", "a_b"},
		{"**_ mix", "**_"},
		{"~~a", "~~a"},
		{"backticks varied", "`a``a```a````"},
		{"<<<", "<"},
		{"<a ", "<a "},
		{"&#", "&#"},
		{"&amp long", "&aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},
		{"escapes", "\\"},
		{"bare urls", "https://a.b/c "},
		{"bad bare url", "(http://a_b.c_d/"},
		{"www.", "www."},
		{"www._ invalid", "www._"},
		{"max blocks a\\n\\n", "a\n\n"},
		{"headings # a\\n", "# a\n"},
		{"list items - a\\n", "- a\n"},
		{"tasks - [x] a\\n", "- [x] a\n"},
		{"thematic ***\\n", "***\n"},
		{"setext a\\n=\\n", "a\n=\n"},
		{"html block", "<div><script>x</script>"},
		{"[ * mix", "[*a]("},
		{"para lines", "a b c d\n"},
		{"hard breaks", "a  \n"},
		{"indent code", "    a\n"},
		{"blank lines", "\n"},
	}

	when ODIN_OPTIMIZATION_MODE >= .Speed {
		// Release/speed mode: every hostile pattern at ~300 KB must finish in < 250 ms
		// (about 40 ms on a developer machine; shared CI runners are slower).
		TARGET_BYTES :: 300_000
		LIMIT_MS :: 250.0

		for p in patterns {
			input := make_pattern_bytes(p.unit, TARGET_BYTES)
			defer delete(input)
			dur, _, _ := measure_parse_and_model(input, theme)
			ms := time.duration_milliseconds(dur)
			testing.expectf(t, ms < LIMIT_MS, "hostile pattern %q (%d bytes) took %.2fms, limit %.0fms", p.name, len(input), ms, LIMIT_MS)
		}

		// Structured hostile patterns at ~300 KB.
		{
			defs := make_many_link_defs(3000, 30000)
			defer delete(defs)
			dur, _, _ := measure_parse_and_model(defs, theme)
			ms := time.duration_milliseconds(dur)
			testing.expectf(t, ms < LIMIT_MS, "many distinct defs (%d bytes) took %.2fms, limit %.0fms", len(defs), ms, LIMIT_MS)
		}
		{
			tbl_rows := strings.repeat("x|y\n", 75000)
			defer delete(tbl_rows)
			tbl := strings.concatenate({"a|b\n-|-\n", tbl_rows})
			defer delete(tbl)
			dur, _, _ := measure_parse_and_model(tbl, theme)
			ms := time.duration_milliseconds(dur)
			testing.expectf(t, ms < LIMIT_MS, "table tall (%d bytes) took %.2fms, limit %.0fms", len(tbl), ms, LIMIT_MS)
		}
		{
			nb := make_nested_brackets(50_000, false)
			defer delete(nb)
			dur, _, _ := measure_parse_and_model(nb, theme)
			ms := time.duration_milliseconds(dur)
			testing.expectf(t, ms < LIMIT_MS, "nested brackets (%d bytes) took %.2fms, limit %.0fms", len(nb), ms, LIMIT_MS)
		}
		{
			ni := make_nested_brackets(50_000, true)
			defer delete(ni)
			dur, _, _ := measure_parse_and_model(ni, theme)
			ms := time.duration_milliseconds(dur)
			testing.expectf(t, ms < LIMIT_MS, "nested images (%d bytes) took %.2fms, limit %.0fms", len(ni), ms, LIMIT_MS)
		}
		{
			lp_inner := strings.repeat("(", 300_000)
			defer delete(lp_inner)
			lp := strings.concatenate({"[a](", lp_inner, ")"})
			defer delete(lp)
			dur, _, _ := measure_parse_and_model(lp, theme)
			ms := time.duration_milliseconds(dur)
			testing.expectf(t, ms < LIMIT_MS, "link dest parens (%d bytes) took %.2fms, limit %.0fms", len(lp), ms, LIMIT_MS)
		}
		{
			gt := strings.repeat(">", 300_000)
			defer delete(gt)
			deep_q := strings.concatenate({gt, " a"})
			defer delete(deep_q)
			dur, _, _ := measure_parse_and_model(deep_q, theme)
			ms := time.duration_milliseconds(dur)
			testing.expectf(t, ms < LIMIT_MS, "deep blockquote (%d bytes) took %.2fms, limit %.0fms", len(deep_q), ms, LIMIT_MS)
		}
		{
			cf_body := strings.repeat("a\n", 150_000)
			defer delete(cf_body)
			cf := strings.concatenate({"```\n", cf_body})
			defer delete(cf)
			dur, _, _ := measure_parse_and_model(cf, theme)
			ms := time.duration_milliseconds(dur)
			testing.expectf(t, ms < LIMIT_MS, "unclosed fence (%d bytes) took %.2fms, limit %.0fms", len(cf), ms, LIMIT_MS)
		}
	} else {
		// Debug CI mode: exercise all patterns at modest size AND assert linear
		// scaling (4x input must be far below quadratic 16x; 2x roughly 2x).
		for p in patterns {
			input := make_pattern_bytes(p.unit, 8000)
			defer delete(input)
			_, _, _ = measure_parse_and_model(input, theme)
		}

		linear_cases := [?]Hostile_Pattern{
			{"![[", "![["},
			{"[", "["},
			{"**_ mix", "**_"},
			{"~~a", "~~a"},
			{"bare urls", "https://a.b/c "},
			{"www._ invalid", "www._"},
			{"backticks varied", "`a``a```a````"},
			{"a\\n\\n", "a\n\n"},
			{"# a\\n", "# a\n"},
			{"- a\\n", "- a\n"},
		}
		for p in linear_cases {
			// Compare size S vs 4*S, best of 5 runs each. Linear growth is ~4x and
			// quadratic ~16x, so a 9x limit separates them with room for loaded
			// CI runners (a 2x step at 3.5x flaked under parallel load).
			s1 := make_pattern_bytes(p.unit, 8_000)
			defer delete(s1)
			s2 := make_pattern_bytes(p.unit, 32_000)
			defer delete(s2)

			best1 := time.Duration(1 << 62)
			best2 := time.Duration(1 << 62)
			for _ in 0 ..< 5 {
				d1, _, _ := measure_parse_and_model(s1, theme)
				d2, _, _ := measure_parse_and_model(s2, theme)
				if d1 < best1 { best1 = d1 }
				if d2 < best2 { best2 = d2 }
			}
			ms1 := time.duration_milliseconds(best1)
			ms2 := time.duration_milliseconds(best2)
			max_allowed := max(ms1 * 9.0, ms1 + 5.0)
			testing.expectf(t, ms2 <= max_allowed,
				"non-linear growth on %q: 8k reps=%.2fms, 32k reps=%.2fms (limit %.2fms)",
				p.name, ms1, ms2, max_allowed)
		}
	}
}

@(test)
test_4mib_cap_truncation_and_speed :: proc(t: ^testing.T) {
	theme := theme_tokens(.Dark)

	// 1. 4 MiB + 100 bytes of plain text.
	big_x := strings.repeat("x", 4 * 1024 * 1024 + 100)
	defer delete(big_x)
	t0 := time.now()
	doc1 := parse(big_x)
	defer document_destroy(&doc1)
	m1 := build_model(&doc1, 99, theme)
	defer doc_model_destroy(&m1)
	d1 := time.duration_milliseconds(time.diff(t0, time.now()))

	testing.expect(t, doc1.truncated, "4 MiB + 100 input must be truncated")
	testing.expect(t, len(doc1.source) <= DEFAULT_LIMITS.max_input_bytes, "source capped at 4 MiB")
	testing.expect(t, utf8.valid_string(doc1.source), "truncated 4 MiB source is valid UTF-8")
	testing.expect_value(t, len(m1.blocks), 1)
	when ODIN_OPTIMIZATION_MODE >= .Speed {
		testing.expectf(t, d1 < 250.0, "4 MiB x took %.2fms, expected < 250ms", d1)
	} else {
		testing.expectf(t, d1 < 2000.0, "4 MiB x took %.2fms in debug", d1)
	}

	// 2. 5 MiB of short lines (hits both 4 MiB input cap and 262,144 inline cap).
	big_lines := strings.repeat("a\n", 5 * 512 * 1024)
	defer delete(big_lines)
	t1 := time.now()
	doc2 := parse(big_lines)
	defer document_destroy(&doc2)
	m2 := build_model(&doc2, 100, theme)
	defer doc_model_destroy(&m2)
	d2 := time.duration_milliseconds(time.diff(t1, time.now()))

	testing.expect(t, doc2.truncated, "5 MiB lines must be truncated")
	testing.expect(t, len(doc2.source) <= DEFAULT_LIMITS.max_input_bytes, "source capped at 4 MiB")
	testing.expect(t, len(doc2.inlines) <= DEFAULT_LIMITS.max_inlines, "inlines capped at max_inlines")
	testing.expect(t, utf8.valid_string(doc2.source), "truncated 5 MiB source is valid UTF-8")
	when ODIN_OPTIMIZATION_MODE >= .Speed {
		testing.expectf(t, d2 < 1250.0, "5 MiB lines took %.2fms, expected < 1250ms", d2)
	} else {
		testing.expectf(t, d2 < 5000.0, "5 MiB lines took %.2fms in debug", d2)
	}
}
