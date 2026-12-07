package dagda

import "core:compress/deflate"
import "core:math/bits"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"

// Spell checking (#158, docs/spelling.md): the parts that do not depend on a
// platform. The host (sdlhost/spell.odin) decides which fields are checked,
// keeps the marks, draws the underline and owns the suggestion menu; this file
// splits text into the words it checks, defines the checker interface the
// platform providers implement, and is the bundled word-list checker used
// where no platform checker is available.

// Spell_Range is one word in a field's committed text, in bytes.
Spell_Range :: struct {
	start: int,
	end:   int,
}

// Words longer than this are never checked (and never marked).
SPELL_MAX_WORD_BYTES :: 96
// Upper bound for suggestions shown in the menu.
SPELL_MAX_SUGGESTIONS :: 8

// Spell_Checker is a spelling provider: a platform checker (sdlhost) or the
// bundled word list (word_list_spell_checker). Every proc runs on the host
// thread. word is one word as spell_words found it, borrowed for the call.
//
//   check    true when word is spelled correctly.
//   suggest  up to max_count replacements, best first, each allocated with
//            allocator (free with spell_suggestions_destroy).
//   learn    add word to the provider's dictionary ("Add to Dictionary").
//            Platform providers write the person's own dictionary, so the
//            word is also accepted by other apps; the bundled list keeps it
//            for the session. Optional.
//   destroy  release ctx. Optional.
Spell_Checker :: struct {
	name:    string,
	ctx:     rawptr,
	check:   proc(ctx: rawptr, word: string) -> bool,
	suggest: proc(ctx: rawptr, word: string, max_count: int, allocator: mem.Allocator) -> []string,
	learn:   proc(ctx: rawptr, word: string) -> bool,
	destroy: proc(ctx: rawptr),
}

spell_suggestions_destroy :: proc(list: []string, allocator := context.allocator) {
	for s in list {
		delete(s, allocator)
	}
	delete(list, allocator)
}

// ---------------------------------------------------------------------------
// Word segmentation

// spell_words appends the checkable words of text to out, in order.
//
// A word is a run of letters, combining marks and digits, with an apostrophe
// (' or ’) kept when a letter follows it ("don't", "o’clock"). Hyphens and
// other punctuation split words, so each half of "well-known" is checked.
// A word is skipped (never checked, never marked) when it:
//   - has fewer than two letters or more than SPELL_MAX_WORD_BYTES bytes;
//   - contains a digit ("mp3", "2nd");
//   - is all capitals ("NASA") or has a capital after a small letter
//     ("iPhone", "camelCase");
//   - has a letter outside the Latin script (the bundled dictionary is
//     English, and scripts written without spaces need a dictionary-based
//     segmenter this does not have);
//   - is part of an address: a whitespace-separated chunk that contains "@",
//     "://", or a "." followed by a letter ("example.com", "a@b.org").
// Returns false only when out cannot grow.
spell_words :: proc(text: string, out: ^[dynamic]Spell_Range) -> bool {
	i := 0
	for i < len(text) {
		r, n := utf8.decode_rune_in_string(text[i:])
		if unicode.is_white_space(r) {
			i += n
			continue
		}
		j := i
		for j < len(text) {
			r2, n2 := utf8.decode_rune_in_string(text[j:])
			if unicode.is_white_space(r2) {
				break
			}
			j += n2
		}
		if !spell_chunk_is_address(text[i:j]) {
			if !spell_chunk_words(text, i, j, out) {
				return false
			}
		}
		i = j
	}
	return true
}

// spell_word_at is the checkable word that contains offset or ends at it.
spell_word_at :: proc(text: string, offset: int) -> (word: Spell_Range, ok: bool) {
	words := make([dynamic]Spell_Range, 0, 16)
	defer delete(words)
	if !spell_words(text, &words) {
		return {}, false
	}
	for w in words {
		if w.start <= offset && offset <= w.end {
			return w, true
		}
	}
	return {}, false
}

@(private = "file")
spell_is_apostrophe :: proc(r: rune) -> bool {
	return r == '\'' || r == '’'
}

