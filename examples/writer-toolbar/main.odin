// writer-toolbar is a word processor's formatting toolbar over a live,
// editable rich-text page. It is built only from what Dagda offers: the
// controls package (toolbar, toggle items, icon buttons, shapes, labels),
// host dropdowns (paragraph style, font, font size), host colour pickers
// (text colour, highlight), menus with standard shortcuts, tooltips, and an
// app-owned style-run model (model.odin, adapted from examples/styled-edit)
// published to Dagda's styled text layout.
//
//   build/writer-toolbar                      run it (follows the system theme)
//   build/writer-toolbar --theme dark         pick a theme
//   build/writer-toolbar --snap a.png --tree a.json --size 640x520
//
// Every toolbar press keeps text focus (keep_text_focus_on_press), so the
// document's caret and selection survive a click on Bold or a pick from a
// list. A driver invoke of a toolbar item, menu item, dropdown option or
// colour swatch reaches the same handler as a click.
//
// stdout, for the acceptance test:
//   READY
//   MODEL <describe()>     whenever the model changes (see model.odin)
//   CMD <name> <origin>    every formatting command applied
package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/controls"
import "dagda:dagda/icons"
import "dagda:dagda/sdlhost"
import sdl "vendor:sdl3"

// --- IDs ------------------------------------------------------------------

DESK :: dagda.Object_Id(1)
PAGE :: dagda.Object_Id(2)
DOC :: dagda.Object_Id(3)
STATUS_BAR :: dagda.Object_Id(4)
STATUS_LEFT :: dagda.Object_Id(5)
STATUS_MID :: dagda.Object_Id(6)
STATUS_RIGHT :: dagda.Object_Id(7)

TOOLBAR :: dagda.Object_Id(10)
UNDO_BTN :: dagda.Object_Id(20)
REDO_BTN :: dagda.Object_Id(21)
STYLE_BTN :: dagda.Object_Id(22)
FAMILY_BTN :: dagda.Object_Id(23)
SIZE_FIELD :: dagda.Object_Id(24)
BOLD_BTN :: dagda.Object_Id(25)
ITALIC_BTN :: dagda.Object_Id(26)
UNDERLINE_BTN :: dagda.Object_Id(27)
STRIKE_BTN :: dagda.Object_Id(28)
COLOR_BTN :: dagda.Object_Id(29)
HIGHLIGHT_BTN :: dagda.Object_Id(30)
ALIGN_LEFT_BTN :: dagda.Object_Id(31)
ALIGN_CENTER_BTN :: dagda.Object_Id(32)
ALIGN_RIGHT_BTN :: dagda.Object_Id(33)
JUSTIFY_BTN :: dagda.Object_Id(34)
MORE_BTN :: dagda.Object_Id(35)

// Menu items.
M_UNDO :: dagda.Object_Id(60)
M_REDO :: dagda.Object_Id(61)
M_BOLD :: dagda.Object_Id(62)
M_ITALIC :: dagda.Object_Id(63)
M_UNDERLINE :: dagda.Object_Id(64)
M_STRIKE :: dagda.Object_Id(65)
M_ALIGN_LEFT :: dagda.Object_Id(66)
M_ALIGN_CENTER :: dagda.Object_Id(67)
M_ALIGN_RIGHT :: dagda.Object_Id(68)
M_THEME_LIGHT :: dagda.Object_Id(70)
M_THEME_DARK :: dagda.Object_Id(71)
M_THEME_SYSTEM :: dagda.Object_Id(72)

// Custom toolbar icons (App.images) for glyphs the bundled set lacks.
IMG_STRIKE :: u64(0x5752_0001)
IMG_ALIGN_LEFT :: u64(0x5752_0002)
IMG_ALIGN_CENTER :: u64(0x5752_0003)
IMG_ALIGN_RIGHT :: u64(0x5752_0004)
IMG_JUSTIFY :: u64(0x5752_0005)

// --- commands --------------------------------------------------------------

Cmd :: enum u8 {
	None,
	Undo,
	Redo,
	Bold,
	Italic,
	Underline,
	Strike,
	Align_Left,
	Align_Center,
	Align_Right,
}

Cmd_Info :: struct {
	name:   string, // for stdout and the More list
	label:  string,
	button: dagda.Object_Id,
	menu:   dagda.Object_Id,
	more:   dagda.Object_Id, // the command's row in the More list
}

CMDS := [Cmd]Cmd_Info{
	.None         = {},
	.Undo         = {"undo", "Undo", UNDO_BTN, M_UNDO, 700},
	.Redo         = {"redo", "Redo", REDO_BTN, M_REDO, 701},
	.Bold         = {"bold", "Bold", BOLD_BTN, M_BOLD, 702},
	.Italic       = {"italic", "Italic", ITALIC_BTN, M_ITALIC, 703},
	.Underline    = {"underline", "Underline", UNDERLINE_BTN, M_UNDERLINE, 704},
	.Strike       = {"strikethrough", "Strikethrough", STRIKE_BTN, M_STRIKE, 705},
	.Align_Left   = {"align-left", "Align left", ALIGN_LEFT_BTN, M_ALIGN_LEFT, 706},
	.Align_Center = {"align-center", "Center", ALIGN_CENTER_BTN, M_ALIGN_CENTER, 707},
	.Align_Right  = {"align-right", "Align right", ALIGN_RIGHT_BTN, M_ALIGN_RIGHT, 708},
}

cmd_of :: proc(id: dagda.Object_Id) -> Cmd {
	for info, c in CMDS {
		if c != .None && (id == info.button || id == info.menu || id == info.more) {
			return c
		}
	}
	return .None
}

// --- fonts, sizes, colours ---------------------------------------------------

Family :: struct {
	name:  string,
	faces: [4]string, // regular, bold, italic, bold italic files; "" for none
}

// FAMILIES[0] is the document font: Dagda's bundled UI font, named by no
// family. DejaVu Serif comes from the repository (regular and bold), so it
// is there on every machine. Dagda cannot list the system's families or say
// whether one is installed, so the app probes for a few by file and lists
// them only when found (init_families).
MAX_FAMILIES :: 8
FAMILIES: [MAX_FAMILIES]Family
N_FAMILIES: int
FONT_DIR :: #directory + "/../../tests/fonts/"
SYSTEM_FONT_DIRS :: [?]string{
	"/usr/share/fonts/liberation/",
	"/usr/share/fonts/truetype/liberation/",
	"/usr/share/fonts/liberation-serif/",
	"/usr/share/fonts/liberation-sans/",
	"/usr/share/fonts/liberation-mono/",
}

