// The control gallery (#151): one entry per control and variant of
// dagda/controls, browsable by hand, by keyboard and through the driver, and
// captured headlessly per entry:
//
//   build/controls-gallery                               browse
//   build/controls-gallery --entry slider/stepped --theme dark --scale 1.5 \
//       --size 800x560 --snap out.png --tree out.json   one capture
//   build/controls-gallery --list                        entry names
//   build/controls-gallery --entry skins/live --skin bevelled   a skin (#314)
//
// The gallery's own chrome (toolbar, entry list) is built from the same
// controls. Every element has a fixed ID: chrome below 100, entry rows
// 1000 + entry, and entry content 10000 + 100 * entry + n.
package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/controls"
import "dagda:dagda/sdlhost"

Entry :: struct {
	name: string,
	note: string,
}

ENTRIES :: [?]Entry{
	{"button/standard", "A neutral push button."},
	{"button/primary", "The default action: accent face."},
	{"button/danger", "A destructive action."},
	{"button/quiet", "No face until hovered, for inline and toolbar actions."},
	{"toolbar/commands", "Commands and toggle items with a separator."},
	{"list/flat", "Selectable rows. Up/Down move the selection."},
	{"list/outline", "Nested rows with disclosure toggles."},
	{"tabs/basic", "A tab strip and its panel. Left/Right switch tabs."},
	{"checkbox/states", "Off, on and mixed."},
	{"switch/basic", "An on/off switch with a leading label."},
	{"slider/continuous", "0 to 100. Arrows, Page Up/Down, Home/End, or drag."},
	{"slider/stepped", "0 to 10 in steps of 2."},
	{"split/horizontal", "Two panes and a draggable, focusable divider."},
	{"split/vertical", "Panes stacked top and bottom."},
	{"dialog/confirm", "A modal dialog with default and cancel buttons."},
	{"text-input/basic", "A labelled field with placeholder text."},
	{"text-input/error", "A field whose value fails validation."},
	{"skins/live", "Skins from token sets alone (#314). Pick one: every control restyles."},
}

ENTRY_COUNT :: len(ENTRIES)

// For each outline node, which expanded[] slot its disclosure drives (-1: a leaf).
OUTLINE_SLOTS :: [?]int{0, -1, -1, 1, 2, 3, -1}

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
PREVIEW :: dagda.Object_Id(25)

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

model_init :: proc(m: ^Model) {
	m.scale = 1
	m.follow_system = true
	m.flat_selected = cid(entry_index("list/flat"), 2)
	m.outline_selected = cid(entry_index("list/outline"), 1)
	m.expanded = {true, false, true, false}
	m.checks = {.Off, .On, .Mixed}
	m.switch_on = true
	m.continuous = 40
	m.stepped = 6
	m.split_h = 0.35
	m.split_v = 0.5
	m.dialog_open = true
	field_set(&m.email, "not-an-email")
	validate_email(m)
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
		{info = {PREV, "gallery.previous"}, text = "Previous"},
		{info = {NEXT, "gallery.next"}, text = "Next"},
		{separator = true},
		{info = {THEME_LIGHT, "gallery.theme.light"}, text = "Light", toggle = !m.follow_system && m.scheme == .Light},
		{info = {THEME_DARK, "gallery.theme.dark"}, text = "Dark", toggle = !m.follow_system && m.scheme == .Dark},
		{info = {THEME_SYSTEM, "gallery.theme.system"}, text = "System", toggle = m.follow_system},
		{separator = true},
		{info = {SCALE_100, "gallery.scale.100"}, text = "100%", toggle = m.scale == 1},
		{info = {SCALE_150, "gallery.scale.150"}, text = "150%", toggle = m.scale == 1.5},
		{info = {SCALE_200, "gallery.scale.200"}, text = "200%", toggle = m.scale == 2},
	}
	bar_h := wrapped_toolbar(ui, TOOLBAR, "gallery.toolbar", {0, 0, size.width, 0}, chrome[:])

	body := dagda.Rect{p, bar_h + p, size.width - 2 * p, size.height - bar_h - 2 * p}
	// Narrow windows drop the entry list; Previous/Next still browse.
	side_w := controls.px(t, 220)
	if size.width >= side_w + controls.px(t, 420) {
		list := controls.list_begin(ui, {SIDEBAR, "gallery.entries"}, {body.x, body.y, side_w, body.height})
		for e, i in entries {
			controls.list_row(ui, &list, {row_id(i), "gallery.entry"}, e.name, i == m.entry)
		}
		controls.list_end(ui, &list)
		body.x += side_w + p
		body.width -= side_w + p
	}

	e := entries[m.entry]
	controls.label(ui, {TITLE, "gallery.entry.title"}, {body.x, body.y, body.width, controls.px(t, 28)}, e.name, .Title)
	controls.label(ui, {NOTE, "gallery.entry.note"}, {body.x, body.y + controls.px(t, 28), body.width, controls.px(t, 22)}, e.note, .Muted)
	status_h := controls.px(t, 22)
	stage := dagda.Rect{body.x, body.y + controls.px(t, 60), body.width, body.height - controls.px(t, 60) - status_h - controls.px(t, 8)}
	theme(m, m.scale)
	build_entry(m, m.entry, stage)
	theme(m, 1)
	controls.label(ui, {STATUS, "gallery.status"}, {body.x, body.y + body.height - status_h, body.width, status_h}, m.status, .Small)
	return controls.ui_end(ui)
}

