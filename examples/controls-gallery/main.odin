// The control gallery (#151): every control family in dagda/controls, one
// page each, browsable by hand, by keyboard and through the driver, and
// captured headlessly per page:
//
//   build/controls-gallery                               browse (opens on Overview)
//   build/controls-gallery --entry sliders --theme dark --scale 1.5 \
//       --size 800x560 --snap out.png --tree out.json   one capture
//   build/controls-gallery --list                        page names and titles
//   build/controls-gallery --entry skins --skin bevelled   a skin (#314)
//
// The gallery's own chrome (toolbar, sidebar) is built from the same
// controls. Every element has a fixed ID: chrome below 100, sidebar rows
// 1000 + entry, and entry content 10000 + 100 * entry + n.
package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/controls"
import "dagda:dagda/icons"
import "dagda:dagda/sdlhost"

Entry :: struct {
	name:  string, // --entry NAME
	title: string, // shown in the sidebar and the page header
	group: string, // sidebar heading; a new heading starts where it changes
	note:  string,
	icon:  icons.Icon,
}

ENTRIES :: [?]Entry{
	{"overview", "Overview", "", "Every control family on one page, all of them live.", .Home},
	{"buttons", "Buttons", "Actions", "Standard, primary, danger and quiet push buttons.", .Check_Circle},
	{"toolbar", "Toolbar", "Actions", "Commands and toggle items. One Tab stop; Left/Right move along it.", .Menu},
	{"tabs", "Tabs", "Navigation", "A tab strip and its panel. Left/Right switch tabs.", .Folder},
	{"lists", "Lists", "Navigation", "A flat list and an outline. Up/Down move the selection.", .List},
	{"split-view", "Split view", "Navigation", "Nested panes with draggable, focusable dividers.", .Sidebar},
	{"toggles", "Toggles", "Input", "Checkboxes (off, on and mixed) and a switch.", .Check},
	{"sliders", "Sliders", "Input", "Arrows, Page Up/Down, Home/End, or drag.", .Sliders},
	{"text-fields", "Text fields", "Input", "A labelled field, and one whose value fails validation.", .Pencil},
	{"dialog", "Dialog", "Overlays", "A modal dialog with default and cancel buttons.", .Maximize},
	{"skins", "Skins", "Theming", "Skins from token sets alone (#314). Pick one: every control restyles.", .Image},
}

ENTRY_COUNT :: len(ENTRIES)

// For each outline node, which expanded[] slot its disclosure drives (-1: a leaf).
OUTLINE_SLOTS :: [?]int{0, -1, -1, 1, 2, 3, -1}
// Outline rows are cid(lists, OUTLINE_ROW0 + node).
OUTLINE_ROW0 :: 21

// Chrome IDs.
TOOLBAR :: dagda.Object_Id(10)
THEME_LIGHT :: dagda.Object_Id(11)
THEME_DARK :: dagda.Object_Id(12)
THEME_SYSTEM :: dagda.Object_Id(18)
PREV :: dagda.Object_Id(13)
NEXT :: dagda.Object_Id(14)
SCALE_100 :: dagda.Object_Id(15)
SCALE_150 :: dagda.Object_Id(16)
SCALE_200 :: dagda.Object_Id(17)
SIDEBAR :: dagda.Object_Id(20)
TITLE :: dagda.Object_Id(22)
NOTE :: dagda.Object_Id(23)
STATUS :: dagda.Object_Id(24)
GROUP_LABEL0 :: dagda.Object_Id(30) // sidebar headings, 30 + n
SIDEBAR_TITLE :: dagda.Object_Id(29)

WORDMARK :: dagda.Object_Id(21)
BAR_TITLE :: dagda.Object_Id(19)
SCALE_MENU :: dagda.Object_Id(25)
THEME_SEG :: dagda.Object_Id(26)
INSPECT :: dagda.Object_Id(27)
STATUS_ICON :: dagda.Object_Id(42) // and 43, the chevron
STATUS_VALUE :: dagda.Object_Id(44)
STAGE :: dagda.Object_Id(46) // the page's scroll area
PAGE_MENU :: dagda.Object_Id(47) // the toolbar's page picker in a narrow window

// page_option_id is a page's option in the narrow window's page picker.
page_option_id :: proc(entry: int) -> dagda.Object_Id {
	return dagda.Object_Id(2000 + entry)
}
STATUS_RIGHT :: dagda.Object_Id(28)
STATUS_BAR :: dagda.Object_Id(40) // and 41, its divider
INSPECT_FIELD0 :: dagda.Object_Id(50) // inspector names and values, 50 + n

row_id :: proc(entry: int) -> dagda.Object_Id {
	return dagda.Object_Id(1000 + entry)
}

cid :: proc(entry, n: int) -> dagda.Object_Id {
	return dagda.Object_Id(10000 + 100 * entry + n)
}

entry_name :: proc(i: int) -> string {
	entries := ENTRIES
	return entries[i].name
}

entry_index :: proc(name: string) -> int {
	entries := ENTRIES
	for e, i in entries {
		if e.name == name {
			return i
		}
	}
	return -1
}

Field :: struct {
	buf: [128]u8,
	len: int,
}

field_text :: proc(f: ^Field) -> string {
	return string(f.buf[:f.len])
}

field_set :: proc(f: ^Field, s: string) {
	f.len = copy(f.buf[:], s)
}

Model :: struct {
	ui:     controls.Ui,
	entry:  int,
	scheme: controls.Scheme,
	// The theme follows the system appearance (#170) until one is chosen
	// with --theme or the Light/Dark buttons; System follows it again.
	follow_system: bool,
	scale:  f32,

	bold, italic, grid: bool,
	flat_selected:      dagda.Object_Id,
	outline_selected:   dagda.Object_Id,
	expanded:           [4]bool,
	tab:                int,
	checks:             [3]dagda.Toggle_State,
	switch_on:          bool,
	continuous:         f32,
	stepped:            f32,
	split_h, split_v:   f32,
	dialog_open:        bool,
	name, email:        Field,
	email_error:        string,
	// The overview's own list selection and checkbox.
	ov_row:   int,
	ov_check: dagda.Toggle_State,
	// The inspected control (status strip) and whether Inspect is open.
	inspect:      dagda.Object_Id,
	inspecting:   bool,
	inspect_buf:  [200]u8,
	inspect_buf2: [80]u8,
	num_bufs:     [5][4]u8,

	status_buf: [160]u8,
	status:     string,

	// The skins page (skins.odin).
	art:         Skin_Art,
	skins:       [4]controls.Skin, // borrowed by the Ui (set_skins)
	// A dropdown on the skins page opens a host chrome popup (#313).
	dropdowns:   [3]dagda.Dropdown, // [0] skins page size, [1] the scale menu, [2] the page picker
	page_opts:   [ENTRY_COUNT]dagda.Dropdown_Option,
	size_opts:   [3]dagda.Dropdown_Option,
	scale_opts:  [3]dagda.Dropdown_Option,
	skin_size:   int,
	skin_check:  dagda.Toggle_State,
	skin_switch: bool,
	skin_slider: f32,
	skin_field:  Field,
	bench: Gallery_Benchmark,
}

