package highlight

import "core:fmt"
import "core:mem"
import "core:strconv"
import "core:strings"

// Pure-Odin diff engine for code view diff mode (#409):
// - Accepts either two texts (Myers line diff with configurable context and
//   expandable collapsed unchanged regions) or a unified diff patch string.
// - Computes word-level intra-line change spans for paired removed/added lines.
// - Projects into Unified or Side-by-Side display rows with permanent stable
//   IDs so expanding a collapsed region never renumbers surrounding hunks or
//   lines.

Diff_Layout :: enum u8 {
	Unified,
	Side_By_Side,
}

Diff_Line_Kind :: enum u8 {
	Context,
	Added,
	Removed,
	Hunk_Header,
	Collapsed,
	File_Header,
	Empty, // filler cell in side-by-side mode
}

// Diff_Word_Span is a UTF-8 byte range [start, end) of an intra-line change.
Diff_Word_Span :: struct {
	start: int,
	end:   int,
}

// Diff_Entry is one logical line or header inside a Diff_Document.
Diff_Entry :: struct {
	id:          u64,            // permanent stable identity
	kind:        Diff_Line_Kind,
	old_line_no: int,            // 1-based, or 0 if absent
	new_line_no: int,            // 1-based, or 0 if absent
	text:        string,         // borrowed from Diff_Document backing buffers
	in_state:    Line_State,     // lexer state entering this line
	words:       []Diff_Word_Span,
	region_idx:  int,            // >= 0 if this entry belongs to a collapsible region, else -1
	banner_idx:  int,            // >= 0 for File_Header / Hunk_Header banners, else -1
}

// Diff_Collapsed_Region describes a collapsible run of unchanged lines.
Diff_Collapsed_Region :: struct {
	id:        u64, // permanent stable hunk ID
	old_start: int, // 1-based first old line
	new_start: int, // 1-based first new line
	count:     int,
	expanded:  bool,
	label:     string, // owned banner text, e.g. "@@ -5,40 +5,40 @@  Expand 40 unchanged lines"
}

// Diff_Row is one visual row in the active Diff_Layout (Unified or Side_By_Side).
Diff_Row :: struct {
	id:           u64, // permanent row ID for Virtual_List_Spec
	is_banner:    bool,
	banner_kind:  Diff_Line_Kind, // .Hunk_Header, .Collapsed, .File_Header
	banner_text:  string,
	region_idx:   int, // >= 0 when expandable .Collapsed banner, else -1

	// Unified uses left_*; Side_By_Side uses both left_* and right_*.
	left_id:       u64,
	left_kind:     Diff_Line_Kind,
	left_line_no:  int,
	left_text:     string,
	left_in_state: Line_State,
	left_words:    []Diff_Word_Span,

	right_id:       u64,
	right_kind:     Diff_Line_Kind,
	right_line_no:  int,
	right_text:     string,
	right_in_state: Line_State,
	right_words:    []Diff_Word_Span,

	banner_idx: int, // >= 0 for File_Header / Hunk_Header banners, else -1
}

Diff_Document :: struct {
	allocator:     mem.Allocator,
	language_name: string,
	language:      ^Language,
	layout:        Diff_Layout,
	context_lines: int,

	// Owned source text buffers for syntax state & line slices.
	old_doc:    Document,
	new_doc:    Document,
	patch_buf:  string,

	entries:    [dynamic]Diff_Entry,
	regions:    [dynamic]Diff_Collapsed_Region,
	rows:       [dynamic]Diff_Row,
	word_pool:  [dynamic][]Diff_Word_Span, // owned word-span slices freed on destroy

	max_line_len: int,
	banner_count: int, // count of File_Header + Hunk_Header banners
	max_line_id:  u64, // highest 1-based line entry ID in entries
}

diff_doc_destroy :: proc(d: ^Diff_Document) {
	if d == nil {
		return
	}
	a := d.allocator
	if a.procedure == nil {
		a = context.allocator
	}
	delete(d.language_name, a)
	doc_destroy(&d.old_doc)
	doc_destroy(&d.new_doc)
	delete(d.patch_buf, a)
	for r in d.regions {
		delete(r.label, a)
	}
	delete(d.regions)
	for wp in d.word_pool {
		delete(wp, a)
	}
	delete(d.word_pool)
	delete(d.entries)
	delete(d.rows)
	d^ = {}
}

