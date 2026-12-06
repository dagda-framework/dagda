package dagda

// The Unicode Bidirectional Algorithm (UAX #9) for Dagda's shaped text
// (#183): explicit embeddings, overrides and isolates (X1-X10), weak and
// neutral types including bracket pairs (W1-W7, N0-N2), implicit levels
// (I1-I2), and per-line level resets and reordering (L1-L2). Character data
// is generated from the UCD (bidi_tables.odin, scripts/gen_bidi_tables.py);
// conformance is tested against the UCD's BidiCharacterTest.txt and
// BidiTest.txt (bidi_test.odin).

import "core:slice"
import "core:unicode/utf8"

Bidi_Class :: enum u8 {
	L, R, AL, EN, ES, ET, AN, CS, NSM, BN, B, S, WS, ON,
	LRE, LRO, RLE, RLO, PDF, LRI, RLI, FSI, PDI,
}

// Bidi_Direction is a paragraph's base direction: .Auto takes it from the
// first strong character (P2-P3), defaulting to left-to-right.
Bidi_Direction :: enum u8 {
	Auto,
	LTR,
	RTL,
}

BIDI_MAX_DEPTH :: 125

bidi_class :: proc(r: rune) -> Bidi_Class {
	return bidi_class_lookup(r)
}

// bidi_removed reports the classes X9 removes from level resolution; they
// keep the level of their embedding.
bidi_removed :: proc(c: Bidi_Class) -> bool {
	#partial switch c {
	case .RLE, .LRE, .RLO, .LRO, .PDF, .BN:
		return true
	}
	return false
}

@(private = "file")
is_isolate_initiator :: proc(c: Bidi_Class) -> bool {
	return c == .LRI || c == .RLI || c == .FSI
}

@(private = "file")
is_ni :: proc(c: Bidi_Class) -> bool {
	#partial switch c {
	case .B, .S, .WS, .ON, .LRI, .RLI, .FSI, .PDI:
		return true
	}
	return false
}

// bidi_first_strong_level implements P2-P3 over classes[from:to], skipping
// isolated content: 1 for R/AL, 0 for L, or -1 when there is no strong
// character (stopping at a PDI that closes an isolate opened before from
// when stop_at_pdi is set).
bidi_first_strong_level :: proc(classes: []Bidi_Class, from, to: int, stop_at_pdi := false) -> int {
	depth := 0
	for i in from ..< to {
		c := classes[i]
		switch {
		case is_isolate_initiator(c):
			depth += 1
		case c == .PDI:
			if depth > 0 {
				depth -= 1
			} else if stop_at_pdi {
				return -1
			}
		case c == .B:
			return -1
		case depth == 0 && c == .L:
			return 0
		case depth == 0 && (c == .R || c == .AL):
			return 1
		}
	}
	return -1
}

// bidi_resolve resolves embedding levels for one paragraph (P2-I2, without
// the line rules L1-L2). classes is modified in place to the resolved types;
// orig receives the original classes (both len(runes)). levels receives one
// level per code point; removed characters (bidi_removed) get the level of
// their embedding. Returns the paragraph level, and ok = false only when
// scratch memory could not be allocated (levels are then unspecified).
bidi_resolve :: proc(runes: []rune, dir: Bidi_Direction, orig, classes: []Bidi_Class, levels: []u8) -> (para: u8, ok: bool) {
	for r, i in runes {
		orig[i] = bidi_class(r)
		classes[i] = orig[i]
	}
	return bidi_resolve_classes(runes, dir, orig, classes, levels)
}

