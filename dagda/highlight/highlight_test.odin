#+test
package highlight

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"

@(private = "file")
has_token :: proc(toks: []Token, line: string, text: string, kind: Token_Kind) -> bool {
	for tok in toks {
		if tok.kind == kind && tok.start >= 0 && tok.end <= len(line) && line[tok.start:tok.end] == text {
			return true
		}
	}
	return false
}

@(test)
test_starter_languages_lookup_and_unknown_fallback :: proc(t: ^testing.T) {
	names := [?]string{
		"odin", "c", "cpp", "rust", "rs", "go", "python", "py",
		"javascript", "js", "typescript", "ts", "json", "toml",
		"yaml", "yml", "shell", "sh", "bash", "markdown", "md", "diff", "patch",
	}
	for name in names {
		lang := find_language(name)
		testing.expectf(t, lang != nil, "expected starter language %q to resolve", name)
	}
	testing.expect(t, find_language("ODIN") != nil)
	testing.expect(t, find_language("  rust  ") != nil)
	testing.expect(t, find_language("unknown-lang-xyz") == nil)
	testing.expect(t, find_language("") == nil)

	// Unknown language falls back cleanly to plain text (0 tokens, empty state).
	toks := make([dynamic]Token)
	defer delete(toks)
	st := lex_line(nil, "let x = 42 // comment", {}, &toks)
	testing.expect_value(t, st, Line_State{})
	testing.expect_value(t, len(toks), 0)
}

@(test)
test_custom_language_registration :: proc(t: ^testing.T) {
	reg: Registry
	defer registry_destroy(&reg)

	kw := [?]string{"select", "from", "where"}
	aliases := [?]string{"my-sql"}
	ok := register_language(&reg, Language{
		name                   = "sql",
		aliases                = aliases[:],
		profile                = .Generic,
		line_comment           = "--",
		strings                = {.Single_Quoted},
		case_insensitive_words = true,
		keywords               = kw[:],
	})
	testing.expect(t, ok)
	lang := find_language("my-sql", &reg)
	testing.expect(t, lang != nil)

	toks := make([dynamic]Token)
	defer delete(toks)
	line := "SELECT name FROM users WHERE id = 7 -- filter"
	_ = lex_line(lang, line, {}, &toks)
	testing.expect(t, has_token(toks[:], line, "SELECT", .Keyword))
	testing.expect(t, has_token(toks[:], line, "FROM", .Keyword))
	testing.expect(t, has_token(toks[:], line, "WHERE", .Keyword))
	testing.expect(t, has_token(toks[:], line, "7", .Number))
	testing.expect(t, has_token(toks[:], line, "-- filter", .Comment))
}