// diff_from_texts computes a line diff between old_text and new_text, collapses
// unchanged regions outside context_lines into expandable Diff_Collapsed_Region
// banners, computes word-level changes for paired modified lines, and builds
// the projected row table for layout.
diff_from_texts :: proc(
	d: ^Diff_Document,
	language_name: string,
	old_text: string,
	new_text: string,
	layout := Diff_Layout.Unified,
	context_lines := 3,
	reg: ^Registry = nil,
	allocator := context.allocator,
) {
	diff_doc_destroy(d)
	d^ = {
		allocator     = allocator,
		layout        = layout,
		context_lines = max(context_lines, 0),
		language_name = strings.clone(language_name, allocator),
		language      = find_language(language_name, reg),
	}
	d.entries.allocator = allocator
	d.regions.allocator = allocator
	d.rows.allocator = allocator
	d.word_pool.allocator = allocator

	doc_init(&d.old_doc, language_name, old_text, reg, allocator)
	doc_init(&d.new_doc, language_name, new_text, reg, allocator)
	if doc_line_count(&d.old_doc) > 0 {
		_ = doc_ensure_states_to(&d.old_doc, doc_line_count(&d.old_doc) - 1)
	}
	if doc_line_count(&d.new_doc) > 0 {
		_ = doc_ensure_states_to(&d.new_doc, doc_line_count(&d.new_doc) - 1)
	}
	d.max_line_len = max(d.old_doc.max_line_len, d.new_doc.max_line_len)

	ops := compute_line_diff_ops(d.old_doc.lines[:], d.new_doc.lines[:], context.temp_allocator)
	defer delete(ops)

	// Mark which ops are changes so we can collapse long unchanged runs.
	n_ops := len(ops)
	keep := make([]bool, n_ops, context.temp_allocator)
	defer delete(keep, context.temp_allocator)

	ctx := d.context_lines
	has_any_change := false
	for op, i in ops {
		if op.kind != .Context {
			has_any_change = true
			lo := max(i - ctx, 0)
			hi := min(i + ctx, n_ops - 1)
			for j in lo ..= hi {
				keep[j] = true
			}
		}
	}
	// If files are identical and short, show them; if long, collapse after ctx lines.
	if !has_any_change && n_ops <= ctx * 2 + 2 {
		for i in 0 ..< n_ops {
			keep[i] = true
		}
	}

	next_entry_id: u64 = 1
	next_region_id: u64 = 1_000_000

	i := 0
	for i < n_ops {
		if !keep[i] {
			// Gather contiguous collapsible unchanged run.
			run_start := i
			for i < n_ops && !keep[i] {
				i += 1
			}
			run_count := i - run_start
			// Don't collapse a tiny 1-line gap: showing 1 line is shorter than a banner.
			if run_count <= 1 {
				for j in run_start ..< i {
					op := ops[j]
					append(&d.entries, Diff_Entry{
						id          = next_entry_id,
						kind        = .Context,
						old_line_no = op.old_idx + 1,
						new_line_no = op.new_idx + 1,
						text        = d.new_doc.lines[op.new_idx],
						in_state    = doc_in_state(&d.new_doc, op.new_idx),
						region_idx  = -1,
						banner_idx  = -1,
					})
					next_entry_id += 1
				}
				continue
			}

			first_op := ops[run_start]
			reg_idx := len(d.regions)
			old_s := first_op.old_idx + 1
			new_s := first_op.new_idx + 1
			lbl := fmt.aprintf(
				"@@ -%d,%d +%d,%d @@  Expand %d unchanged lines",
				old_s, run_count, new_s, run_count, run_count,
				allocator = allocator,
			)
			append(&d.regions, Diff_Collapsed_Region{
				id        = next_region_id,
				old_start = old_s,
				new_start = new_s,
				count     = run_count,
				expanded  = false,
				label     = lbl,
			})
			next_region_id += 1

			for j in run_start ..< i {
				op := ops[j]
				append(&d.entries, Diff_Entry{
					id          = next_entry_id,
					kind        = .Context,
					old_line_no = op.old_idx + 1,
					new_line_no = op.new_idx + 1,
					text        = d.new_doc.lines[op.new_idx],
					in_state    = doc_in_state(&d.new_doc, op.new_idx),
					region_idx  = reg_idx,
					banner_idx  = -1,
				})
				next_entry_id += 1
			}
			continue
		}

		op := ops[i]
		switch op.kind {
		case .Context:
			append(&d.entries, Diff_Entry{
				id          = next_entry_id,
				kind        = .Context,
				old_line_no = op.old_idx + 1,
				new_line_no = op.new_idx + 1,
				text        = d.new_doc.lines[op.new_idx],
				in_state    = doc_in_state(&d.new_doc, op.new_idx),
				region_idx  = -1,
				banner_idx  = -1,
			})
			next_entry_id += 1
		case .Removed:
			append(&d.entries, Diff_Entry{
				id          = next_entry_id,
				kind        = .Removed,
				old_line_no = op.old_idx + 1,
				text        = d.old_doc.lines[op.old_idx],
				in_state    = doc_in_state(&d.old_doc, op.old_idx),
				region_idx  = -1,
				banner_idx  = -1,
			})
			next_entry_id += 1
		case .Added:
			append(&d.entries, Diff_Entry{
				id          = next_entry_id,
				kind        = .Added,
				new_line_no = op.new_idx + 1,
				text        = d.new_doc.lines[op.new_idx],
				in_state    = doc_in_state(&d.new_doc, op.new_idx),
				region_idx  = -1,
				banner_idx  = -1,
			})
			next_entry_id += 1
		case .Hunk_Header, .Collapsed, .File_Header, .Empty:
		}
		i += 1
	}

	d.max_line_id = next_entry_id - 1
	d.banner_count = 0
	attach_word_diffs(d)
	diff_rebuild_rows(d)
}