@(private = "file")
spell_is_word_rune :: proc(r: rune) -> bool {
	return unicode.is_letter(r) || unicode.is_number(r) || unicode.is_nonspacing_mark(r) || unicode.is_spacing_mark(r)
}

@(private = "file")
spell_chunk_is_address :: proc(chunk: string) -> bool {
	if strings.contains_rune(chunk, '@') || strings.contains(chunk, "://") {
		return true
	}
	for i := 0; i + 1 < len(chunk); i += 1 {
		if chunk[i] == '.' {
			r, _ := utf8.decode_rune_in_string(chunk[i + 1:])
			if unicode.is_letter(r) {
				return true
			}
		}
	}
	return false
}

@(private = "file")
spell_chunk_words :: proc(text: string, start, end: int, out: ^[dynamic]Spell_Range) -> bool {
	k := start
	for k < end {
		r, n := utf8.decode_rune_in_string(text[k:end])
		if !spell_is_word_rune(r) {
			k += n
			continue
		}
		tok := k
		for k < end {
			r, n = utf8.decode_rune_in_string(text[k:end])
			if spell_is_word_rune(r) {
				k += n
				continue
			}
			if spell_is_apostrophe(r) && k + n < end {
				next, _ := utf8.decode_rune_in_string(text[k + n:end])
				if unicode.is_letter(next) {
					k += n
					continue
				}
			}
			break
		}
		if spell_token_checkable(text[tok:k]) {
			prev := len(out)
			if n2, err := append(out, Spell_Range{tok, k}); err != nil || n2 != 1 || len(out) != prev + 1 {
				return false
			}
		}
	}
	return true
}

@(private = "file")
spell_token_checkable :: proc(tok: string) -> bool {
	if len(tok) > SPELL_MAX_WORD_BYTES {
		return false
	}
	letters, uppers, lowers := 0, 0, 0
	prev_lower := false
	for r in tok {
		if unicode.is_number(r) {
			return false
		}
		if !unicode.is_letter(r) {
			prev_lower = false
			continue
		}
		if r >= 0x0250 && !(r >= 0x1E00 && r <= 0x1EFF) {
			return false
		}
		letters += 1
		if unicode.is_upper(r) {
			if prev_lower {
				return false
			}
			uppers += 1
		} else if unicode.is_lower(r) {
			lowers += 1
		}
		prev_lower = unicode.is_lower(r)
	}
	if letters < 2 {
		return false
	}
	if uppers >= 2 && lowers == 0 {
		return false
	}
	return true
}

// ---------------------------------------------------------------------------
// The bundled word list

// Word_List is the bundled fallback checker's dictionary: one word per line,
// most common first (the line number is the word's rank, used to order
// suggestions that are equally close). dagda/spelldict ships an English list;
// any list in the same format works. See docs/spelling.md.
Word_List :: struct {
	text:      string, // owned; every word ends with '\n'
	starts:    []u32,  // byte offset of each word in rank order, plus len(text)
	index:     []u32,  // open-addressing hash table: rank+1, or 0 when empty
	shape:     []u32,  // per rank: spell_shape (letters present, length)
	// "Add to Dictionary" for this session, sorted. A short sorted list, not
	// a map: a map lookup with no insert in the program crashes the pinned
	// compiler's js_wasm32 backend (missing map_seed_from_map_data).
	learned:   [dynamic]string,
	allocator: mem.Allocator,
}