// bidi_resolve_classes is bidi_resolve with classes already in orig (and
// copied into classes); runes is used for bracket pairs and may be nil.
bidi_resolve_classes :: proc(runes: []rune, dir: Bidi_Direction, orig, classes: []Bidi_Class, levels: []u8) -> (para: u8, ok: bool) {
	n := len(classes)
	switch dir {
	case .LTR:
		para = 0
	case .RTL:
		para = 1
	case .Auto:
		para = bidi_first_strong_level(orig, 0, n) == 1 ? 1 : 0
	}
	if n == 0 {
		return para, true
	}

	// All scratch memory up front, checked once: index tables carved from one
	// block (each n ints), run table, embedding levels.
	Run :: struct {
		first, last: int, // indices into kept
	}
	scratch, s_err := make([]int, 6 * n)
	defer delete(scratch)
	run_table, r_err := make([]Run, n)
	defer delete(run_table)
	embed, e_err := make([]u8, n)
	defer delete(embed)
	pair_scratch, p_err := make([][2]int, n)
	defer delete(pair_scratch)
	if s_err != nil || r_err != nil || e_err != nil || p_err != nil {
		return para, false
	}
	match_pdi := scratch[0 * n:1 * n]
	matched_by := scratch[1 * n:2 * n]
	iso_stack := scratch[2 * n:3 * n]
	kept_buf := scratch[3 * n:4 * n]
	run_of := scratch[4 * n:5 * n] // text index of a run's first char -> run
	seq_buf := scratch[5 * n:6 * n]

	// Matching PDI for each isolate initiator (BD9), and the reverse.
	{
		depth := 0
		for i in 0 ..< n {
			match_pdi[i], matched_by[i], run_of[i] = -1, -1, -1
		}
		for i in 0 ..< n {
			c := orig[i]
			if is_isolate_initiator(c) {
				iso_stack[depth] = i
				depth += 1
			} else if c == .PDI && depth > 0 {
				depth -= 1
				o := iso_stack[depth]
				match_pdi[o], matched_by[i] = i, o
			} else if c == .B {
				depth = 0
			}
		}
	}

	// X1-X8.
	Entry :: struct {
		level:    u8,
		override: Bidi_Class, // .ON = neutral (no override)
		isolate:  bool,
	}
	stack: [BIDI_MAX_DEPTH + 2]Entry
	sp := 0
	stack[0] = {para, .ON, false}
	overflow_isolate, overflow_embedding, valid_isolate := 0, 0, 0
	for i in 0 ..< n {
		c := orig[i]
		top := stack[sp]
		#partial switch c {
		case .RLE, .LRE, .RLO, .LRO:
			rtl := c == .RLE || c == .RLO
			next := rtl ? (top.level + 1) | 1 : (top.level + 2) &~ 1
			levels[i] = top.level
			if int(next) <= BIDI_MAX_DEPTH && overflow_isolate == 0 && overflow_embedding == 0 {
				ov := Bidi_Class.ON
				if c == .RLO { ov = .R }
				if c == .LRO { ov = .L }
				sp += 1
				stack[sp] = {next, ov, false}
			} else if overflow_isolate == 0 {
				overflow_embedding += 1
			}
		case .RLI, .LRI, .FSI:
			levels[i] = top.level
			if top.override != .ON {
				classes[i] = top.override
			}
			rtl := c == .RLI
			if c == .FSI {
				end := match_pdi[i] >= 0 ? match_pdi[i] : n
				rtl = bidi_first_strong_level(orig, i + 1, end) == 1
			}
			next := rtl ? (top.level + 1) | 1 : (top.level + 2) &~ 1
			if int(next) <= BIDI_MAX_DEPTH && overflow_isolate == 0 && overflow_embedding == 0 {
				valid_isolate += 1
				sp += 1
				stack[sp] = {next, .ON, true}
			} else {
				overflow_isolate += 1
			}
		case .PDI:
			if overflow_isolate > 0 {
				overflow_isolate -= 1
			} else if valid_isolate > 0 {
				overflow_embedding = 0
				for !stack[sp].isolate {
					sp -= 1
				}
				sp -= 1
				valid_isolate -= 1
			}
			levels[i] = stack[sp].level
			if stack[sp].override != .ON {
				classes[i] = stack[sp].override
			}
		case .PDF:
			if overflow_isolate > 0 {
			} else if overflow_embedding > 0 {
				overflow_embedding -= 1
			} else if !stack[sp].isolate && sp > 0 {
				sp -= 1
			}
			levels[i] = stack[sp].level
		case .B:
			// X8: a paragraph separator ends every embedding and isolate.
			levels[i] = para
			sp = 0
			overflow_isolate, overflow_embedding, valid_isolate = 0, 0, 0
		case .BN:
			levels[i] = top.level
		case:
			levels[i] = top.level
			if top.override != .ON {
				classes[i] = top.override
			}
		}
	}

	// X10: level runs over the retained characters, linked into isolating
	// run sequences through matching isolate initiators and PDIs.
	nk := 0
	for i in 0 ..< n {
		if !bidi_removed(orig[i]) {
			kept_buf[nk] = i
			nk += 1
		}
	}
	kept := kept_buf[:nk]
	if nk == 0 {
		return para, true
	}
	nr := 0
	{
		start := 0
		for k in 1 ..= nk {
			if k == nk || levels[kept[k]] != levels[kept[k - 1]] {
				run_table[nr] = Run{start, k - 1}
				nr += 1
				start = k
			}
		}
	}
	runs := run_table[:nr]
	for r, ri in runs {
		run_of[kept[r.first]] = ri
	}
	// sos/eos compare embedding levels from X1-X8, not levels I1-I2 has
	// already raised in an earlier sequence.
	copy(embed, levels)
	for r in runs {
		first := kept[r.first]
		if orig[first] == .PDI && matched_by[first] >= 0 {
			continue // appended to the sequence of its initiator
		}
		ns := 0
		cur := r
		for {
			for k in cur.first ..= cur.last {
				seq_buf[ns] = kept[k]
				ns += 1
			}
			last := kept[cur.last]
			if !is_isolate_initiator(orig[last]) || match_pdi[last] < 0 {
				break
			}
			ri := run_of[match_pdi[last]]
			if ri < 0 {
				break
			}
			cur = runs[ri]
		}
		bidi_resolve_sequence(seq_buf[:ns], kept, runes, orig, classes, levels, embed, para, match_pdi, pair_scratch)
	}
	return para, true
}

