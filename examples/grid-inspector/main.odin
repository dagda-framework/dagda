// A spreadsheet's formula bar, grid and cell inspector: dense professional
// controls built only from dagda/controls and the host tables.
//
//   build/grid-inspector                              open it
//   build/grid-inspector --theme dark --size 1180x720 --snap out.png --tree out.json
//
// Layout: a compact toolbar; a formula bar (name box, cancel/commit, fx and
// the formula field); the grid (8 columns x 20 rows, sticky headers); a
// right-hand property panel for the selected cells; a status bar.
//
// IDs: chrome and panel controls are constants below 1000. A cell's ID is
// CELL_BASE + 100 * row + column: the cell's address is its identity (B3 is
// always B3), so the ID never moves. Painted parts of a cell use
// controls.part_id(cell, n).
package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/controls"
import "dagda:dagda/driver"
import "dagda:dagda/icons"
import "dagda:dagda/sdlhost"

// --- IDs ----------------------------------------------------------------------

TOOLBAR :: dagda.Object_Id(1)
TB_BOLD :: dagda.Object_Id(2)
TB_ITALIC :: dagda.Object_Id(3)
TB_ALIGN_LEFT :: dagda.Object_Id(4)
TB_ALIGN_CENTER :: dagda.Object_Id(5)
TB_ALIGN_RIGHT :: dagda.Object_Id(6)
TB_DEC_LESS :: dagda.Object_Id(7)
TB_DEC_MORE :: dagda.Object_Id(8)
THEME_SEG :: dagda.Object_Id(9)
THEME_LIGHT :: dagda.Object_Id(10)
THEME_DARK :: dagda.Object_Id(11)
TB_TITLE :: dagda.Object_Id(12)

FORMULA_BAR :: dagda.Object_Id(20)
NAME_BOX :: dagda.Object_Id(21)
FX_CANCEL :: dagda.Object_Id(22)
FX_COMMIT :: dagda.Object_Id(23)
FX_LABEL :: dagda.Object_Id(24)
FORMULA :: dagda.Object_Id(25)
FORMULA_RULE :: dagda.Object_Id(26)

GRID :: dagda.Object_Id(30)
GRID_BODY :: dagda.Object_Id(31) // the scrolling cells
GRID_COLS :: dagda.Object_Id(32) // the column header strip
GRID_ROWS :: dagda.Object_Id(33) // the row header strip
GRID_CORNER :: dagda.Object_Id(34)
GRID_LINES :: dagda.Object_Id(35) // 35 + n, gridlines
GRID_SELECTION :: dagda.Object_Id(80)
GRID_ACTIVE :: dagda.Object_Id(81)

STATUS_BAR :: dagda.Object_Id(90)
STATUS_MODE :: dagda.Object_Id(91)
STATUS_SUM :: dagda.Object_Id(92)
STATUS_RULE :: dagda.Object_Id(93)

PANEL :: dagda.Object_Id(100)
PANEL_TITLE :: dagda.Object_Id(101)
PANEL_REF :: dagda.Object_Id(102)
PANEL_RULE :: dagda.Object_Id(103)
PANEL_SCROLL :: dagda.Object_Id(104)
SEC_NUMBER :: dagda.Object_Id(110)
SEC_ALIGN :: dagda.Object_Id(111)
SEC_FONT :: dagda.Object_Id(112)
SEC_FILL :: dagda.Object_Id(113)
SEC_COLUMN :: dagda.Object_Id(114)
FORMAT_SELECT :: dagda.Object_Id(120)
DEC_MINUS :: dagda.Object_Id(121)
DEC_FIELD :: dagda.Object_Id(122)
DEC_PLUS :: dagda.Object_Id(123)
SAMPLE :: dagda.Object_Id(124)
ALIGN_SEG :: dagda.Object_Id(125)
ALIGN_AUTO :: dagda.Object_Id(126)
ALIGN_LEFT :: dagda.Object_Id(127)
ALIGN_CENTER :: dagda.Object_Id(128)
ALIGN_RIGHT :: dagda.Object_Id(129)
WRAP :: dagda.Object_Id(130)
BOLD :: dagda.Object_Id(131)
ITALIC :: dagda.Object_Id(132)
TEXT_COLOR :: dagda.Object_Id(133)
FILL_COLOR :: dagda.Object_Id(134)
BORDER_MENU :: dagda.Object_Id(135)
COL_WIDTH :: dagda.Object_Id(136)
CAPTION0 :: dagda.Object_Id(140) // row captions, 140 + n

FORMAT_OPT0 :: dagda.Object_Id(160) // + Number_Format
BORDER_OPT0 :: dagda.Object_Id(170) // + Border_Command
FILL_SWATCH0 :: dagda.Object_Id(200) // + n
INK_SWATCH0 :: dagda.Object_Id(230) // + n

COL_HEAD0 :: dagda.Object_Id(2000) // + column
ROW_HEAD0 :: dagda.Object_Id(3000) // + row
CELL_BASE :: dagda.Object_Id(10_000)

cell_id :: proc(r: Ref) -> dagda.Object_Id {
	return CELL_BASE + dagda.Object_Id(100 * r.row + r.col)
}

cell_of :: proc(id: dagda.Object_Id) -> (Ref, bool) {
	if id < CELL_BASE {
		return {}, false
	}
	n := int(id - CELL_BASE)
	r := Ref{n / 100, n % 100}
	return r, in_sheet(r)
}

// Custom icon images (SVG): the bundled set has no alignment glyphs.
IMG_ALIGN_LEFT :: u64(5001)
IMG_ALIGN_CENTER :: u64(5002)
IMG_ALIGN_RIGHT :: u64(5003)

SVG_HEAD :: `<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" stroke="#000000" stroke-width="2" stroke-linecap="round">`
ALIGN_LEFT_SVG :: SVG_HEAD + `<line x1="4" y1="6" x2="20" y2="6"/><line x1="4" y1="10" x2="14" y2="10"/><line x1="4" y1="14" x2="20" y2="14"/><line x1="4" y1="18" x2="14" y2="18"/></svg>`
ALIGN_CENTER_SVG :: SVG_HEAD + `<line x1="4" y1="6" x2="20" y2="6"/><line x1="7" y1="10" x2="17" y2="10"/><line x1="4" y1="14" x2="20" y2="14"/><line x1="7" y1="18" x2="17" y2="18"/></svg>`
ALIGN_RIGHT_SVG :: SVG_HEAD + `<line x1="4" y1="6" x2="20" y2="6"/><line x1="10" y1="10" x2="20" y2="10"/><line x1="4" y1="14" x2="20" y2="14"/><line x1="10" y1="18" x2="20" y2="18"/></svg>`

// --- model --------------------------------------------------------------------

Field :: struct {
	buf:     [RAW_MAX]u8,
	n:       int,
	editing: bool, // typed into since it was last loaded
}

field_text :: proc(f: ^Field) -> string { return string(f.buf[:f.n]) }
field_set :: proc(f: ^Field, s: string) { f.n = copy(f.buf[:], s); f.editing = false }

Swatch :: struct {
	name:  string,
	color: dagda.Color,
}

FILL_SWATCHES :: [?]Swatch{
	{"White", {0xFF, 0xFF, 0xFF, 255}}, {"Light grey", {0xF1, 0xF3, 0xF5, 255}}, {"Grey", {0xD5, 0xD9, 0xDF, 255}},
	{"Light blue", {0xE8, 0xEE, 0xF8, 255}}, {"Light green", {0xE3, 0xF4, 0xE7, 255}}, {"Light yellow", {0xFE, 0xF6, 0xD8, 255}},
	{"Light orange", {0xFD, 0xE8, 0xD7, 255}}, {"Light red", {0xFC, 0xE4, 0xE4, 255}}, {"Blue", {0x23, 0x5F, 0xE4, 255}},
	{"Green", {0x15, 0x80, 0x3D, 255}}, {"Amber", {0xB4, 0x53, 0x09, 255}}, {"Red", {0xC0, 0x26, 0x2D, 255}},
}