@(test)
test_all_starter_languages_lex_tokens :: proc(t: ^testing.T) {
	toks := make([dynamic]Token)
	defer delete(toks)

	// Odin
	{
		line := `main :: proc() -> int { return 42 } // hi`
		clear(&toks)
		_ = lex_line(find_language("odin"), line, {}, &toks)
		testing.expect(t, has_token(toks[:], line, "proc", .Keyword))
		testing.expect(t, has_token(toks[:], line, "int", .Type))
		testing.expect(t, has_token(toks[:], line, "return", .Keyword))
		testing.expect(t, has_token(toks[:], line, "42", .Number))
		testing.expect(t, has_token(toks[:], line, "// hi", .Comment))
	}
	// C
	{
		line := `#include <stdio.h>`
		clear(&toks)
		_ = lex_line(find_language("c"), line, {}, &toks)
		testing.expect(t, has_token(toks[:], line, "#include", .Attribute))
	}
	// Rust
	{
		line := `#[derive(Debug)] pub fn run<'a>(x: usize) -> Option<i32>`
		clear(&toks)
		_ = lex_line(find_language("rust"), line, {}, &toks)
		testing.expect(t, has_token(toks[:], line, "#[derive(Debug)]", .Attribute))
		testing.expect(t, has_token(toks[:], line, "pub", .Keyword))
		testing.expect(t, has_token(toks[:], line, "fn", .Keyword))
		testing.expect(t, has_token(toks[:], line, "'a", .Attribute))
		testing.expect(t, has_token(toks[:], line, "usize", .Type))
	}
	// Go
	{
		line := `func add(a int) error { return nil }`
		clear(&toks)
		_ = lex_line(find_language("go"), line, {}, &toks)
		testing.expect(t, has_token(toks[:], line, "func", .Keyword))
		testing.expect(t, has_token(toks[:], line, "add", .Function))
		testing.expect(t, has_token(toks[:], line, "nil", .Constant))
	}
	// Python
	{
		line := `@dataclass def greet(name: str): return f"hi {name}" # ok`
		clear(&toks)
		_ = lex_line(find_language("python"), line, {}, &toks)
		testing.expect(t, has_token(toks[:], line, "@dataclass", .Attribute))
		testing.expect(t, has_token(toks[:], line, "def", .Keyword))
		testing.expect(t, has_token(toks[:], line, `f"hi {name}"`, .String))
		testing.expect(t, has_token(toks[:], line, "# ok", .Comment))
	}
	// JavaScript & TypeScript
	{
		line := `export interface User { readonly id: number; active: boolean }`
		clear(&toks)
		_ = lex_line(find_language("typescript"), line, {}, &toks)
		testing.expect(t, has_token(toks[:], line, "interface", .Keyword))
		testing.expect(t, has_token(toks[:], line, "readonly", .Keyword))
		testing.expect(t, has_token(toks[:], line, "number", .Type))
	}
	// JSON
	{
		line := `  "count": 123, "ok": true, "msg": "hello"`
		clear(&toks)
		_ = lex_line(find_language("json"), line, {}, &toks)
		testing.expect(t, has_token(toks[:], line, `"count"`, .Attribute))
		testing.expect(t, has_token(toks[:], line, "123", .Number))
		testing.expect(t, has_token(toks[:], line, "true", .Constant))
		testing.expect(t, has_token(toks[:], line, `"hello"`, .String))
	}
	// TOML
	{
		line := `port = 8080 # default`
		clear(&toks)
		_ = lex_line(find_language("toml"), line, {}, &toks)
		testing.expect(t, has_token(toks[:], line, "port", .Attribute))
		testing.expect(t, has_token(toks[:], line, "8080", .Number))
		testing.expect(t, has_token(toks[:], line, "# default", .Comment))
	}
	// YAML
	{
		line := `  enabled: true # flag`
		clear(&toks)
		_ = lex_line(find_language("yaml"), line, {}, &toks)
		testing.expect(t, has_token(toks[:], line, "enabled", .Attribute))
		testing.expect(t, has_token(toks[:], line, "true", .Constant))
		testing.expect(t, has_token(toks[:], line, "# flag", .Comment))
	}
	// Shell
	{
		line := `for f in "$DIR"/*.odin; do echo $f; done`
		clear(&toks)
		_ = lex_line(find_language("shell"), line, {}, &toks)
		testing.expect(t, has_token(toks[:], line, "for", .Keyword))
		testing.expect(t, has_token(toks[:], line, `"$DIR"`, .String))
		testing.expect(t, has_token(toks[:], line, "echo", .Function))
		testing.expect(t, has_token(toks[:], line, "$f", .Attribute))
	}
	// Markdown
	{
		line := "## Heading"
		clear(&toks)
		_ = lex_line(find_language("markdown"), line, {}, &toks)
		testing.expect(t, has_token(toks[:], line, "## Heading", .Keyword))
	}
	// Diff
	{
		clear(&toks)
		_ = lex_line(find_language("diff"), "@@ -1,3 +1,4 @@", {}, &toks)
		testing.expect(t, has_token(toks[:], "@@ -1,3 +1,4 @@", "@@ -1,3 +1,4 @@", .Diff_Hunk))
		clear(&toks)
		_ = lex_line(find_language("diff"), "+added line", {}, &toks)
		testing.expect(t, has_token(toks[:], "+added line", "+added line", .Diff_Add))
		clear(&toks)
		_ = lex_line(find_language("diff"), "-removed line", {}, &toks)
		testing.expect(t, has_token(toks[:], "-removed line", "-removed line", .Diff_Remove))
	}
}