// diff_from_unified parses a unified diff patch string into a Diff_Document,
// syntax-highlighting line content with language_name (or plain text if blank)
// and computing word-level diffs for paired removed/added blocks.
diff_from_unified :: proc(
	d: ^Diff_Document,
	language_name: string,
	patch_text: string,
	layout := Diff_Layout.Unified,
	reg: ^Registry = nil,
	allocator := context.allocator,
) {
	diff_doc_destroy(d)
	d^ = {
		allocator     = allocator,
		layout        = layout,
		language_name = strings.clone(language_name, allocator),
		language      = find_language(language_name, reg),
		patch_buf     = strings.clone(patch_text, allocator),
	}
	d.entries.allocator = allocator
	d.regions.allocator = allocator
	d.rows.allocator = allocator
	d.word_pool.allocator = allocator

	s := d.patch_buf
	old_no := 0
	new_no := 0
	rem_old := 0
	rem_new := 0
	old_state: Line_State
	new_state: Line_State
	next_line_id: u64 = 1
	next_banner_idx := 0

	start := 0
	for i := 0; i <= len(s); i += 1 {
		if i < len(s) && s[i] != '\n' {
			continue
		}
		end := i
		if end > start && s[end - 1] == '\r' {
			end -= 1
		}
		if i == len(s) && start == len(s) && len(d.entries) > 0 {
			break
		}
		raw := s[start:end]
		start = i + 1

		if strings.has_prefix(raw, "\\ No newline") {
			continue
		}

		// Inside an active hunk, honor the hunk's remaining old/new line counts
		// so body lines beginning with "--- ", "+++ ", "diff ", or "index "
		// (e.g. removed SQL/Lua "--" comments, YAML "---" markers, or "++"
		// additions) are never misread as file headers.
		if rem_old > 0 || rem_new > 0 {
			if len(raw) > 0 && raw[0] == '-' && rem_old > 0 {
				body := raw[1:]
				st := old_state
				if d.language != nil {
					old_state = lex_line(d.language, body, old_state, nil)
				}
				append(&d.entries, Diff_Entry{
					id          = next_line_id,
					kind        = .Removed,
					old_line_no = old_no,
					text        = body,
					in_state    = st,
					region_idx  = -1,
					banner_idx  = -1,
				})
				old_no += 1
				rem_old -= 1
				next_line_id += 1
				if len(body) > d.max_line_len { d.max_line_len = len(body) }
				continue
			}
			if len(raw) > 0 && raw[0] == '+' && rem_new > 0 {
				body := raw[1:]
				st := new_state
				if d.language != nil {
					new_state = lex_line(d.language, body, new_state, nil)
				}
				append(&d.entries, Diff_Entry{
					id          = next_line_id,
					kind        = .Added,
					new_line_no = new_no,
					text        = body,
					in_state    = st,
					region_idx  = -1,
					banner_idx  = -1,
				})
				new_no += 1
				rem_new -= 1
				next_line_id += 1
				if len(body) > d.max_line_len { d.max_line_len = len(body) }
				continue
			}
			if (len(raw) == 0 || raw[0] == ' ') && rem_old > 0 && rem_new > 0 {
				body := len(raw) > 0 ? raw[1:] : ""
				st := new_state
				if d.language != nil {
					next_st := lex_line(d.language, body, new_state, nil)
					old_state = next_st
					new_state = next_st
				}
				append(&d.entries, Diff_Entry{
					id          = next_line_id,
					kind        = .Context,
					old_line_no = old_no,
					new_line_no = new_no,
					text        = body,
					in_state    = st,
					region_idx  = -1,
					banner_idx  = -1,
				})
				old_no += 1
				new_no += 1
				rem_old -= 1
				rem_new -= 1
				next_line_id += 1
				if len(body) > d.max_line_len { d.max_line_len = len(body) }
				continue
			}
			// Truncated/malformed hunk: leave hunk mode and parse as between-hunk header.
			rem_old = 0
			rem_new = 0
		}

		// Between hunks: accept hunk headers and git/unified preamble metadata
		// only; skip blank lines and non-patch text so preamble lines never
		// become numbered context lines.
		if strings.has_prefix(raw, "@@") {
			if os_n, oc_n, ns_n, nc_n, ok := parse_hunk_header(raw); ok {
				old_no = os_n
				new_no = ns_n
				rem_old = oc_n
				rem_new = nc_n
				old_state = {}
				new_state = {}
				append(&d.entries, Diff_Entry{
					id         = u64(next_banner_idx) + 1,
					kind       = .Hunk_Header,
					text       = raw,
					region_idx = -1,
					banner_idx = next_banner_idx,
				})
				next_banner_idx += 1
				if len(raw) > d.max_line_len { d.max_line_len = len(raw) }
				continue
			}
		}

		if is_diff_preamble_line(raw) {
			append(&d.entries, Diff_Entry{
				id         = u64(next_banner_idx) + 1,
				kind       = .File_Header,
				text       = raw,
				region_idx = -1,
				banner_idx = next_banner_idx,
			})
			next_banner_idx += 1
			if len(raw) > d.max_line_len { d.max_line_len = len(raw) }
		}
	}

	d.max_line_id = next_line_id - 1
	d.banner_count = next_banner_idx
	attach_word_diffs(d)
	diff_rebuild_rows(d)
}