init_families :: proc(s: ^App_State) {
	add :: proc(s: ^App_State, name: string, faces: [4]string) {
		if N_FAMILIES >= MAX_FAMILIES { return }
		FAMILIES[N_FAMILIES] = {name, faces}
		N_FAMILIES += 1
		for f in faces { if len(f) > 0 { append(&s.font_paths, f) } }
	}
	add(s, "Inter", {})
	add(s, "DejaVu Serif", {strings.concatenate({FONT_DIR, "dejavu/DejaVuSerif.ttf"}), strings.concatenate({FONT_DIR, "dejavu/DejaVuSerif-Bold.ttf"}), "", ""})
	System :: struct { name, base: string }
	wanted := [?]System{{"Liberation Serif", "LiberationSerif"}, {"Liberation Sans", "LiberationSans"}, {"Liberation Mono", "LiberationMono"}}
	for w in wanted {
		for dir in SYSTEM_FONT_DIRS {
			regular := strings.concatenate({dir, w.base, "-Regular.ttf"}, context.temp_allocator)
			if !os.exists(regular) { continue }
			faces: [4]string
			for suffix, i in ([4]string{"-Regular.ttf", "-Bold.ttf", "-Italic.ttf", "-BoldItalic.ttf"}) {
				path := strings.concatenate({dir, w.base, suffix}, context.temp_allocator)
				if os.exists(path) { faces[i] = strings.clone(path) }
			}
			add(s, w.name, faces)
			break
		}
	}
}
FAMILY_OPT :: dagda.Object_Id(300)

SIZES := [?]u8{8, 9, 10, 11, 12, 14, 15, 16, 18, 20, 24, 28, 32, 36, 48, 72}
SIZE_OPT :: dagda.Object_Id(400)
STYLE_OPT :: dagda.Object_Id(200)

Swatch :: struct {
	id:    dagda.Object_Id,
	name:  string,
	color: dagda.Color,
}

// The first text colour is Automatic (the theme's text colour); the first
// highlight is None. Both are stored in the model as alpha 0.
TEXT_COLORS := [?]Swatch{
	{500, "Automatic", {}},
	{501, "Dark red", {0xA4, 0x1E, 0x22, 255}},
	{502, "Orange", {0xC8, 0x5A, 0x0A, 255}},
	{503, "Green", {0x1E, 0x7B, 0x3A, 255}},
	{504, "Teal", {0x0E, 0x74, 0x80, 255}},
	{505, "Blue", {0x1F, 0x5F, 0xC4, 255}},
	{506, "Purple", {0x6E, 0x3F, 0xB8, 255}},
	{507, "Grey", {0x6B, 0x72, 0x80, 255}},
}
HIGHLIGHTS := [?]Swatch{
	{600, "No highlight", {}},
	{601, "Yellow", {0xFF, 0xE8, 0x6B, 255}},
	{602, "Green", {0xB7, 0xEB, 0xA5, 255}},
	{603, "Cyan", {0xA8, 0xE6, 0xF0, 255}},
	{604, "Pink", {0xF8, 0xC0, 0xD8, 255}},
	{605, "Orange", {0xFF, 0xD0, 0xA0, 255}},
}

MAX_PARAS :: 256
UNUSED_ID :: dagda.Object_Id(0xFFFF_FFFF_0000_0001)

// --- state -------------------------------------------------------------------

App_State :: struct {
	ui:            controls.Ui,
	scheme:        controls.Scheme,
	follow_system: bool,

	doc:           Doc,
	// The document's last observed selection. It is kept while focus is
	// elsewhere (the size field, a keyboard-focused toolbar item, or none),
	// so toolbar commands and driver invokes always have a target.
	anchor, caret: int,
	doc_focused:   bool,
	pending:       Pending,
	model:         string, // last printed describe()
	// The size field's typed draft while it has text focus.
	size_draft:    [8]u8,
	size_draft_n:  int,
	size_editing:  bool,
	size_text:     [8]u8,

	// Layout of the last build (for keep_text_focus_on_press).
	bar_top, bar_bottom: f32,

	// Text built each frame.
	status_buf:    [3][96]u8,

	// Borrowed App tables (fixed length; refreshed in every build).
	multiline:     [1]dagda.Object_Id,
	styled:        [1]dagda.Styled_Text_Entry,
	spans:         [dynamic]dagda.Text_Style_Span,
	aligns:        [dynamic]dagda.Text_Paragraph_Align,
	indents:       [MAX_PARAS]dagda.Paragraph_Indent,
	dropdowns:     [4]dagda.Dropdown,
	style_opts:    [len(Para_Style)]dagda.Dropdown_Option,
	family_opts:   [MAX_FAMILIES]dagda.Dropdown_Option,
	size_opts:     [len(SIZES)]dagda.Dropdown_Option,
	size_names:    [len(SIZES)][4]u8,
	more_opts:     [len(Cmd)]dagda.Dropdown_Option,
	pickers:       [2]dagda.Color_Picker,
	text_sw:       [len(TEXT_COLORS)]dagda.Color_Swatch,
	hl_sw:         [len(HIGHLIGHTS)]dagda.Color_Swatch,
	tooltips:      [16]dagda.Tooltip,
	menu_checks:   [12]dagda.Menu_Check,
	edit_items:    [2]sdlhost.Menu_Item,
	format_items:  [7]sdlhost.Menu_Item,
	view_items:    [3]sdlhost.Menu_Item,
	menus:         [3]sdlhost.Menu,
	shortcuts:     [4]sdlhost.Menu_Shortcut,
	fonts:         [MAX_FAMILIES + 1]sdlhost.Font_Family,
	font_paths:    [dynamic]string,
	images:        [5]sdlhost.Image_Source,
}

Pending :: struct {
	valid:    bool,
	lo, hi:   int,
	inserted: string,
}

say :: proc(format: string, args: ..any) {
	fmt.printf(format, ..args)
	fmt.println()
	_ = os.flush(os.stdout)
}

origin_name :: proc() -> string {
	switch sdlhost.current_action_origin() {
	case .Local:  return "local"
	case .Driver: return "driver"
	case .None:   return "none"
	}
	return "none"
}

// target is the range formatting applies to: the document's selection.
target :: proc(s: ^App_State) -> (lo, hi: int) {
	a, c := clamp_offset(&s.doc, s.anchor), clamp_offset(&s.doc, s.caret)
	return min(a, c), max(a, c)
}

// return_focus gives the document back its text focus and selection after
// a local command that took focus away (Enter in the size field, a list
// opened from the keyboard). Pointer presses on the toolbar never take it.
return_focus :: proc(s: ^App_State) {
	if !s.doc_focused && sdlhost.current_action_origin() == .Local {
		a, c := clamp_offset(&s.doc, s.anchor), clamp_offset(&s.doc, s.caret)
		_ = sdlhost.request_text_selection(DOC, a, c)
	}
}

// --- build ---------------------------------------------------------------------

tokens_page :: proc(t: controls.Tokens, scheme: controls.Scheme) -> (page, desk, ink: controls.Color) {
	if scheme == .Dark {
		return t.surface_raised, t.sheet, t.text
	}
	return {255, 255, 255, 255}, t.surface, PAGE_INK_LIGHT
}