@(private = "file")
bidi_resolve_sequence :: proc(seq, kept: []int, runes: []rune, orig, classes: []Bidi_Class, levels, embed: []u8, para: u8, match_pdi: []int, pair_scratch: [][2]int) {
	level := embed[seq[0]]
	// sos / eos from the neighbouring retained characters.
	prev_level := para
	{
		// The retained character before seq[0] in text order.
		lo, hi := 0, len(kept)
		for lo < hi {
			mid := (lo + hi) / 2
			if kept[mid] < seq[0] { lo = mid + 1 } else { hi = mid }
		}
		if lo > 0 {
			prev_level = embed[kept[lo - 1]]
		}
	}
	next_level := para
	last := seq[len(seq) - 1]
	if !is_isolate_initiator(orig[last]) {
		lo, hi := 0, len(kept)
		for lo < hi {
			mid := (lo + hi) / 2
			if kept[mid] <= last { lo = mid + 1 } else { hi = mid }
		}
		if lo < len(kept) {
			next_level = embed[kept[lo]]
		}
	}
	sos: Bidi_Class = max(level, prev_level) % 2 == 1 ? .R : .L
	eos: Bidi_Class = max(level, next_level) % 2 == 1 ? .R : .L
	e: Bidi_Class = level % 2 == 1 ? .R : .L
	m := len(seq)
	t :: proc(classes: []Bidi_Class, seq: []int, k: int) -> ^Bidi_Class { return &classes[seq[k]] }

	// W1.
	for k in 0 ..< m {
		c := t(classes, seq, k)
		if c^ == .NSM {
			if k == 0 {
				c^ = sos
			} else {
				p := t(classes, seq, k - 1)^
				c^ = (is_isolate_initiator(p) || p == .PDI) ? .ON : p
			}
		}
	}
	// W2, W3.
	last_strong := sos
	for k in 0 ..< m {
		c := t(classes, seq, k)
		#partial switch c^ {
		case .L, .R, .AL:
			last_strong = c^
		case .EN:
			if last_strong == .AL {
				c^ = .AN
			}
		}
	}
	for k in 0 ..< m {
		c := t(classes, seq, k)
		if c^ == .AL {
			c^ = .R
		}
	}
	// W4.
	for k in 1 ..< max(m - 1, 1) {
		c := t(classes, seq, k)
		p, nx := t(classes, seq, k - 1)^, t(classes, seq, k + 1)^
		if c^ == .ES && p == .EN && nx == .EN {
			c^ = .EN
		} else if c^ == .CS && p == nx && (p == .EN || p == .AN) {
			c^ = p
		}
	}
	// W5.
	for k := 0; k < m; {
		if t(classes, seq, k)^ != .ET {
			k += 1
			continue
		}
		j := k
		for j < m && t(classes, seq, j)^ == .ET {
			j += 1
		}
		adjacent := (k > 0 && t(classes, seq, k - 1)^ == .EN) || (j < m && t(classes, seq, j)^ == .EN)
		if adjacent {
			for x in k ..< j {
				t(classes, seq, x)^ = .EN
			}
		}
		k = j
	}
	// W6.
	for k in 0 ..< m {
		c := t(classes, seq, k)
		if c^ == .ES || c^ == .ET || c^ == .CS {
			c^ = .ON
		}
	}
	// W7.
	last_strong = sos
	for k in 0 ..< m {
		c := t(classes, seq, k)
		#partial switch c^ {
		case .L, .R:
			last_strong = c^
		case .EN:
			if last_strong == .L {
				c^ = .L
			}
		}
	}

	// N0: bracket pairs (BD16).
	if runes != nil {
		// Pairs as [open, close] positions in seq; at most one per character.
		np := 0
		Open :: struct {
			close: u32,
			pos:   int,
		}
		stack: [63]Open
		depth := 0
		overflow := false
		canon :: proc(r: u32) -> u32 {
			switch r {
			case 0x2329: return 0x3008
			case 0x232A: return 0x3009
			}
			return r
		}
		scan: for k in 0 ..< m {
			if t(classes, seq, k)^ != .ON {
				continue
			}
			r := canon(u32(runes[seq[k]]))
			is_open := false
			for p in BIDI_BRACKET_PAIRS {
				if canon(p[0]) == r {
					if depth == len(stack) {
						overflow = true
						break scan
					}
					stack[depth] = {canon(p[1]), k}
					depth += 1
					is_open = true
					break
				}
			}
			if is_open {
				continue
			}
			for p in BIDI_BRACKET_PAIRS {
				if canon(p[1]) == r {
					for d := depth - 1; d >= 0; d -= 1 {
						if stack[d].close == r {
							pair_scratch[np] = {stack[d].pos, k}
							np += 1
							depth = d
							break
						}
					}
					break
				}
			}
		}
		if overflow {
			np = 0
		}
		pairs := pair_scratch[:np]
		// In order of opening positions.
		slice.sort_by(pairs, proc(a, b: [2]int) -> bool { return a[0] < b[0] })
		strong_of :: proc(c: Bidi_Class) -> Bidi_Class {
			#partial switch c {
			case .L:
				return .L
			case .R, .AL, .EN, .AN:
				return .R
			}
			return .ON
		}
		for p in pairs {
			found_e, found_o := false, false
			for k in p[0] + 1 ..< p[1] {
				s := strong_of(t(classes, seq, k)^)
				if s == e {
					found_e = true
				} else if s != .ON {
					found_o = true
				}
			}
			dir := Bidi_Class.ON
			if found_e {
				dir = e
			} else if found_o {
				ctx := sos
				for k := p[0] - 1; k >= 0; k -= 1 {
					s := strong_of(t(classes, seq, k)^)
					if s != .ON {
						ctx = s
						break
					}
				}
				dir = ctx != e ? ctx : e
			}
			if dir == .ON {
				continue
			}
			for k in p {
				t(classes, seq, k)^ = dir
				for j in k + 1 ..< m {
					if orig[seq[j]] != .NSM {
						break
					}
					t(classes, seq, j)^ = dir
				}
			}
		}
	}

	// N1, N2.
	for k := 0; k < m; {
		if !is_ni(t(classes, seq, k)^) {
			k += 1
			continue
		}
		j := k
		for j < m && is_ni(t(classes, seq, j)^) {
			j += 1
		}
		strong_dir :: proc(c: Bidi_Class) -> Bidi_Class {
			#partial switch c {
			case .L:
				return .L
			case .R, .EN, .AN:
				return .R
			}
			return .ON
		}
		before := k == 0 ? sos : strong_dir(t(classes, seq, k - 1)^)
		after := j == m ? eos : strong_dir(t(classes, seq, j)^)
		res := before == after && before != .ON ? before : e
		for x in k ..< j {
			t(classes, seq, x)^ = res
		}
		k = j
	}

	// I1, I2.
	for k in 0 ..< m {
		i := seq[k]
		c := classes[i]
		if level % 2 == 0 {
			#partial switch c {
			case .R:
				levels[i] = level + 1
			case .AN, .EN:
				levels[i] = level + 2
			}
		} else {
			#partial switch c {
			case .L, .EN, .AN:
				levels[i] = level + 1
			}
		}
	}
}