// diff_set_layout switches between .Unified and .Side_By_Side and rebuilds rows.
diff_set_layout :: proc(d: ^Diff_Document, layout: Diff_Layout) {
	if d == nil || d.layout == layout {
		return
	}
	d.layout = layout
	diff_rebuild_rows(d)
}

// diff_expand_region expands collapsed region region_idx (if valid and collapsed).
// Returns true if state changed and rows were rebuilt.
diff_expand_region :: proc(d: ^Diff_Document, region_idx: int) -> bool {
	if d == nil || region_idx < 0 || region_idx >= len(d.regions) {
		return false
	}
	if d.regions[region_idx].expanded {
		return false
	}
	d.regions[region_idx].expanded = true
	diff_rebuild_rows(d)
	return true
}

// diff_expand_region_by_id expands the collapsed region whose permanent id
// matches region_id. Returns true if found and expanded.
diff_expand_region_by_id :: proc(d: ^Diff_Document, region_id: u64) -> bool {
	if d == nil {
		return false
	}
	for r, idx in d.regions {
		if r.id == region_id {
			return diff_expand_region(d, idx)
		}
	}
	return false
}

// diff_rebuild_rows projects d.entries and d.regions into d.rows for d.layout.
diff_rebuild_rows :: proc(d: ^Diff_Document) {
	if d == nil {
		return
	}
	clear(&d.rows)
	n := len(d.entries)
	i := 0
	for i < n {
		e := d.entries[i]
		// Collapsed unchanged region?
		if e.region_idx >= 0 && !d.regions[e.region_idx].expanded {
			reg_idx := e.region_idx
			reg := d.regions[reg_idx]
			append(&d.rows, Diff_Row{
				id          = reg.id,
				is_banner   = true,
				banner_kind = .Collapsed,
				banner_text = reg.label,
				region_idx  = reg_idx,
				banner_idx  = -1,
			})
			for i < n && d.entries[i].region_idx == reg_idx {
				i += 1
			}
			continue
		}

		// File or hunk banner.
		if e.kind == .File_Header || e.kind == .Hunk_Header {
			append(&d.rows, Diff_Row{
				id          = e.id,
				is_banner   = true,
				banner_kind = e.kind,
				banner_text = e.text,
				region_idx  = -1,
				banner_idx  = e.banner_idx,
			})
			i += 1
			continue
		}

		if d.layout == .Unified {
			append(&d.rows, Diff_Row{
				id            = e.id,
				region_idx    = -1,
				left_id       = e.id,
				left_kind     = e.kind,
				left_line_no  = e.kind == .Added ? e.new_line_no : e.old_line_no,
				right_line_no = e.kind == .Removed ? 0 : e.new_line_no,
				left_text     = e.text,
				left_in_state = e.in_state,
				left_words    = e.words,
				banner_idx    = -1,
			})
			i += 1
			continue
		}

		// Side-by-side layout.
		if e.kind == .Context {
			append(&d.rows, Diff_Row{
				id             = e.id,
				region_idx     = -1,
				left_id        = e.id,
				left_kind      = .Context,
				left_line_no   = e.old_line_no,
				left_text      = e.text,
				left_in_state  = e.in_state,
				right_id       = e.id,
				right_kind     = .Context,
				right_line_no  = e.new_line_no,
				right_text     = e.text,
				right_in_state = e.in_state,
				banner_idx     = -1,
			})
			i += 1
			continue
		}

		// Pair contiguous Removed block followed by Added block side by side.
		rem_start := i
		for i < n && d.entries[i].kind == .Removed && d.entries[i].region_idx < 0 {
			i += 1
		}
		rem_end := i
		add_start := i
		for i < n && d.entries[i].kind == .Added && d.entries[i].region_idx < 0 {
			i += 1
		}
		add_end := i

		rem_n := rem_end - rem_start
		add_n := add_end - add_start
		pairs := max(rem_n, add_n)
		for k in 0 ..< pairs {
			row := Diff_Row{region_idx = -1, left_kind = .Empty, right_kind = .Empty, banner_idx = -1}
			if k < rem_n {
				re := d.entries[rem_start + k]
				row.id = re.id
				row.left_id = re.id
				row.left_kind = .Removed
				row.left_line_no = re.old_line_no
				row.left_text = re.text
				row.left_in_state = re.in_state
				row.left_words = re.words
			}
			if k < add_n {
				ae := d.entries[add_start + k]
				if row.id == 0 {
					row.id = ae.id
				}
				row.right_id = ae.id
				row.right_kind = .Added
				row.right_line_no = ae.new_line_no
				row.right_text = ae.text
				row.right_in_state = ae.in_state
				row.right_words = ae.words
			}
			append(&d.rows, row)
		}
	}
}