set_status :: proc(m: ^Model, format: string, args: ..any) {
	m.status = fmt.bprintf(m.status_buf[:], format, ..args)
}

show_entry :: proc(m: ^Model, entry: int) {
	entries := ENTRIES
	m.entry = entry
	set_status(m, "Showing %s", entries[entry].title)
}

model_init :: proc(m: ^Model) {
	m.scale = 1
	m.follow_system = true
	lists := entry_index("lists")
	m.flat_selected = cid(lists, 2)
	m.outline_selected = cid(lists, OUTLINE_ROW0)
	m.expanded = {true, false, true, false}
	m.checks = {.Off, .On, .Mixed}
	m.switch_on = true
	m.continuous = 40
	m.stepped = 6
	m.split_h = 0.3
	m.split_v = 0.62
	m.dialog_open = true
	field_set(&m.name, "Quarterly review")
	field_set(&m.email, "not-an-email")
	validate_email(m)
	m.ov_row = 1
	m.ov_check = .On
	m.inspect = cid(0, 24)
	m.status = "Ready"
	m.skin_check = .On
	m.skin_switch = true
	m.skin_slider = 60
	m.skin_size = 1
	field_set(&m.skin_field, "Quarterly review")
}

validate_email :: proc(m: ^Model) {
	s := field_text(&m.email)
	at := strings.index_byte(s, '@')
	m.email_error = ""
	if len(s) == 0 {
		m.email_error = "Enter an email address."
	} else if at <= 0 || at == len(s) - 1 || strings.index_byte(s[at:], '.') < 0 {
		m.email_error = "Enter an email address like name@example.com."
	}
}

// --- build ----------------------------------------------------------------

canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	m := (^Model)(user_data)
	if m.bench.active { gallery_bench_begin(m) }
	ui := &m.ui
	size, ok := sdlhost.current_viewport()
	if !ok {
		size = {960, 640}
	}
	controls.ui_begin(ui, size)
	m.dropdowns = {}
	// The gallery's own chrome stays at 100%; --scale applies to the page.
	theme(m, 1)
	t := ui.tokens
	px :: controls.px
	entries := ENTRIES

	// Sidebar: the wordmark, then the pages by group. Narrow windows drop it;
	// Previous/Next still browse.
	side_w := px(t, 196)
	has_side := size.width >= side_w + px(t, 420)
	left: f32 = 0
	if has_side {
		sb := controls.sidebar_begin(ui, {SIDEBAR, "gallery.entries"}, {0, 0, side_w, size.height}, "")
		// The wordmark is 4991 x 1740 units: 22 high is 63 wide.
		controls.image(ui, {WORDMARK, "gallery.wordmark"}, {px(t, 20), px(t, 17), px(t, 63), px(t, 22)}, IMG_WORDMARK, t.text_heading, name = "Dagda")
		controls.sidebar_skip(ui, &sb, 44)
		group := ""
		groups := 0
		for e, i in entries {
			if e.group != group && len(e.group) > 0 {
				controls.sidebar_group(ui, &sb, {GROUP_LABEL0 + dagda.Object_Id(groups), "gallery.group"}, e.group)
				groups += 1
			}
			group = e.group
			controls.sidebar_row(ui, &sb, {row_id(i), "gallery.entry"}, e.title, e.icon, i == m.entry)
		}
		controls.sidebar_end(ui, &sb)
		left = side_w
	}

	// Toolbar: page arrows and title at left, theme and scale at right.
	bar_h := px(t, 52)
	tb := controls.toolbar_begin(ui, {TOOLBAR, "gallery.toolbar"}, {left, 0, size.width - left, bar_h})
	tb.x += px(t, 8)
	_, _ = controls.toolbar_icon_button(ui, &tb, {PREV, "gallery.previous"}, .Chevron_Left, accessible_name = "Previous page")
	_, _ = controls.toolbar_icon_button(ui, &tb, {NEXT, "gallery.next"}, .Chevron_Right, accessible_name = "Next page")
	controls.toolbar_end(ui, &tb)
	if has_side {
		controls.text(ui, {BAR_TITLE, "gallery.title"}, {tb.x + px(t, 8), 0, px(t, 200), bar_h}, "Control gallery", 14, t.text_heading, bold = true)
	} else {
		// No sidebar: the title is the page picker.
		pw := px(t, 8 * f32(len(entries[m.entry].title)) + 44)
		controls.icon_button(ui, {PAGE_MENU, "gallery.pages"}, {tb.x + px(t, 4), (bar_h - px(t, t.control_h)) / 2, pw, px(t, t.control_h)}, .Chevron_Down, entries[m.entry].title, .Quiet, trailing = true)
		// It stands in for the page title, so it carries the title's weight.
		for &bs in ui.button_styles[:ui.n_button_styles] {
			if bs.id == PAGE_MENU {
				bs.style.weight = .Semibold
			}
		}
		for &o, i in m.page_opts {
			o = {info = {page_option_id(i), "gallery.page.option"}, text = entries[i].title}
		}
		m.dropdowns[2] = {id = PAGE_MENU, kind = .List, options = m.page_opts[:], selected = page_option_id(m.entry)}
	}
	ch := px(t, t.control_h)
	scale_w := px(t, 84)
	seg_w := px(t, 108)
	right := size.width - px(t, 16)
	// Theme and scale stay in the bar at every width (480 wide still fits).
	{
		scale_texts := [?]string{"100%", "150%", "200%"}
		scale_i := m.scale == 1 ? 0 : m.scale == 1.5 ? 1 : 2
		controls.button(ui, {SCALE_MENU, "gallery.scale"}, {right - scale_w, (bar_h - ch) / 2, scale_w, ch}, scale_texts[scale_i])
		scale_ids := [?]dagda.Object_Id{SCALE_100, SCALE_150, SCALE_200}
		for &o, i in m.scale_opts {
			o = {info = {scale_ids[i], "gallery.scale.option"}, text = scale_texts[i]}
		}
		m.dropdowns[1] = {id = SCALE_MENU, kind = .List, options = m.scale_opts[:], selected = scale_ids[scale_i]}
		segs := [?]controls.Segment{
			{info = {THEME_LIGHT, "gallery.theme.light"}, icon = .Sun, name = "Light"},
			{info = {THEME_DARK, "gallery.theme.dark"}, icon = .Moon, name = "Dark"},
			{info = {THEME_SYSTEM, "gallery.theme.system"}, icon = .Monitor, name = "System"},
		}
		sel := m.follow_system ? 2 : m.scheme == .Light ? 0 : 1
		controls.segmented(ui, {THEME_SEG, "gallery.theme"}, {right - scale_w - px(t, 10) - seg_w, (bar_h - ch) / 2, seg_w, ch}, segs[:], sel)
	}

	// Content: a page title, the page, and the status strip at the bottom.
	inset := has_side ? px(t, 30) : px(t, 16)
	body := dagda.Rect{left + inset, bar_h + px(t, 22), size.width - left - 2 * inset, 0}
	strip_h := m.inspecting ? px(t, 64) : px(t, 38)
	body.height = size.height - strip_h - px(t, 16) - body.y
	e := entries[m.entry]
	title_h := px(t, 32)
	controls.label(ui, {TITLE, "gallery.entry.title"}, {body.x, body.y, body.width - px(t, 110), title_h}, e.title, .Title)
	top := title_h + px(t, 18)
	if m.entry == 0 {
		iw := px(t, 92)
		controls.icon_button(ui, {INSPECT, "gallery.inspect"}, {body.x + body.width - iw, body.y, iw, ch}, .Scan, m.inspecting ? "Close" : "Inspect")
	} else {
		controls.label(ui, {NOTE, "gallery.entry.note"}, {body.x, body.y + title_h, body.width, px(t, 22)}, e.note, .Muted)
		top += px(t, 18)
	}
	stage := dagda.Rect{body.x, body.y + top, body.width, body.height - top}
	theme(m, m.scale)
	// The page scrolls when it is taller than the window; a focused control
	// scrolls into view. The dialog page's dialog is an overlay, not page.
	strip := dagda.Rect{left, size.height - strip_h, size.width - left, strip_h}
	if entry_name(m.entry) == "dialog" {
		// The strip goes first so the open dialog's scrim covers it.
		theme(m, 1)
		status_strip(m, strip)
		theme(m, m.scale)
		build_entry(m, m.entry, stage)
		theme(m, 1)
		return controls.ui_end(ui)
	} else {
		// The viewport runs to the window's edge so the scroll bar sits in
		// the margin, clear of the page. It also starts `ring` outside the
		// page on the left and top, so the focus ring of a control at the
		// page's edge, drawn 3 pt outside it, is not clipped by the scroll
		// area. A page that scrolls gets the same room below its last
		// control; one that fits is left as tall as it is, so it never
		// scrolls only for that room.
		ring := px(t, 4)
		sa := controls.scroll_begin(ui, {STAGE, "gallery.page"}, {stage.x - ring, stage.y - ring, size.width - stage.x + ring, stage.height + ring})
		build_entry(m, m.entry, stage)
		bottom := stage.y
		for e in ui.elements[sa.first:ui.n_elements] {
			bottom = max(bottom, e.bounds.y + e.bounds.height)
		}
		controls.scroll_end(ui, &sa, pad = bottom > stage.y + stage.height ? 4 : 0)
	}
	theme(m, 1)
	status_strip(m, strip)
	return controls.ui_end(ui)
}