// word_list_init loads a list from data, which is plain UTF-8 text or the
// same text gzip-compressed (as dagda/spelldict ships it). Empty lines and
// carriage returns are ignored. Returns false on malformed input or when
// memory runs out, leaving wl empty.
word_list_init :: proc(wl: ^Word_List, data: []u8, allocator := context.allocator) -> bool {
	word_list_destroy(wl)
	wl.allocator = allocator
	raw := data
	inflated: [dynamic]u8
	defer delete(inflated)
	if len(data) >= 2 && data[0] == 0x1f && data[1] == 0x8b {
		if err := deflate.decompress_gzip(&inflated, data); err != nil {
			return false
		}
		raw = inflated[:]
	}
	if !utf8.valid_string(string(raw)) {
		return false
	}
	// Copy the words (dropping empty lines and \r) and record their starts.
	text := make([dynamic]u8, 0, len(raw) + 1, allocator)
	starts := make([dynamic]u32, 0, 1024, allocator)
	ok := false
	defer if !ok {
		delete(text)
		delete(starts)
	}
	line := 0
	for line < len(raw) {
		end := line
		for end < len(raw) && raw[end] != '\n' {
			end += 1
		}
		w := raw[line:end]
		for len(w) > 0 && w[len(w) - 1] == '\r' {
			w = w[:len(w) - 1]
		}
		if len(w) > 0 {
			if u64(len(text)) + u64(len(w)) + 1 > u64(max(u32)) {
				return false
			}
			if _, err := append(&starts, u32(len(text))); err != nil {
				return false
			}
			if _, err := append(&text, ..w); err != nil {
				return false
			}
			if _, err := append(&text, '\n'); err != nil {
				return false
			}
		}
		line = end + 1
	}
	if _, err := append(&starts, u32(len(text))); err != nil {
		return false
	}
	n := len(starts) - 1
	// A power-of-two table at most half full: lookups stay short without
	// sorting the list (which keeps its rank order).
	slots := 64
	for slots < 2 * n {
		slots *= 2
	}
	index, err := make([]u32, slots, allocator)
	if err != nil {
		return false
	}
	shape, serr := make([]u32, n, allocator)
	if serr != nil {
		delete(index, allocator)
		return false
	}
	wl.text = string(text[:])
	wl.starts = starts[:]
	wl.index = index
	wl.shape = shape
	mask := u64(slots - 1)
	for i in 0 ..< n {
		w := word_list_word(wl, i)
		shape[i] = spell_shape(w)
		slot := spell_hash(w) & mask
		for index[slot] != 0 {
			if word_list_word(wl, int(index[slot] - 1)) == w {
				break // a repeated line keeps its first (better) rank
			}
			slot = (slot + 1) & mask
		}
		if index[slot] == 0 {
			index[slot] = u32(i + 1)
		}
	}
	ok = true
	return true
}

@(private = "file")
spell_hash :: proc(s: string) -> u64 {
	h: u64 = 0xcbf29ce484222325
	for i in 0 ..< len(s) {
		h = (h ~ u64(s[i])) * 0x100000001b3
	}
	return h
}

word_list_destroy :: proc(wl: ^Word_List) {
	if wl.allocator.procedure != nil {
		delete(wl.text, wl.allocator)
		delete(wl.starts, wl.allocator)
		delete(wl.index, wl.allocator)
		delete(wl.shape, wl.allocator)
	}
	key_alloc := wl.allocator.procedure != nil ? wl.allocator : context.allocator
	for k in wl.learned {
		delete(k, key_alloc)
	}
	delete(wl.learned)
	wl^ = {}
}

word_list_len :: proc(wl: ^Word_List) -> int {
	return max(len(wl.starts) - 1, 0)
}

// word_list_word is the word of the given rank (0 = most common).
word_list_word :: proc(wl: ^Word_List, rank: int) -> string {
	return wl.text[wl.starts[rank]:wl.starts[rank + 1] - 1]
}

// word_list_find reports whether word is in the list exactly (bytes), and its
// rank.
word_list_find :: proc(wl: ^Word_List, word: string) -> (rank: int, found: bool) {
	if len(wl.index) == 0 {
		return -1, false
	}
	mask := u64(len(wl.index) - 1)
	slot := spell_hash(word) & mask
	for wl.index[slot] != 0 {
		r := int(wl.index[slot] - 1)
		if word_list_word(wl, r) == word {
			return r, true
		}
		slot = (slot + 1) & mask
	}
	return -1, false
}