INK_SWATCHES :: [?]Swatch{
	{"Black", {0x11, 0x14, 0x18, 255}}, {"Dark grey", {0x4B, 0x55, 0x63, 255}}, {"Grey", {0x8A, 0x93, 0xA1, 255}},
	{"White", {0xFF, 0xFF, 0xFF, 255}}, {"Blue", {0x1D, 0x4E, 0xD8, 255}}, {"Green", {0x15, 0x80, 0x3D, 255}},
	{"Amber", {0xB4, 0x53, 0x09, 255}}, {"Red", {0xC0, 0x26, 0x2D, 255}},
}

SECTION_COUNT :: 5

App :: struct {
	ui:     controls.Ui,
	scheme: controls.Scheme,
	sheet:  Sheet,

	// Selection: the active cell and the anchor of the range.
	active, anchor: Ref,
	formula:        Field, // the formula bar's draft of the active cell
	name_box:       Field, // the name box's draft of the reference
	decimals:       Field, // the decimals field's draft
	expanded:       [SECTION_COUNT]bool,
	status:         string,
	status_buf:     [160]u8,

	// Per-build text, kept until the next build.
	display_bufs: [ROWS][COLS][64]u8,
	ref_buf:      [32]u8,
	sum_buf:      [128]u8,
	sample_buf:   [64]u8,
	head_bufs:    [ROWS][4]u8,
	ink_buf:      [16]u8,
	fill_buf:     [16]u8,
	row_y:        [ROWS + 1]f32, // row tops in grid content units
	row_h:        [ROWS]f32,

	// Host tables (borrowed for the run).
	dropdowns:     [2]dagda.Dropdown,
	format_opts:   [len(Number_Format)]dagda.Dropdown_Option,
	border_opts:   [len(Border_Command)]dagda.Dropdown_Option,
	pickers:       [2]dagda.Color_Picker,
	fill_swatches: [len(FILL_SWATCHES)]dagda.Color_Swatch,
	ink_swatches:  [len(INK_SWATCHES)]dagda.Color_Swatch,
	images:        [3]sdlhost.Image_Source,
	key_contexts:  [4]sdlhost.Key_Context,
	actions:       [9]dagda.Named_Action,
	edits:         [ROWS * COLS]dagda.Advertised_Edit,
	styled:        [ROWS * COLS]dagda.Styled_Text_Entry,
	spans:         [ROWS * COLS][1]dagda.Text_Style_Span,
	wraps:         [ROWS * COLS]dagda.Object_Id,
	n_styled, n_wraps: int,
}

set_status :: proc(a: ^App, format: string, args: ..any) {
	a.status = fmt.bprintf(a.status_buf[:], format, ..args)
}

range_of :: proc(a: ^App) -> (lo, hi: Ref) {
	return {min(a.active.row, a.anchor.row), min(a.active.col, a.anchor.col)},
		{max(a.active.row, a.anchor.row), max(a.active.col, a.anchor.col)}
}

in_range :: proc(a: ^App, r: Ref) -> bool {
	lo, hi := range_of(a)
	return r.row >= lo.row && r.row <= hi.row && r.col >= lo.col && r.col <= hi.col
}

range_text :: proc(a: ^App, buf: []u8) -> string {
	lo, hi := range_of(a)
	if lo == hi {
		return ref_text(buf, lo)
	}
	b1, b2: [8]u8
	return fmt.bprintf(buf, "%s:%s", ref_text(b1[:], lo), ref_text(b2[:], hi))
}

active_fmt :: proc(a: ^App) -> ^Cell_Format {
	return &a.sheet.cells[a.active.row][a.active.col].fmt
}

// load_drafts shows the active cell in the formula bar, name box and panel.
load_drafts :: proc(a: ^App) {
	field_set(&a.formula, cell_raw(&a.sheet, a.active))
	buf: [32]u8
	field_set(&a.name_box, range_text(a, buf[:]))
	field_set(&a.decimals, fmt.bprintf(buf[:], "%d", active_fmt(a).decimals))
}

// select moves the active cell (extend keeps the anchor: a range). A pending
// formula edit is committed first, as leaving a cell does in a spreadsheet.
select :: proc(a: ^App, r: Ref, extend := false) {
	if a.formula.editing {
		commit_formula(a, false)
	}
	a.active = {clamp(r.row, 0, ROWS - 1), clamp(r.col, 0, COLS - 1)}
	if !extend {
		a.anchor = a.active
	}
	load_drafts(a)
	_ = sdlhost.scroll_into_view(GRID_BODY, cell_rect(a, a.active))
}

commit_formula :: proc(a: ^App, move := true) {
	buf: [8]u8
	cell_set(&a.sheet, a.active, field_text(&a.formula))
	set_status(a, "Entered %s", ref_text(buf[:], a.active))
	a.formula.editing = false
	if move {
		select(a, {a.active.row + 1, a.active.col})
	}
	_ = sdlhost.request_focus(GRID)
}

cancel_formula :: proc(a: ^App) {
	load_drafts(a)
	set_status(a, "Edit cancelled")
	_ = sdlhost.request_focus(GRID)
}

go_to :: proc(a: ^App) -> bool {
	lo, hi, ok := parse_range(field_text(&a.name_box))
	if !ok {
		set_status(a, "%q is not a cell reference", field_text(&a.name_box))
		return true
	}
	// The active cell is the reference's first cell; the range runs to its last.
	select(a, hi)
	a.active = lo
	load_drafts(a)
	buf: [32]u8
	set_status(a, "Went to %s", range_text(a, buf[:]))
	_ = sdlhost.request_focus(GRID)
	return true
}

// apply_format calls f on the format of every selected cell.
apply_format :: proc(a: ^App, f: proc(c: ^Cell_Format, data: rawptr), data: rawptr = nil) {
	lo, hi := range_of(a)
	for r in lo.row ..= hi.row {
		for c in lo.col ..= hi.col {
			f(&a.sheet.cells[r][c].fmt, data)
		}
	}
	load_drafts(a)
}

set_number :: proc(a: ^App, n: Number_Format) {
	nn := n
	apply_format(a, proc(c: ^Cell_Format, d: rawptr) {
		c.number = (^Number_Format)(d)^
		if c.number == .Currency && c.decimals == 0 { c.decimals = 2 }
	}, &nn)
	names := NUMBER_FORMAT_NAMES
	set_status(a, "Format %s", names[n])
}

set_decimals :: proc(a: ^App, n: int) {
	v := clamp(n, 0, 10)
	apply_format(a, proc(c: ^Cell_Format, d: rawptr) {
		c.decimals = (^int)(d)^
		if c.number == .General { c.number = .Number }
	}, &v)
	set_status(a, "%d decimal places", v)
}

set_align :: proc(a: ^App, h: H_Align) {
	v := h
	apply_format(a, proc(c: ^Cell_Format, d: rawptr) { c.align = (^H_Align)(d)^ }, &v)
	set_status(a, "Aligned %v", h)
}

set_bold :: proc(a: ^App, on: bool) {
	v := on
	apply_format(a, proc(c: ^Cell_Format, d: rawptr) { c.bold = (^bool)(d)^ }, &v)
	set_status(a, on ? "Bold on" : "Bold off")
}

set_italic :: proc(a: ^App, on: bool) {
	v := on
	apply_format(a, proc(c: ^Cell_Format, d: rawptr) { c.italic = (^bool)(d)^ }, &v)
	set_status(a, on ? "Italic on" : "Italic off")
}

set_wrap :: proc(a: ^App, on: bool) {
	v := on
	apply_format(a, proc(c: ^Cell_Format, d: rawptr) { c.wrap = (^bool)(d)^ }, &v)
	set_status(a, on ? "Wrap text on" : "Wrap text off")
}