// status_strip shows the inspected control: its role and value at left, its
// kind and ID at right, from controls.describe. Inspect expands the same data
// into labelled fields.
status_strip :: proc(m: ^Model, r: dagda.Rect) {
	ui := &m.ui
	t := ui.tokens
	px :: controls.px
	controls.shape(ui, STATUS_BAR, r, t.surface, role = "gallery.status-bar")
	controls.shape(ui, STATUS_BAR + 1, {r.x, r.y, r.width, max(px(t, 1), 1)}, t.border)
	d, ok := controls.describe(ui, m.inspect)
	pad := px(t, 20)
	if !ok {
		controls.label(ui, {STATUS, "gallery.status"}, {r.x + pad, r.y, r.width - 2 * pad, px(t, 38)}, m.status, .Caption)
		return
	}
	value := d.value
	if len(value) == 0 { value = "—" }
	if !m.inspecting {
		// [>_] role  ›  value, the role in the monospace face.
		isz := px(t, t.icon_size)
		x := r.x + pad
		controls.icon(ui, STATUS_ICON, {x, r.y + (r.height - isz) / 2, isz, isz}, .Terminal, .Muted)
		x += isz + px(t, 10)
		role_w := min(px(t, 7.6) * f32(len(d.role)) + px(t, 8), r.width * 0.45)
		controls.label(ui, {STATUS, "gallery.status"}, {x, r.y, role_w, r.height}, d.role, .Mono)
		x += role_w + px(t, 6)
		csz := px(t, 14)
		controls.icon(ui, STATUS_ICON + 1, {x, r.y + (r.height - csz) / 2, csz, csz}, .Chevron_Right, .Muted)
		x += csz + px(t, 6)
		controls.label(ui, {STATUS_VALUE, "gallery.status.value"}, {x, r.y, r.width * 0.5 - (x - r.x), r.height}, value, .Small)
		right := fmt.bprintf(m.inspect_buf2[:], "%s · #%d", d.kind, u64(m.inspect))
		controls.label(ui, {STATUS_RIGHT, "gallery.status.kind"}, {r.x + r.width * 0.5, r.y, r.width * 0.5 - pad, r.height}, right, .Caption, .Right)
		return
	}
	Field :: struct { name, value: string }
	id_text := fmt.bprintf(m.inspect_buf2[:], "#%d", u64(m.inspect))
	fields := [?]Field{{"Role", d.role}, {"Object ID", id_text}, {"Control", d.kind}, {"Value", value}}
	fw := (r.width - 2 * pad) / f32(len(fields))
	for f, i in fields {
		x := r.x + pad + f32(i) * fw
		controls.label(ui, {INSPECT_FIELD0 + dagda.Object_Id(2 * i), "gallery.inspect.name"}, {x, r.y + px(t, 10), fw - px(t, 8), px(t, 18)}, f.name, .Caption)
		style: controls.Text_Style = i < 2 ? .Mono : .Body
		controls.label(ui, {INSPECT_FIELD0 + dagda.Object_Id(2 * i + 1), "gallery.inspect.value"}, {x, r.y + px(t, 30), fw - px(t, 8), px(t, 22)}, f.value, style)
	}
}

// caption is a small muted heading over a specimen.
caption :: proc(ui: ^controls.Ui, id: dagda.Object_Id, x, y, w: f32, text: string) -> f32 {
	t := ui.tokens
	h := controls.px(t, 20)
	controls.label(ui, {id, "gallery.caption"}, {x, y, w, h}, text, .Caption)
	return h + controls.px(t, 6)
}