PAGE_INK_LIGHT :: controls.Color{0x1F, 0x23, 0x28, 255}

// lighten lifts a text colour chosen for a white page so it reads on the
// dark theme's page; the model keeps the colour as chosen.
lighten :: proc(c: controls.Color) -> controls.Color {
	mix :: proc(x: u8) -> u8 { return u8((u32(x) * 55 + 255 * 45) / 100) }
	return {mix(c.r), mix(c.g), mix(c.b), c.a}
}

sdl_color :: proc(c: controls.Color) -> Maybe(sdl.Color) {
	return sdl.Color{c.r, c.g, c.b, c.a}
}

// raw_element adds an element the controls package has no builder for (the
// document and the size field) to the Ui's tables.
raw_element :: proc(ui: ^controls.Ui, info: dagda.Object_Info, kind: dagda.Element_Kind, rect: dagda.Rect, text: string) -> bool {
	if ui.n_elements >= len(ui.elements) { return false }
	ui.elements[ui.n_elements] = {info = info, kind = kind, text = text, bounds = rect}
	ui.n_elements += 1
	return true
}

// editable registers id as an editable field with its own style and
// colours, in the Ui's tables (attach handed them to the App).
editable :: proc(ui: ^controls.Ui, id: dagda.Object_Id, style: dagda.Field_Style, colors: sdlhost.Field_Editing_Colors) {
	if ui.n_edit_targets < len(ui.edit_targets) {
		ui.edit_targets[ui.n_edit_targets] = id
		ui.n_edit_targets += 1
	}
	if ui.n_field_styles < len(ui.field_styles) {
		ui.field_styles[ui.n_field_styles] = style
		ui.n_field_styles += 1
	}
	if ui.n_field_colors < len(ui.field_colors) {
		ui.field_colors[ui.n_field_colors] = colors
		ui.n_field_colors += 1
	}
}

set_toggle_state :: proc(ui: ^controls.Ui, id: dagda.Object_Id, state: Flag_State) {
	t := ui.tokens
	for &e in ui.toggles[:ui.n_toggles] {
		if e.id == id {
			e.state = dagda.Toggle_State(state)
		}
	}
	if state != .Mixed { return }
	// A styled toggle paints no Mixed mark of its own: give Mixed a face
	// between Off and On.
	for &bs in ui.button_styles[:ui.n_button_styles] {
		if bs.id == id {
			bs.style.fill = t.hover
			bs.style.border = t.border_strong
		}
	}
}

set_icon_image :: proc(ui: ^controls.Ui, id: dagda.Object_Id, image: u64) {
	for &bs in ui.button_styles[:ui.n_button_styles] {
		if bs.id == id {
			bs.style.icon_image_id = image
		}
	}
}

Item_Kind :: enum u8 {
	Command,
	Toggle,
	Icon_Image, // a toggle or command drawn with one of our own images
	Dropdown,
	Picker,
	Size_Field,
	Separator,
}

Item :: struct {
	kind:    Item_Kind,
	info:    dagda.Object_Info,
	icon:    icons.Icon,
	image:   u64,
	text:    string,
	toggled: Maybe(bool),
	state:   Flag_State,
	width:   f32,
	disabled: bool,
	cmd:     Cmd,
}

item_width :: proc(t: controls.Tokens, it: Item) -> f32 {
	switch it.kind {
	case .Separator: return controls.px(t, 9)
	case .Dropdown, .Size_Field, .Picker: return controls.px(t, it.width) + controls.px(t, 4)
	case .Command, .Toggle, .Icon_Image:
		h := controls.px(t, t.control_h) - controls.px(t, 4)
		return max(h, controls.px(t, t.icon_size) + controls.px(t, 12)) + controls.px(t, 4)
	}
	return 0
}

canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	s := (^App_State)(user_data)
	ui := &s.ui
	size, ok := sdlhost.current_viewport()
	if !ok { size = {1120, 760} }
	a := sdlhost.system_appearance()
	if s.follow_system { s.scheme = controls.scheme_for(a) }
	controls.set_theme(ui, s.scheme, 1, a.contrast == .High)
	controls.ui_begin(ui, size)
	t := ui.tokens
	px :: controls.px
	doc := &s.doc
	page_c, desk_c, ink := tokens_page(t, s.scheme)

	// The model as the toolbar shows it.
	lo, hi := target(s)
	look, uniform := range_look(doc, lo, hi)
	states: [Style_Flag]Flag_State
	for f in Style_Flag { states[f] = range_state(doc, lo, hi, f) }
	p0 := paragraph_index(doc.text, lo)
	p1 := paragraph_index(doc.text, hi)
	para_style: Maybe(Para_Style) = doc.paras[p0].style
	para_align: Maybe(Align) = doc.paras[p0].align
	for p in p0 ..= p1 {
		if doc.paras[p].style != doc.paras[p0].style { para_style = nil }
		if doc.paras[p].align != doc.paras[p0].align { para_align = nil }
	}
	if m := describe(doc, context.temp_allocator); m != s.model {
		delete(s.model)
		s.model = strings.clone(m)
		say("MODEL %s", m)
	}

	// Window chrome: the in-window menu bar overlays the top of the canvas
	// (the macOS system menu bar replaces it).
	top: f32 = ODIN_OS == .Darwin ? 0 : sdlhost.menu_bar_height()
	bar_h := px(t, 48)
	status_h := px(t, 28)
	s.bar_top, s.bar_bottom = top, top + bar_h

	// Desk and page.
	desk := dagda.Rect{0, top + bar_h, size.width, max(size.height - top - bar_h - status_h, 0)}
	controls.shape(ui, DESK, desk, desk_c, role = "writer.desk")
	narrow := size.width < px(t, 720)
	page_w := min(px(t, 760), size.width - (narrow ? px(t, 24) : px(t, 64)))
	page := dagda.Rect{(size.width - page_w) / 2, desk.y + (narrow ? px(t, 12) : px(t, 24)), page_w, 0}
	page.height = max(desk.y + desk.height - page.y + px(t, 4), 0) // runs off the bottom, like a long page
	controls.shape(ui, PAGE, page, page_c, radius = px(t, 3), stroke = t.border, stroke_width = 1, role = "writer.page")
	margin_x := narrow ? px(t, 20) : px(t, 56)
	margin_y := narrow ? px(t, 16) : px(t, 40)
	body := dagda.Rect{page.x + margin_x, page.y + margin_y, page.width - 2 * margin_x, max(page.height - margin_y - px(t, 8), 0)}
	raw_element(ui, {DOC, "doc.body"}, .Label, body, doc.text)
	editable(ui, DOC, {id = DOC, font_size = f32(PARA_LOOKS[.Body].size), box = .None},
		{id = DOC, text = sdl_color(ink), background = sdl_color(page_c)})
	publish_styles(s)

	// Toolbar items, most important first: what does not fit is left out
	// and offered from the More list (commands) and the menus.
	style_name := "Mixed"
	if ps, ok := para_style.?; ok { style_name = PARA_LOOKS[ps].name }
	family_name := uniform[.Family] ? FAMILIES[look.family].name : "Mixed"
	size_text := ""
	if s.size_editing {
		size_text = string(s.size_draft[:s.size_draft_n])
	} else if uniform[.Size] {
		size_text = fmt.bprintf(s.size_text[:], "%d", look.size)
	}
	align_on :: proc(a: Maybe(Align), want: Align) -> Maybe(bool) {
		v, ok := a.?
		return ok && v == want
	}
	flag_on :: proc(st: Flag_State) -> Maybe(bool) { return st == .On }
	items := [?]Item{
		{kind = .Command, info = {UNDO_BTN, "edit.undo"}, icon = .Undo, cmd = .Undo, disabled = len(doc.undo) == 0},
		{kind = .Command, info = {REDO_BTN, "edit.redo"}, icon = .Redo, cmd = .Redo, disabled = len(doc.redo) == 0},
		{kind = .Separator},
		{kind = .Dropdown, info = {STYLE_BTN, "format.paragraph-style"}, text = style_name, width = 116},
		{kind = .Dropdown, info = {FAMILY_BTN, "format.font"}, text = family_name, width = 150},
		{kind = .Size_Field, info = {SIZE_FIELD, "format.size"}, text = size_text, width = 72},
		{kind = .Separator},
		{kind = .Toggle, info = {BOLD_BTN, "format.bold"}, icon = .Bold, toggled = flag_on(states[.Bold]), state = states[.Bold], cmd = .Bold},
		{kind = .Toggle, info = {ITALIC_BTN, "format.italic"}, icon = .Italic, toggled = flag_on(states[.Italic]), state = states[.Italic], cmd = .Italic},
		{kind = .Toggle, info = {UNDERLINE_BTN, "format.underline"}, icon = .Underline, toggled = flag_on(states[.Underline]), state = states[.Underline], cmd = .Underline},
		{kind = .Icon_Image, info = {STRIKE_BTN, "format.strikethrough"}, image = IMG_STRIKE, toggled = flag_on(states[.Strike]), state = states[.Strike], cmd = .Strike},
		{kind = .Separator},
		// Picker controls draw no icon (only text, a value bar and a chevron).
		{kind = .Picker, info = {COLOR_BTN, "format.text-color"}, text = "A", width = 46},
		{kind = .Picker, info = {HIGHLIGHT_BTN, "format.highlight"}, text = "ab", width = 50},
		{kind = .Separator},
		{kind = .Icon_Image, info = {ALIGN_LEFT_BTN, "format.align-left"}, image = IMG_ALIGN_LEFT, toggled = align_on(para_align, .Left), cmd = .Align_Left},
		{kind = .Icon_Image, info = {ALIGN_CENTER_BTN, "format.align-center"}, image = IMG_ALIGN_CENTER, toggled = align_on(para_align, .Center), cmd = .Align_Center},
		{kind = .Icon_Image, info = {ALIGN_RIGHT_BTN, "format.align-right"}, image = IMG_ALIGN_RIGHT, toggled = align_on(para_align, .Right), cmd = .Align_Right},
		// Dagda's paragraph alignment has no justify (Label_H_Align).
		{kind = .Icon_Image, info = {JUSTIFY_BTN, "format.justify"}, image = IMG_JUSTIFY, toggled = false, disabled = true},
	}
	edge := px(t, 6)
	natural := edge
	for it in items { natural += item_width(t, it) }
	more_w := px(t, 64)
	bar := dagda.Rect{0, top, size.width, bar_h}
	room_w := bar.width
	overflow := natural + edge > room_w
	if overflow { room_w -= more_w + px(t, 8) }
	// The bar is painted full width; items flow only up to room_w, leaving
	// the right end for the More button.
	tb := controls.toolbar_begin(ui, {TOOLBAR, "writer.toolbar"}, bar)
	tb.rect.width = room_w
	tb.x += px(t, 2)
	ch := px(t, t.control_h) - px(t, 4)
	hidden_cmds: [len(Cmd)]Cmd
	n_hidden := 0
	for it, i in items {
		built := false
		switch it.kind {
		case .Separator:
			// Only between two items that both fit: never a trailing rule.
			if i + 1 < len(items) && tb.hidden == 0 && tb.x + item_width(t, it) + item_width(t, items[i + 1]) <= tb.rect.x + tb.rect.width - edge {
				controls.toolbar_separator(ui, &tb)
			}
			continue
		case .Command:
			_, built = controls.toolbar_icon_button(ui, &tb, it.info, it.icon, disabled = it.disabled)
		case .Toggle:
			_, built = controls.toolbar_icon_button(ui, &tb, it.info, it.icon, toggled = it.toggled)
			if built { set_toggle_state(ui, it.info.id, it.state) }
		case .Icon_Image:
			// Any bundled icon reserves the slot; our image replaces it.
			_, built = controls.toolbar_icon_button(ui, &tb, it.info, .Minus, toggled = it.toggled, disabled = it.disabled)
			if built {
				set_icon_image(ui, it.info.id, it.image)
				if it.cmd == .Strike { set_toggle_state(ui, it.info.id, it.state) }
			}
		case .Picker:
			_, built = controls.toolbar_button(ui, &tb, it.info, it.text, width = it.width)
			if built {
				for &bs in ui.button_styles[:ui.n_button_styles] {
					if bs.id == it.info.id {
						bs.style.weight = .Semibold
						bs.style.inset = px(t, 11)
					}
				}
			}
		case .Dropdown, .Size_Field:
			w := px(t, it.width)
			if tb.hidden == 0 && tb.x + w <= tb.rect.x + tb.rect.width - edge {
				r := dagda.Rect{tb.x, tb.rect.y + (tb.rect.height - ch) / 2, w, ch}
				if it.kind == .Dropdown {
					controls.button(ui, it.info, r, it.text)
					// Left-aligned like a field, at the toolbar's text size.
					for &bs in ui.button_styles[:ui.n_button_styles] {
						if bs.id == it.info.id {
							bs.style.align = .Left
							bs.style.inset = px(t, 10)
							bs.style.font_size = px(t, t.font_body)
						}
					}
				} else {
					raw_element(ui, it.info, .Label, r, it.text)
					editable(ui, it.info.id,
						{id = it.info.id, font_size = px(t, t.font_body), corner_radius = px(t, t.radius), corner_style = t.corner_style},
						{id = it.info.id, text = sdl_color(t.text), background = sdl_color(t.surface_sunken), border = sdl_color(t.border_strong), hover_border = sdl_color(t.text_muted)})
				}
				tb.x += w + px(t, 4)
				// Count it as an item: separators derive their IDs from the count.
				tb.count += 1
				built = true
			} else {
				tb.hidden += 1
			}
		}
		if !built && it.cmd != .None {
			hidden_cmds[n_hidden] = it.cmd
			n_hidden += 1
		}
	}
	controls.toolbar_end(ui, &tb)
	s.dropdowns = {}
	if overflow {
		// A dropdown control draws no icon, so More is a text button.
		r := dagda.Rect{bar.width - more_w - px(t, 8), bar.y + (bar.height - ch) / 2, more_w, ch}
		controls.button(ui, {MORE_BTN, "writer.more"}, r, "More", .Quiet)
		for c, i in hidden_cmds[:n_hidden] {
			s.more_opts[i] = {info = {CMDS[c].more, "writer.more.option"}, text = CMDS[c].label, disabled = (c == .Undo && len(doc.undo) == 0) || (c == .Redo && len(doc.redo) == 0)}
		}
		s.dropdowns[3] = {id = MORE_BTN, kind = .List, options = s.more_opts[:n_hidden]}
	}

	// Dropdown and picker tables (entries whose control was left out are
	// ignored by the host).
	for &o, i in s.style_opts {
		ps := Para_Style(i)
		o = {info = {STYLE_OPT + dagda.Object_Id(i), "format.paragraph-style.option"}, text = PARA_LOOKS[ps].name}
	}
	style_sel: Maybe(dagda.Object_Id)
	if ps, ok := para_style.?; ok { style_sel = STYLE_OPT + dagda.Object_Id(ps) }
	for i in 0 ..< N_FAMILIES {
		s.family_opts[i] = {info = {FAMILY_OPT + dagda.Object_Id(i), "format.font.option"}, text = FAMILIES[i].name}
	}
	family_sel: Maybe(dagda.Object_Id)
	if uniform[.Family] { family_sel = FAMILY_OPT + dagda.Object_Id(look.family) }
	size_sel: Maybe(dagda.Object_Id)
	for &o, i in s.size_opts {
		o = {info = {SIZE_OPT + dagda.Object_Id(i), "format.size.option"}, text = fmt.bprintf(s.size_names[i][:], "%d", SIZES[i])}
		if uniform[.Size] && SIZES[i] == look.size { size_sel = o.info.id }
	}
	s.dropdowns[0] = {id = STYLE_BTN, kind = .List, options = s.style_opts[:], selected = style_sel}
	s.dropdowns[1] = {id = FAMILY_BTN, kind = .List, options = s.family_opts[:N_FAMILIES], selected = family_sel}
	s.dropdowns[2] = {id = SIZE_FIELD, kind = .Editable, options = s.size_opts[:], selected = size_sel}

	for sw, i in TEXT_COLORS {
		c := sw.color
		if i == 0 { c = ink }
		s.text_sw[i] = {info = {sw.id, "format.text-color.swatch"}, color = c, name = sw.name}
	}
	for sw, i in HIGHLIGHTS {
		s.hl_sw[i] = {info = {sw.id, "format.highlight.swatch"}, color = sw.color, name = sw.name}
	}
	text_value: Maybe(dagda.Color)
	if uniform[.Color] { text_value = look.color.a == 0 ? ink : look.color }
	hl_value: Maybe(dagda.Color)
	if uniform[.Highlight] && look.highlight.a != 0 { hl_value = look.highlight }
	s.pickers = {
		{id = COLOR_BTN, kind = .Full, swatches = s.text_sw[:], value = text_value},
		{id = HIGHLIGHT_BTN, kind = .Palette, swatches = s.hl_sw[:], value = hl_value},
	}

	// Status bar.
	sb := dagda.Rect{0, size.height - status_h, size.width, status_h}
	controls.shape(ui, STATUS_BAR, sb, t.surface, role = "writer.status-bar")
	controls.shape(ui, STATUS_BAR + 100, {0, sb.y, sb.width, max(px(t, 1), 1)}, t.border)
	words := 0
	in_word := false
	for c in doc.text {
		space := c == ' ' || c == '\n' || c == '\t'
		if !space && !in_word { words += 1 }
		in_word = !space
	}
	left := fmt.bprintf(s.status_buf[0][:], "Paragraph %d of %d  ·  %d words", p0 + 1, len(doc.paras), words)
	mid := fmt.bprintf(s.status_buf[1][:], "%s  ·  %s %s", style_name, family_name, len(size_text) > 0 ? size_text : "–")
	right := hi > lo ? fmt.bprintf(s.status_buf[2][:], "Selection %d–%d", lo, hi) : fmt.bprintf(s.status_buf[2][:], "Caret at %d", lo)
	pad := px(t, 14)
	third := (sb.width - 2 * pad) / 3
	controls.label(ui, {STATUS_LEFT, "writer.status.position"}, {sb.x + pad, sb.y, third * 1.2, sb.height}, left, .Caption)
	if !narrow {
		controls.label(ui, {STATUS_MID, "writer.status.format"}, {sb.x + pad + third * 1.2, sb.y, third * 0.9, sb.height}, mid, .Caption, .Center)
	}
	controls.label(ui, {STATUS_RIGHT, "writer.status.selection"}, {sb.x + pad + third * 2.1, sb.y, third * 0.9, sb.height}, right, .Caption, .Right)

	// Accessible names: a control's text (its value) would otherwise name it.
	names := [?]sdlhost.Accessibility_Node{
		{id = DOC, role = .Text_Field, name = "Document"},
		{id = STYLE_BTN, role = .Combo_Box, name = "Paragraph style"},
		{id = FAMILY_BTN, role = .Combo_Box, name = "Font"},
		{id = SIZE_FIELD, role = .Combo_Box, name = "Font size"},
		{id = COLOR_BTN, role = .Button, name = "Text colour"},
		{id = HIGHLIGHT_BTN, role = .Button, name = "Highlight"},
		{id = MORE_BTN, role = .Combo_Box, name = "More formatting"},
	}
	for n in names {
		if ui.n_a11y < len(ui.a11y) {
			ui.a11y[ui.n_a11y] = n
			ui.n_a11y += 1
		}
	}

	// Menu state and tooltips.
	checks := [?]struct{ id: dagda.Object_Id, on: bool }{
		{M_BOLD, states[.Bold] == .On}, {M_ITALIC, states[.Italic] == .On},
		{M_UNDERLINE, states[.Underline] == .On}, {M_STRIKE, states[.Strike] == .On},
		{M_ALIGN_LEFT, align_on(para_align, .Left).? or_else false},
		{M_ALIGN_CENTER, align_on(para_align, .Center).? or_else false},
		{M_ALIGN_RIGHT, align_on(para_align, .Right).? or_else false},
		{M_THEME_LIGHT, !s.follow_system && s.scheme == .Light},
		{M_THEME_DARK, !s.follow_system && s.scheme == .Dark},
		{M_THEME_SYSTEM, s.follow_system},
	}
	for c, i in checks { s.menu_checks[i] = {id = c.id, checked = c.on} }
	s.edit_items[0].enabled = len(doc.undo) > 0
	s.edit_items[1].enabled = len(doc.redo) > 0
	cv := controls.ui_end(ui)
	for e, i in cv.elements { for f in cv.elements[i+1:] { if e.info.id == f.info.id { fmt.eprintln("DUP", u64(e.info.id), e.info.role, e.kind, f.info.role, f.kind) } } }
	return cv
}