set_borders :: proc(a: ^App, b: Border_Command) {
	lo, hi := range_of(a)
	for r in lo.row ..= hi.row {
		for c in lo.col ..= hi.col {
			e := &a.sheet.cells[r][c].fmt.edges
			switch b {
			case .None:    e^ = {}
			case .All:     e^ = {.Top, .Bottom, .Left, .Right}
			case .Bottom:  if r == hi.row { e^ += {.Bottom} }
			case .Outline:
				if r == lo.row { e^ += {.Top} }
				if r == hi.row { e^ += {.Bottom} }
				if c == lo.col { e^ += {.Left} }
				if c == hi.col { e^ += {.Right} }
			}
		}
	}
	names := BORDER_NAMES
	set_status(a, "%s", names[b])
}

set_width :: proc(a: ^App, w: f32) {
	lo, hi := range_of(a)
	for c in lo.col ..= hi.col {
		a.sheet.width[c] = clamp(w, 40, 240)
	}
	set_status(a, "Column width %.0f", w)
}

// --- layout -------------------------------------------------------------------

ROW_HEAD_W :: 40
HEAD_H :: 24
BASE_ROW_H :: 24
MAX_ROW_H :: 96 // a wrapped row grows to at most this

col_x :: proc(a: ^App, c: int) -> f32 {
	x: f32 = 0
	for i in 0 ..< c {
		x += a.sheet.width[i]
	}
	return x
}

// cell_rect is a cell in grid content units (the body's scroll content).
cell_rect :: proc(a: ^App, r: Ref) -> dagda.Rect {
	return {col_x(a, r.col), a.row_y[r.row], a.sheet.width[r.col], a.row_h[r.row]}
}

// measure_rows makes a row with wrapped text tall enough for its lines.
measure_rows :: proc(a: ^App, font: f32) {
	y: f32 = 0
	one_line := sdlhost.measure_text("Ag", font).height
	for r in 0 ..< ROWS {
		h: f32 = BASE_ROW_H
		for c in 0 ..< COLS {
			cell := &a.sheet.cells[r][c]
			if !cell.fmt.wrap || cell.n == 0 {
				continue
			}
			text, _ := display(&a.sheet, {r, c}, a.display_bufs[r][c][:])
			size := sdlhost.measure_text(text, font, max(a.sheet.width[c] - 12, 8))
			if size.height > one_line * 1.5 {
				h = max(h, min(size.height + 8, MAX_ROW_H))
			}
		}
		a.row_y[r], a.row_h[r] = y, h
		y += h
	}
	a.row_y[ROWS] = y
}

// --- styling helpers ----------------------------------------------------------

// compact is this app's density: Dagda has no density option, so the app
// overrides the metric tokens after the theme sets them.
compact :: proc(t: ^controls.Tokens) {
	t.control_h = 26
	t.row_h = 24
	t.font_body = 13
	t.font_control = 12
	t.font_small = 11
	t.font_heading = 13
	t.pad = 8
	t.gap = 6
	t.icon_size = 14
	t.radius = 5
}

theme :: proc(a: ^App) {
	controls.set_theme(&a.ui, a.scheme)
	compact(&a.ui.tokens)
}

style_of :: proc(ui: ^controls.Ui, id: dagda.Object_Id) -> ^dagda.Button_Style {
	for i := ui.n_button_styles - 1; i >= 0; i -= 1 {
		if ui.button_styles[i].id == id {
			return &ui.button_styles[i].style
		}
	}
	return nil
}

element_of :: proc(ui: ^controls.Ui, id: dagda.Object_Id) -> ^dagda.Canvas_Element {
	for i := ui.n_elements - 1; i >= 0; i -= 1 {
		if ui.elements[i].info.id == id {
			return &ui.elements[i]
		}
	}
	return nil
}

// set_icon puts one of the app's SVG images on a button built without a
// bundled icon.
set_icon :: proc(ui: ^controls.Ui, id: dagda.Object_Id, image: u64, tint: Maybe(dagda.Color) = nil) {
	if s := style_of(ui, id); s != nil {
		s.icon_image_id = image
		s.icon_size = controls.px(ui.tokens, ui.tokens.icon_size)
		if c, ok := tint.?; ok {
			s.icon_tint, s.icon_hover_tint = c, ui.tokens.text_heading
		}
	}
}

// bare_field is a single-line field without the caption text_input always
// puts above it, at rect's height: the caption's room is taken from above
// the rect and the empty caption is collapsed so it never takes a press.
bare_field :: proc(ui: ^controls.Ui, info: dagda.Object_Info, rect: dagda.Rect, value: string, placeholder := "", name := "") {
	t := ui.tokens
	saved := ui.tokens.control_h
	ui.tokens.control_h = rect.height / t.scale - 4
	cap := controls.px(t, 20 + 4)
	controls.text_input(ui, info, {rect.x, rect.y - cap, rect.width, rect.height + cap}, "", value, placeholder)
	ui.tokens.control_h = saved
	if e := element_of(ui, controls.part_id(info.id, 1)); e != nil {
		e.bounds = {rect.x, rect.y, 0, 0}
	}
	if len(name) > 0 {
		for &n in ui.a11y[:ui.n_a11y] {
			if n.id == info.id { n.name = name }
		}
	}
}

// --- build ----------------------------------------------------------------------

canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	a := (^App)(user_data)
	ui := &a.ui
	size, ok := sdlhost.current_viewport()
	if !ok {
		size = {1180, 720}
	}
	controls.ui_begin(ui, size)
	theme(a)
	t := ui.tokens
	px :: controls.px
	a.dropdowns = {}
	a.pickers = {}
	a.n_styled, a.n_wraps = 0, 0

	panel_w := size.width >= px(t, 760) ? px(t, 272) : px(t, 236)
	bar_h := px(t, 36)
	fx_h := px(t, 36)
	status_h := px(t, 26)

	build_toolbar(a, {0, 0, size.width, bar_h})
	build_formula_bar(a, {0, bar_h, size.width, fx_h})
	body_y := bar_h + fx_h
	body_h := size.height - body_y - status_h
	build_grid(a, {0, body_y, size.width - panel_w, body_h})
	build_panel(a, {size.width - panel_w, body_y, panel_w, body_h})
	build_status(a, {0, size.height - status_h, size.width, status_h})

	// Pad the app's own tables: unused entries name no element.
	for &e in a.styled[a.n_styled:] { e = {id = ui.reserved_id} }
	for &e in a.wraps[a.n_wraps:] { e = ui.reserved_id }
	a.key_contexts[3] = {id = GRID, name = "grid"}
	return controls.ui_end(ui)
}