// word_list_check applies the bundled checker's case rules: a word is correct
// when it is in the list as written (with ’ read as '), or when it is
// capitalised ("Receive", at the start of a sentence) and its lower-case form
// is in the list, or when it was learned this session. A proper noun in the
// list ("Africa") is not accepted in lower case.
word_list_check :: proc(wl: ^Word_List, word: string) -> bool {
	buf: [SPELL_MAX_WORD_BYTES * 2]u8
	w, ok := spell_normalize(word, buf[:], false)
	if !ok {
		return true // not a word this checker can judge; never mark it
	}
	if _, found := word_list_find(wl, w); found {
		return true
	}
	if word_list_learned(wl, w) {
		return true
	}
	if spell_is_capitalized(w) {
		lower_buf: [SPELL_MAX_WORD_BYTES * 2]u8
		lw, lok := spell_normalize(w, lower_buf[:], true)
		if lok {
			if _, found := word_list_find(wl, lw); found {
				return true
			}
			if word_list_learned(wl, lw) {
				return true
			}
		}
	}
	return false
}

// word_list_learn accepts word for the rest of the session.
word_list_learn :: proc(wl: ^Word_List, word: string) -> bool {
	buf: [SPELL_MAX_WORD_BYTES * 2]u8
	w, ok := spell_normalize(word, buf[:], false)
	if !ok {
		return false
	}
	at, found := slice.binary_search(wl.learned[:], w)
	if found {
		return true
	}
	alloc := wl.allocator.procedure != nil ? wl.allocator : context.allocator
	key, err := strings.clone(w, alloc)
	if err != nil {
		return false
	}
	if wl.learned.allocator.procedure == nil {
		wl.learned.allocator = alloc
	}
	if _, ierr := inject_at(&wl.learned, at, key); ierr != nil {
		delete(key, alloc)
		return false
	}
	return true
}

@(private = "file")
word_list_learned :: proc(wl: ^Word_List, w: string) -> bool {
	_, found := slice.binary_search(wl.learned[:], w)
	return found
}

@(private = "file")
Spell_Candidate :: struct {
	dist:          int,
	typo:          bool, // same letters reordered, or one letter doubled or undoubled
	first_differs: bool,
	rank:          int,
}

@(private = "file")
spell_candidate_less :: proc(a, b: Spell_Candidate) -> bool {
	if a.dist != b.dist {
		return a.dist < b.dist
	}
	if a.typo != b.typo {
		return a.typo
	}
	if a.first_differs != b.first_differs {
		return !a.first_differs
	}
	return a.rank < b.rank
}

// spell_shape summarises a word for the suggestion prefilter: bits 0-25 say
// which of a-z it contains (either case), bit 26 any other letter, and bits
// 27-31 its length in runes (capped at 31).
@(private = "file")
spell_shape :: proc(word: string) -> u32 {
	mask: u32
	n: u32
	for r in word {
		c := r
		if c >= 'A' && c <= 'Z' {
			c += 'a' - 'A'
		} else if c >= 0x80 {
			c = unicode.to_lower(c)
		}
		if c >= 'a' && c <= 'z' {
			mask |= 1 << u32(c - 'a')
		} else {
			mask |= 1 << 26
		}
		n += 1
	}
	return mask | min(n, 31) << 27
}

// spell_is_typo: b is a with two adjacent letters swapped, or with one letter
// doubled or undoubled -- the slips people make most, preferred among
// suggestions that are equally close.
@(private = "file")
spell_is_typo :: proc(a, b: []rune) -> bool {
	if len(a) == len(b) {
		diff := -1
		for i in 0 ..< len(a) {
			if a[i] != b[i] {
				diff = i
				break
			}
		}
		return diff >= 0 && diff + 1 < len(a) && a[diff] == b[diff + 1] && a[diff + 1] == b[diff] && slice_eq(a[diff + 2:], b[diff + 2:])
	}
	long, short := a, b
	if len(long) < len(short) {
		long, short = short, long
	}
	if len(long) != len(short) + 1 {
		return false
	}
	for i in 1 ..< len(long) {
		if long[i] == long[i - 1] && slice_eq(long[:i], short[:i]) && slice_eq(long[i + 1:], short[i:]) {
			return true
		}
	}
	return false

	slice_eq :: proc(x, y: []rune) -> bool {
		if len(x) != len(y) {
			return false
		}
		for i in 0 ..< len(x) {
			if x[i] != y[i] {
				return false
			}
		}
		return true
	}
}