build_entry :: proc(m: ^Model, entry: int, r: dagda.Rect) {
	ui := &m.ui
	t := ui.tokens
	h := controls.px(t, t.control_h)
	g := controls.px(t, t.gap)
	w := min(r.width, controls.px(t, 360))
	name := entry_name(entry)
	switch name {
	case "button/standard":
		controls.button(ui, {cid(entry, 1), "gallery.button"}, {r.x, r.y, controls.px(t, 120), h}, "Save")
	case "button/primary":
		controls.button(ui, {cid(entry, 1), "gallery.button"}, {r.x, r.y, controls.px(t, 120), h}, "Continue", .Primary)
	case "button/danger":
		controls.button(ui, {cid(entry, 1), "gallery.button"}, {r.x, r.y, controls.px(t, 140), h}, "Delete Slide", .Danger)
	case "button/quiet":
		controls.button(ui, {cid(entry, 1), "gallery.button"}, {r.x, r.y, controls.px(t, 120), h}, "Show more", .Quiet)
	case "toolbar/commands":
		items := [?]Bar_Item{
			{info = {cid(entry, 2), "format.undo"}, text = "Undo"},
			{info = {cid(entry, 3), "format.redo"}, text = "Redo"},
			{separator = true},
			{info = {cid(entry, 4), "format.bold"}, text = "Bold", toggle = m.bold},
			{info = {cid(entry, 5), "format.italic"}, text = "Italic", toggle = m.italic},
			{separator = true},
			{info = {cid(entry, 6), "view.grid"}, text = "Grid", toggle = m.grid},
		}
		wrapped_toolbar(ui, cid(entry, 1), "gallery.format-bar", {r.x, r.y, min(r.width, controls.px(t, 460)), 0}, items[:])
	case "list/flat":
		names := [?]string{"Introduction", "Market", "Roadmap", "Team", "Questions"}
		l := controls.list_begin(ui, {cid(entry, 0), "gallery.slides"}, {r.x, r.y, w, controls.px(t, t.row_h) * f32(len(names)) + controls.px(t, 8)})
		for n, i in names {
			id := cid(entry, i + 1)
			controls.list_row(ui, &l, {id, "slide.row"}, n, id == m.flat_selected)
		}
		controls.list_end(ui, &l)
	case "list/outline":
		Node :: struct { text: string, depth, parent: int }
		nodes := [?]Node{{"Chapter 1", 0, -1}, {"Opening", 1, 0}, {"Inciting event", 1, 0}, {"Chapter 2", 0, -1}, {"Chapter 3", 0, -1}, {"Climax", 1, 4}, {"Aftermath", 2, 5}}
		parent_slot := OUTLINE_SLOTS
		visible := 0
		for n, i in nodes {
			if outline_visible(m, nodes[:], parent_slot[:], i) { visible += 1 }
			_ = n
		}
		l := controls.list_begin(ui, {cid(entry, 0), "gallery.outline"}, {r.x, r.y, w, controls.px(t, t.row_h) * f32(visible) + controls.px(t, 8)}, outline = true)
		for n, i in nodes {
			if !outline_visible(m, nodes[:], parent_slot[:], i) { continue }
			d := controls.Disclosure.None
			if parent_slot[i] >= 0 {
				d = m.expanded[parent_slot[i]] ? .Expanded : .Collapsed
			}
			id := cid(entry, i + 1)
			controls.list_row(ui, &l, {id, "outline.row"}, n.text, id == m.outline_selected, n.depth, d)
		}
		controls.list_end(ui, &l)
	case "tabs/basic":
		items := [?]controls.Tab{{{cid(entry, 1), "tab"}, "General"}, {{cid(entry, 2), "tab"}, "Layout"}, {{cid(entry, 3), "tab"}, "Advanced"}}
		panel := controls.tabs(ui, {cid(entry, 0), "gallery.tabs"}, {r.x, r.y, min(r.width, controls.px(t, 480)), min(r.height, controls.px(t, 200))}, items[:], m.tab)
		texts := [?]string{"General settings live here.", "Layout settings live here.", "Advanced settings live here."}
		controls.label(ui, {cid(entry, 10), "tab.content"}, {panel.x, panel.y, panel.width, controls.px(t, 24)}, texts[clamp(m.tab, 0, 2)])
	case "checkbox/states":
		labels := [?]string{"Show slide numbers", "Snap to grid", "Select all slides"}
		for lbl, i in labels {
			controls.checkbox(ui, {cid(entry, i + 1), "gallery.checkbox"}, {r.x, r.y + f32(i) * (h + g / 2), w, h}, lbl, m.checks[i])
		}
	case "switch/basic":
		controls.toggle_switch(ui, {cid(entry, 1), "gallery.switch"}, {r.x, r.y, w, h}, "Autosave", m.switch_on)
	case "slider/continuous":
		controls.slider(ui, {cid(entry, 1), "gallery.slider"}, {r.x, r.y, w, h}, m.continuous, 0, 100)
	case "slider/stepped":
		controls.slider(ui, {cid(entry, 1), "gallery.slider"}, {r.x, r.y, w, h}, m.stepped, 0, 10, 2)
	case "split/horizontal", "split/vertical":
		vertical := name == "split/vertical"
		area := dagda.Rect{r.x, r.y, min(r.width, controls.px(t, 520)), min(r.height, controls.px(t, 240))}
		a, b := controls.split(ui, {cid(entry, 1), "gallery.divider"}, area, vertical ? m.split_v : m.split_h, vertical)
		pane(ui, cid(entry, 2), a, vertical ? "Top" : "Navigator")
		pane(ui, cid(entry, 4), b, vertical ? "Bottom" : "Editor")
	case "dialog/confirm":
		controls.button(ui, {cid(entry, 1), "gallery.open-dialog"}, {r.x, r.y, controls.px(t, 150), h}, "Delete slide…")
		if m.dialog_open {
			d := controls.dialog_begin(ui, {cid(entry, 2), "dialog.delete"}, "Delete this slide?", {420, 200})
			controls.label(ui, {cid(entry, 3), "dialog.message"}, {d.body.x, d.body.y, d.body.width, controls.px(t, 24)}, "The slide and its notes are removed.", .Muted)
			controls.dialog_button(ui, &d, {cid(entry, 4), "dialog.confirm"}, "Delete", is_default = true, variant = .Danger)
			controls.dialog_button(ui, &d, {cid(entry, 5), "dialog.cancel"}, "Cancel", is_cancel = true)
			controls.dialog_end(ui, &d)
		}
	case "text-input/basic":
		controls.text_input(ui, {cid(entry, 1), "field.name"}, {r.x, r.y, w, controls.px(t, 92)}, "Presentation name", field_text(&m.name), "Untitled presentation")
	case "text-input/error":
		controls.text_input(ui, {cid(entry, 1), "field.email"}, {r.x, r.y, w, controls.px(t, 92)}, "Email", field_text(&m.email), "name@example.com", m.email_error)
	case "skins/live":
		build_skins(m, entry, r)
	}
}

