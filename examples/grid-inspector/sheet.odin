package main

// The sheet model: cells, their raw contents and formats, cell references,
// a small formula evaluator and number formatting. It knows nothing about
// the UI; main.odin draws it and edits it.

import "core:fmt"
import "core:math"
import "core:strconv"
import "core:strings"
import "dagda:dagda"

COLS :: 8
ROWS :: 20
RAW_MAX :: 160

Number_Format :: enum u8 {
	General,
	Number,
	Currency,
	Percent,
	Date,
}

NUMBER_FORMAT_NAMES :: [Number_Format]string{
	.General  = "General",
	.Number   = "Number",
	.Currency = "Currency",
	.Percent  = "Percent",
	.Date     = "Date",
}

H_Align :: enum u8 {
	General, // text left, numbers right
	Left,
	Center,
	Right,
}

// Edge is one side of a cell that carries a border line.
Edge :: enum u8 {
	Top,
	Bottom,
	Left,
	Right,
}
Edges :: bit_set[Edge; u8]

// Border_Command is what the Borders menu applies to a selected range.
Border_Command :: enum u8 {
	None,
	Bottom,
	Outline,
	All,
}

BORDER_NAMES :: [Border_Command]string{
	.None    = "No border",
	.Bottom  = "Bottom border",
	.Outline = "Outline",
	.All     = "All borders",
}

Cell_Format :: struct {
	number:   Number_Format,
	decimals: int,
	align:    H_Align,
	bold:     bool,
	italic:   bool,
	wrap:     bool,
	fill:     Maybe(dagda.Color),
	ink:      Maybe(dagda.Color),
	edges:    Edges,
}

Cell :: struct {
	raw: [RAW_MAX]u8,
	n:   int,
	fmt: Cell_Format,
}

Sheet :: struct {
	cells: [ROWS][COLS]Cell,
	width: [COLS]f32, // column widths in canvas units
	rev:   dagda.Revision, // bumped on every content change (driver edits)
}

Ref :: struct {
	row, col: int,
}

cell_raw :: proc(s: ^Sheet, r: Ref) -> string {
	c := &s.cells[r.row][r.col]
	return string(c.raw[:c.n])
}

cell_set :: proc(s: ^Sheet, r: Ref, text: string) {
	c := &s.cells[r.row][r.col]
	t := strings.trim_space(text)
	c.n = copy(c.raw[:], t)
	s.rev += 1
}

in_sheet :: proc(r: Ref) -> bool {
	return r.row >= 0 && r.row < ROWS && r.col >= 0 && r.col < COLS
}

col_name :: proc(c: int) -> string {
	names := [COLS]string{"A", "B", "C", "D", "E", "F", "G", "H"}
	return names[c]
}

// ref_text writes "B3" into buf.
ref_text :: proc(buf: []u8, r: Ref) -> string {
	return fmt.bprintf(buf, "%s%d", col_name(r.col), r.row + 1)
}

// parse_ref reads one reference ("b3", "H20") at the start of s; n is the
// bytes used. Only single-letter columns exist in this sheet.
parse_ref :: proc(s: string) -> (r: Ref, n: int, ok: bool) {
	if len(s) < 2 {
		return
	}
	ch := s[0]
	if ch >= 'a' && ch <= 'z' {
		ch -= 'a' - 'A'
	}
	if ch < 'A' || ch > 'Z' {
		return
	}
	i := 1
	row := 0
	for i < len(s) && s[i] >= '0' && s[i] <= '9' && i < 6 {
		row = row * 10 + int(s[i] - '0')
		i += 1
	}
	if i == 1 {
		return
	}
	r = {row - 1, int(ch - 'A')}
	return r, i, true
}

// parse_range reads "B3" or "B3:C5" (the whole string, spaces ignored).
parse_range :: proc(text: string) -> (a, b: Ref, ok: bool) {
	s := strings.trim_space(text)
	r1, n1 := parse_ref(s) or_return
	if n1 == len(s) {
		return r1, r1, in_sheet(r1)
	}
	if s[n1] != ':' {
		return
	}
	r2, n2 := parse_ref(s[n1 + 1:]) or_return
	if n1 + 1 + n2 != len(s) {
		return
	}
	return r1, r2, in_sheet(r1) && in_sheet(r2)
}