// bidi_line_levels applies L1 to levels[from:to] (one line of a paragraph):
// segment and paragraph separators, and whitespace and isolate controls
// before them or at the line end, go back to the paragraph level. Removed
// characters next to such whitespace follow it.
bidi_line_levels :: proc(orig: []Bidi_Class, levels: []u8, from, to: int, para: u8) {
	trailing := true
	for i := to - 1; i >= from; i -= 1 {
		c := orig[i]
		#partial switch c {
		case .S, .B:
			levels[i] = para
			trailing = true
		case .WS, .LRI, .RLI, .FSI, .PDI, .BN, .LRE, .RLE, .LRO, .RLO, .PDF:
			if trailing {
				levels[i] = para
			}
		case:
			trailing = false
		}
	}
}

// bidi_visual_order applies L2 to the levels of one line: order[v] is the
// logical index shown at visual position v. Entries where skip is set (for
// example removed characters) are left out; len(order) must be the number
// of others. Returns the filled prefix.
bidi_visual_order :: proc(levels: []u8, order: []int, skip: []bool = nil) -> []int {
	n := 0
	hi, lo_odd := u8(0), u8(255)
	for l, i in levels {
		if skip != nil && skip[i] {
			continue
		}
		order[n] = i
		n += 1
		hi = max(hi, l)
		if l % 2 == 1 {
			lo_odd = min(lo_odd, l)
		}
	}
	out := order[:n]
	if lo_odd == 255 {
		return out
	}
	for lvl := int(hi); lvl >= int(lo_odd); lvl -= 1 {
		i := 0
		for i < n {
			if int(levels[out[i]]) < lvl {
				i += 1
				continue
			}
			j := i
			for j < n && int(levels[out[j]]) >= lvl {
				j += 1
			}
			for a, b := i, j - 1; a < b; a, b = a + 1, b - 1 {
				out[a], out[b] = out[b], out[a]
			}
			i = j
		}
	}
	return out
}

// bidi_runes decodes s into code points (caller deletes).
bidi_runes :: proc(s: string, allocator := context.allocator) -> []rune {
	return utf8.string_to_runes(s, allocator)
}