build_entry :: proc(m: ^Model, entry: int, r: dagda.Rect) {
	ui := &m.ui
	t := ui.tokens
	h := controls.px(t, t.control_h)
	g := controls.px(t, t.gap)
	w := min(r.width, controls.px(t, 360))
	bottom := r.y + r.height
	switch entry_name(entry) {
	case "overview":
		build_overview(m, entry, r)
	case "buttons":
		// Three rows, as on the Overview: each variant, with icons, disabled.
		Specimen :: struct { text: string, variant: controls.Button_Variant, role: string, icon: icons.Icon, trailing: bool }
		Row :: struct { title: string, first: int, items: []Specimen, disabled: bool }
		variants := [?]Specimen{
			{"Save", .Standard, "gallery.button.standard", .None, false},
			{"Continue", .Primary, "gallery.button.primary", .None, false},
			{"Delete Slide", .Danger, "gallery.button.danger", .None, false},
			{"Show more", .Quiet, "gallery.button.quiet", .None, false},
			{"Discard", .Danger_Subtle, "gallery.button.tinted", .None, false},
		}
		with_icons := [?]Specimen{
			{"Continue", .Primary, "gallery.button.next", .Arrow_Right, true},
			{"Duplicate", .Standard, "gallery.button.duplicate", .Copy, false},
			{"Delete", .Danger_Subtle, "gallery.button.delete", .Trash, false},
			{"Share", .Quiet, "gallery.button.share", .Share, false},
			{"", .Quiet, "gallery.button.more", .More_Horizontal, false},
		}
		disabled := [?]Specimen{
			{"Save", .Standard, "gallery.button.standard.disabled", .None, false},
			{"Continue", .Primary, "gallery.button.primary.disabled", .None, false},
			{"Delete", .Danger_Subtle, "gallery.button.delete.disabled", .Trash, false},
		}
		rows := [?]Row{{"Variants", 1, variants[:], false}, {"With icons", 21, with_icons[:], false}, {"Disabled", 31, disabled[:], true}}
		y := r.y
		for row, ri in rows {
			if ri > 0 {
				controls.shape(ui, cid(entry, 50 + ri), {r.x, y - controls.px(t, 20), r.width, max(controls.px(t, 1), 1)}, t.border)
			}
			controls.label(ui, {cid(entry, 41 + ri), "gallery.buttons.heading"}, {r.x, y, r.width, controls.px(t, 22)}, row.title, .Heading)
			y += controls.px(t, 34)
			x := r.x
			for s, i in row.items {
				bw := len(s.text) == 0 ? h : controls.px(t, 7.4 * f32(len(s.text)) + 30 + (s.icon != .None ? 22 : 0))
				if x > r.x && x + bw > r.x + r.width { x, y = r.x, y + h + g }
				id := cid(entry, row.first + i)
				if s.icon == .None && !row.disabled {
					controls.button(ui, {id, s.role}, {x, y, bw, h}, s.text, s.variant)
				} else {
					controls.icon_button(ui, {id, s.role}, {x, y, bw, h}, s.icon, s.text, s.variant, disabled = row.disabled, trailing = s.trailing, accessible_name = len(s.text) == 0 ? "More actions" : "")
				}
				x += bw + g
			}
			y += h + controls.px(t, 40)
		}
	case "toolbar":
		items := [?]Bar_Item{
			{info = {cid(entry, 2), "format.undo"}, text = "Undo", icon = .Undo},
			{info = {cid(entry, 3), "format.redo"}, text = "Redo", icon = .Redo},
			{separator = true},
			{info = {cid(entry, 4), "format.bold"}, text = "Bold", icon = .Bold, toggle = m.bold},
			{info = {cid(entry, 5), "format.italic"}, text = "Italic", icon = .Italic, toggle = m.italic},
			{separator = true},
			{info = {cid(entry, 6), "view.grid"}, text = "Grid", icon = .Grid, toggle = m.grid},
		}
		wrapped_toolbar(ui, cid(entry, 1), "gallery.format-bar", {r.x, r.y, min(r.width, controls.px(t, 520)), 0}, items[:])
	case "tabs":
		tabs_specimen(m, entry, 0, {r.x, r.y, min(r.width, controls.px(t, 480)), min(r.height, controls.px(t, 200))})
	case "lists":
		two := r.width >= 2 * controls.px(t, 220) + 2 * g
		col := two ? min((r.width - 2 * g) / 2, controls.px(t, 300)) : min(r.width, controls.px(t, 360))
		y := r.y + caption(ui, cid(entry, 40), r.x, r.y, col, "Flat")
		flat_list(m, entry, 0, {r.x, y, col, 0}, m.flat_selected)
		ox, oy := r.x + col + 2 * g, r.y
		if !two {
			ox, oy = r.x, y + controls.px(t, t.row_h) * 5 + controls.px(t, 8) + g * 2
		}
		if oy + controls.px(t, 26) + controls.px(t, t.row_h) * 3 <= bottom {
			oy += caption(ui, cid(entry, 41), ox, oy, col, "Outline")
			outline_list(m, entry, {ox, oy, col, bottom - oy})
		}
	case "split-view":
		area := dagda.Rect{r.x, r.y, min(r.width, controls.px(t, 600)), clamp(r.height, controls.px(t, 200), controls.px(t, 320))}
		// One framed area; the dividers are the only lines inside it.
		controls.shape(ui, cid(entry, 10), area, t.sheet, radius = controls.px(t, t.radius), stroke = t.border, stroke_width = 1, role = "gallery.split")
		nav, rest := controls.split(ui, {cid(entry, 1), "gallery.divider"}, area, m.split_h)
		pane(ui, cid(entry, 2), nav, "Navigator")
		editor, console := controls.split(ui, {cid(entry, 4), "gallery.divider.vertical"}, rest, m.split_v, true)
		pane(ui, cid(entry, 6), editor, "Editor")
		pane(ui, cid(entry, 8), console, "Console")
	case "toggles":
		y := r.y + caption(ui, cid(entry, 11), r.x, r.y, w, "Checkbox")
		labels := [?]string{"Show slide numbers", "Snap to grid", "Select all slides"}
		for lbl, i in labels {
			controls.checkbox(ui, {cid(entry, i + 1), "gallery.checkbox"}, {r.x, y, w, h}, lbl, m.checks[i])
			y += h + g / 2
		}
		y += g * 2
		if y + controls.px(t, 26) + h <= bottom {
			y += caption(ui, cid(entry, 12), r.x, y, w, "Switch")
			controls.toggle_switch(ui, {cid(entry, 4), "gallery.switch"}, {r.x, y, w, h}, "Autosave", m.switch_on)
		}
	case "sliders":
		y := r.y + caption(ui, cid(entry, 11), r.x, r.y, w, "Continuous, 0 to 100")
		controls.slider(ui, {cid(entry, 1), "gallery.slider"}, {r.x, y, w, h}, m.continuous, 0, 100)
		y += h + g * 3
		if y + controls.px(t, 26) + h <= bottom {
			y += caption(ui, cid(entry, 12), r.x, y, w, "Stepped, 0 to 10 by 2")
			controls.slider(ui, {cid(entry, 2), "gallery.slider.stepped"}, {r.x, y, w, h}, m.stepped, 0, 10, 2)
		}
	case "text-fields":
		fh := controls.px(t, 84) // caption, field and an error line
		controls.text_input(ui, {cid(entry, 1), "field.name"}, {r.x, r.y, w, fh}, "Presentation name", field_text(&m.name), "Untitled presentation")
		if r.y + fh + g + fh <= bottom {
			controls.text_input(ui, {cid(entry, 2), "field.email"}, {r.x, r.y + fh + g, w, fh}, "Email", field_text(&m.email), "name@example.com", m.email_error)
		}
	case "dialog":
		controls.button(ui, {cid(entry, 1), "gallery.open-dialog"}, {r.x, r.y, controls.px(t, 150), h}, "Delete slide…")
		if m.dialog_open {
			d := controls.dialog_begin(ui, {cid(entry, 2), "dialog.delete"}, "Delete this slide?", {400, 168})
			controls.label(ui, {cid(entry, 3), "dialog.message"}, {d.body.x, d.body.y, d.body.width, controls.px(t, 24)}, "The slide and its notes are removed.", .Muted)
			controls.dialog_button(ui, &d, {cid(entry, 4), "dialog.confirm"}, "Delete", is_default = true, variant = .Danger)
			controls.dialog_button(ui, &d, {cid(entry, 5), "dialog.cancel"}, "Cancel", is_cancel = true)
			controls.dialog_end(ui, &d)
		}
	case "skins":
		build_skins(m, entry, r)
	}
}

