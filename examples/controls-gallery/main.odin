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

// A label's text starts this far inside its rect (the host's default
// Label_Style inset, which controls.label keeps). Labels that line up with
// the edge of something else start this much further left.
LABEL_INSET :: f32(16)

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

	status_buf: [160]u8,
	status:     string,

	// The skins page (skins.odin).
	art:         Skin_Art,
	skins:       [4]controls.Skin, // borrowed by the Ui (set_skins)
	// A dropdown on the skins page opens a host chrome popup (#313).
	dropdowns:   [1]dagda.Dropdown,
	size_opts:   [3]dagda.Dropdown_Option,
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
	m.dropdowns[0] = {}
	// The gallery's own chrome stays at 100%; --scale applies to the entry.
	theme(m, 1)
	t := ui.tokens
	p := controls.px(t, t.pad)
	entries := ENTRIES

	chrome := [?]Bar_Item{
		{info = {PREV, "gallery.previous"}, text = "Previous", icon = .Chevron_Left},
		{info = {NEXT, "gallery.next"}, text = "Next", icon = .Chevron_Right},
		{separator = true},
		{info = {THEME_LIGHT, "gallery.theme.light"}, text = "Light", icon = .Sun, toggle = !m.follow_system && m.scheme == .Light},
		{info = {THEME_DARK, "gallery.theme.dark"}, text = "Dark", icon = .Moon, toggle = !m.follow_system && m.scheme == .Dark},
		{info = {THEME_SYSTEM, "gallery.theme.system"}, text = "System", icon = .Settings, toggle = m.follow_system},
		{separator = true},
		{info = {SCALE_100, "gallery.scale.100"}, text = "100%", toggle = m.scale == 1},
		{info = {SCALE_150, "gallery.scale.150"}, text = "150%", toggle = m.scale == 1.5},
		{info = {SCALE_200, "gallery.scale.200"}, text = "200%", toggle = m.scale == 2},
	}
	bar_h := wrapped_toolbar(ui, TOOLBAR, "gallery.toolbar", {0, 0, size.width, 0}, chrome[:])

	body := dagda.Rect{p, bar_h + p, size.width - 2 * p, size.height - bar_h - 2 * p}
	// Narrow windows drop the sidebar; Previous/Next still browse.
	side_w := controls.px(t, 208)
	if size.width >= side_w + controls.px(t, 420) {
		sb := controls.sidebar_begin(ui, {SIDEBAR, "gallery.entries"}, {body.x, body.y, side_w, body.height})
		// Headings line up with the rows' icons.
		text_x := sb.rect.x + controls.px(t, 18) - LABEL_INSET
		controls.label(ui, {SIDEBAR_TITLE, "gallery.entries.title"}, {text_x, sb.y + controls.px(t, 2), side_w, controls.px(t, 22)}, "Controls", .Body)
		sb.y += controls.px(t, 30)
		group := ""
		groups := 0
		for e, i in entries {
			if e.group != group && len(e.group) > 0 {
				sb.y += controls.px(t, 8)
				h := controls.px(t, 20)
				controls.label(ui, {GROUP_LABEL0 + dagda.Object_Id(groups), "gallery.group"}, {text_x, sb.y, side_w - controls.px(t, 18), h}, e.group, .Small)
				sb.y += h + controls.px(t, 2)
				groups += 1
			}
			group = e.group
			controls.sidebar_row(ui, &sb, {row_id(i), "gallery.entry"}, e.title, e.icon, i == m.entry)
		}
		controls.sidebar_end(ui, &sb)
		body.x += side_w + p * 1.5
		body.width -= side_w + p * 1.5
	} else {
		body.x += controls.px(t, 4)
		body.width -= controls.px(t, 4)
	}

	e := entries[m.entry]
	head := controls.px(t, 2)
	tx := body.x - LABEL_INSET
	controls.label(ui, {TITLE, "gallery.entry.title"}, {tx, body.y + head, body.width + LABEL_INSET, controls.px(t, 28)}, e.title, .Title)
	controls.label(ui, {NOTE, "gallery.entry.note"}, {tx, body.y + head + controls.px(t, 28), body.width + LABEL_INSET, controls.px(t, 22)}, e.note, .Muted)
	status_h := controls.px(t, 22)
	top := head + controls.px(t, 62)
	stage := dagda.Rect{body.x, body.y + top, body.width, body.height - top - status_h - controls.px(t, 8)}
	theme(m, m.scale)
	build_entry(m, m.entry, stage)
	theme(m, 1)
	controls.label(ui, {STATUS, "gallery.status"}, {tx, body.y + body.height - status_h, body.width + LABEL_INSET, status_h}, m.status, .Small)
	return controls.ui_end(ui)
}