// --- evaluation -------------------------------------------------------------

Value_Kind :: enum u8 {
	Empty,
	Number,
	Text,
	Error,
}

Value :: struct {
	kind: Value_Kind,
	num:  f64,
	text: string, // raw text, or the error code
}

MAX_DEPTH :: 32

evaluate :: proc(s: ^Sheet, r: Ref, depth := 0) -> Value {
	if depth > MAX_DEPTH {
		return {kind = .Error, text = "#CYCLE!"}
	}
	raw := cell_raw(s, r)
	if len(raw) == 0 {
		return {}
	}
	if raw[0] == '=' {
		p := Parser{sheet = s, src = raw[1:], depth = depth}
		v := parse_expr(&p)
		skip_space(&p)
		if p.err == "" && p.pos != len(p.src) {
			p.err = "#VALUE!"
		}
		if p.err != "" {
			return {kind = .Error, text = p.err}
		}
		return {kind = .Number, num = v}
	}
	if v, ok := strconv.parse_f64(raw); ok {
		return {kind = .Number, num = v}
	}
	return {kind = .Text, text = raw}
}

Parser :: struct {
	sheet: ^Sheet,
	src:   string,
	pos:   int,
	depth: int,
	err:   string,
}

skip_space :: proc(p: ^Parser) {
	for p.pos < len(p.src) && p.src[p.pos] == ' ' {
		p.pos += 1
	}
}

peek :: proc(p: ^Parser) -> u8 {
	skip_space(p)
	return p.pos < len(p.src) ? p.src[p.pos] : 0
}

fail :: proc(p: ^Parser, code: string) -> f64 {
	if p.err == "" {
		p.err = code
	}
	return 0
}

parse_expr :: proc(p: ^Parser) -> f64 {
	v := parse_term(p)
	for p.err == "" {
		switch peek(p) {
		case '+': p.pos += 1; v += parse_term(p)
		case '-': p.pos += 1; v -= parse_term(p)
		case: return v
		}
	}
	return v
}

parse_term :: proc(p: ^Parser) -> f64 {
	v := parse_factor(p)
	for p.err == "" {
		switch peek(p) {
		case '*': p.pos += 1; v *= parse_factor(p)
		case '/':
			p.pos += 1
			d := parse_factor(p)
			if d == 0 {
				return fail(p, "#DIV/0!")
			}
			v /= d
		case: return v
		}
	}
	return v
}

ref_number :: proc(p: ^Parser, r: Ref) -> (f64, bool) {
	if !in_sheet(r) {
		fail(p, "#REF!")
		return 0, false
	}
	v := evaluate(p.sheet, r, p.depth + 1)
	switch v.kind {
	case .Empty:  return 0, false
	case .Number: return v.num, true
	case .Text:   fail(p, "#VALUE!")
	case .Error:  fail(p, v.text)
	}
	return 0, false
}