Slide :: struct {
	title:      string,
	bg, a, b:   controls.Color, // thumbnail and artwork colours
}

SLIDES :: [4]Slide{
	{"Introduction", {0x1B, 0x22, 0x4A, 255}, {0x8B, 0x7C, 0xF6, 255}, {0x5B, 0x8D, 0xEF, 255}},
	{"Market",       {0x0F, 0x28, 0x47, 255}, {0x2F, 0x6F, 0xE0, 255}, {0x3D, 0xD9, 0xB0, 255}},
	{"Roadmap",      {0xFC, 0xE3, 0xC8, 255}, {0xF0, 0x5A, 0x3C, 255}, {0xF6, 0xA6, 0x4B, 255}},
	{"Team",         {0x0F, 0x33, 0x33, 255}, {0x3D, 0xD9, 0x8A, 255}, {0x2B, 0xB5, 0xD6, 255}},
}

// build_overview shows one live example of each control family in two
// columns, separated by rules, with no cards around them. The examples share
// one model: the list picks the slide, the field names the deck, the slider
// sets the artwork's opacity, and the Preview tab draws the result.
build_overview :: proc(m: ^Model, entry: int, r: dagda.Rect) {
	ui := &m.ui
	t := ui.tokens
	px :: controls.px
	h := px(t, t.control_h)
	g := px(t, t.gap)
	gap := px(t, 28)
	cols := r.width >= px(t, 600) ? 2 : 1
	cw := (r.width - f32(cols - 1) * gap) / f32(cols)
	head := px(t, 22) + px(t, 12) // section heading and the space under it
	rule := px(t, 20)             // space on each side of a row's rule
	Kind :: enum { Buttons, Toggles, Slider, Field, Tabs, List }
	Section :: struct { kind: Kind, title: string, content: f32 }
	slide_rows := f32(4) * px(t, 36) + f32(3) * px(t, 2)
	// Narrow columns wrap the buttons and stack the toggles.
	button_ws := [?]f32{px(t, 104), px(t, 64), px(t, 92), h}
	button_lines := 1
	{
		bx: f32 = 0
		for w in button_ws {
			if bx > 0 && bx + w > cw { button_lines += 1; bx = 0 }
			bx += w + g
		}
	}
	toggle_w := px(t, 140) + px(t, 20) + px(t, 112)
	toggle_lines := cw >= toggle_w ? 1 : 2
	sections := [?]Section{
		{.Buttons, "Buttons", f32(button_lines) * h + f32(button_lines - 1) * g},
		{.Toggles, "Toggles", f32(toggle_lines) * h + f32(toggle_lines - 1) * g},
		{.Slider, "Slider", px(t, 18) + px(t, 6) + h},
		{.Field, "Text field", px(t, 20) + px(t, 4) + px(t, t.control_h + 4)},
		{.Tabs, "Tabs", px(t, t.control_h + 4) + px(t, t.pad) + px(t, 112)},
		{.List, "List", slide_rows},
	}
	slides := SLIDES
	sel := clamp(m.ov_row, 0, len(slides) - 1)
	y := r.y
	for i := 0; i < len(sections); i += cols {
		row_h: f32 = 0
		for j in 0 ..< cols {
			if i + j < len(sections) { row_h = max(row_h, sections[i + j].content + head) }
		}
		for j in 0 ..< cols {
			if i + j >= len(sections) { break }
			s := sections[i + j]
			base := 1 + 10 * (i + j) // each section owns cid(entry, base .. base + 9)
			x := r.x + f32(j) * (cw + gap)
			if i > 0 {
				controls.shape(ui, cid(entry, 70 + i + j), {x, y - rule, cw, max(px(t, 1), 1)}, t.border)
			}
			controls.label(ui, {cid(entry, base), "overview.heading"}, {x, y, cw, px(t, 22)}, s.title, .Heading)
			c := dagda.Rect{x, y + head, cw, s.content}
			switch s.kind {
			case .Buttons:
				// Each button takes the next place on the line, or starts a new one.
				places: [len(button_ws)]dagda.Rect
				bx, by := c.x, c.y
				for w, k in button_ws {
					if bx > c.x && bx + w > c.x + c.width { bx, by = c.x, by + h + g }
					places[k] = {bx, by, w, h}
					bx += w + g
				}
				controls.icon_button(ui, {cid(entry, base + 2), "overview.continue"}, places[0], .Arrow_Right, "Continue", .Primary, trailing = true)
				controls.button(ui, {cid(entry, base + 1), "overview.save"}, places[1], "Save")
				controls.icon_button(ui, {cid(entry, base + 3), "overview.delete"}, places[2], .Trash, "Delete", .Danger_Subtle)
				controls.icon_button(ui, {cid(entry, base + 4), "overview.more"}, places[3], .More_Horizontal, variant = .Quiet, accessible_name = "More actions")
			case .Toggles:
				cb := dagda.Rect{c.x, c.y, px(t, 140), h}
				sw := dagda.Rect{c.x + px(t, 160), c.y, px(t, 112), h}
				if toggle_lines > 1 {
					sw = {c.x, c.y + h + g, px(t, 112), h}
				}
				controls.checkbox(ui, {cid(entry, base + 2), "overview.checkbox"}, cb, "Snap to grid", m.ov_check)
				controls.toggle_switch(ui, {cid(entry, base + 3), "overview.switch"}, sw, "Autosave", m.switch_on)
			case .Slider:
				controls.label(ui, {cid(entry, base + 1), "overview.slider.label"}, {c.x, c.y, c.width, px(t, 18)}, "Opacity", .Caption)
				controls.slider(ui, {cid(entry, base + 3), "overview.slider"}, {c.x, c.y + px(t, 24), c.width, h}, m.continuous, 0, 100, format = "%.0f%%")
			case .Field:
				controls.text_input(ui, {cid(entry, base + 2), "overview.field"}, {c.x, c.y, c.width, c.height}, "Presentation name", field_text(&m.name), "Untitled presentation")
			case .Tabs:
				items := [?]controls.Tab{{{cid(entry, base + 3), "tab"}, "Preview"}, {{cid(entry, base + 4), "tab"}, "Layout"}, {{cid(entry, base + 5), "tab"}, "Advanced"}}
				panel := controls.tabs(ui, {cid(entry, base + 2), "gallery.tabs"}, {c.x, c.y, c.width, c.height}, items[:], m.tab)
				switch m.tab {
				case 0: slide_preview(m, entry, {panel.x, panel.y, panel.width, px(t, 112)}, slides[sel], sel)
				case 1: controls.label(ui, {cid(entry, base + 6), "tab.content"}, {panel.x, panel.y, panel.width, px(t, 24)}, "Title and content, one column.", .Muted)
				case:   controls.label(ui, {cid(entry, base + 6), "tab.content"}, {panel.x, panel.y, panel.width, px(t, 24)}, "Transitions off. Notes hidden.", .Muted)
				}
			case .List:
				l := controls.list_begin(ui, {cid(entry, base + 2), "overview.list"}, c)
				for sl, k in slides {
					num := fmt.bprintf(m.num_bufs[k][:], "%02d", k + 1)
					media := controls.list_row(ui, &l, {cid(entry, base + 3 + k), "overview.row"}, sl.title, k == sel, leading = num, leading_w = 22, media_w = 36, height = 36, check = true)
					thumbnail(ui, cid(entry, 80 + 4 * k), media, sl)
				}
				controls.list_end(ui, &l)
			}
		}
		y += row_h + 2 * rule
	}
}