Bar_Item :: struct {
	info:      dagda.Object_Info,
	text:      string,
	toggle:    Maybe(bool),
	separator: bool,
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
	width_of :: proc(t: controls.Tokens, it: Bar_Item) -> f32 {
		return it.separator ? controls.px(t, 9) : controls.toolbar_measure(t, it.text) + controls.px(t, 4)
	}
	for i := 0; i < len(items); i += 1 {
		it := items[i]
		w := width_of(t, it)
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
				x += width_of(t, items[j])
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
			controls.toolbar_button(ui, &tb, it.info, it.text, it.toggle)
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
		m.entry = (m.entry + ENTRY_COUNT - 1) % ENTRY_COUNT
		set_status(m, "Showing %s", entry_name(m.entry))
		return true
	case NEXT:
		m.entry = (m.entry + 1) % ENTRY_COUNT
		set_status(m, "Showing %s", entry_name(m.entry))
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
		m.entry = int(id - row_id(0))
		set_status(m, "Showing %s", entry_name(m.entry))
		return true
	}
	if entry_name(m.entry) == "skins/live" && skin_pick(m, m.entry, id) {
		return true
	}
	ev, ok := controls.activate(&m.ui, id)
	if !ok {
		return false
	}
	return apply_event(m, ev)
}

apply_event :: proc(m: ^Model, ev: controls.Event) -> bool {
	entry := m.entry
	name := entry_name(entry)
	switch ev.kind {
	case .None:
		return false
	case .Pressed:
		if name == "dialog/confirm" && ev.item == cid(entry, 1) {
			m.dialog_open = true
			set_status(m, "Dialog opened")
		} else if name == "dialog/confirm" && ev.item == cid(entry, 4) {
			m.dialog_open = false
			set_status(m, "Deleted")
		} else {
			set_status(m, "Pressed %d", u64(ev.item))
		}
	case .Toggled:
		switch name {
		case "toolbar/commands":
			switch ev.item {
			case cid(entry, 4): m.bold = ev.checked
			case cid(entry, 5): m.italic = ev.checked
			case cid(entry, 6): m.grid = ev.checked
			}
		case "checkbox/states":
			i := int(ev.item - cid(entry, 1))
			m.checks[i] = ev.checked ? .On : .Off
		case "switch/basic":
			m.switch_on = ev.checked
		case "skins/live":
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
			// Arrowing through the entry list shows each entry in turn.
			m.entry = int(ev.item - row_id(0))
			set_status(m, "Showing %s", entry_name(m.entry))
			return true
		}
		if name == "list/flat" {
			m.flat_selected = ev.item
		} else {
			m.outline_selected = ev.item
		}
		set_status(m, "Selected %d", u64(ev.item))
	case .Row_Expanded:
		slots := OUTLINE_SLOTS
		i := int(ev.item - cid(entry, 1))
		if i >= 0 && i < len(slots) && slots[i] >= 0 {
			m.expanded[slots[i]] = ev.checked
		}
		set_status(m, "%s %d", ev.checked ? "Expanded" : "Collapsed", u64(ev.item))
	case .Value_Changed:
		switch name {
		case "slider/continuous": m.continuous = ev.value
		case "slider/stepped":    m.stepped = ev.value
		case "split/horizontal":  m.split_h = ev.value
		case "split/vertical":    m.split_v = ev.value
		case "skins/live":        m.skin_slider = ev.value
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

// on_focus_change makes selection follow keyboard focus in tab strips and
// lists (the host moves focus on their arrow keys).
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
	case "text-input/basic":
		field_set(&m.name, text)
		set_status(m, "Name is %q", field_text(&m.name))
	case "text-input/error":
		field_set(&m.email, text)
		validate_email(m)
		set_status(m, len(m.email_error) > 0 ? "Email invalid" : "Email valid")
	case "skins/live":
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
				fmt.println(e.name)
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
		m.entry = entry_index("text-input/basic")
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