// publish_styles hands the model to Dagda's styled layout: one span per
// piece with its full look, one alignment and indent per paragraph.
publish_styles :: proc(s: ^App_State) {
	doc := &s.doc
	dark := s.scheme == .Dark
	clear(&s.spans)
	clear(&s.aligns)
	for pc in pieces(doc, 0, len(doc.text)) {
		l := effective(pc.style, doc.paras[pc.para])
		st := dagda.Text_Style{
			bold          = .Bold in l.flags,
			italic        = .Italic in l.flags,
			underline     = .Underline in l.flags,
			strikethrough = .Strike in l.flags,
			font_size     = f32(l.size),
		}
		if l.family != 0 { st.font_family = FAMILIES[l.family].name }
		if l.color.a != 0 { st.color = dark ? lighten(l.color) : l.color }
		if l.highlight.a != 0 {
			st.background = l.highlight
			// Highlights are light: text on them keeps dark ink in a dark theme.
			if dark { st.color = l.color.a != 0 ? l.color : PAGE_INK_LIGHT }
		}
		append(&s.spans, dagda.Text_Style_Span{start = pc.start, end = pc.end, style = st})
	}
	align := [Align]dagda.Label_H_Align{.Left = .Left, .Center = .Center, .Right = .Right}
	for i in 0 ..< MAX_PARAS {
		s.indents[i] = {id = UNUSED_ID, paragraph = -1}
	}
	for p, i in doc.paras {
		append(&s.aligns, dagda.Text_Paragraph_Align{paragraph = i, align = align[p.align]})
		if ind := PARA_LOOKS[p.style].indent; ind > 0 && i < MAX_PARAS {
			s.indents[i] = {id = DOC, paragraph = i, left = ind}
		}
	}
	s.styled = {{id = DOC, spans = s.spans[:], paragraph_aligns = s.aligns[:]}}
}