build_toolbar :: proc(a: ^App, r: dagda.Rect) {
	ui := &a.ui
	t := ui.tokens
	px :: controls.px
	f := active_fmt(a)
	tb := controls.toolbar_begin(ui, {TOOLBAR, "sheet.toolbar"}, r)
	tb.x += px(t, 4)
	_, _ = controls.toolbar_icon_button(ui, &tb, {TB_BOLD, "format.bold"}, .Bold, toggled = f.bold, accessible_name = "Bold")
	_, _ = controls.toolbar_icon_button(ui, &tb, {TB_ITALIC, "format.italic"}, .Italic, toggled = f.italic, accessible_name = "Italic")
	controls.toolbar_separator(ui, &tb)
	Align_Item :: struct { id: dagda.Object_Id, role: string, image: u64, align: H_Align, name: string }
	items := [?]Align_Item{
		{TB_ALIGN_LEFT, "format.align.left", IMG_ALIGN_LEFT, .Left, "Align left"},
		{TB_ALIGN_CENTER, "format.align.center", IMG_ALIGN_CENTER, .Center, "Align center"},
		{TB_ALIGN_RIGHT, "format.align.right", IMG_ALIGN_RIGHT, .Right, "Align right"},
	}
	for it in items {
		if _, placed := controls.toolbar_icon_button(ui, &tb, {it.id, it.role}, .None, toggled = f.align == it.align, accessible_name = it.name); placed {
			set_icon(ui, it.id, it.image)
		}
	}
	controls.toolbar_separator(ui, &tb)
	_, _ = controls.toolbar_icon_button(ui, &tb, {TB_DEC_LESS, "format.decimals.less"}, .Minus, ".0", accessible_name = "Decrease decimals")
	_, _ = controls.toolbar_icon_button(ui, &tb, {TB_DEC_MORE, "format.decimals.more"}, .Plus, ".00", accessible_name = "Increase decimals")
	controls.toolbar_end(ui, &tb)

	ch := px(t, 24)
	sw := px(t, 64)
	segs := [?]controls.Segment{
		{info = {THEME_LIGHT, "theme.light"}, icon = .Sun, name = "Light"},
		{info = {THEME_DARK, "theme.dark"}, icon = .Moon, name = "Dark"},
	}
	controls.segmented(ui, {THEME_SEG, "theme"}, {r.x + r.width - sw - px(t, 10), r.y + (r.height - ch) / 2, sw, ch}, segs[:], a.scheme == .Light ? 0 : 1)
	tx := tb.x + px(t, 12)
	tw := r.x + r.width - sw - px(t, 24) - tx
	if tw > px(t, 120) {
		controls.label(ui, {TB_TITLE, "sheet.title"}, {tx, r.y, tw, r.height}, "Regional sales — 2026", .Caption, .Right)
	}
}

build_formula_bar :: proc(a: ^App, r: dagda.Rect) {
	ui := &a.ui
	t := ui.tokens
	px :: controls.px
	controls.shape(ui, FORMULA_BAR, r, t.sheet, role = "sheet.formula-bar")
	controls.shape(ui, FORMULA_RULE, {r.x, r.y + r.height - max(px(t, 1), 1), r.width, max(px(t, 1), 1)}, t.border)
	h := px(t, 26)
	y := r.y + (r.height - h) / 2
	x := r.x + px(t, 8)
	nw := px(t, 88)
	bare_field(ui, {NAME_BOX, "sheet.name-box"}, {x, y, nw, h}, field_text(&a.name_box), "A1", "Name box")
	x += nw + px(t, 6)
	bw := px(t, 26)
	editing := a.formula.editing
	controls.icon_button(ui, {FX_CANCEL, "formula.cancel"}, {x, y, bw, h}, .Close, variant = .Quiet, tone = .Muted, disabled = !editing, accessible_name = "Cancel edit")
	x += bw + px(t, 2)
	controls.icon_button(ui, {FX_COMMIT, "formula.commit"}, {x, y, bw, h}, .Check, variant = .Quiet, tone = editing ? .Accent : .Muted, disabled = !editing, accessible_name = "Enter")
	x += bw + px(t, 6)
	fw := px(t, 22)
	controls.text(ui, {FX_LABEL, "formula.fx"}, {x, y, fw, h}, "fx", 13, t.text_muted, align = .Center)
	if s := &ui.label_styles[ui.n_label_styles - 1]; s.id == FX_LABEL {
		// fx is set in italics, as spreadsheets set it.
		a.spans[a.n_styled][0] = {start = 0, end = 2, style = {italic = true}}
		a.styled[a.n_styled] = {id = FX_LABEL, spans = a.spans[a.n_styled][:]}
		a.n_styled += 1
	}
	x += fw + px(t, 6)
	bare_field(ui, {FORMULA, "formula.field"}, {x, y, r.x + r.width - px(t, 8) - x, h}, field_text(&a.formula), "", "Formula")
}