// caption is a small muted heading over a specimen.
caption :: proc(ui: ^controls.Ui, id: dagda.Object_Id, x, y, w: f32, text: string) -> f32 {
	t := ui.tokens
	h := controls.px(t, 20)
	controls.label(ui, {id, "gallery.caption"}, {x - LABEL_INSET, y, w + LABEL_INSET, h}, text, .Small)
	return h + controls.px(t, 6)
}

// card is a titled panel; it returns the area inside it.
card :: proc(ui: ^controls.Ui, id: dagda.Object_Id, r: dagda.Rect, title: string) -> dagda.Rect {
	t := ui.tokens
	p := controls.px(t, 14)
	controls.panel(ui, id, r, "gallery.card")
	th := controls.px(t, 22)
	controls.label(ui, {id + 1, "gallery.card.title"}, {r.x + p - LABEL_INSET, r.y + controls.px(t, 10), max(r.width - 2 * p, 0) + LABEL_INSET, th}, title, .Body)
	y := r.y + controls.px(t, 10) + th + controls.px(t, 8)
	return {r.x + p, y, max(r.width - 2 * p, 0), max(r.y + r.height - p - y, 0)}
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
		Specimen :: struct { caption, text: string, variant: controls.Button_Variant, role: string }
		specimens := [?]Specimen{
			{"Standard", "Save", .Standard, "gallery.button.standard"},
			{"Primary", "Continue", .Primary, "gallery.button.primary"},
			{"Danger", "Delete Slide", .Danger, "gallery.button.danger"},
			{"Quiet", "Show more", .Quiet, "gallery.button.quiet"},
		}
		cell := controls.px(t, 140)
		cols := clamp(int((r.width + g) / (cell + g * 2)), 1, len(specimens))
		for s, i in specimens {
			x := r.x + f32(i % cols) * (cell + g * 2)
			y := r.y + f32(i / cols) * (controls.px(t, 26) + h + g * 2)
			if y + controls.px(t, 26) + h > bottom { break }
			y += caption(ui, cid(entry, 11 + i), x, y, cell, s.caption)
			controls.button(ui, {cid(entry, 1 + i), s.role}, {x, y, cell, h}, s.text, s.variant)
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
		area := dagda.Rect{r.x, r.y, min(r.width, controls.px(t, 600)), min(r.height, controls.px(t, 300))}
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
			d := controls.dialog_begin(ui, {cid(entry, 2), "dialog.delete"}, "Delete this slide?", {420, 200})
			controls.label(ui, {cid(entry, 3), "dialog.message"}, {d.body.x, d.body.y, d.body.width, controls.px(t, 24)}, "The slide and its notes are removed.", .Muted)
			controls.dialog_button(ui, &d, {cid(entry, 4), "dialog.confirm"}, "Delete", is_default = true, variant = .Danger)
			controls.dialog_button(ui, &d, {cid(entry, 5), "dialog.cancel"}, "Cancel", is_cancel = true)
			controls.dialog_end(ui, &d)
		}
	case "skins":
		build_skins(m, entry, r)
	}
}