// thumbnail draws a slide's small artwork in a list row's media slot.
thumbnail :: proc(ui: ^controls.Ui, id: dagda.Object_Id, r: dagda.Rect, s: Slide) {
	if r.width <= 0 { return }
	t := ui.tokens
	controls.shape(ui, id, r, s.bg, radius = controls.px(t, 4))
	d := r.height * 0.62
	controls.shape(ui, id + 1, {r.x + r.width - d * 1.35, r.y + (r.height - d) / 2 - 1, d, d}, s.a, .Ellipse)
	controls.shape(ui, id + 2, {r.x + r.width - d * 0.95, r.y + (r.height - d) / 2 + 1, d * 0.8, d * 0.8}, s.b, .Ellipse)
}

// slide_preview draws the selected slide: the deck's name from the field, the
// slide's title from the list, and its artwork at the slider's opacity.
slide_preview :: proc(m: ^Model, entry: int, r: dagda.Rect, s: Slide, index: int) {
	ui := &m.ui
	t := ui.tokens
	px :: controls.px
	bg := s.bg
	light := int(bg.r) + int(bg.g) + int(bg.b) > 3 * 160
	ink := light ? controls.Color{0x2A, 0x1C, 0x14, 255} : controls.Color{255, 255, 255, 255}
	soft := light ? controls.Color{0x6B, 0x4E, 0x3A, 255} : controls.Color{0xB8, 0xC4, 0xD8, 255}
	controls.shape(ui, cid(entry, 60), r, bg, radius = px(t, 8), role = "overview.preview")
	alpha := u8(clamp(m.continuous, 0, 100) * 2.55)
	a, b := s.a, s.b
	a.a, b.a = alpha, alpha
	d := r.height * 0.78
	cx := r.x + r.width - d * 1.55
	controls.shape(ui, cid(entry, 61), {cx, r.y + (r.height - d) / 2 - px(t, 6), d, d}, a, .Ellipse)
	controls.shape(ui, cid(entry, 62), {cx + d * 0.55, r.y + (r.height - d) / 2 + px(t, 6), d, d}, b, .Ellipse)
	controls.text(ui, {cid(entry, 66), "overview.preview.deck"}, {r.x + px(t, 20), r.y + px(t, 22), r.width * 0.6, px(t, 18)}, field_text(&m.name), 11, soft)
	controls.text(ui, {cid(entry, 67), "overview.preview.title"}, {r.x + px(t, 20), r.y + px(t, 42), r.width * 0.6, px(t, 36)}, s.title, 25, ink, bold = true)
	num := fmt.bprintf(m.num_bufs[4][:], "%02d", index + 1)
	controls.text(ui, {cid(entry, 68), "overview.preview.number"}, {r.x + r.width - px(t, 44), r.y + r.height - px(t, 26), px(t, 28), px(t, 18)}, num, 10, ink, align = .Right)
}

// tabs_specimen is the tab strip on the Tabs page (first = 0) and in the
// overview's card (first = the card's first free ID).
tabs_specimen :: proc(m: ^Model, entry, first: int, r: dagda.Rect) {
	ui := &m.ui
	t := ui.tokens
	items := [?]controls.Tab{{{cid(entry, first + 1), "tab"}, "General"}, {{cid(entry, first + 2), "tab"}, "Layout"}, {{cid(entry, first + 3), "tab"}, "Advanced"}}
	panel := controls.tabs(ui, {cid(entry, first), "gallery.tabs"}, r, items[:], m.tab)
	texts := [?]string{"General settings live here.", "Layout settings live here.", "Advanced settings live here."}
	controls.label(ui, {cid(entry, first + 4), "tab.content"}, {panel.x, panel.y, panel.width, controls.px(t, 24)}, texts[clamp(m.tab, 0, 2)])
}

flat_list :: proc(m: ^Model, entry, first: int, r: dagda.Rect, selected: dagda.Object_Id) {
	ui := &m.ui
	t := ui.tokens
	names := [?]string{"Introduction", "Market", "Roadmap", "Team", "Questions"}
	l := controls.list_begin(ui, {cid(entry, first), "gallery.slides"}, {r.x, r.y, r.width, controls.px(t, t.row_h) * f32(len(names)) + controls.px(t, 8)})
	for n, i in names {
		id := cid(entry, first + i + 1)
		controls.list_row(ui, &l, {id, "slide.row"}, n, id == selected)
	}
	controls.list_end(ui, &l)
}

outline_list :: proc(m: ^Model, entry: int, r: dagda.Rect) {
	ui := &m.ui
	t := ui.tokens
	Node :: struct { text: string, depth, parent: int }
	nodes := [?]Node{{"Chapter 1", 0, -1}, {"Opening", 1, 0}, {"Inciting event", 1, 0}, {"Chapter 2", 0, -1}, {"Chapter 3", 0, -1}, {"Climax", 1, 4}, {"Aftermath", 2, 5}}
	parent_slot := OUTLINE_SLOTS
	visible := 0
	for _, i in nodes {
		if outline_visible(m, nodes[:], parent_slot[:], i) { visible += 1 }
	}
	height := min(controls.px(t, t.row_h) * f32(visible) + controls.px(t, 8), r.height)
	l := controls.list_begin(ui, {cid(entry, OUTLINE_ROW0 - 1), "gallery.outline"}, {r.x, r.y, r.width, height}, outline = true)
	for n, i in nodes {
		if !outline_visible(m, nodes[:], parent_slot[:], i) { continue }
		d := controls.Disclosure.None
		if parent_slot[i] >= 0 {
			d = m.expanded[parent_slot[i]] ? .Expanded : .Collapsed
		}
		id := cid(entry, OUTLINE_ROW0 + i)
		controls.list_row(ui, &l, {id, "outline.row"}, n.text, id == m.outline_selected, n.depth, d)
	}
	controls.list_end(ui, &l)
}