@(test)
test_multiline_comments_and_strings_carry_state :: proc(t: ^testing.T) {
	toks := make([dynamic]Token)
	defer delete(toks)

	// Odin nested block comments /* /* ... */ */
	odin := find_language("odin")
	st := lex_line(odin, "x := 1 /* outer", {}, &toks)
	testing.expect_value(t, st.mode, State_Mode.Block_Comment)
	testing.expect_value(t, st.depth, u16(1))

	clear(&toks)
	st = lex_line(odin, "/* inner */ still comment", st, &toks)
	testing.expect_value(t, st.mode, State_Mode.Block_Comment)
	testing.expect_value(t, st.depth, u16(1))
	testing.expect(t, has_token(toks[:], "/* inner */ still comment", "/* inner */ still comment", .Comment))

	clear(&toks)
	st = lex_line(odin, "end */ return 0", st, &toks)
	testing.expect_value(t, st.mode, State_Mode.Normal)
	testing.expect(t, has_token(toks[:], "end */ return 0", "end */", .Comment))
	testing.expect(t, has_token(toks[:], "end */ return 0", "return", .Keyword))

	// Python triple-quoted string across lines.
	py := find_language("python")
	clear(&toks)
	st = lex_line(py, `doc = """first line`, {}, &toks)
	testing.expect_value(t, st.mode, State_Mode.String_Triple_Double)
	clear(&toks)
	st = lex_line(py, `middle line`, st, &toks)
	testing.expect_value(t, st.mode, State_Mode.String_Triple_Double)
	testing.expect(t, has_token(toks[:], "middle line", "middle line", .String))
	clear(&toks)
	st = lex_line(py, `end""" + 1`, st, &toks)
	testing.expect_value(t, st.mode, State_Mode.Normal)
	testing.expect(t, has_token(toks[:], `end""" + 1`, `end"""`, .String))
	testing.expect(t, has_token(toks[:], `end""" + 1`, "1", .Number))

	// Rust raw string r#"..."# across lines.
	rs := find_language("rust")
	clear(&toks)
	st = lex_line(rs, `let s = r#"line 1 "quoted"`, {}, &toks)
	testing.expect_value(t, st.mode, State_Mode.String_Rust_Raw)
	testing.expect_value(t, st.delim_count, u8(1))
	clear(&toks)
	st = lex_line(rs, `still raw "#;`, st, &toks)
	testing.expect_value(t, st.mode, State_Mode.Normal)
	testing.expect(t, has_token(toks[:], `still raw "#;`, `still raw "#`, .String))

	// Markdown fenced code block across lines.
	md := find_language("markdown")
	clear(&toks)
	st = lex_line(md, "```odin", {}, &toks)
	testing.expect_value(t, st.mode, State_Mode.Markdown_Fence)
	clear(&toks)
	st = lex_line(md, "inside fence", st, &toks)
	testing.expect_value(t, st.mode, State_Mode.Markdown_Fence)
	testing.expect(t, has_token(toks[:], "inside fence", "inside fence", .String))
	clear(&toks)
	st = lex_line(md, "```", st, &toks)
	testing.expect_value(t, st.mode, State_Mode.Normal)
}

@(test)
test_incremental_edit_touches_only_one_line_on_100k_file :: proc(t: ^testing.T) {
	b: strings.Builder
	strings.builder_init(&b)
	defer strings.builder_destroy(&b)
	for i in 0 ..< 100_000 {
		fmt.sbprintf(&b, "line_%d :: proc(x: int) -> int {{ return x + %d }}\n", i, i)
	}

	doc: Document
	doc_init(&doc, "odin", strings.to_string(b))
	defer doc_destroy(&doc)

	testing.expect_value(t, doc_line_count(&doc), 100_000)
	// Lazy frontier: nothing lexed up front.
	testing.expect_value(t, doc.lexed_to, 0)

	// Ensure states for the whole document so edits inside the lexed range test convergence.
	_ = doc_ensure_states_to(&doc, 99_999)
	testing.expect_value(t, doc.lexed_to, 100_000)

	// Single-line edit that does not change outgoing state re-lexes ONLY 1 line!
	relexed := doc_edit_line(&doc, 50_000, "line_50000 :: proc(x: int) -> int { return x + 999999 }")
	testing.expect_value(t, relexed, 1)
	testing.expect_value(t, doc.last_relexed_lines, 1)

	// Opening an unclosed block comment near the top is bounded by
	// DEFAULT_EDIT_RELEX_BUDGET and pulls lexed_to back so the tail stays lazy.
	relexed_open := doc_edit_line(&doc, 10, "/* comment starts")
	testing.expect_value(t, relexed_open, DEFAULT_EDIT_RELEX_BUDGET)
	testing.expect_value(t, doc.last_relexed_lines, DEFAULT_EDIT_RELEX_BUDGET)
	testing.expect_value(t, doc.lexed_to, 10 + DEFAULT_EDIT_RELEX_BUDGET)
	testing.expect_value(t, doc.states[10].mode, State_Mode.Block_Comment)
	testing.expect_value(t, doc.states[10 + DEFAULT_EDIT_RELEX_BUDGET - 1].mode, State_Mode.Block_Comment)

	// Editing past the lazy frontier must NOT eagerly lex intermediate lines
	// and must report the true relexed count (0).
	relexed_past := doc_edit_line(&doc, 50_000, "line_50000 :: proc(x: int) -> int { return x + 777 }")
	testing.expect_value(t, relexed_past, 0)
	testing.expect_value(t, doc.last_relexed_lines, 0)
	testing.expect_value(t, doc.lexed_to, 10 + DEFAULT_EDIT_RELEX_BUDGET)

	// Restore line 10, place a closer on line 12, then reopen on line 10:
	// re-lexes line 10 (Normal->Block_Comment), line 11 (Block_Comment->Block_Comment),
	// line 12 (Block_Comment->Normal == old Normal) -> stops at 3 lines!
	_ = doc_edit_line(&doc, 10, "line_10 :: proc(x: int) -> int { return x + 10 }")
	_ = doc_edit_line(&doc, 12, "*/ line_12 :: proc(x: int) -> int { return x + 12 }")
	relexed_span := doc_edit_line(&doc, 10, "/* comment starts")
	testing.expect_value(t, relexed_span, 3)

	// Ensure to end, then appending one line re-lexes ONLY that 1 line!
	_ = doc_ensure_states_to(&doc, 99_999)
	relexed_app := doc_append_line(&doc, "// appended")
	testing.expect_value(t, relexed_app, 1)
	testing.expect_value(t, doc_line_count(&doc), 100_001)
}