// build_overview lays out one card per control family, in two columns when
// they fit, and leaves out the cards that do not fit below.
build_overview :: proc(m: ^Model, entry: int, r: dagda.Rect) {
	ui := &m.ui
	t := ui.tokens
	h := controls.px(t, t.control_h)
	g := controls.px(t, t.gap)
	gap := controls.px(t, 14)
	cols := r.width >= controls.px(t, 600) ? 2 : 1
	cw := (r.width - f32(cols - 1) * gap) / f32(cols)
	chrome := controls.px(t, 10 + 22 + 8 + 14) // card title and padding
	Kind :: enum { Buttons, Toggles, Slider, Field, Tabs, List }
	Card :: struct { kind: Kind, title: string, content: f32 }
	cards := [?]Card{
		{.Buttons, "Buttons", 2 * h + g},
		{.Toggles, "Toggles", 2 * h + g},
		{.Slider, "Slider", controls.px(t, 26) + h},
		{.Field, "Text field", controls.px(t, 60)},
		{.Tabs, "Tabs", controls.px(t, 128)},
		{.List, "List", controls.px(t, t.row_h) * 4 + controls.px(t, 8)},
	}
	y := r.y
	for i := 0; i < len(cards); i += cols {
		row_h: f32 = 0
		for j in 0 ..< cols {
			if i + j < len(cards) { row_h = max(row_h, cards[i + j].content + chrome) }
		}
		if y + row_h > r.y + r.height { break }
		for j in 0 ..< cols {
			if i + j >= len(cards) { break }
			c := cards[i + j]
			base := 1 + 10 * (i + j) // each card owns cid(entry, base .. base + 9)
			in_ := card(ui, cid(entry, base), {r.x + f32(j) * (cw + gap), y, cw, row_h}, c.title)
			switch c.kind {
			case .Buttons:
				bw := (in_.width - g) / 2
				controls.button(ui, {cid(entry, base + 2), "overview.save"}, {in_.x, in_.y, bw, h}, "Save")
				controls.button(ui, {cid(entry, base + 3), "overview.continue"}, {in_.x + bw + g, in_.y, bw, h}, "Continue", .Primary)
				controls.button(ui, {cid(entry, base + 4), "overview.delete"}, {in_.x, in_.y + h + g, bw, h}, "Delete", .Danger)
				controls.button(ui, {cid(entry, base + 5), "overview.more"}, {in_.x + bw + g, in_.y + h + g, bw, h}, "Show more", .Quiet)
			case .Toggles:
				controls.checkbox(ui, {cid(entry, base + 2), "overview.checkbox"}, {in_.x, in_.y, in_.width, h}, "Snap to grid", m.ov_check)
				controls.toggle_switch(ui, {cid(entry, base + 3), "overview.switch"}, {in_.x, in_.y + h + g, in_.width, h}, "Autosave", m.switch_on)
			case .Slider:
				controls.label(ui, {cid(entry, base + 2), "overview.slider.label"}, {in_.x - LABEL_INSET, in_.y, in_.width + LABEL_INSET, controls.px(t, 20)}, "Opacity", .Small)
				controls.slider(ui, {cid(entry, base + 3), "overview.slider"}, {in_.x, in_.y + controls.px(t, 26), in_.width, h}, m.continuous, 0, 100)
			case .Field:
				controls.text_input(ui, {cid(entry, base + 2), "overview.field"}, {in_.x, in_.y, in_.width, controls.px(t, 60)}, "Presentation name", field_text(&m.name), "Untitled presentation")
			case .Tabs:
				tabs_specimen(m, entry, base + 2, {in_.x, in_.y, in_.width, in_.height})
			case .List:
				names := [?]string{"Introduction", "Market", "Roadmap", "Team"}
				l := controls.list_begin(ui, {cid(entry, base + 2), "overview.list"}, {in_.x, in_.y, in_.width, controls.px(t, t.row_h) * f32(len(names)) + controls.px(t, 8)})
				for n, k in names {
					controls.list_row(ui, &l, {cid(entry, base + 3 + k), "overview.row"}, n, k == m.ov_row)
				}
				controls.list_end(ui, &l)
			}
		}
		y += row_h + gap
	}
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
	controls.panel(ui, id, r)
	controls.label(ui, {id + 1, "pane.label"}, {r.x + controls.px(t, 10), r.y + controls.px(t, 8), max(r.width - controls.px(t, 20), 0), controls.px(t, 22)}, text, .Muted)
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