// --- input -----------------------------------------------------------------

run_cmd :: proc(s: ^App_State, c: Cmd) -> bool {
	lo, hi := target(s)
	doc := &s.doc
	switch c {
	case .None:
		return false
	case .Undo:
		if !undo(doc) { return false }
	case .Redo:
		if !redo(doc) { return false }
	case .Bold:
		_ = toggle_flag(doc, lo, hi, .Bold)
	case .Italic:
		_ = toggle_flag(doc, lo, hi, .Italic)
	case .Underline:
		_ = toggle_flag(doc, lo, hi, .Underline)
	case .Strike:
		_ = toggle_flag(doc, lo, hi, .Strike)
	case .Align_Left:
		_ = set_align(doc, lo, hi, .Left)
	case .Align_Center:
		_ = set_align(doc, lo, hi, .Center)
	case .Align_Right:
		_ = set_align(doc, lo, hi, .Right)
	}
	say("CMD %s %s", CMDS[c].name, origin_name())
	return_focus(s)
	return true
}

handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	s := (^App_State)(user_data)
	if action != .Activate { return false }
	if c := cmd_of(id); c != .None {
		return run_cmd(s, c)
	}
	switch id {
	case M_THEME_LIGHT, M_THEME_DARK:
		s.scheme = id == M_THEME_LIGHT ? .Light : .Dark
		s.follow_system = false
		return true
	case M_THEME_SYSTEM:
		s.follow_system = true
		return true
	}
	ev, ok := controls.activate(&s.ui, id)
	return ok && ev.kind != .None
}

on_dropdown :: proc(user_data: rawptr, c: sdlhost.Dropdown_Choice) -> sdlhost.Dropdown_Result {
	s := (^App_State)(user_data)
	lo, hi := target(s)
	doc := &s.doc
	switch c.kind {
	case .Option:
		switch c.dropdown_id {
		case STYLE_BTN:
			ps := Para_Style(c.option_id - STYLE_OPT)
			_ = set_para_style(doc, lo, hi, ps)
			say("CMD style=%s %s", PARA_LOOKS[ps].short, origin_name())
		case FAMILY_BTN:
			i := int(c.option_id - FAMILY_OPT)
			_ = set_family(doc, lo, hi, u8(i))
			say("CMD font=%s %s", FAMILIES[i].name, origin_name())
		case SIZE_FIELD:
			v := SIZES[int(c.option_id - SIZE_OPT)]
			_ = set_size(doc, lo, hi, v)
			s.size_editing = false
			say("CMD size=%d %s", v, origin_name())
		case MORE_BTN:
			_ = run_cmd(s, cmd_of(c.option_id))
			return .Accepted
		case:
			return .Refused
		}
		return_focus(s)
		return .Accepted
	case .Text:
		v, ok := strconv.parse_int(strings.trim_space(c.text))
		if !ok || v < 1 || v > 200 {
			say("CMD size-refused %s %s", c.text, origin_name())
			return .Refused
		}
		_ = set_size(doc, lo, hi, u8(v))
		s.size_editing = false
		say("CMD size=%d %s", v, origin_name())
		return_focus(s)
		return .Accepted
	case .Revert:
		s.size_editing = false
		return_focus(s)
		return .Accepted
	}
	return .Refused
}

on_color :: proc(user_data: rawptr, ev: sdlhost.Color_Event) -> sdlhost.Color_Result {
	s := (^App_State)(user_data)
	if ev.kind != .Commit { return .Accepted }
	lo, hi := target(s)
	col := ev.color.? or_else dagda.Color{}
	sw, has_sw := ev.swatch_id.?
	if ev.picker_id == COLOR_BTN {
		if has_sw && sw == TEXT_COLORS[0].id { col = {} } // Automatic
		_ = set_color(&s.doc, lo, hi, col)
		say("CMD color=%02X%02X%02X%02X %s", col.r, col.g, col.b, col.a, origin_name())
	} else {
		if has_sw && sw == HIGHLIGHTS[0].id { col = {} }
		_ = set_highlight(&s.doc, lo, hi, col)
		say("CMD highlight=%02X%02X%02X%02X %s", col.r, col.g, col.b, col.a, origin_name())
	}
	return_focus(s)
	return .Accepted
}