// --- Hunk header & preamble parser -------------------------------------------

@(private = "file")
is_diff_preamble_line :: proc(raw: string) -> bool {
	return strings.has_prefix(raw, "diff ") ||
		strings.has_prefix(raw, "index ") ||
		strings.has_prefix(raw, "--- ") ||
		strings.has_prefix(raw, "+++ ") ||
		raw == "---" || raw == "+++" ||
		strings.has_prefix(raw, "old mode ") ||
		strings.has_prefix(raw, "new mode ") ||
		strings.has_prefix(raw, "new file mode ") ||
		strings.has_prefix(raw, "deleted file mode ") ||
		strings.has_prefix(raw, "copy from ") ||
		strings.has_prefix(raw, "copy to ") ||
		strings.has_prefix(raw, "rename from ") ||
		strings.has_prefix(raw, "rename to ") ||
		strings.has_prefix(raw, "similarity index ") ||
		strings.has_prefix(raw, "dissimilarity index ") ||
		strings.has_prefix(raw, "Binary files ")
}

@(private = "file")
parse_hunk_header :: proc(line: string) -> (old_start, old_count, new_start, new_count: int, ok: bool) {
	// Format: @@ -old_s[,old_c] +new_s[,new_c] @@[ optional context]
	if !strings.has_prefix(line, "@@") {
		return 0, 0, 0, 0, false
	}
	minus := strings.index_byte(line[2:], '-')
	if minus < 0 { return 0, 0, 0, 0, false }
	minus += 2

	old_s, n1, ok1 := parse_leading_uint(line[minus + 1:])
	if !ok1 { return 0, 0, 0, 0, false }
	pos := minus + 1 + n1
	old_c := 1
	if pos < len(line) && line[pos] == ',' {
		c, nc, okc := parse_leading_uint(line[pos + 1:])
		if !okc { return 0, 0, 0, 0, false }
		old_c = c
		pos += 1 + nc
	}

	plus_rel := strings.index_byte(line[pos:], '+')
	if plus_rel < 0 { return 0, 0, 0, 0, false }
	plus := pos + plus_rel

	new_s, m1, ok2 := parse_leading_uint(line[plus + 1:])
	if !ok2 { return 0, 0, 0, 0, false }
	pos = plus + 1 + m1
	new_c := 1
	if pos < len(line) && line[pos] == ',' {
		c, nc, okc := parse_leading_uint(line[pos + 1:])
		if !okc { return 0, 0, 0, 0, false }
		new_c = c
		pos += 1 + nc
	}

	if strings.index(line[pos:], "@@") < 0 {
		return 0, 0, 0, 0, false
	}
	return old_s, old_c, new_s, new_c, true
}

@(private = "file")
parse_leading_uint :: proc(s: string) -> (val: int, consumed: int, ok: bool) {
	j := 0
	for j < len(s) && s[j] >= '0' && s[j] <= '9' {
		j += 1
	}
	if j == 0 { return 0, 0, false }
	v, v_ok := strconv.parse_int(s[:j])
	return v, j, v_ok
}