// word_list_suggest lists up to max_count words from the list within two
// edits of word (insertions, deletions, substitutions and swaps of adjacent
// letters, ignoring case), closest first; among equally close words, those
// that keep the first letter come first, then the more common. A capitalised
// word gets capitalised suggestions. Deterministic for a given list.
word_list_suggest :: proc(wl: ^Word_List, word: string, max_count: int, allocator := context.allocator) -> []string {
	count := clamp(max_count, 0, SPELL_MAX_SUGGESTIONS)
	if count == 0 || word_list_len(wl) == 0 {
		return nil
	}
	norm_buf: [SPELL_MAX_WORD_BYTES * 2]u8
	norm, nok := spell_normalize(word, norm_buf[:], false)
	if !nok {
		return nil
	}
	query: [SPELL_MAX_WORD_BYTES]rune
	qn := spell_lower_runes(norm, query[:])
	if qn <= 0 {
		return nil
	}
	best: [SPELL_MAX_SUGGESTIONS]Spell_Candidate
	nbest := 0
	cand: [SPELL_MAX_WORD_BYTES]rune
	// Two edits change at most four of the letters present and the length by
	// at most two, so most of the list is skipped without decoding it.
	qshape := spell_shape(norm)
	qlen := int(qshape >> 27)
	for rank in 0 ..< word_list_len(wl) {
		cshape := wl.shape[rank]
		if abs(int(cshape >> 27) - qlen) > 2 || bits.count_ones((cshape ~ qshape) & 0x07ff_ffff) > 4 {
			continue
		}
		w := word_list_word(wl, rank)
		cn := spell_lower_runes(w, cand[:])
		if cn <= 0 || abs(cn - qn) > 2 {
			continue
		}
		d := spell_osa_bounded(query[:qn], cand[:cn], 2)
		if d > 2 {
			continue
		}
		c := Spell_Candidate{dist = d, typo = spell_is_typo(query[:qn], cand[:cn]), first_differs = query[0] != cand[0], rank = rank}
		// One entry per word ignoring case ("Will"/"will"): keep the better.
		dup := -1
		for i in 0 ..< nbest {
			if strings.equal_fold(word_list_word(wl, best[i].rank), w) {
				dup = i
				break
			}
		}
		if dup >= 0 {
			if !spell_candidate_less(c, best[dup]) {
				continue
			}
			copy(best[dup:nbest - 1], best[dup + 1:nbest])
			nbest -= 1
		}
		if nbest == count && !spell_candidate_less(c, best[nbest - 1]) {
			continue
		}
		at := nbest < count ? nbest : count - 1
		for at > 0 && spell_candidate_less(c, best[at - 1]) {
			if at < count {
				best[at] = best[at - 1]
			}
			at -= 1
		}
		best[at] = c
		if nbest < count {
			nbest += 1
		}
	}
	out, err := make([]string, nbest, allocator)
	if err != nil {
		return nil
	}
	capitalize := spell_is_capitalized(norm)
	for i in 0 ..< nbest {
		s, cerr := spell_apply_case(word_list_word(wl, best[i].rank), capitalize, allocator)
		if cerr != nil {
			for j in 0 ..< i {
				delete(out[j], allocator)
			}
			delete(out, allocator)
			return nil
		}
		out[i] = s
	}
	return out
}

// word_list_spell_checker wraps wl as a Spell_Checker named "bundled". wl
// must outlive the checker; destroy does not free it.
word_list_spell_checker :: proc(wl: ^Word_List) -> Spell_Checker {
	return {
		name = "bundled",
		ctx = wl,
		check = proc(ctx: rawptr, word: string) -> bool {
			return word_list_check((^Word_List)(ctx), word)
		},
		suggest = proc(ctx: rawptr, word: string, max_count: int, allocator: mem.Allocator) -> []string {
			return word_list_suggest((^Word_List)(ctx), word, max_count, allocator)
		},
		learn = proc(ctx: rawptr, word: string) -> bool {
			return word_list_learn((^Word_List)(ctx), word)
		},
	}
}

