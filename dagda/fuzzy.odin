package dagda

import "core:unicode"
import "core:unicode/utf8"

// Fuzzy matching for search lists such as the command palette (#246). It is
// pure and allocation-free.
//
// The query is split at spaces into words. Each word must match the text as
// a subsequence, ignoring case, and the words may match in any order, so
// "up move" finds "Move Up". A word scores more when its letters are
// consecutive, when they start words of the text ("mu" in "Move Up"), and
// when the text starts with it. Gaps cost a little.

FUZZY_WORD_START :: 8
FUZZY_CONSECUTIVE :: 5
FUZZY_PREFIX :: 12
FUZZY_MATCH :: 1

// fuzzy_score scores query against text. ok is false when some word of the
// query does not match. An empty query matches everything with score 0.
fuzzy_score :: proc(query, text: string) -> (score: int, ok: bool) {
	rest := query
	for len(rest) > 0 {
		// Next space-separated word.
		i := 0
		for i < len(rest) && rest[i] == ' ' {
			i += 1
		}
		rest = rest[i:]
		j := 0
		for j < len(rest) && rest[j] != ' ' {
			j += 1
		}
		word := rest[:j]
		rest = rest[j:]
		if len(word) == 0 {
			continue
		}
		s, m := fuzzy_word_score(word, text)
		if !m {
			return 0, false
		}
		score += s
	}
	return score, true
}

@(private = "file")
fuzzy_fold :: proc(r: rune) -> rune {
	return unicode.to_lower(r)
}

@(private = "file")
fuzzy_is_separator :: proc(r: rune) -> bool {
	switch r {
	case ' ', '.', '_', '-', '/', ':', '(', ')', '[', ']', ',', '+':
		return true
	}
	return false
}

// fuzzy_word_start reports whether the rune at byte offset i of text starts
// a word: the first rune, one after a separator, or an upper-case letter
// after a lower-case one ("moveUp").
@(private = "file")
fuzzy_word_start :: proc(text: string, i: int, prev: rune, has_prev: bool) -> bool {
	if !has_prev {
		return true
	}
	if fuzzy_is_separator(prev) {
		return true
	}
	r, _ := utf8.decode_rune_in_string(text[i:])
	return unicode.is_upper(r) && unicode.is_lower(prev)
}

// fuzzy_word_score matches one word, trying every start position of its first
// letter and keeping the best greedy alignment from there.
@(private = "file")
fuzzy_word_score :: proc(word, text: string) -> (best: int, ok: bool) {
	first, _ := utf8.decode_rune_in_string(word)
	first = fuzzy_fold(first)
	prev: rune
	has_prev := false
	for start := 0; start < len(text); {
		r, n := utf8.decode_rune_in_string(text[start:])
		if fuzzy_fold(r) == first {
			if s, m := fuzzy_align(word, text, start, prev, has_prev); m && (!ok || s > best) {
				best, ok = s, true
			}
		}
		prev, has_prev = r, true
		start += n
	}
	return
}

@(private = "file")
fuzzy_align :: proc(word, text: string, start: int, prev_at_start: rune, has_prev_at_start: bool) -> (score: int, ok: bool) {
	wi := 0
	ti := start
	prev := prev_at_start
	has_prev := has_prev_at_start
	last_match := -2 // rune index of the last matched text rune
	rune_index := 0
	for wi < len(word) && ti < len(text) {
		wr, wn := utf8.decode_rune_in_string(word[wi:])
		tr, tn := utf8.decode_rune_in_string(text[ti:])
		if fuzzy_fold(wr) == fuzzy_fold(tr) {
			score += FUZZY_MATCH
			if fuzzy_word_start(text, ti, prev, has_prev) {
				score += FUZZY_WORD_START
			}
			if last_match == rune_index - 1 {
				score += FUZZY_CONSECUTIVE
			} else if last_match >= 0 {
				score -= min(rune_index - last_match - 1, 3)
			}
			last_match = rune_index
			wi += wn
		}
		prev, has_prev = tr, true
		ti += tn
		rune_index += 1
	}
	if wi < len(word) {
		return 0, false
	}
	if start == 0 {
		score += FUZZY_PREFIX
	}
	return score, true
}