@(test)
test_highlight_block_for_markdown_integration :: proc(t: ^testing.T) {
	code := "package main\n/* multi\nline */\nmain :: proc() { return }\n"
	blk := highlight_block("odin", code, theme_dark())
	defer highlighted_block_destroy(&blk)

	testing.expect(t, blk.recognized)
	testing.expect_value(t, blk.language, "odin")
	testing.expect_value(t, blk.line_count, 4)
	testing.expect(t, len(blk.spans) >= 5)

	// Verify span byte ranges match the original code string.
	found_pkg := false
	found_comment_line2 := false
	for sp in blk.spans {
		testing.expect(t, sp.start >= 0 && sp.start < sp.end && sp.end <= len(code))
		sub := code[sp.start:sp.end]
		if sub == "package" { found_pkg = true }
		if sub == "line */" { found_comment_line2 = true }
	}
	testing.expect(t, found_pkg)
	testing.expect(t, found_comment_line2)

	// Unknown language falls back to 0 spans without failing.
	plain := highlight_block("no-such-lang", "hello world\nsecond line", theme_light())
	defer highlighted_block_destroy(&plain)
	testing.expect(t, !plain.recognized)
	testing.expect_value(t, plain.line_count, 2)
	testing.expect_value(t, len(plain.spans), 0)
}

@(test)
test_diff_two_texts_word_diff_collapse_and_expand :: proc(t: ^testing.T) {
	old_b: strings.Builder
	new_b: strings.Builder
	strings.builder_init(&old_b)
	strings.builder_init(&new_b)
	defer strings.builder_destroy(&old_b)
	defer strings.builder_destroy(&new_b)

	// 25 lines with a change at line 2 and a change at line 22 -> middle collapses.
	for i in 1 ..= 25 {
		if i == 2 {
			fmt.sbprintln(&old_b, `msg := "hello world"`)
			fmt.sbprintln(&new_b, `msg := "hello dagda"`)
		} else if i == 22 {
			fmt.sbprintln(&old_b, "count := 10")
			fmt.sbprintln(&new_b, "count := 20")
		} else {
			fmt.sbprintf(&old_b, "unchanged_%d := %d\n", i, i)
			fmt.sbprintf(&new_b, "unchanged_%d := %d\n", i, i)
		}
	}

	d: Diff_Document
	diff_from_texts(&d, "odin", strings.to_string(old_b), strings.to_string(new_b), .Unified, 2)
	defer diff_doc_destroy(&d)

	// Must have at least 1 collapsed region between the two hunks.
	testing.expect(t, len(d.regions) >= 1)
	testing.expect(t, !d.regions[0].expanded)
	rows_before := len(d.rows)

	// Word-level diff on line 2 must highlight only "world" -> "dagda" (not the whole line!).
	found_word_rem := false
	found_word_add := false
	for row in d.rows {
		if row.left_kind == .Removed && strings.contains(row.left_text, "world") {
			for w in row.left_words {
				if row.left_text[w.start:w.end] == "world" {
					found_word_rem = true
				}
			}
		}
		if row.left_kind == .Added && strings.contains(row.left_text, "dagda") {
			for w in row.left_words {
				if row.left_text[w.start:w.end] == "dagda" {
					found_word_add = true
				}
			}
		}
	}
	testing.expect(t, found_word_rem)
	testing.expect(t, found_word_add)

	// Expanding the collapsed region increases row count by region.count - 1.
	reg_count := d.regions[0].count
	reg_id := d.regions[0].id
	testing.expect(t, diff_expand_region_by_id(&d, reg_id))
	testing.expect(t, d.regions[0].expanded)
	testing.expect_value(t, len(d.rows), rows_before - 1 + reg_count)

	// Switching to side-by-side pairs removed & added on the same row.
	diff_set_layout(&d, .Side_By_Side)
	paired := false
	for row in d.rows {
		if !row.is_banner && row.left_kind == .Removed && row.right_kind == .Added {
			paired = true
			break
		}
	}
	testing.expect(t, paired)
}