// --- Linear-space Myers divide-and-conquer line diff -------------------------
//
// Uses Myers (1986) Section 4b middle-snake divide-and-conquer with two
// reusable O(MYERS_MAX_D) vectors (~16 KiB total working memory), instead of
// an O(D^2) trace table. When the differing middle slice's edit distance
// exceeds MYERS_MAX_D, it falls back cleanly to a single line-replace hunk
// (all removed lines followed by all added lines) so huge unrelated diffs stay
// strictly bounded in both time and memory.

MYERS_MAX_D         :: 1024
MAX_WORD_DIFF_BLOCK :: 256

@(private = "package")
Line_Diff_Op :: struct {
	kind:    Diff_Line_Kind,
	old_idx: int,
	new_idx: int,
}

@(private = "file")
Middle_Snake :: struct {
	x_start, y_start: int,
	x_end, y_end:     int,
	found:            bool,
}

@(private = "file")
myers_find_middle_snake :: proc(a, b: []string, vf, vb: []int, max_d: int) -> Middle_Snake {
	n := len(a)
	m := len(b)
	delta := n - m
	odd := (delta & 1) != 0
	half_max := min((n + m + 1) / 2, (max_d + 1) / 2)
	off := half_max + 1

	// Reset only the slice of vf/vb used by this call.
	span := 2 * half_max + 3
	for i in 0 ..< span {
		vf[i] = -1
		vb[i] = -1
	}
	vf[off + 1] = 0
	vb[off + 1] = 0

	for d := 0; d <= half_max; d += 1 {
		// Forward step.
		for k := -d; k <= d; k += 2 {
			x_start: int
			if d == 0 {
				x_start = 0
			} else {
				down_ok := k != d && vf[off + k + 1] >= 0
				right_ok := k != -d && vf[off + k - 1] >= 0
				down_x := down_ok ? vf[off + k + 1] : -1
				right_x := right_ok ? vf[off + k - 1] + 1 : -1
				if down_ok && (down_x > n || down_x - k > m) {
					down_ok = false
				}
				if right_ok && (right_x > n || right_x - k > m) {
					right_ok = false
				}
				if !down_ok && !right_ok {
					vf[off + k] = -1
					continue
				}
				if down_ok && (!right_ok || down_x >= right_x) {
					x_start = down_x
				} else {
					x_start = right_x
				}
			}
			y_start := x_start - k
			x := x_start
			y := y_start
			for x < n && y < m && a[x] == b[y] {
				x += 1
				y += 1
			}
			vf[off + k] = x
			if odd {
				kb := delta - k
				if kb >= -(d - 1) && kb <= (d - 1) && vb[off + kb] >= 0 && x + vb[off + kb] >= n {
					return Middle_Snake{
						x_start = x_start,
						y_start = y_start,
						x_end   = x,
						y_end   = y,
						found   = true,
					}
				}
			}
		}

		// Backward step (mirrored coordinates u = n - x, v = m - y, kb = u - v).
		for kb := -d; kb <= d; kb += 2 {
			u_start: int
			if d == 0 {
				u_start = 0
			} else {
				down_ok := kb != d && vb[off + kb + 1] >= 0
				right_ok := kb != -d && vb[off + kb - 1] >= 0
				down_u := down_ok ? vb[off + kb + 1] : -1
				right_u := right_ok ? vb[off + kb - 1] + 1 : -1
				if down_ok && (down_u > n || down_u - kb > m) {
					down_ok = false
				}
				if right_ok && (right_u > n || right_u - kb > m) {
					right_ok = false
				}
				if !down_ok && !right_ok {
					vb[off + kb] = -1
					continue
				}
				if down_ok && (!right_ok || down_u >= right_u) {
					u_start = down_u
				} else {
					u_start = right_u
				}
			}
			v_start := u_start - kb
			u := u_start
			v := v_start
			for u < n && v < m && a[n - 1 - u] == b[m - 1 - v] {
				u += 1
				v += 1
			}
			vb[off + kb] = u
			if !odd {
				k := delta - kb
				if k >= -d && k <= d && vf[off + k] >= 0 && vf[off + k] + u >= n {
					return Middle_Snake{
						x_start = n - u,
						y_start = m - v,
						x_end   = n - u_start,
						y_end   = m - v_start,
						found   = true,
					}
				}
			}
		}
	}
	return {}
}