parse_factor :: proc(p: ^Parser) -> f64 {
	c := peek(p)
	switch {
	case c == '-':
		p.pos += 1
		return -parse_factor(p)
	case c == '(':
		p.pos += 1
		v := parse_expr(p)
		if peek(p) != ')' {
			return fail(p, "#VALUE!")
		}
		p.pos += 1
		return v
	case (c >= '0' && c <= '9') || c == '.':
		start := p.pos
		for p.pos < len(p.src) && ((p.src[p.pos] >= '0' && p.src[p.pos] <= '9') || p.src[p.pos] == '.') {
			p.pos += 1
		}
		v, ok := strconv.parse_f64(p.src[start:p.pos])
		if !ok {
			return fail(p, "#VALUE!")
		}
		return v
	case (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z'):
		start := p.pos
		for p.pos < len(p.src) && ((p.src[p.pos] >= 'A' && p.src[p.pos] <= 'Z') || (p.src[p.pos] >= 'a' && p.src[p.pos] <= 'z')) {
			p.pos += 1
		}
		word := strings.to_upper(p.src[start:p.pos], context.temp_allocator)
		if peek(p) == '(' {
			p.pos += 1
			return parse_function(p, word)
		}
		p.pos = start
		r, n, ok := parse_ref(p.src[p.pos:])
		if !ok {
			return fail(p, "#NAME?")
		}
		p.pos += n
		v, _ := ref_number(p, r)
		return v
	}
	return fail(p, "#VALUE!")
}

// parse_function reads "A1:B5)" after "NAME(" and folds the range.
parse_function :: proc(p: ^Parser, name: string) -> f64 {
	skip_space(p)
	a, n1, ok1 := parse_ref(p.src[p.pos:])
	if !ok1 {
		return fail(p, "#VALUE!")
	}
	p.pos += n1
	b := a
	if peek(p) == ':' {
		p.pos += 1
		skip_space(p)
		r, n2, ok2 := parse_ref(p.src[p.pos:])
		if !ok2 {
			return fail(p, "#VALUE!")
		}
		p.pos += n2
		b = r
	}
	if peek(p) != ')' {
		return fail(p, "#VALUE!")
	}
	p.pos += 1
	sum, count: f64
	lo, hi := math.inf_f64(1), math.inf_f64(-1)
	for row in min(a.row, b.row) ..= max(a.row, b.row) {
		for col in min(a.col, b.col) ..= max(a.col, b.col) {
			r := Ref{row, col}
			if !in_sheet(r) {
				return fail(p, "#REF!")
			}
			v := evaluate(p.sheet, r, p.depth + 1)
			#partial switch v.kind {
			case .Number:
				sum += v.num
				count += 1
				lo, hi = min(lo, v.num), max(hi, v.num)
			case .Error:
				return fail(p, v.text)
			}
		}
	}
	switch name {
	case "SUM":     return sum
	case "COUNT":   return count
	case "AVERAGE": return count > 0 ? sum / count : fail(p, "#DIV/0!")
	case "MIN":     return count > 0 ? lo : 0
	case "MAX":     return count > 0 ? hi : 0
	}
	return fail(p, "#NAME?")
}

// --- formatting ---------------------------------------------------------------

// group writes the integer part of |v| rounded to decimals with thousands
// separators, then the fraction.
fixed :: proc(buf: []u8, v: f64, decimals: int, separators: bool) -> string {
	scratch: [64]u8
	s := fmt.bprintf(scratch[:], "%.*f", decimals, abs(v))
	dot := strings.index_byte(s, '.')
	whole := dot >= 0 ? s[:dot] : s
	b := strings.builder_from_bytes(buf)
	if v < 0 && strings.trim(s, "0.") != "" {
		strings.write_byte(&b, '-')
	}
	for i in 0 ..< len(whole) {
		if separators && i > 0 && (len(whole) - i) % 3 == 0 {
			strings.write_byte(&b, ',')
		}
		strings.write_byte(&b, whole[i])
	}
	if dot >= 0 {
		strings.write_string(&b, s[dot:])
	}
	return strings.to_string(b)
}

// general prints a number without trailing zeros, as a spreadsheet's General.
general :: proc(buf: []u8, v: f64) -> string {
	if v == math.trunc(v) && abs(v) < 1e15 {
		return fmt.bprintf(buf, "%d", i64(v))
	}
	s := fmt.bprintf(buf, "%.6f", v)
	s = strings.trim_right(s, "0")
	return strings.trim_right(s, ".")
}