// build_grid draws the sheet: the corner, a column header strip and a row
// header strip that follow the body's scroll, and the body of cells. One
// composite element (GRID) takes keyboard focus; cells are its children.
build_grid :: proc(a: ^App, r: dagda.Rect) {
	ui := &a.ui
	t := ui.tokens
	px :: controls.px
	font := px(t, t.font_body)
	measure_rows(a, font)
	head_w, head_h := px(t, ROW_HEAD_W), px(t, HEAD_H)
	content_w := col_x(a, COLS)
	content_h := a.row_y[ROWS]
	body := dagda.Rect{r.x + head_w, r.y + head_h, max(r.width - head_w, 1), max(r.height - head_h, 1)}
	off, _ := sdlhost.scroll_offset_of(GRID_BODY)
	over := sdlhost.scroll_overscroll_of(GRID_BODY)
	off.x = clamp(off.x, 0, max(content_w - body.width, 0)) + over.x
	off.y = clamp(off.y, 0, max(content_h - body.height, 0)) + over.y
	lo, hi := range_of(a)
	grid_ink := t.scheme == .Light ? dagda.Color{0xE6, 0xE8, 0xEC, 255} : dagda.Color{0x2C, 0x2F, 0x36, 255}
	edge_ink := t.text

	// The grid's own element: the keyboard focus target for the whole sheet.
	// The host paints a composite's focus ring at the composite's place in
	// the draw order, so everything drawn later covers it; it starts below
	// the strips' top edge so no stray piece of the ring shows above them.
	// The active cell's outline is the focus indicator, as in spreadsheets.
	controls.label(ui, {GRID, "sheet.grid"}, {r.x, r.y + px(t, 4), r.width, r.height - px(t, 4)}, "")
	if e := element_of(ui, GRID); e != nil {
		e.focus = .Composite
	}
	controls.shape(ui, GRID_CORNER, {r.x, r.y, head_w, head_h}, t.surface, stroke = t.border, stroke_width = 1, role = "sheet.corner")

	// Column headers, clipped to the strip and shifted with the body.
	cols := controls.scroll_begin(ui, {GRID_COLS, "sheet.column-headers"}, {body.x, r.y, body.width, head_h})
	for c in 0 ..< COLS {
		x := body.x + col_x(a, c) - off.x
		on := c >= lo.col && c <= hi.col
		head_cell(ui, {COL_HEAD0 + dagda.Object_Id(c), "sheet.column"}, {x, r.y, a.sheet.width[c], head_h}, col_name(c), on, .Center)
	}
	controls.scroll_end(ui, &cols, content_height = head_h)

	rows := controls.scroll_begin(ui, {GRID_ROWS, "sheet.row-headers"}, {r.x, body.y, head_w, body.height})
	for row in 0 ..< ROWS {
		y := body.y + a.row_y[row] - off.y
		on := row >= lo.row && row <= hi.row
		head_cell(ui, {ROW_HEAD0 + dagda.Object_Id(row), "sheet.row"}, {r.x, y, head_w, a.row_h[row]}, fmt.bprintf(a.head_bufs[row][:], "%d", row + 1), on, .Center)
	}
	controls.scroll_end(ui, &rows, content_height = body.height)

	// The body scrolls both ways; children are laid out from its top-left.
	sa := controls.scroll_begin(ui, {GRID_BODY, "sheet.cells"}, body)
	ox, oy := body.x, body.y
	controls.shape(ui, controls.part_id(GRID_BODY, 1), {ox, oy, content_w, content_h}, t.sheet)
	// Fills under everything else.
	for row in 0 ..< ROWS {
		for c in 0 ..< COLS {
			if fill, has := a.sheet.cells[row][c].fmt.fill.?; has {
				cr := cell_rect(a, {row, c})
				controls.shape(ui, controls.part_id(cell_id({row, c}), 1), {ox + cr.x, oy + cr.y, cr.width, cr.height}, fill)
			}
		}
	}
	line := max(px(t, 1), 1)
	for c in 1 ..= COLS {
		controls.shape(ui, GRID_LINES + dagda.Object_Id(c), {ox + col_x(a, c) - line, oy, line, content_h}, grid_ink)
	}
	for row in 1 ..= ROWS {
		controls.shape(ui, controls.part_id(GRID_LINES, u64(row)), {ox, oy + a.row_y[row] - line, content_w, line}, grid_ink)
	}
	// Text.
	for row in 0 ..< ROWS {
		for c in 0 ..< COLS {
			ref := Ref{row, c}
			cell := &a.sheet.cells[row][c]
			if cell.n == 0 {
				continue
			}
			text, numeric := display(&a.sheet, ref, a.display_bufs[row][c][:])
			f := cell.fmt
			align: dagda.Label_H_Align = numeric ? .Right : .Left
			switch f.align {
			case .General:
			case .Left:   align = .Left
			case .Center: align = .Center
			case .Right:  align = .Right
			}
			ink := t.text
			if fill, has := f.fill.?; has {
				// A filled cell keeps its ink readable whatever the theme.
				ink = luminance(fill) > 0.5 ? dagda.Color{0x1A, 0x1D, 0x23, 255} : dagda.Color{0xFF, 0xFF, 0xFF, 255}
			}
			if c, has := f.ink.?; has {
				ink = c
			}
			if len(text) > 0 && text[0] == '#' && !numeric {
				ink = t.danger
			}
			cr := cell_rect(a, ref)
			id := controls.part_id(cell_id(ref), 2)
			controls.text(ui, {id, "sheet.cell.text"}, {ox + cr.x + px(t, 6), oy + cr.y, cr.width - px(t, 12), cr.height}, text, 13, ink, bold = f.bold, align = align)
			if f.italic && a.n_styled < len(a.styled) {
				a.spans[a.n_styled][0] = {start = 0, end = len(text), style = {italic = true}}
				a.styled[a.n_styled] = {id = id, spans = a.spans[a.n_styled][:]}
				a.n_styled += 1
			}
			if f.wrap && a.n_wraps < len(a.wraps) {
				a.wraps[a.n_wraps] = id
				a.n_wraps += 1
			}
		}
	}
	// Border edges.
	for row in 0 ..< ROWS {
		for c in 0 ..< COLS {
			e := a.sheet.cells[row][c].fmt.edges
			if e == {} {
				continue
			}
			cr := cell_rect(a, {row, c})
			x, y := ox + cr.x - line, oy + cr.y - line
			w, h := cr.width + line, cr.height + line
			id := cell_id({row, c})
			if .Top in e    { controls.shape(ui, controls.part_id(id, 3), {x, y, w, line}, edge_ink) }
			if .Bottom in e { controls.shape(ui, controls.part_id(id, 4), {x, y + h - line, w, line}, edge_ink) }
			if .Left in e   { controls.shape(ui, controls.part_id(id, 5), {x, y, line, h}, edge_ink) }
			if .Right in e  { controls.shape(ui, controls.part_id(id, 6), {x + w - line, y, line, h}, edge_ink) }
		}
	}
	// The selected range, tinted, and the active cell, outlined.
	r0, r1 := cell_rect(a, lo), cell_rect(a, hi)
	sel := dagda.Rect{ox + r0.x, oy + r0.y, r1.x + r1.width - r0.x, r1.y + r1.height - r0.y}
	tint := t.accent
	tint.a = 24
	if lo != hi {
		controls.shape(ui, GRID_SELECTION, sel, tint, stroke = t.accent, stroke_width = line, role = "sheet.selection")
	}
	ar := cell_rect(a, a.active)
	controls.shape(ui, GRID_ACTIVE, {ox + ar.x - line, oy + ar.y - line, ar.width + line, ar.height + line}, {}, stroke = t.accent, stroke_width = px(t, 2), role = "sheet.active")
	// The hit targets last, so they are on top: one transparent button per
	// cell carrying the cell's role and shown value for drivers.
	for row in 0 ..< ROWS {
		for c in 0 ..< COLS {
			ref := Ref{row, c}
			cr := cell_rect(a, ref)
			text := ""
			if a.sheet.cells[row][c].n > 0 {
				text, _ = display(&a.sheet, ref, a.display_bufs[row][c][:])
			}
			id := cell_id(ref)
			controls.button(ui, {id, "sheet.cell"}, {ox + cr.x, oy + cr.y, cr.width, cr.height}, text, .Quiet)
			if s := style_of(ui, id); s != nil {
				clear := dagda.Color{}
				s.fill, s.hover, s.pressed, s.border, s.text = clear, clear, clear, clear, clear
				s.corner_radius = 0
			}
			if e := element_of(ui, id); e != nil {
				e.focus = .Child
			}
		}
	}
	controls.scroll_end(ui, &sa, content_height = content_h)
	if ui.n_scroll_containers > 0 {
		ui.scroll_containers[ui.n_scroll_containers - 1].content_size = {content_w, content_h}
	}
}

luminance :: proc(c: dagda.Color) -> f32 {
	return (0.2126 * f32(c.r) + 0.7152 * f32(c.g) + 0.0722 * f32(c.b)) / 255
}

// head_cell is a column or row header: a flat button (a press selects the
// column or row), tinted while the selection covers it.
head_cell :: proc(ui: ^controls.Ui, info: dagda.Object_Info, r: dagda.Rect, text: string, on: bool, align: dagda.Label_H_Align) {
	t := ui.tokens
	controls.button(ui, info, r, text, .Quiet)
	if s := style_of(ui, info.id); s != nil {
		fill := on ? t.selection : t.surface
		s.fill, s.hover, s.pressed = fill, on ? t.selection : t.control_hover, t.control_pressed
		s.border = t.border
		s.text = on ? t.selection_text : t.text_muted
		s.corner_radius = 0
		s.font_size = controls.px(t, 11)
		s.weight = on ? dagda.Font_Weight.Semibold : dagda.Font_Weight.Medium
		s.align = align
	}
	if e := element_of(ui, info.id); e != nil {
		e.focus = .Child
	}
}

// --- the property panel ---------------------------------------------------------

