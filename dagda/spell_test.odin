#+test
#+build !js
package dagda

import "core:compress/deflate"
import "core:slice"
import "core:testing"
import "dagda:dagda/spelldict"

// #158: word segmentation, the bundled checker and its suggestions.

@(private = "file")
words_of :: proc(text: string, out: ^[dynamic]string) {
	ranges := make([dynamic]Spell_Range, context.temp_allocator)
	_ = spell_words(text, &ranges)
	clear(out)
	for r in ranges {
		append(out, text[r.start:r.end])
	}
}

@(test)
test_spell_segmentation :: proc(t: ^testing.T) {
	got := make([dynamic]string, context.temp_allocator)
	defer free_all(context.temp_allocator)
	words_of("Don't stop, café’s naïve résumé!", &got)
	testing.expect(t, slice.equal(got[:], []string{"Don't", "stop", "café’s", "naïve", "résumé"}), "plain words")
	// Skipped: single letters, digits, ALL CAPS, camelCase, addresses, paths,
	// non-Latin scripts.
	words_of("a I x2 NASA iPhone mail@example.com https://x.org/teh file.txt 日本語 Привет ok", &got)
	testing.expectf(t, slice.equal(got[:], []string{"ok"}), "skips: %v", got[:])
	// Trailing apostrophes are not part of the word.
	words_of("the dogs' bowl", &got)
	testing.expectf(t, slice.equal(got[:], []string{"the", "dogs", "bowl"}), "apostrophe: %v", got[:])

	w, ok := spell_word_at("hello wrold", 8)
	testing.expect(t, ok && w == Spell_Range{6, 11})
	w, ok = spell_word_at("hello wrold", 11) // at the end of a word
	testing.expect(t, ok && w == Spell_Range{6, 11})
	_, ok = spell_word_at("hello wrold", 5) // between words: the end of hello
	testing.expect(t, ok)
	_, ok = spell_word_at("a  b", 2)
	testing.expect(t, !ok)
}

@(private = "file")
SMALL :: "the\nreceive\nrelieve\nhello\nworld\nAfrica\n"

@(test)
test_spell_word_list_check_and_learn :: proc(t: ^testing.T) {
	wl: Word_List
	testing.expect(t, word_list_init(&wl, transmute([]u8)string(SMALL)))
	defer word_list_destroy(&wl)
	testing.expect_value(t, word_list_len(&wl), 6)
	testing.expect(t, word_list_check(&wl, "receive"))
	testing.expect(t, word_list_check(&wl, "Receive"))   // capitalised
	testing.expect(t, !word_list_check(&wl, "recieve"))
	testing.expect(t, word_list_check(&wl, "Africa"))
	testing.expect(t, !word_list_check(&wl, "africa"))   // a proper noun keeps its capital
	testing.expect(t, word_list_learn(&wl, "Dagda"))
	testing.expect(t, word_list_check(&wl, "Dagda"))
	// The checker interface reaches the same list.
	c := word_list_spell_checker(&wl)
	testing.expect_value(t, c.name, "bundled")
	testing.expect(t, !c.check(c.ctx, "wrold"))
	s := c.suggest(c.ctx, "Wrold", 3, context.allocator)
	defer spell_suggestions_destroy(s)
	testing.expectf(t, len(s) >= 1 && s[0] == "World", "case transferred: %v", s)
}

@(test)
test_spell_bundled_dictionary :: proc(t: ^testing.T) {
	wl: Word_List
	if !testing.expect(t, word_list_init(&wl, spelldict.EN_US), "bundled list did not load") {
		return
	}
	defer word_list_destroy(&wl)
	testing.expectf(t, word_list_len(&wl) > 100_000, "%d words", word_list_len(&wl))
	for w in ([]string{"the", "receive", "don't", "don’t", "Africa", "color"}) {
		testing.expectf(t, word_list_check(&wl, w), "%q marked", w)
	}
	for w in ([]string{"recieve", "teh", "definately", "africa", "colour"}) {
		testing.expectf(t, !word_list_check(&wl, w), "%q accepted", w)
	}
	Case :: struct { word, first: string }
	for c in ([]Case{{"recieve", "receive"}, {"teh", "the"}, {"helo", "hello"}, {"wrold", "world"}, {"Definately", "Definitely"}}) {
		s := word_list_suggest(&wl, c.word, 5)
		testing.expectf(t, len(s) > 0 && s[0] == c.first, "%q -> %v, want %q first", c.word, s, c.first)
		spell_suggestions_destroy(s)
	}
}

// The gzip form of a list loads like the plain one (spelldict ships gzip).
@(test)
test_spell_word_list_gzip_matches_plain :: proc(t: ^testing.T) {
	raw: [dynamic]u8
	defer delete(raw)
	if !testing.expect(t, deflate.decompress_gzip(&raw, spelldict.EN_US) == nil) {
		return
	}
	plain, gz: Word_List
	testing.expect(t, word_list_init(&plain, raw[:]))
	testing.expect(t, word_list_init(&gz, spelldict.EN_US))
	defer word_list_destroy(&plain)
	defer word_list_destroy(&gz)
	testing.expect_value(t, word_list_len(&plain), word_list_len(&gz))
	testing.expect_value(t, word_list_word(&plain, 0), word_list_word(&gz, 0))
	// Not a word list: rejected, nothing allocated.
	bad: Word_List
	testing.expect(t, !word_list_init(&bad, []u8{0x1f, 0x8b, 0, 0}))
	word_list_destroy(&bad)
}

@(test)
test_spell_osa_distance :: proc(t: ^testing.T) {
	d :: proc(a, b: string, bound := 2) -> int {
		ra, rb: [32]rune
		na, nb := 0, 0
		for r in a { ra[na] = r; na += 1 }
		for r in b { rb[nb] = r; nb += 1 }
		return spell_osa_bounded(ra[:na], rb[:nb], bound)
	}
	testing.expect_value(t, d("teh", "the"), 1)      // adjacent swap
	testing.expect_value(t, d("helo", "hello"), 1)
	testing.expect_value(t, d("kitten", "sitting"), 3) // over the bound: bound + 1
	testing.expect_value(t, d("same", "same"), 0)
}