@(test)
test_diff_from_unified_patch :: proc(t: ^testing.T) {
	patch := `--- a/counter.odin
+++ b/counter.odin
@@ -10,4 +10,5 @@
 main :: proc() {
-    count := 0
+    count := 1
+    fmt.println(count)
 }
`
	d: Diff_Document
	diff_from_unified(&d, "odin", patch, .Unified)
	defer diff_doc_destroy(&d)

	has_hdr := false
	has_hunk := false
	has_rem := false
	has_add := false
	for row in d.rows {
		if row.is_banner && row.banner_kind == .File_Header { has_hdr = true }
		if row.is_banner && row.banner_kind == .Hunk_Header { has_hunk = true }
		if !row.is_banner && row.left_kind == .Removed && row.left_line_no == 11 { has_rem = true }
		if !row.is_banner && row.left_kind == .Added && row.right_line_no == 11 { has_add = true }
	}
	testing.expect(t, has_hdr)
	testing.expect(t, has_hunk)
	testing.expect(t, has_rem)
	testing.expect(t, has_add)

	diff_set_layout(&d, .Side_By_Side)
	testing.expect(t, len(d.rows) > 0)
}

@(test)
test_word_diff_pure_insertions_and_deletions_no_leak :: proc(t: ^testing.T) {
	// Direct compute_word_diff: empty side must return nil (no backing leak).
	os1, ns1 := compute_word_diff("foo", "foo bar")
	defer delete(os1)
	defer delete(ns1)
	testing.expect_value(t, len(os1), 0)
	testing.expect(t, raw_data(os1) == nil)
	testing.expect(t, len(ns1) > 0)

	os2, ns2 := compute_word_diff("foo bar", "foo")
	defer delete(os2)
	defer delete(ns2)
	testing.expect(t, len(os2) > 0)
	testing.expect_value(t, len(ns2), 0)
	testing.expect(t, raw_data(ns2) == nil)

	os3, ns3 := compute_word_diff("alpha omega", "alpha middle omega")
	defer delete(os3)
	defer delete(ns3)
	testing.expect_value(t, len(os3), 0)
	testing.expect(t, raw_data(os3) == nil)
	testing.expect(t, len(ns3) > 0)

	// Full diff_from_texts & diff_from_unified with pure insertions and pure
	// deletions inside modified lines (run under ODIN_TEST_FAIL_ON_BAD_MEMORY).
	old_src := "foo\nalpha middle omega\none two three\n"
	new_src := "foo bar\nalpha omega\none three\n"
	d: Diff_Document
	diff_from_texts(&d, "odin", old_src, new_src, .Unified, 3)
	defer diff_doc_destroy(&d)

	saw_pure_ins := false
	saw_pure_del := false
	for e in d.entries {
		if e.kind == .Added && e.text == "foo bar" && len(e.words) > 0 {
			saw_pure_ins = true
		}
		if e.kind == .Removed && e.text == "alpha middle omega" && len(e.words) > 0 {
			saw_pure_del = true
		}
	}
	testing.expect(t, saw_pure_ins)
	testing.expect(t, saw_pure_del)
}

@(test)
test_unified_diff_hunk_counts_special_prefixes_and_git_preamble :: proc(t: ^testing.T) {
	// Covers:
	//   - Git preamble metadata (diff --git, new file mode, index, Binary files differ)
	//     kept as unnumbered File_Header metadata (never numbered Context lines).
	//   - Removed SQL/Lua "--" comments (raw "--- old comment") inside a hunk.
	//   - Removed/added YAML "---" document markers (raw "----" and "+---").
	//   - Added "++ " lines (raw "+++ counter" and "++++").
	//   - Accurate line numbering across all following lines and hunks.
	patch := `diff --git a/query.sql b/query.sql
old mode 100644
new mode 100755
index 1234567..89abcdef 100755
--- a/query.sql
+++ b/query.sql
@@ -1,4 +1,4 @@
 SELECT 1;
--- old sql comment
+-- new sql comment
----
+---
 SELECT 2;
diff --git a/inc.c b/inc.c
new file mode 100644
index 0000000..1111111
--- /dev/null
+++ b/inc.c
@@ -0,0 +1,3 @@
+++ count;
++++
+return count;
diff --git a/logo.png b/logo.png
index aaaaaaa..bbbbbbb 100644
Binary files a/logo.png and b/logo.png differ
Binary files differ
`
	d: Diff_Document
	diff_from_unified(&d, "", patch, .Unified)
	defer diff_doc_destroy(&d)

	found_sql_rem := false
	found_yaml_rem := false
	found_yaml_add := false
	found_select2_ok := false
	found_pp_add := false
	found_ppp_add := false
	found_new_mode_hdr := false
	found_binary_hdr := false

	for e in d.entries {
		// Preamble lines must NEVER become numbered Context lines.
		if e.kind == .Context {
			testing.expect(t, !strings.has_prefix(e.text, "new file mode"))
			testing.expect(t, !strings.has_prefix(e.text, "old mode"))
			testing.expect(t, !strings.has_prefix(e.text, "Binary files"))
			testing.expect(t, !strings.has_prefix(e.text, "diff --git"))
			testing.expect(t, !strings.has_prefix(e.text, "index "))
		}
		if e.kind == .File_Header {
			testing.expect_value(t, e.old_line_no, 0)
			testing.expect_value(t, e.new_line_no, 0)
			if strings.has_prefix(e.text, "new file mode") { found_new_mode_hdr = true }
			if strings.has_prefix(e.text, "Binary files") { found_binary_hdr = true }
		}
		if e.kind == .Removed && e.text == "-- old sql comment" && e.old_line_no == 2 {
			found_sql_rem = true
		}
		if e.kind == .Removed && e.text == "---" && e.old_line_no == 3 {
			found_yaml_rem = true
		}
		if e.kind == .Added && e.text == "---" && e.new_line_no == 3 {
			found_yaml_add = true
		}
		if e.kind == .Context && e.text == "SELECT 2;" && e.old_line_no == 4 && e.new_line_no == 4 {
			found_select2_ok = true
		}
		if e.kind == .Added && e.text == "++ count;" && e.new_line_no == 1 {
			found_pp_add = true
		}
		if e.kind == .Added && e.text == "+++" && e.new_line_no == 2 {
			found_ppp_add = true
		}
	}

	testing.expect(t, found_sql_rem)
	testing.expect(t, found_yaml_rem)
	testing.expect(t, found_yaml_add)
	testing.expect(t, found_select2_ok)
	testing.expect(t, found_pp_add)
	testing.expect(t, found_ppp_add)
	testing.expect(t, found_new_mode_hdr)
	testing.expect(t, found_binary_hdr)
}