on_selection :: proc(user_data: rawptr, sel: sdlhost.Text_Selection) -> bool {
	s := (^App_State)(user_data)
	if sel.active && sel.id == DOC {
		s.anchor, s.caret = sel.anchor, sel.caret
		s.doc_focused = true
		clear_typing_if_moved(&s.doc, true, sel.anchor, sel.caret)
	} else {
		s.doc_focused = false
	}
	if !(sel.active && sel.id == SIZE_FIELD) {
		s.size_editing = false
	}
	return true
}

before_commit :: proc(user_data: rawptr, p: sdlhost.Text_Edit_Proposal) -> sdlhost.Text_Edit_Decision {
	s := (^App_State)(user_data)
	delete(s.pending.inserted)
	s.pending = {valid = true, lo = p.range_start, hi = p.range_end, inserted = strings.clone(p.inserted_text)}
	return {}
}

commit :: proc(user_data: rawptr, id: dagda.Object_Id, new_text: string) -> bool {
	s := (^App_State)(user_data)
	if id == SIZE_FIELD {
		// The typed draft; applied when Enter submits it (on_dropdown .Text).
		s.size_draft_n = copy(s.size_draft[:], new_text)
		s.size_editing = true
		s.pending.valid = false
		return true
	}
	if id != DOC { return false }
	cur := s.doc.text
	p := s.pending
	s.pending.valid = false
	lo, hi, inserted := p.lo, p.hi, p.inserted
	expected := p.valid && p.lo <= p.hi && p.hi <= len(cur) ? strings.concatenate({cur[:p.lo], p.inserted, cur[p.hi:]}, context.temp_allocator) : ""
	if !p.valid || expected != new_text {
		// No matching proposal: derive the replaced range from the bytes.
		pre := 0
		for pre < len(cur) && pre < len(new_text) && cur[pre] == new_text[pre] { pre += 1 }
		suf := 0
		for suf < len(cur) - pre && suf < len(new_text) - pre && cur[len(cur) - 1 - suf] == new_text[len(new_text) - 1 - suf] { suf += 1 }
		lo, hi, inserted = pre, len(cur) - suf, new_text[pre:len(new_text) - suf]
	}
	replace(&s.doc, lo, hi, inserted)
	return true
}

text_undo :: proc(user_data: rawptr, id: dagda.Object_Id) -> bool {
	s := (^App_State)(user_data)
	if id != DOC { return false }
	return run_cmd(s, .Undo)
}

text_redo :: proc(user_data: rawptr, id: dagda.Object_Id) -> bool {
	s := (^App_State)(user_data)
	if id != DOC { return false }
	return run_cmd(s, .Redo)
}

app_undo :: proc(user_data: rawptr) -> bool {
	return run_cmd((^App_State)(user_data), .Undo)
}

app_redo :: proc(user_data: rawptr) -> bool {
	return run_cmd((^App_State)(user_data), .Redo)
}

keep_focus :: proc(user_data: rawptr, hit: sdlhost.Hover_Event) -> bool {
	s := (^App_State)(user_data)
	return hit.has_target && hit.point.y >= s.bar_top && hit.point.y < s.bar_bottom
}

on_ready :: proc(user_data: rawptr, h: sdlhost.Rebuild_Handle) {
	say("READY")
}

// --- startup -----------------------------------------------------------------

SVG_HEAD :: `<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" stroke="#000000" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">`
SVG_TAIL :: `</svg>`

SVG_STRIKE :: SVG_HEAD + `<path d="M16 6.5c-.8-1.5-2.3-2.5-4.3-2.5-2.6 0-4.4 1.4-4.4 3.5 0 1.3.7 2.2 1.9 2.9"/><line x1="4" y1="12" x2="20" y2="12"/><path d="M15.6 14.6c.5.6.7 1.2.7 2 0 2.1-1.9 3.4-4.6 3.4-2.2 0-3.9-1-4.7-2.6"/>` + SVG_TAIL
SVG_ALIGN_LEFT :: SVG_HEAD + `<line x1="4" y1="6" x2="20" y2="6"/><line x1="4" y1="10" x2="14" y2="10"/><line x1="4" y1="14" x2="20" y2="14"/><line x1="4" y1="18" x2="14" y2="18"/>` + SVG_TAIL
SVG_ALIGN_CENTER :: SVG_HEAD + `<line x1="4" y1="6" x2="20" y2="6"/><line x1="7" y1="10" x2="17" y2="10"/><line x1="4" y1="14" x2="20" y2="14"/><line x1="7" y1="18" x2="17" y2="18"/>` + SVG_TAIL
SVG_ALIGN_RIGHT :: SVG_HEAD + `<line x1="4" y1="6" x2="20" y2="6"/><line x1="10" y1="10" x2="20" y2="10"/><line x1="4" y1="14" x2="20" y2="14"/><line x1="10" y1="18" x2="20" y2="18"/>` + SVG_TAIL
SVG_JUSTIFY :: SVG_HEAD + `<line x1="4" y1="6" x2="20" y2="6"/><line x1="4" y1="10" x2="20" y2="10"/><line x1="4" y1="14" x2="20" y2="14"/><line x1="4" y1="18" x2="20" y2="18"/>` + SVG_TAIL

