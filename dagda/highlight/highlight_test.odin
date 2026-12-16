#+test
package highlight

import "core:fmt"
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

	// Opening a block comment on line 10 and closing it on line 12 stops at line 12!
	relexed_open := doc_edit_line(&doc, 10, "/* comment starts")
	// Without a closing */, it runs to end of lexed_to — test a bounded 3-line span first:
	_ = relexed_open
	// Restore line 10, then place a closer on line 12 first, then opener on line 10.
	_ = doc_edit_line(&doc, 10, "line_10 :: proc(x: int) -> int { return x + 10 }")
	_ = doc_edit_line(&doc, 12, "*/ line_12 :: proc(x: int) -> int { return x + 12 }")
	relexed_span := doc_edit_line(&doc, 10, "/* comment starts")
	// Re-lexes line 10 (Normal->Block_Comment), line 11 (Block_Comment->Block_Comment),
	// line 12 (Block_Comment->Normal == old Normal) -> stops at 3 lines!
	testing.expect_value(t, relexed_span, 3)

	// Appending one line re-lexes ONLY that 1 line!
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