build_panel :: proc(a: ^App, r: dagda.Rect) {
	ui := &a.ui
	t := ui.tokens
	px :: controls.px
	f := active_fmt(a)
	sb := controls.sidebar_begin(ui, {PANEL, "inspector"}, r)
	// The sidebar's divider is on its right edge; this panel sits at the
	// window's right, so it draws its own on the left.
	controls.shape(ui, PANEL_RULE, {r.x, r.y, max(px(t, 1), 1), r.height}, t.border)
	pad := px(t, 14)
	controls.label(ui, {PANEL_TITLE, "inspector.title"}, {r.x + pad, sb.y, r.width * 0.5, px(t, 24)}, "Format cells", .Heading)
	controls.label(ui, {PANEL_REF, "inspector.selection"}, {r.x + r.width * 0.5, sb.y, r.width * 0.5 - pad, px(t, 24)}, range_text(a, a.ref_buf[:]), .Mono, .Right)
	controls.sidebar_skip(ui, &sb, 30)
	// The sections scroll when the window is too short for them.
	sa := controls.scroll_begin(ui, {PANEL_SCROLL, "inspector.scroll"}, {r.x, sb.y - px(t, 4), r.width, r.y + r.height - sb.y + px(t, 4)})

	h := px(t, t.control_h)
	gap := px(t, 6)
	lw := px(t, 78)
	cx := r.x + pad + lw
	cw := r.width - 2 * pad - lw
	caption := 0
	row_label :: proc(ui: ^controls.Ui, n: ^int, x, y, w, h: f32, text: string) {
		controls.label(ui, {CAPTION0 + dagda.Object_Id(n^), "inspector.caption"}, {x, y, w, h}, text, .Caption)
		n^ += 1
	}
	advance :: proc(sb: ^controls.Sidebar, v: f32) { sb.y += v }

	// Number.
	if controls.sidebar_section(ui, &sb, {SEC_NUMBER, "inspector.section"}, "Number", a.expanded[0]) {
		y := sb.y + px(t, 2)
		row_label(ui, &caption, r.x + pad, y, lw, h, "Format")
		names := NUMBER_FORMAT_NAMES
		controls.icon_button(ui, {FORMAT_SELECT, "inspector.format"}, {cx, y, cw, h}, .Chevron_Down, names[f.number], trailing = true)
		if s := style_of(ui, FORMAT_SELECT); s != nil {
			s.align, s.inset, s.weight = .Left, px(t, 10), nil
		}
		for &o, i in a.format_opts {
			o = {info = {FORMAT_OPT0 + dagda.Object_Id(i), "inspector.format.option"}, text = names[Number_Format(i)]}
		}
		a.dropdowns[0] = {id = FORMAT_SELECT, kind = .List, options = a.format_opts[:], selected = FORMAT_OPT0 + dagda.Object_Id(f.number)}
		y += h + gap
		row_label(ui, &caption, r.x + pad, y, lw, h, "Decimals")
		sw := h
		dec_disabled := f.number == .Date
		controls.icon_button(ui, {DEC_MINUS, "inspector.decimals.less"}, {cx, y, sw, h}, .Minus, disabled = dec_disabled || f.decimals <= 0, accessible_name = "Fewer decimal places")
		bare_field(ui, {DEC_FIELD, "inspector.decimals"}, {cx + sw + px(t, 4), y, px(t, 48), h}, field_text(&a.decimals), "0", "Decimal places")
		controls.icon_button(ui, {DEC_PLUS, "inspector.decimals.more"}, {cx + sw + px(t, 56), y, sw, h}, .Plus, disabled = dec_disabled || f.decimals >= 10, accessible_name = "More decimal places")
		y += h + gap
		row_label(ui, &caption, r.x + pad, y, lw, h, "Sample")
		sample, _ := display(&a.sheet, a.active, a.sample_buf[:])
		if len(sample) == 0 { sample = "—" }
		controls.label(ui, {SAMPLE, "inspector.sample"}, {cx, y, cw, h}, sample, .Mono)
		y += h + px(t, 6)
		advance(&sb, y - sb.y)
	}

	// Alignment.
	if controls.sidebar_section(ui, &sb, {SEC_ALIGN, "inspector.section"}, "Alignment", a.expanded[1]) {
		y := sb.y + px(t, 2)
		row_label(ui, &caption, r.x + pad, y, lw, h, "Horizontal")
		segs := [?]controls.Segment{
			{info = {ALIGN_AUTO, "inspector.align.auto"}, text = "Auto"},
			{info = {ALIGN_LEFT, "inspector.align.left"}, name = "Left"},
			{info = {ALIGN_CENTER, "inspector.align.center"}, name = "Center"},
			{info = {ALIGN_RIGHT, "inspector.align.right"}, name = "Right"},
		}
		controls.segmented(ui, {ALIGN_SEG, "inspector.align"}, {cx, y, cw, h}, segs[:], int(f.align))
		imgs := [?]u64{0, IMG_ALIGN_LEFT, IMG_ALIGN_CENTER, IMG_ALIGN_RIGHT}
		for s, i in segs {
			if i > 0 {
				set_icon(ui, s.info.id, imgs[i], int(f.align) == i ? t.text_heading : t.text_muted)
			}
		}
		y += h + gap
		controls.checkbox(ui, {WRAP, "inspector.wrap"}, {cx, y, cw, h}, "Wrap text", f.wrap ? .On : .Off)
		y += h + px(t, 6)
		advance(&sb, y - sb.y)
	}

	// Font.
	if controls.sidebar_section(ui, &sb, {SEC_FONT, "inspector.section"}, "Font", a.expanded[2]) {
		y := sb.y + px(t, 2)
		row_label(ui, &caption, r.x + pad, y, lw, h, "Style")
		pressed_icon(ui, {BOLD, "inspector.bold"}, {cx, y, h + px(t, 4), h}, .Bold, f.bold, "Bold")
		pressed_icon(ui, {ITALIC, "inspector.italic"}, {cx + h + px(t, 8), y, h + px(t, 4), h}, .Italic, f.italic, "Italic")
		y += h + gap
		row_label(ui, &caption, r.x + pad, y, lw, h, "Text colour")
		ink_text := "Automatic"
		ink_list := INK_SWATCHES
		if c, has := f.ink.?; has { ink_text = colour_name(c, ink_list[:], a.ink_buf[:]) }
		controls.button(ui, {TEXT_COLOR, "inspector.text-colour"}, {cx, y, cw, h}, ink_text)
		swatches := INK_SWATCHES
		for &s, i in a.ink_swatches {
			s = {info = {INK_SWATCH0 + dagda.Object_Id(i), "inspector.text-colour.swatch"}, color = swatches[i].color, name = swatches[i].name}
		}
		a.pickers[0] = {id = TEXT_COLOR, kind = .Full, swatches = a.ink_swatches[:], value = f.ink}
		y += h + px(t, 6)
		advance(&sb, y - sb.y)
	}

	// Fill and border.
	if controls.sidebar_section(ui, &sb, {SEC_FILL, "inspector.section"}, "Fill and border", a.expanded[3]) {
		y := sb.y + px(t, 2)
		row_label(ui, &caption, r.x + pad, y, lw, h, "Fill")
		fill_text := "No fill"
		fill_list := FILL_SWATCHES
		if c, has := f.fill.?; has { fill_text = colour_name(c, fill_list[:], a.fill_buf[:]) }
		controls.button(ui, {FILL_COLOR, "inspector.fill"}, {cx, y, cw, h}, fill_text)
		swatches := FILL_SWATCHES
		for &s, i in a.fill_swatches {
			s = {info = {FILL_SWATCH0 + dagda.Object_Id(i), "inspector.fill.swatch"}, color = swatches[i].color, name = swatches[i].name}
		}
		a.pickers[1] = {id = FILL_COLOR, kind = .Full, swatches = a.fill_swatches[:], value = f.fill}
		y += h + gap
		row_label(ui, &caption, r.x + pad, y, lw, h, "Borders")
		controls.icon_button(ui, {BORDER_MENU, "inspector.borders"}, {cx, y, cw, h}, .Chevron_Down, "Apply border", trailing = true)
		if s := style_of(ui, BORDER_MENU); s != nil {
			s.align, s.inset, s.weight = .Left, px(t, 10), nil
		}
		names := BORDER_NAMES
		for &o, i in a.border_opts {
			o = {info = {BORDER_OPT0 + dagda.Object_Id(i), "inspector.borders.option"}, text = names[Border_Command(i)]}
		}
		a.dropdowns[1] = {id = BORDER_MENU, kind = .List, options = a.border_opts[:]}
		y += h + px(t, 6)
		advance(&sb, y - sb.y)
	}

	// Column.
	if controls.sidebar_section(ui, &sb, {SEC_COLUMN, "inspector.section"}, "Column", a.expanded[4]) {
		y := sb.y + px(t, 2)
		row_label(ui, &caption, r.x + pad, y, lw, h, "Width")
		controls.slider(ui, {COL_WIDTH, "inspector.column-width"}, {cx, y, cw, h}, a.sheet.width[a.active.col], 40, 240, 4, "%.0f")
		y += h + px(t, 6)
		advance(&sb, y - sb.y)
	}
	controls.scroll_end(ui, &sa, pad = 8)
	controls.sidebar_end(ui, &sb)
}

// pressed_icon is an icon button that stays pressed while on: the controls
// have toggles only inside a toolbar, so the face and the toggle state are
// patched onto an icon_button.
pressed_icon :: proc(ui: ^controls.Ui, info: dagda.Object_Info, r: dagda.Rect, ic: icons.Icon, on: bool, name: string) {
	t := ui.tokens
	controls.icon_button(ui, info, r, ic, accessible_name = name)
	if s := style_of(ui, info.id); s != nil && on {
		s.fill, s.hover, s.pressed = t.selection, t.selection, t.selection
		s.border, s.text = t.accent, t.selection_text
		s.icon_tint, s.icon_hover_tint = t.selection_text, t.selection_text
	}
	if ui.n_toggles < len(ui.toggles) {
		ui.toggles[ui.n_toggles] = {id = info.id, state = on ? .On : .Off}
		ui.n_toggles += 1
	}
}