Bar_Item :: struct {
	info:      dagda.Object_Info,
	text:      string,
	icon:      icons.Icon,
	toggle:    Maybe(bool),
	separator: bool,
}

ICON_SIZE :: 16

bar_item_width :: proc(t: controls.Tokens, it: Bar_Item) -> f32 {
	if it.separator {
		return controls.px(t, 9)
	}
	w := controls.toolbar_measure(t, it.text)
	if it.icon != .None {
		w += controls.px(t, ICON_SIZE) + controls.px(t, 6)
	}
	return w + controls.px(t, 4)
}

// wrapped_toolbar lays items out in toolbar rows of rect's width, starting
// a new row (a toolbar of its own, ID first_id + 50 * row, row 0 being
// first_id) when the next item would not fit, so nothing is ever left out.
// A separator that would end or start a row is dropped. It returns the
// height used.
wrapped_toolbar :: proc(ui: ^controls.Ui, first_id: dagda.Object_Id, role: string, rect: dagda.Rect, items: []Bar_Item) -> f32 {
	t := ui.tokens
	row_h := controls.px(t, t.control_h) + controls.px(t, 12)
	edge := controls.px(t, 6)
	// Split into rows first, so each row's toolbar can be painted before its items.
	Row :: struct { first, last: int }
	rows: [16]Row
	n := 0
	x := rect.x + edge
	start := 0
	for i := 0; i < len(items); i += 1 {
		it := items[i]
		w := bar_item_width(t, it)
		if !it.separator && x + w - controls.px(t, 4) > rect.x + rect.width - edge && i > start && n < len(rows) - 1 {
			// Break at the row's last separator, keeping a group together.
			brk := i
			for j := i - 1; j > start; j -= 1 {
				if items[j].separator {
					brk = j
					break
				}
			}
			rows[n] = {start, brk}
			n += 1
			start = brk
			x = rect.x + edge
			for j in brk ..< i {
				x += bar_item_width(t, items[j])
			}
		}
		x += w
	}
	rows[n] = {start, len(items)}
	n += 1
	for row, ri in rows[:n] {
		id := first_id + dagda.Object_Id(50 * ri)
		tb := controls.toolbar_begin(ui, {id, role}, {rect.x, rect.y + f32(ri) * row_h, rect.width, row_h})
		for it, i in items[row.first:row.last] {
			if it.separator {
				if i > 0 && row.first + i < row.last - 1 && !items[row.first + i - 1].separator {
					controls.toolbar_separator(ui, &tb)
				}
				continue
			}
			if it.icon != .None {
				controls.toolbar_icon_button(ui, &tb, it.info, it.icon, it.text, it.toggle, icon_size = ICON_SIZE)
			} else {
				controls.toolbar_button(ui, &tb, it.info, it.text, it.toggle)
			}
		}
		controls.toolbar_end(ui, &tb)
	}
	return f32(n) * row_h
}

pane :: proc(ui: ^controls.Ui, id: dagda.Object_Id, r: dagda.Rect, text: string) {
	t := ui.tokens
	controls.shape(ui, id, r, {}, role = "panel")
	controls.label(ui, {id + 1, "pane.label"}, {r.x + controls.px(t, 14), r.y + controls.px(t, 10), max(r.width - controls.px(t, 28), 0), controls.px(t, 20)}, text, .Caption)
}

outline_visible :: proc(m: ^Model, nodes: []$T, slot: []int, i: int) -> bool {
	p := nodes[i].parent
	for p >= 0 {
		if !m.expanded[slot[p]] {
			return false
		}
		p = nodes[p].parent
	}
	return true
}

// --- input ----------------------------------------------------------------

// theme sets the Ui's tokens: the system's scheme while following it, else
// the chosen one; contrast always follows the system's preference.
theme :: proc(m: ^Model, scale: f32) {
	a := sdlhost.system_appearance()
	if m.follow_system {
		m.scheme = controls.scheme_for(a)
	}
	controls.set_theme(&m.ui, m.scheme, scale, a.contrast == .High)
}

apply_theme :: proc(m: ^Model) {
	theme(m, m.scale)
}

handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	m := (^Model)(user_data)
	switch id {
	case PREV:
		show_entry(m, (m.entry + ENTRY_COUNT - 1) % ENTRY_COUNT)
		return true
	case NEXT:
		show_entry(m, (m.entry + 1) % ENTRY_COUNT)
		return true
	case THEME_LIGHT, THEME_DARK:
		m.scheme = id == THEME_LIGHT ? .Light : .Dark
		m.follow_system = false
		apply_theme(m)
		set_status(m, "Theme %v", m.scheme)
		return true
	case THEME_SYSTEM:
		m.follow_system = true
		apply_theme(m)
		set_status(m, "Theme follows the system (%v)", m.scheme)
		return true
	case SCALE_100, SCALE_150, SCALE_200:
		m.scale = id == SCALE_100 ? 1 : id == SCALE_150 ? 1.5 : 2
		apply_theme(m)
		set_status(m, "Scale %v%%", int(m.scale * 100))
		return true
	case INSPECT:
		m.inspecting = !m.inspecting
		return true
	}
	if id >= row_id(0) && id < row_id(ENTRY_COUNT) {
		show_entry(m, int(id - row_id(0)))
		return true
	}
	if entry_name(m.entry) == "skins" && skin_pick(m, m.entry, id) {
		return true
	}
	ev, ok := controls.activate(&m.ui, id)
	if !ok {
		return false
	}
	return apply_event(m, ev)
}

// in_range reports whether id is one of cid(entry, lo) ..= cid(entry, hi).
in_range :: proc(id: dagda.Object_Id, entry, lo, hi: int) -> bool {
	return id >= cid(entry, lo) && id <= cid(entry, hi)
}