// ---------------------------------------------------------------------------
// Helpers

// spell_normalize copies word into buf with ’ read as ', optionally in lower
// case. ok is false when it does not fit.
spell_normalize :: proc(word: string, buf: []u8, lower: bool) -> (out: string, ok: bool) {
	n := 0
	for r in word {
		c := r
		if c == '’' {
			c = '\''
		}
		if lower {
			c = unicode.to_lower(c)
		}
		b, w := utf8.encode_rune(c)
		if n + w > len(buf) {
			return "", false
		}
		copy(buf[n:], b[:w])
		n += w
	}
	return string(buf[:n]), n > 0
}

// spell_is_capitalized: first letter upper case, every other letter lower.
spell_is_capitalized :: proc(word: string) -> bool {
	first := true
	for r in word {
		if !unicode.is_letter(r) {
			continue
		}
		if first {
			if !unicode.is_upper(r) && !unicode.is_title(r) {
				return false
			}
			first = false
		} else if unicode.is_upper(r) {
			return false
		}
	}
	return !first
}

@(private = "file")
spell_lower_runes :: proc(word: string, out: []rune) -> int {
	n := 0
	for r in word {
		if n == len(out) {
			return -1
		}
		out[n] = unicode.to_lower(r)
		n += 1
	}
	return n
}

@(private = "file")
spell_apply_case :: proc(word: string, capitalize: bool, allocator: mem.Allocator) -> (string, mem.Allocator_Error) {
	if !capitalize || len(word) == 0 {
		return strings.clone(word, allocator)
	}
	r, n := utf8.decode_rune_in_string(word)
	if !unicode.is_lower(r) {
		return strings.clone(word, allocator)
	}
	b, w := utf8.encode_rune(unicode.to_upper(r))
	out, err := make([]u8, w + len(word) - n, allocator)
	if err != nil {
		return "", err
	}
	copy(out, b[:w])
	copy(out[w:], word[n:])
	return string(out), nil
}

// spell_osa_bounded is the optimal-string-alignment distance between a and b
// (insert, delete, substitute, swap adjacent), or bound+1 once it exceeds
// bound. Both slices are at most SPELL_MAX_WORD_BYTES runes.
spell_osa_bounded :: proc(a, b: []rune, bound: int) -> int {
	m, n := len(a), len(b)
	if abs(m - n) > bound {
		return bound + 1
	}
	rows: [3][SPELL_MAX_WORD_BYTES + 1]int
	prev2, prev, cur := &rows[0], &rows[1], &rows[2]
	for j in 0 ..= n {
		prev[j] = j
	}
	for i in 1 ..= m {
		cur[0] = i
		row_min := cur[0]
		for j in 1 ..= n {
			cost := a[i - 1] == b[j - 1] ? 0 : 1
			v := min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + cost)
			if i > 1 && j > 1 && a[i - 1] == b[j - 2] && a[i - 2] == b[j - 1] {
				v = min(v, prev2[j - 2] + 1)
			}
			cur[j] = v
			row_min = min(row_min, v)
		}
		if row_min > bound {
			return bound + 1
		}
		prev2, prev, cur = prev, cur, prev2
	}
	return min(prev[n], bound + 1)
}

// ---------------------------------------------------------------------------
// Resolved marks

// Spelling_Entry lists the misspelled words of one spell-checked field's
// committed text (see spelling_of), and the provider that judged them.
Spelling_Entry :: struct {
	id:       Object_Id,
	provider: string,        // "enchant:hunspell", "macos", "windows", "bundled", or "none"
	words:    []Spell_Range, // misspelled, in text order
}

// spelling_of reports whether id is a spell-checked field in frame, and its
// misspelled words.
spelling_of :: proc(frame: Frame, id: Object_Id) -> (entry: Spelling_Entry, ok: bool) {
	for e in frame.spelling {
		if e.id == id {
			return e, true
		}
	}
	return {}, false
}