colour_name :: proc(c: dagda.Color, swatches: []Swatch, buf: []u8) -> string {
	for s in swatches {
		if s.color == c {
			return s.name
		}
	}
	return fmt.bprintf(buf, "#%02X%02X%02X", c.r, c.g, c.b)
}

build_status :: proc(a: ^App, r: dagda.Rect) {
	ui := &a.ui
	t := ui.tokens
	px :: controls.px
	controls.shape(ui, STATUS_BAR, r, t.surface, role = "sheet.status-bar")
	controls.shape(ui, STATUS_RULE, {r.x, r.y, r.width, max(px(t, 1), 1)}, t.border)
	pad := px(t, 12)
	mode := a.formula.editing ? "Edit" : "Ready"
	controls.label(ui, {STATUS_MODE, "sheet.status"}, {r.x + pad, r.y, r.width * 0.5, r.height}, len(a.status) > 0 ? a.status : mode, .Caption)
	lo, hi := range_of(a)
	sum, count, nums: f64
	for row in lo.row ..= hi.row {
		for c in lo.col ..= hi.col {
			v := evaluate(&a.sheet, {row, c})
			if v.kind != .Empty { count += 1 }
			if v.kind == .Number { sum += v.num; nums += 1 }
		}
	}
	text := ""
	if nums > 0 {
		b1, b2: [32]u8
		text = fmt.bprintf(a.sum_buf[:], "Average %s     Sum %s     Count %d",
			fixed(b1[:], sum / nums, 2, true), fixed(b2[:], sum, 2, true), int(count))
	} else {
		text = fmt.bprintf(a.sum_buf[:], "Count %d", int(count))
	}
	controls.label(ui, {STATUS_SUM, "sheet.summary"}, {r.x + r.width * 0.4, r.y, r.width * 0.6 - pad, r.height}, text, .Caption, .Right)
}

// --- input ------------------------------------------------------------------------

handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	a := (^App)(user_data)
	if action != .Activate {
		return false
	}
	if ref, ok := cell_of(id); ok {
		mods, clicks := sdlhost.current_activation_click()
		select(a, ref, extend = .Shift in mods)
		a.status = ""
		if clicks >= 2 {
			// A double click edits the cell in the formula bar.
			_ = sdlhost.request_text_focus(FORMULA)
		} else {
			_ = sdlhost.request_focus(GRID)
		}
		return true
	}
	if id >= COL_HEAD0 && id < COL_HEAD0 + COLS {
		c := int(id - COL_HEAD0)
		a.anchor = {0, c}
		select(a, {ROWS - 1, c}, extend = true)
		a.active, a.anchor = {0, c}, {ROWS - 1, c}
		load_drafts(a)
		_ = sdlhost.request_focus(GRID)
		return true
	}
	if id >= ROW_HEAD0 && id < ROW_HEAD0 + ROWS {
		row := int(id - ROW_HEAD0)
		select(a, {row, 0})
		a.anchor = {row, COLS - 1}
		load_drafts(a)
		_ = sdlhost.request_focus(GRID)
		return true
	}
	f := active_fmt(a)
	switch id {
	case FX_COMMIT:
		commit_formula(a)
		return true
	case FX_CANCEL:
		cancel_formula(a)
		return true
	case TB_DEC_LESS, DEC_MINUS:
		set_decimals(a, f.decimals - 1)
		return true
	case TB_DEC_MORE, DEC_PLUS:
		set_decimals(a, f.decimals + 1)
		return true
	case TB_ALIGN_LEFT:
		set_align(a, f.align == .Left ? .General : .Left)
		return true
	case TB_ALIGN_CENTER:
		set_align(a, f.align == .Center ? .General : .Center)
		return true
	case TB_ALIGN_RIGHT:
		set_align(a, f.align == .Right ? .General : .Right)
		return true
	case BOLD, TB_BOLD:
		set_bold(a, !f.bold)
		return true
	case ITALIC, TB_ITALIC:
		set_italic(a, !f.italic)
		return true
	case THEME_LIGHT, THEME_DARK:
		a.scheme = id == THEME_LIGHT ? .Light : .Dark
		theme(a)
		return true
	case ALIGN_AUTO, ALIGN_LEFT, ALIGN_CENTER, ALIGN_RIGHT:
		set_align(a, H_Align(int(id - ALIGN_AUTO)))
		return true
	}
	ev, ok := controls.activate(&a.ui, id)
	return ok && apply_event(a, ev)
}

apply_event :: proc(a: ^App, ev: controls.Event) -> bool {
	#partial switch ev.kind {
	case .Toggled:
		if ev.item == WRAP {
			set_wrap(a, ev.checked)
			return true
		}
	case .Tab_Selected:
		return handle(a, ev.item, .Activate)
	case .Row_Expanded:
		i := int(ev.item - SEC_NUMBER)
		if i >= 0 && i < SECTION_COUNT {
			a.expanded[i] = ev.checked
			return true
		}
	case .Value_Changed:
		if ev.item == COL_WIDTH {
			set_width(a, ev.value)
			return true
		}
	}
	return false
}

grid_focused :: proc() -> bool {
	f := sdlhost.current_focused_button()
	return f.focused && f.id == GRID
}

on_key :: proc(user_data: rawptr, key: sdlhost.Key, mods: sdlhost.Key_Mods, repeat: bool) -> bool {
	a := (^App)(user_data)
	if grid_focused() {
		extend := .Shift in mods
		r := a.active
		#partial switch key {
		case .Up:       r.row -= 1
		case .Down:     r.row += 1
		case .Left:     r.col -= 1
		case .Right:    r.col += 1
		case .PageUp:   r.row -= 10
		case .PageDown: r.row += 10
		case .Home:     r.col = 0; if .Ctrl in mods { r.row = 0 }
		case .End:      r.col = COLS - 1; if .Ctrl in mods { r.row = ROWS - 1 }
		case .Enter:    r.row += .Shift in mods ? -1 : 1; extend = false
		case .Delete:
			lo, hi := range_of(a)
			for row in lo.row ..= hi.row {
				for c in lo.col ..= hi.col { cell_set(&a.sheet, {row, c}, "") }
			}
			load_drafts(a)
			set_status(a, "Cleared")
			return true
		case:
			return false
		}
		select(a, r, extend)
		a.status = ""
		return true
	}
	ev, ok := controls.key(&a.ui, key, mods, sdlhost.current_focused_button())
	return ok && apply_event(a, ev)
}

on_pointer :: proc(user_data: rawptr, ev: sdlhost.Pointer_Event) -> bool {
	a := (^App)(user_data)
	out, ok := controls.pointer(&a.ui, ev)
	return ok && apply_event(a, out)
}

on_focus_change :: proc(user_data: rawptr, change: sdlhost.Focus_Change) -> bool {
	a := (^App)(user_data)
	ev, ok := controls.focus_changed(&a.ui, change)
	return ok && apply_event(a, ev)
}

on_commit :: proc(user_data: rawptr, id: dagda.Object_Id, text: string) -> bool {
	a := (^App)(user_data)
	f: ^Field
	switch id {
	case FORMULA:   f = &a.formula
	case NAME_BOX:  f = &a.name_box
	case DEC_FIELD: f = &a.decimals
	case:           return false
	}
	f.n = copy(f.buf[:], text)
	f.editing = true
	return true
}