@(test)
test_lexer_markdown_fence_js_template_escape_and_nested_depth_saturation :: proc(t: ^testing.T) {
	toks := make([dynamic]Token)
	defer delete(toks)

	// 1. Markdown closing fence followed by non-whitespace text must NOT close the block.
	md := find_language("markdown")
	st := lex_line(md, "```odin", {}, &toks)
	testing.expect_value(t, st.mode, State_Mode.Markdown_Fence)

	clear(&toks)
	st = lex_line(md, "``` python", st, &toks)
	testing.expect_value(t, st.mode, State_Mode.Markdown_Fence)
	testing.expect(t, has_token(toks[:], "``` python", "``` python", .String))

	clear(&toks)
	st = lex_line(md, "```   ", st, &toks)
	testing.expect_value(t, st.mode, State_Mode.Normal)

	// 2. Escaped backtick inside JS & TS template literals (single-line & multi-line).
	for name in ([?]string{"javascript", "typescript"}) {
		lang := find_language(name)
		line := "const s = `hello \\`world\\` \\\\` + 42"
		clear(&toks)
		st = lex_line(lang, line, {}, &toks)
		testing.expect_value(t, st.mode, State_Mode.Normal)
		testing.expect(t, has_token(toks[:], line, "`hello \\`world\\` \\\\`", .String))
		testing.expect(t, has_token(toks[:], line, "42", .Number))

		// Multi-line JS/TS template with escaped backticks on both lines.
		clear(&toks)
		st = lex_line(lang, "const m = `line1 \\`still", {}, &toks)
		testing.expect_value(t, st.mode, State_Mode.String_Backtick)
		clear(&toks)
		st = lex_line(lang, "still \\`inside\\` done` + 9", st, &toks)
		testing.expect_value(t, st.mode, State_Mode.Normal)
		testing.expect(t, has_token(toks[:], "still \\`inside\\` done` + 9", "still \\`inside\\` done`", .String))
		testing.expect(t, has_token(toks[:], "still \\`inside\\` done` + 9", "9", .Number))
	}
	// Odin/Go raw backtick strings still do NOT treat backslash as escape.
	odin := find_language("odin")
	clear(&toks)
	st = lex_line(odin, "s := `raw\\` + 7", {}, &toks)
	testing.expect_value(t, st.mode, State_Mode.Normal)
	testing.expect(t, has_token(toks[:], "s := `raw\\` + 7", "`raw\\`", .String))
	testing.expect(t, has_token(toks[:], "s := `raw\\` + 7", "7", .Number))

	// 3. Odin & Rust nested block comment depth saturates at max(u16) instead of wrapping.
	for name in ([?]string{"odin", "rust"}) {
		lang := find_language(name)
		near_max := Line_State{mode = .Block_Comment, depth = max(u16) - 1}
		clear(&toks)
		st = lex_line(lang, "/* /* /* still comment", near_max, &toks)
		testing.expect_value(t, st.mode, State_Mode.Block_Comment)
		testing.expect_value(t, st.depth, max(u16))
		testing.expect(t, has_token(toks[:], "/* /* /* still comment", "/* /* /* still comment", .Comment))
	}
}