main :: proc() {
	s := new(App_State)
	s.follow_system = true
	host_args := make([dynamic]string)
	args := os.args[1:]
	for i := 0; i < len(args); i += 1 {
		switch {
		case args[i] == "--theme" && i + 1 < len(args):
			i += 1
			switch args[i] {
			case "light": s.scheme, s.follow_system = .Light, false
			case "dark":  s.scheme, s.follow_system = .Dark, false
			case:
				fmt.eprintln("writer-toolbar: --theme is light or dark")
				os.exit(2)
			}
		case:
			append(&host_args, args[i])
		}
	}
	opts, ok := sdlhost.parse_cli_args(host_args[:])
	if !ok {
		fmt.eprintln("usage: writer-toolbar [--theme light|dark] [--size WxH] [--control-stdin] [--socket PATH] [--snap PNG --tree JSON]")
		os.exit(2)
	}
	if !controls.ui_init(&s.ui, s.scheme) {
		fmt.eprintln("writer-toolbar: out of memory")
		os.exit(1)
	}
	s.model = strings.clone("")

	// Fonts registered by file; the document font (index 0) is the UI font.
	init_families(s)
	sample_document(&s.doc)
	n_fonts := 0
	for f in FAMILIES[1:N_FAMILIES] {
		s.fonts[n_fonts] = {name = f.name, regular = f.faces[0], bold = f.faces[1], italic = f.faces[2], bold_italic = f.faces[3]}
		n_fonts += 1
	}
	if s.ui.has_mono {
		s.fonts[n_fonts] = s.ui.mono_family[0]
		n_fonts += 1
	}

	svgs := [?]struct{ id: u64, svg: string }{
		{IMG_STRIKE, SVG_STRIKE}, {IMG_ALIGN_LEFT, SVG_ALIGN_LEFT}, {IMG_ALIGN_CENTER, SVG_ALIGN_CENTER},
		{IMG_ALIGN_RIGHT, SVG_ALIGN_RIGHT}, {IMG_JUSTIFY, SVG_JUSTIFY},
	}
	for v, i in svgs {
		s.images[i] = {id = v.id, format = .SVG, bytes = transmute([]u8)v.svg}
	}

	s.edit_items = {
		{info = {M_UNDO, "menu.undo"}, text = "Undo", enabled = false},
		{info = {M_REDO, "menu.redo"}, text = "Redo", enabled = false},
	}
	s.format_items = {
		{info = {M_BOLD, "menu.bold"}, text = "Bold", enabled = true},
		{info = {M_ITALIC, "menu.italic"}, text = "Italic", enabled = true},
		{info = {M_UNDERLINE, "menu.underline"}, text = "Underline", enabled = true},
		{info = {M_STRIKE, "menu.strikethrough"}, text = "Strikethrough", enabled = true},
		{info = {M_ALIGN_LEFT, "menu.align-left"}, text = "Align Left", enabled = true},
		{info = {M_ALIGN_CENTER, "menu.align-center"}, text = "Center", enabled = true},
		{info = {M_ALIGN_RIGHT, "menu.align-right"}, text = "Align Right", enabled = true},
	}
	s.view_items = {
		{info = {M_THEME_LIGHT, "menu.theme.light"}, text = "Light Theme", enabled = true},
		{info = {M_THEME_DARK, "menu.theme.dark"}, text = "Dark Theme", enabled = true},
		{info = {M_THEME_SYSTEM, "menu.theme.system"}, text = "Follow System Theme", enabled = true},
	}
	s.menus = {{text = "Edit", items = s.edit_items[:]}, {text = "Format", items = s.format_items[:]}, {text = "View", items = s.view_items[:]}}
	s.shortcuts = {
		{item_id = M_UNDO, shortcut = .Undo},
		{item_id = M_BOLD, shortcut = .Bold},
		{item_id = M_ITALIC, shortcut = .Italic},
		{item_id = M_UNDERLINE, shortcut = .Underline},
	}
	s.tooltips = {
		{id = UNDO_BTN, text = "Undo", command = M_UNDO},
		{id = REDO_BTN, text = "Redo"},
		{id = STYLE_BTN, text = "Paragraph style"},
		{id = FAMILY_BTN, text = "Font"},
		{id = SIZE_FIELD, text = "Font size"},
		{id = BOLD_BTN, text = "Bold", command = M_BOLD},
		{id = ITALIC_BTN, text = "Italic", command = M_ITALIC},
		{id = UNDERLINE_BTN, text = "Underline", command = M_UNDERLINE},
		{id = STRIKE_BTN, text = "Strikethrough"},
		{id = COLOR_BTN, text = "Text colour"},
		{id = HIGHLIGHT_BTN, text = "Highlight"},
		{id = ALIGN_LEFT_BTN, text = "Align left"},
		{id = ALIGN_CENTER_BTN, text = "Center"},
		{id = ALIGN_RIGHT_BTN, text = "Align right"},
		{id = JUSTIFY_BTN, text = "Justify (not available)"},
		{id = MORE_BTN, text = "More formatting"},
	}
	s.multiline = {DOC}

	app := sdlhost.App{
		title                    = "Writer",
		width                    = 1120,
		height                   = 760,
		user_data                = s,
		canvas                   = canvas,
		handle                   = handle,
		on_ready                 = on_ready,
		on_undo                  = app_undo,
		on_redo                  = app_redo,
		text_edit                = {enabled = true, on_commit = commit, on_undo = text_undo},
		on_text_redo             = text_redo,
		multiline_text_targets   = s.multiline[:],
		wrap_text_targets        = s.multiline[:],
		styled_texts             = s.styled[:],
		paragraph_indents        = s.indents[:],
		font_families            = s.fonts[:n_fonts],
		keep_text_focus_on_press = keep_focus,
		on_text_selection        = on_selection,
		on_text_before_commit    = before_commit,
		dropdowns                = s.dropdowns[:],
		on_dropdown              = on_dropdown,
		color_pickers            = s.pickers[:],
		on_color                 = on_color,
		tooltips                 = s.tooltips[:],
		menus                    = s.menus[:],
		menu_checks              = s.menu_checks[:],
		menu_shortcuts           = s.shortcuts[:],
		images                   = s.images[:],
	}
	controls.attach(&s.ui, &app)
	code := sdlhost.run(app, opts)
	doc_destroy(&s.doc)
	delete(s.pending.inserted)
	delete(s.spans)
	delete(s.aligns)
	delete(s.model)
	for p in s.font_paths { delete(p) }
	delete(s.font_paths)
	controls.ui_destroy(&s.ui)
	os.exit(code)
}

// sample_document is the starting page: headings, body text, a quote and
// some direct formatting. It is not an undoable step.
sample_document :: proc(d: ^Doc) {
	text := strings.join({
		"Quarterly Planning Notes",
		"This memo collects the decisions from the planning review. The team agreed to ship the reporting update first and to move the archive work to the next cycle.",
		"Decisions",
		"Reporting ships in the first week. Archive work moves to the next cycle, pending a cost estimate from the storage group.",
		"Keep the scope small enough that every change can be reviewed in a day.",
		"Open questions are tracked in the shared list. Send corrections before Friday.",
	}, "\n\n", context.temp_allocator)
	doc_init(d, text)
	style_para :: proc(d: ^Doc, p: int, ps: Para_Style) {
		a, b := paragraph_range(d.text, p)
		_ = set_para_style(d, a, b, ps)
	}
	// Dagda has no paragraph spacing: an empty paragraph separates blocks.
	style_para(d, 0, .Heading_1)
	style_para(d, 4, .Heading_2)
	style_para(d, 8, .Quote)
	mark :: proc(d: ^Doc, needle: string) -> (lo, hi: int) {
		i := strings.index(d.text, needle)
		return i, i + len(needle)
	}
	if lo, hi := mark(d, "ship the reporting update first"); lo >= 0 { _ = toggle_flag(d, lo, hi, .Bold) }
	if lo, hi := mark(d, "pending a cost estimate"); lo >= 0 { _ = toggle_flag(d, lo, hi, .Italic) }
	if lo, hi := mark(d, "first week"); lo >= 0 { _ = toggle_flag(d, lo, hi, .Underline) }
	if lo, hi := mark(d, "before Friday"); lo >= 0 { _ = set_highlight(d, lo, hi, HIGHLIGHTS[1].color) }
	if lo, hi := mark(d, "Open questions"); lo >= 0 { _ = set_color(d, lo, hi, TEXT_COLORS[5].color) }
	forget_history(d)
}