apply_event :: proc(m: ^Model, ev: controls.Event) -> bool {
	entry := m.entry
	name := entry_name(entry)
	// The status strip follows the control used last on the Overview.
	if name == "overview" && ev.item >= cid(entry, 0) && ev.item < cid(entry, 100) {
		m.inspect = ev.item
	}
	switch ev.kind {
	case .None:
		return false
	case .Pressed:
		if name == "dialog" && ev.item == cid(entry, 1) {
			m.dialog_open = true
			set_status(m, "Dialog opened")
		} else if name == "dialog" && ev.item == cid(entry, 4) {
			m.dialog_open = false
			set_status(m, "Deleted")
		} else {
			set_status(m, "Pressed %d", u64(ev.item))
		}
	case .Toggled:
		switch name {
		case "overview":
			if ev.item == cid(entry, 13) {
				m.ov_check = ev.checked ? .On : .Off
			} else {
				m.switch_on = ev.checked
			}
		case "toolbar":
			switch ev.item {
			case cid(entry, 4): m.bold = ev.checked
			case cid(entry, 5): m.italic = ev.checked
			case cid(entry, 6): m.grid = ev.checked
			}
		case "toggles":
			if ev.item == cid(entry, 4) {
				m.switch_on = ev.checked
			} else {
				i := int(ev.item - cid(entry, 1))
				m.checks[i] = ev.checked ? .On : .Off
			}
		case "skins":
			if ev.item == cid(entry, 12) {
				m.skin_check = ev.checked ? .On : .Off
			} else if ev.item == cid(entry, 13) {
				m.skin_switch = ev.checked
			}
		}
		set_status(m, "Toggled %d %s", u64(ev.item), ev.checked ? "on" : "off")
	case .Tab_Selected:
		if ev.control == THEME_SEG {
			return handle(m, ev.item, .Activate)
		}
		m.tab = ev.index
		set_status(m, "Tab %d", ev.index)
	case .Row_Selected:
		if ev.control == SIDEBAR {
			// Arrowing through the sidebar shows each page in turn.
			show_entry(m, int(ev.item - row_id(0)))
			return true
		}
		if name == "overview" {
			m.ov_row = int(ev.item - ev.control) - 1
		} else if in_range(ev.item, entry, 1, 5) {
			m.flat_selected = ev.item
		} else {
			m.outline_selected = ev.item
		}
		set_status(m, "Selected %d", u64(ev.item))
	case .Row_Expanded:
		slots := OUTLINE_SLOTS
		i := int(ev.item - cid(entry, OUTLINE_ROW0))
		if i >= 0 && i < len(slots) && slots[i] >= 0 {
			m.expanded[slots[i]] = ev.checked
		}
		set_status(m, "%s %d", ev.checked ? "Expanded" : "Collapsed", u64(ev.item))
	case .Value_Changed:
		switch name {
		case "overview":   m.continuous = ev.value
		case "sliders":    if ev.item == cid(entry, 2) { m.stepped = ev.value } else { m.continuous = ev.value }
		case "split-view": if ev.item == cid(entry, 4) { m.split_v = ev.value } else { m.split_h = ev.value }
		case "skins":      m.skin_slider = ev.value
		}
		set_status(m, "Value %.2f", ev.value)
	case .Dismissed:
		m.dialog_open = false
		set_status(m, "Dialog dismissed")
	}
	return true
}

on_key :: proc(user_data: rawptr, key: sdlhost.Key, mods: sdlhost.Key_Mods, repeat: bool) -> bool {
	m := (^Model)(user_data)
	ev, ok := controls.key(&m.ui, key, mods, sdlhost.current_focused_button())
	if !ok {
		return false
	}
	return apply_event(m, ev)
}

// on_focus_change makes selection follow keyboard focus in tab strips,
// lists and the sidebar (the host moves focus on their arrow keys).
on_focus_change :: proc(user_data: rawptr, change: sdlhost.Focus_Change) -> bool {
	m := (^Model)(user_data)
	ev, ok := controls.focus_changed(&m.ui, change)
	if !ok {
		return false
	}
	return apply_event(m, ev)
}

on_pointer :: proc(user_data: rawptr, ev: sdlhost.Pointer_Event) -> bool {
	m := (^Model)(user_data)
	out, ok := controls.pointer(&m.ui, ev)
	if !ok {
		return false
	}
	return apply_event(m, out)
}

on_commit :: proc(user_data: rawptr, id: dagda.Object_Id, text: string) -> bool {
	m := (^Model)(user_data)
	switch entry_name(m.entry) {
	case "overview", "text-fields":
		if id == cid(m.entry, 2) && entry_name(m.entry) == "text-fields" {
			field_set(&m.email, text)
			validate_email(m)
			set_status(m, len(m.email_error) > 0 ? "Email invalid" : "Email valid")
		} else {
			field_set(&m.name, text)
			set_status(m, "Name is %q", field_text(&m.name))
		}
	case "skins":
		field_set(&m.skin_field, text)
		set_status(m, "Title is %q", field_text(&m.skin_field))
	case:
		return false
	}
	return true
}

// --- startup --------------------------------------------------------------

main :: proc() {
	m := new(Model)
	model_init(m)
	host_args := make([dynamic]string)
	skin := ""
	args := os.args[1:]
	for i := 0; i < len(args); i += 1 {
		a := args[i]
		switch {
		case a == "--bench":
			m.bench.active = true
		case a == "--list":
			entries := ENTRIES
			for e in entries {
				fmt.printfln("%s\t%s", e.name, e.title)
			}
			return
		case a == "--entry" && i + 1 < len(args):
			i += 1
			m.entry = entry_index(args[i])
			if m.entry < 0 {
				fmt.eprintfln("controls-gallery: no entry %q (see --list)", args[i])
				os.exit(2)
			}
		case a == "--theme" && i + 1 < len(args):
			i += 1
			switch args[i] {
			case "light": m.scheme, m.follow_system = .Light, false
			case "dark":  m.scheme, m.follow_system = .Dark, false
			case:
				fmt.eprintfln("controls-gallery: --theme is light or dark")
				os.exit(2)
			}
		case a == "--skin" && i + 1 < len(args):
			i += 1
			skin = args[i]
		case a == "--scale" && i + 1 < len(args):
			i += 1
			v, ok := strconv.parse_f32(args[i])
			if !ok || !(v >= 0.5 && v <= 4) {
				fmt.eprintfln("controls-gallery: --scale is a number from 0.5 to 4")
				os.exit(2)
			}
			m.scale = v
		case:
			append(&host_args, a)
		}
	}
	opts, ok := sdlhost.parse_cli_args(host_args[:])
	if !ok {
		fmt.eprintln("usage: controls-gallery [--entry NAME] [--theme light|dark] [--scale N] [--skin NAME] [--list] [host options]")
		os.exit(2)
	}
	if !controls.ui_init(&m.ui, m.scheme, m.scale) {
		fmt.eprintln("controls-gallery: out of memory")
		os.exit(1)
	}
	register_gallery_skins(m)
	if m.bench.active {
		m.entry = entry_index("text-fields")
		skin = "bevelled"
		field_set(&m.name, "Inventory report")
	}
	if len(skin) > 0 && !controls.use_skin(&m.ui, skin) {
		fmt.eprintfln("controls-gallery: no skin %q (default, flat, bevelled, textured)", skin)
		os.exit(2)
	}
	app := sdlhost.App{
		title      = "Dagda — Controls",
		width      = 960,
		height     = 640,
		user_data  = m,
		canvas     = canvas,
		handle     = handle,
		on_key     = on_key,
		on_pointer = on_pointer,
		on_focus_change = on_focus_change,
		text_edit  = {on_commit = on_commit},
		images     = m.art.images[:],
		dropdowns  = m.dropdowns[:],
		on_dropdown = on_dropdown,
	}
	controls.attach(&m.ui, &app)
	if m.bench.active { gallery_bench_attach(m, &app) }
	os.exit(sdlhost.run(app, opts))
}