@(private = "file")
myers_diff_rec :: proc(
	a, b: []string,
	a_base, b_base: int,
	vf, vb: []int,
	max_d: int,
	ops: ^[dynamic]Line_Diff_Op,
) {
	// Trim common prefix and suffix before dividing.
	prefix := 0
	min_len := min(len(a), len(b))
	for prefix < min_len && a[prefix] == b[prefix] {
		prefix += 1
	}
	suffix := 0
	for suffix < (min_len - prefix) &&
	    a[len(a) - 1 - suffix] == b[len(b) - 1 - suffix] {
		suffix += 1
	}

	for i in 0 ..< prefix {
		append(ops, Line_Diff_Op{kind = .Context, old_idx = a_base + i, new_idx = b_base + i})
	}

	ma := a[prefix:len(a) - suffix]
	mb := b[prefix:len(b) - suffix]
	ma_base := a_base + prefix
	mb_base := b_base + prefix
	n := len(ma)
	m := len(mb)

	if n == 0 {
		for j in 0 ..< m {
			append(ops, Line_Diff_Op{kind = .Added, new_idx = mb_base + j})
		}
	} else if m == 0 {
		for i in 0 ..< n {
			append(ops, Line_Diff_Op{kind = .Removed, old_idx = ma_base + i})
		}
	} else {
		snake := myers_find_middle_snake(ma, mb, vf, vb, max_d)
		if !snake.found {
			// Fallback when edit distance exceeds MYERS_MAX_D: line-replace hunk.
			for i in 0 ..< n {
				append(ops, Line_Diff_Op{kind = .Removed, old_idx = ma_base + i})
			}
			for j in 0 ..< m {
				append(ops, Line_Diff_Op{kind = .Added, new_idx = mb_base + j})
			}
		} else {
			myers_diff_rec(ma[:snake.x_start], mb[:snake.y_start], ma_base, mb_base, vf, vb, max_d, ops)
			for x, y := snake.x_start, snake.y_start; x < snake.x_end && y < snake.y_end; x, y = x + 1, y + 1 {
				append(ops, Line_Diff_Op{kind = .Context, old_idx = ma_base + x, new_idx = mb_base + y})
			}
			myers_diff_rec(ma[snake.x_end:], mb[snake.y_end:], ma_base + snake.x_end, mb_base + snake.y_end, vf, vb, max_d, ops)
		}
	}

	a_suf := len(a) - suffix
	b_suf := len(b) - suffix
	for i in 0 ..< suffix {
		append(ops, Line_Diff_Op{
			kind    = .Context,
			old_idx = a_base + a_suf + i,
			new_idx = b_base + b_suf + i,
		})
	}
}

@(private = "package")
compute_line_diff_ops :: proc(old_lines, new_lines: []string, allocator := context.allocator) -> [dynamic]Line_Diff_Op {
	ops := make([dynamic]Line_Diff_Op, 0, len(old_lines) + len(new_lines), allocator)
	max_d := min(len(old_lines) + len(new_lines), MYERS_MAX_D)
	half_max := (max_d + 1) / 2
	buf_len := 2 * half_max + 3
	vf := make([]int, buf_len, context.temp_allocator)
	vb := make([]int, buf_len, context.temp_allocator)
	defer delete(vf, context.temp_allocator)
	defer delete(vb, context.temp_allocator)

	myers_diff_rec(old_lines, new_lines, 0, 0, vf, vb, max_d, &ops)
	return ops
}

// --- Word-level intra-line diff ----------------------------------------------

@(private = "file")
Word_Tok :: struct {
	start: int,
	end:   int,
}