@(test)
test_document_10000_edits_keep_memory_flat :: proc(t: ^testing.T) {
	tracker: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracker, context.allocator)
	defer mem.tracking_allocator_destroy(&tracker)
	ta := mem.tracking_allocator(&tracker)

	doc: Document
	doc_init(&doc, "odin", "line_0 := 0\nline_1 := 1\nline_2 := 2\nline_3 := 3\n", nil, ta)
	defer doc_destroy(&doc)

	// Warm up owned line slots for 4 lines.
	buf: [128]u8
	for i in 0 ..< 4 {
		s := fmt.bprintf(buf[:], "line_%d := %d // warm", i, i)
		_ = doc_edit_line(&doc, i, s)
	}
	baseline_bytes := tracker.current_memory_allocated

	// Perform 10,000 edits across the lines; memory must stay flat.
	for step in 0 ..< 10_000 {
		idx := step % 4
		s := fmt.bprintf(buf[:], "line_%d := %d // edit step %d", idx, step, step)
		_ = doc_edit_line(&doc, idx, s)
	}
	after_bytes := tracker.current_memory_allocated
	testing.expectf(
		t,
		after_bytes <= baseline_bytes + 4096,
		"expected flat memory after 10,000 edits: baseline=%d after=%d",
		baseline_bytes, after_bytes,
	)

	// Verify doc_destroy releases everything with zero leaks.
	doc_destroy(&doc)
	testing.expect_value(t, tracker.current_memory_allocated, i64(0))
	testing.expect_value(t, len(tracker.bad_free_array), 0)
}

@(test)
test_document_borrowed_storage_survives_edits_and_shrinks_until_next_frame :: proc(t: ^testing.T) {
	tracker: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracker, context.allocator)
	defer mem.tracking_allocator_destroy(&tracker)
	ta := mem.tracking_allocator(&tracker)

	doc: Document
	doc_init(&doc, "odin", "initial_line_0\ninitial_line_1\n", nil, ta)
	defer doc_destroy(&doc)

	// Build a large (>4096 B) line so shrinking triggers the shrink-reclaim path.
	big_b: strings.Builder
	strings.builder_init(&big_b)
	defer strings.builder_destroy(&big_b)
	for i in 0 ..< 512 {
		fmt.sbprintf(&big_b, "chunk_%04d_", i)
	}
	big_line := strings.to_string(big_b)
	testing.expect(t, len(big_line) > 4096)

	// 1. Frame 1 borrows from doc.backing; editing line 0 to big_line must keep
	//    Frame 1's borrowed string intact until Frame 2.
	doc_begin_frame(&doc)
	frame1_line0 := doc_line(&doc, 0)
	_ = doc_edit_line(&doc, 0, big_line)
	testing.expect_value(t, frame1_line0, "initial_line_0")
	testing.expect_value(t, doc_line(&doc, 0), big_line)

	// 2. Frame 2 borrows big_line (from owned_lines); shrinking line 0 to a tiny
	//    string BEFORE Frame 3 must NOT free or overwrite Frame 2's 8 KiB buffer!
	doc_begin_frame(&doc)
	frame2_line0 := doc_line(&doc, 0)
	testing.expect_value(t, frame2_line0, big_line)
	bytes_before_shrink := tracker.current_memory_allocated

	_ = doc_edit_line(&doc, 0, "tiny")
	_ = doc_edit_line(&doc, 0, "tiny2")
	// Frame 2's borrowed text must STILL be readable and untouched!
	testing.expect_value(t, frame2_line0, big_line)
	testing.expect_value(t, doc_line(&doc, 0), "tiny2")
	// Retired big buffer is still alive until the next doc_begin_frame.
	testing.expect(t, len(doc.retired_bufs) >= 1)
	testing.expect(t, tracker.current_memory_allocated >= bytes_before_shrink)

	// 3. Frame 3 starts: doc_begin_frame frees the retired big buffer, and
	//    Frame 3 borrows "tiny2". A same-size rewrite before Frame 4 must NOT
	//    corrupt Frame 3's borrowed "tiny2"!
	doc_begin_frame(&doc)
	testing.expect_value(t, len(doc.retired_bufs), 0)
	testing.expect(t, tracker.current_memory_allocated < bytes_before_shrink)

	frame3_line0 := doc_line(&doc, 0)
	testing.expect_value(t, frame3_line0, "tiny2")
	_ = doc_edit_line(&doc, 0, "XXXXX")
	testing.expect_value(t, frame3_line0, "tiny2")
	testing.expect_value(t, doc_line(&doc, 0), "XXXXX")

	// 4. Replacing the whole document via doc_set_text before Frame 4 must also
	//    keep Frame 3's borrowed lines (both owned and backing) valid until Frame 4.
	frame3_line1 := doc_line(&doc, 1)
	testing.expect_value(t, frame3_line1, "initial_line_1")
	doc_set_text(&doc, "odin", "replacement_0\nreplacement_1\n")
	testing.expect_value(t, frame3_line0, "tiny2")
	testing.expect_value(t, frame3_line1, "initial_line_1")
	testing.expect_value(t, doc_line(&doc, 0), "replacement_0")

	// Frame 4 releases retired strings & buffers.
	doc_begin_frame(&doc)
	testing.expect_value(t, len(doc.retired_bufs), 0)
	testing.expect_value(t, len(doc.retired_strings), 0)

	// Destroy releases everything with zero leaks and zero bad frees.
	doc_destroy(&doc)
	testing.expect_value(t, tracker.current_memory_allocated, i64(0))
	testing.expect_value(t, len(tracker.bad_free_array), 0)
}