// civil converts a day serial (days since 1899-12-30, as spreadsheets count)
// to a calendar date.
civil :: proc(serial: f64) -> (y, m, d: int) {
	z := int(math.floor(serial)) - 25569 + 719468 // to days since 0000-03-01
	era := (z >= 0 ? z : z - 146096) / 146097
	doe := z - era * 146097
	yoe := (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
	y = yoe + era * 400
	doy := doe - (365 * yoe + yoe / 4 - yoe / 100)
	mp := (5 * doy + 2) / 153
	d = doy - (153 * mp + 2) / 5 + 1
	m = mp < 10 ? mp + 3 : mp - 9
	if m <= 2 {
		y += 1
	}
	return
}

// display is what a cell shows: its value in its number format.
display :: proc(s: ^Sheet, r: Ref, buf: []u8) -> (text: string, numeric: bool) {
	v := evaluate(s, r)
	f := s.cells[r.row][r.col].fmt
	switch v.kind {
	case .Empty:
		return "", false
	case .Text, .Error:
		return v.text, false
	case .Number:
	}
	scratch: [64]u8
	switch f.number {
	case .General:
		return general(buf, v.num), true
	case .Number:
		return fixed(buf, v.num, f.decimals, true), true
	case .Currency:
		n := fixed(scratch[:], v.num, f.decimals, true)
		if len(n) > 0 && n[0] == '-' {
			return fmt.bprintf(buf, "-$%s", n[1:]), true
		}
		return fmt.bprintf(buf, "$%s", n), true
	case .Percent:
		return fmt.bprintf(buf, "%s%%", fixed(scratch[:], v.num * 100, f.decimals, true)), true
	case .Date:
		y, m, d := civil(v.num)
		return fmt.bprintf(buf, "%04d-%02d-%02d", y, m, d), true
	}
	return "", false
}

// --- the starting sheet --------------------------------------------------------

sheet_init :: proc(s: ^Sheet) {
	widths := [COLS]f32{120, 84, 84, 84, 84, 92, 72, 96}
	s.width = widths
	rows := [?][COLS]string{
		{"Region", "Q1", "Q2", "Q3", "Q4", "Total", "Share", "Reviewed"},
		{"North", "18250", "19400", "21075", "22800", "=SUM(B2:E2)", "=F2/F9", "46021"},
		{"South", "14200", "13950", "15120", "16480", "=SUM(B3:E3)", "=F3/F9", "46024"},
		{"East", "21400", "22950", "21880", "24310", "=SUM(B4:E4)", "=F4/F9", "46030"},
		{"West", "16890", "17220", "18640", "19050", "=SUM(B5:E5)", "=F5/F9", "46031"},
		{"Central", "9450", "10120", "11300", "11975", "=SUM(B6:E6)", "=F6/F9", "46035"},
		{"Online", "12780", "15600", "18920", "23140", "=SUM(B7:E7)", "=F7/F9", "46038"},
		{},
		{"Total", "=SUM(B2:B7)", "=SUM(C2:C7)", "=SUM(D2:D7)", "=SUM(E2:E7)", "=SUM(F2:F7)", "=SUM(G2:G7)", ""},
		{"Average", "=AVERAGE(B2:B7)", "=AVERAGE(C2:C7)", "=AVERAGE(D2:D7)", "=AVERAGE(E2:E7)", "=AVERAGE(F2:F7)", "", ""},
		{},
		{"Note", "Net of returns; online from Q2.", "", "", "", "", "", ""},
	}
	for row, i in rows {
		for v, j in row {
			cell_set(s, {i, j}, v)
		}
	}
	header := Cell_Format{bold = true, edges = {.Bottom}}
	for c in 0 ..< COLS {
		s.cells[0][c].fmt = header
	}
	for r in 1 ..= 9 {
		for c in 1 ..= 5 {
			s.cells[r][c].fmt = {number = .Currency}
		}
		s.cells[r][6].fmt = {number = .Percent, decimals = 1}
		s.cells[r][7].fmt = {number = .Date, align = .Center}
	}
	for c in 0 ..< COLS {
		s.cells[8][c].fmt.bold = true
		s.cells[8][c].fmt.edges = {.Top, .Bottom}
		s.cells[9][c].fmt.italic = true
	}
	s.cells[8][0].fmt.edges += {.Left}
	s.cells[8][COLS - 1].fmt.edges += {.Right}
	s.cells[11][0].fmt.bold = true
	s.cells[11][1].fmt.wrap = true
}