@(private = "file")
split_diff_words :: proc(line: string, out: ^[dynamic]Word_Tok) {
	clear(out)
	n := len(line)
	i := 0
	for i < n {
		c := line[i]
		start := i
		if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c >= 0x80 {
			i += 1
			for i < n {
				ch := line[i]
				if (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '_' || ch >= 0x80 {
					i += 1
				} else {
					break
				}
			}
		} else if c == ' ' || c == '\t' {
			i += 1
			for i < n && (line[i] == ' ' || line[i] == '\t') {
				i += 1
			}
		} else {
			i += 1
		}
		append(out, Word_Tok{start = start, end = i})
	}
}

// compute_word_diff returns intra-line changed UTF-8 byte spans for old_line
// and new_line using word-level LCS. Adjacent changed spans are merged.
compute_word_diff :: proc(
	old_line, new_line: string,
	allocator := context.allocator,
) -> (old_spans: []Diff_Word_Span, new_spans: []Diff_Word_Span) {
	if old_line == new_line {
		return nil, nil
	}
	a := make([dynamic]Word_Tok, 0, 32, context.temp_allocator)
	b := make([dynamic]Word_Tok, 0, 32, context.temp_allocator)
	defer delete(a)
	defer delete(b)
	split_diff_words(old_line, &a)
	split_diff_words(new_line, &b)

	// Trim identical prefix/suffix words.
	pre := 0
	lim := min(len(a), len(b))
	for pre < lim && old_line[a[pre].start:a[pre].end] == new_line[b[pre].start:b[pre].end] {
		pre += 1
	}
	suf := 0
	for suf < (lim - pre) &&
	    old_line[a[len(a) - 1 - suf].start:a[len(a) - 1 - suf].end] ==
	    new_line[b[len(b) - 1 - suf].start:b[len(b) - 1 - suf].end] {
		suf += 1
	}

	na := len(a) - pre - suf
	nb := len(b) - pre - suf

	old_out := make([dynamic]Diff_Word_Span, allocator)
	new_out := make([dynamic]Diff_Word_Span, allocator)

	finish :: proc(old_out, new_out: ^[dynamic]Diff_Word_Span) -> (old_s, new_s: []Diff_Word_Span) {
		if len(old_out) == 0 {
			delete(old_out^)
		} else {
			old_s = old_out[:]
		}
		if len(new_out) == 0 {
			delete(new_out^)
		} else {
			new_s = new_out[:]
		}
		return old_s, new_s
	}

	append_span :: proc(dst: ^[dynamic]Diff_Word_Span, s, e: int) {
		if s >= e { return }
		if n := len(dst); n > 0 && dst[n - 1].end == s {
			dst[n - 1].end = e
			return
		}
		append(dst, Diff_Word_Span{start = s, end = e})
	}

	// For very long lines (> 128 changed tokens each), highlight the whole
	// differing middle range directly in O(1).
	if na == 0 || nb == 0 || na * nb > 16384 {
		if na > 0 {
			append_span(&old_out, a[pre].start, a[pre + na - 1].end)
		}
		if nb > 0 {
			append_span(&new_out, b[pre].start, b[pre + nb - 1].end)
		}
		return finish(&old_out, &new_out)
	}

	// DP LCS table on [0..na] x [0..nb].
	stride := nb + 1
	dp := make([]u16, (na + 1) * stride, context.temp_allocator)
	defer delete(dp, context.temp_allocator)

	for i := na - 1; i >= 0; i -= 1 {
		wa := old_line[a[pre + i].start:a[pre + i].end]
		for j := nb - 1; j >= 0; j -= 1 {
			wb := new_line[b[pre + j].start:b[pre + j].end]
			if wa == wb {
				dp[i * stride + j] = dp[(i + 1) * stride + (j + 1)] + 1
			} else {
				dp[i * stride + j] = max(dp[(i + 1) * stride + j], dp[i * stride + (j + 1)])
			}
		}
	}

	i, j := 0, 0
	for i < na && j < nb {
		wa := old_line[a[pre + i].start:a[pre + i].end]
		wb := new_line[b[pre + j].start:b[pre + j].end]
		if wa == wb {
			i += 1
			j += 1
		} else if dp[(i + 1) * stride + j] >= dp[i * stride + (j + 1)] {
			append_span(&old_out, a[pre + i].start, a[pre + i].end)
			i += 1
		} else {
			append_span(&new_out, b[pre + j].start, b[pre + j].end)
			j += 1
		}
	}
	for i < na {
		append_span(&old_out, a[pre + i].start, a[pre + i].end)
		i += 1
	}
	for j < nb {
		append_span(&new_out, b[pre + j].start, b[pre + j].end)
		j += 1
	}

	return finish(&old_out, &new_out)
}

@(private = "file")
attach_word_diffs :: proc(d: ^Diff_Document) {
	n := len(d.entries)
	i := 0
	for i < n {
		if d.entries[i].kind != .Removed || d.entries[i].region_idx >= 0 {
			i += 1
			continue
		}
		rem_s := i
		for i < n && d.entries[i].kind == .Removed && d.entries[i].region_idx < 0 {
			i += 1
		}
		rem_e := i
		add_s := i
		for i < n && d.entries[i].kind == .Added && d.entries[i].region_idx < 0 {
			i += 1
		}
		add_e := i
		pairs := min(rem_e - rem_s, add_e - add_s)
		if pairs > MAX_WORD_DIFF_BLOCK {
			continue
		}
		for k in 0 ..< pairs {
			old_e := &d.entries[rem_s + k]
			new_e := &d.entries[add_s + k]
			os, ns := compute_word_diff(old_e.text, new_e.text, d.allocator)
			if len(os) > 0 {
				old_e.words = os
				append(&d.word_pool, os)
			}
			if len(ns) > 0 {
				new_e.words = ns
				append(&d.word_pool, ns)
			}
		}
	}
}