on_action :: proc(user_data: rawptr, inv: sdlhost.Action_Invocation) -> bool {
	a := (^App)(user_data)
	switch inv.name {
	case "formula.commit":  commit_formula(a)
	case "formula.cancel":  cancel_formula(a)
	case "namebox.go":      return go_to(a)
	case "namebox.cancel":  load_drafts(a); _ = sdlhost.request_focus(GRID)
	case "decimals.set":
		n, ok := strconv.parse_int(strings.trim_space(field_text(&a.decimals)))
		if !ok {
			set_status(a, "Decimal places are a whole number from 0 to 10")
			return true
		}
		set_decimals(a, n)
	case "decimals.cancel": load_drafts(a)
	case "decimals.up":     set_decimals(a, active_fmt(a).decimals + 1)
	case "decimals.down":   set_decimals(a, active_fmt(a).decimals - 1)
	case "cell.edit":       _ = sdlhost.request_text_focus(FORMULA)
	case:                   return false
	}
	return true
}

on_dropdown :: proc(user_data: rawptr, choice: sdlhost.Dropdown_Choice) -> sdlhost.Dropdown_Result {
	a := (^App)(user_data)
	if choice.kind != .Option {
		return .Refused
	}
	id := choice.option_id
	if id >= FORMAT_OPT0 && id < FORMAT_OPT0 + len(Number_Format) {
		set_number(a, Number_Format(id - FORMAT_OPT0))
		return .Accepted
	}
	if id >= BORDER_OPT0 && id < BORDER_OPT0 + len(Border_Command) {
		set_borders(a, Border_Command(id - BORDER_OPT0))
		return .Accepted
	}
	return .Refused
}

on_color :: proc(user_data: rawptr, ev: sdlhost.Color_Event) -> sdlhost.Color_Result {
	a := (^App)(user_data)
	if ev.kind != .Commit {
		return .Accepted
	}
	c := ev.color
	switch ev.picker_id {
	case TEXT_COLOR:
		apply_format(a, proc(f: ^Cell_Format, d: rawptr) { f.ink = (^Maybe(dagda.Color))(d)^ }, &c)
		set_status(a, "Text colour set")
	case FILL_COLOR:
		apply_format(a, proc(f: ^Cell_Format, d: rawptr) { f.fill = (^Maybe(dagda.Color))(d)^ }, &c)
		set_status(a, "Fill set")
	case:
		return .Refused
	}
	return .Accepted
}

// Driver edits: every cell advertises "set_value", the agent's way to enter
// a value or formula (the same cell_set the formula bar's Enter uses).
on_edit :: proc(user_data: rawptr, target: dagda.Action_Target, edit: string, arg: dagda.Edit_Argument) -> dagda.Edit_Result {
	a := (^App)(user_data)
	ref, ok := cell_of(target.id)
	if !ok {
		return .Unknown_Object
	}
	if target.base_revision != a.sheet.rev {
		return .Stale_Revision
	}
	cell_set(&a.sheet, ref, arg.text)
	if ref == a.active {
		load_drafts(a)
	}
	buf: [8]u8
	set_status(a, "Entered %s", ref_text(buf[:], ref))
	return .Applied
}

edit_revision :: proc(user_data: rawptr, id: dagda.Object_Id) -> (dagda.Revision, bool) {
	a := (^App)(user_data)
	if _, ok := cell_of(id); ok {
		return a.sheet.rev, true
	}
	return 0, false
}

KEYMAP :: `{"bindings":[
	{"keys":"enter","action":"formula.commit","context":"formula"},
	{"keys":"escape","action":"formula.cancel","context":"formula"},
	{"keys":"enter","action":"namebox.go","context":"namebox"},
	{"keys":"escape","action":"namebox.cancel","context":"namebox"},
	{"keys":"enter","action":"decimals.set","context":"decimals"},
	{"keys":"escape","action":"decimals.cancel","context":"decimals"},
	{"keys":"up","action":"decimals.up","context":"decimals"},
	{"keys":"down","action":"decimals.down","context":"decimals"},
	{"keys":"f2","action":"cell.edit","context":"grid"}
]}`

// --- startup ----------------------------------------------------------------------

main :: proc() {
	a := new(App)
	a.scheme = .Light
	sheet_init(&a.sheet)
	a.expanded = {true, true, true, true, true}
	a.active, a.anchor = {1, 1}, {1, 1}
	host_args := make([dynamic]string)
	args := os.args[1:]
	for i := 0; i < len(args); i += 1 {
		switch {
		case args[i] == "--theme" && i + 1 < len(args):
			i += 1
			a.scheme = args[i] == "dark" ? .Dark : .Light
		case args[i] == "--select" && i + 1 < len(args):
			// Start with a cell or range selected (for captures).
			i += 1
			lo, hi, ok := parse_range(args[i])
			if !ok {
				fmt.eprintfln("grid-inspector: --select takes a reference such as B3 or B2:E7")
				os.exit(2)
			}
			a.active, a.anchor = lo, hi
		case:
			append(&host_args, args[i])
		}
	}
	load_drafts(a)
	opts, ok := sdlhost.parse_cli_args(host_args[:])
	capacity := controls.DEFAULT_CAPACITY
	capacity.elements, capacity.graphics, capacity.styles = 2048, 1536, 1024
	capacity.scroll_children = 2048
	if !ok || !controls.ui_init(&a.ui, a.scheme, capacity = capacity) {
		fmt.eprintln("usage: grid-inspector [--theme light|dark] [--select REF] [host options]")
		os.exit(2)
	}
	a.images = {
		{id = IMG_ALIGN_LEFT, format = .SVG, bytes = transmute([]u8)string(ALIGN_LEFT_SVG)},
		{id = IMG_ALIGN_CENTER, format = .SVG, bytes = transmute([]u8)string(ALIGN_CENTER_SVG)},
		{id = IMG_ALIGN_RIGHT, format = .SVG, bytes = transmute([]u8)string(ALIGN_RIGHT_SVG)},
	}
	a.key_contexts = {{id = FORMULA, name = "formula"}, {id = NAME_BOX, name = "namebox"}, {id = DEC_FIELD, name = "decimals"}, {id = GRID, name = "grid"}}
	a.actions = {
		{name = "formula.commit", label = "Enter the formula"},
		{name = "formula.cancel", label = "Cancel the edit"},
		{name = "namebox.go", label = "Go to the reference"},
		{name = "namebox.cancel", label = "Cancel go to"},
		{name = "decimals.set", label = "Set decimal places"},
		{name = "decimals.cancel", label = "Cancel decimal places"},
		{name = "decimals.up", label = "More decimal places"},
		{name = "decimals.down", label = "Fewer decimal places"},
		{name = "cell.edit", label = "Edit the active cell"},
	}
	for row in 0 ..< ROWS {
		for c in 0 ..< COLS {
			a.edits[row * COLS + c] = {object_id = cell_id({row, c}), edit = "set_value", argument = .Text}
		}
	}
	app := sdlhost.App{
		title           = "Regional sales — Grid",
		width           = 1180,
		height          = 720,
		user_data       = a,
		canvas          = canvas,
		handle          = handle,
		on_key          = on_key,
		on_pointer      = on_pointer,
		on_focus_change = on_focus_change,
		text_edit       = {on_commit = on_commit},
		actions         = a.actions[:],
		on_action       = on_action,
		key_contexts    = a.key_contexts[:],
		keymap          = KEYMAP,
		dropdowns       = a.dropdowns[:],
		on_dropdown     = on_dropdown,
		color_pickers   = a.pickers[:],
		on_color        = on_color,
		images          = a.images[:],
		styled_texts    = a.styled[:],
		wrap_text_targets = a.wraps[:],
		edits           = driver.Edit_Source{edits = a.edits[:], handler = on_edit, revision_of = edit_revision, user_data = a},
	}
	controls.attach(&a.ui, &app)
	code := sdlhost.run(app, opts)
	controls.ui_destroy(&a.ui)
	os.exit(code)
}