@(test)
test_myers_linear_space_correctness_and_20k_diff_memory_bound :: proc(t: ^testing.T) {
	// 1. Verify reconstruction and exact minimal edit distance against DP LCS
	//    on 40 deterministic pseudo-random pairs of sequences.
	state: u64 = 0x9E37_79B9_7F4A_7C15
	next_u32 :: proc(s: ^u64) -> u32 {
		s^ = s^ * 6364136223846793005 + 1442695040888963407
		return u32(s^ >> 32)
	}
	alphabet := [?]string{"a", "b", "c", "d", "e", "f"}

	for _ in 0 ..< 40 {
		n := int(next_u32(&state) % 24)
		m := int(next_u32(&state) % 24)
		a := make([]string, n, context.temp_allocator)
		b := make([]string, m, context.temp_allocator)
		defer delete(a, context.temp_allocator)
		defer delete(b, context.temp_allocator)
		for i in 0 ..< n { a[i] = alphabet[next_u32(&state) % u32(len(alphabet))] }
		for j in 0 ..< m { b[j] = alphabet[next_u32(&state) % u32(len(alphabet))] }

		ops := compute_line_diff_ops(a, b, context.temp_allocator)
		defer delete(ops)

		// Reconstruct old and new sequences from ops and count edits.
		oi, ni, edits := 0, 0, 0
		for op in ops {
			#partial switch op.kind {
			case .Context:
				testing.expect_value(t, op.old_idx, oi)
				testing.expect_value(t, op.new_idx, ni)
				testing.expect_value(t, a[oi], b[ni])
				oi += 1
				ni += 1
			case .Removed:
				testing.expect_value(t, op.old_idx, oi)
				oi += 1
				edits += 1
			case .Added:
				testing.expect_value(t, op.new_idx, ni)
				ni += 1
				edits += 1
			}
		}
		testing.expect_value(t, oi, n)
		testing.expect_value(t, ni, m)

		// Exact DP LCS edit distance check.
		stride := m + 1
		dp := make([]int, (n + 1) * stride, context.temp_allocator)
		defer delete(dp, context.temp_allocator)
		for i := n - 1; i >= 0; i -= 1 {
			for j := m - 1; j >= 0; j -= 1 {
				if a[i] == b[j] {
					dp[i * stride + j] = dp[(i + 1) * stride + (j + 1)] + 1
				} else {
					dp[i * stride + j] = max(dp[(i + 1) * stride + j], dp[i * stride + (j + 1)])
				}
			}
		}
		want_edits := n + m - 2 * dp[0]
		testing.expect_value(t, edits, want_edits)
	}

	// 2. Two completely different 20,000-line files must stay strictly bounded
	//    in working memory (well below the old 134 MB O(D^2) blowup).
	old_b, new_b: strings.Builder
	strings.builder_init_len_cap(&old_b, 0, 20_000 * 24)
	strings.builder_init_len_cap(&new_b, 0, 20_000 * 24)
	defer strings.builder_destroy(&old_b)
	defer strings.builder_destroy(&new_b)
	for i in 0 ..< 20_000 {
		fmt.sbprintf(&old_b, "old_unique_line_%d\n", i)
		fmt.sbprintf(&new_b, "new_unique_line_%d\n", i)
	}

	temp_tracker: mem.Tracking_Allocator
	mem.tracking_allocator_init(&temp_tracker, context.temp_allocator)
	defer mem.tracking_allocator_destroy(&temp_tracker)

	d: Diff_Document
	{
		context.temp_allocator = mem.tracking_allocator(&temp_tracker)
		diff_from_texts(&d, "", strings.to_string(old_b), strings.to_string(new_b), .Unified, 3)
	}
	defer diff_doc_destroy(&d)

	// Linear-space Myers + ops scratch must stay well under 8 MB peak (vs 134 MB before).
	testing.expectf(
		t,
		temp_tracker.peak_memory_allocated < 8 * 1024 * 1024,
		"expected bounded Myers peak temp memory < 8 MB, got %d bytes",
		temp_tracker.peak_memory_allocated,
	)
	testing.expect_value(t, len(d.entries), 40_000)
}
