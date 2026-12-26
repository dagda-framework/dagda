// slide-inspector: a presentation editor's slide inspector, built from the
// controls package and the host's colour pickers, dropdowns, tooltips,
// gradients and advertised edits.
//
//   build/slide-inspector                         edit the deck
//   build/slide-inspector --theme dark --snap out.png --tree out.json
//
// Left: one thumbnail per slide, drawn from the same model as the canvas, so
// a change shows in both at once. Up/Down move the selection, Alt+Up and
// Alt+Down move the selected slide. Centre: the selected slide. Right: the
// inspector, in three tabs (Slide, Text, Shape) of collapsible groups, with
// dependent controls: gradient options only for a gradient background, the
// shadow blur only with a shadow, the duration disabled for no transition,
// the border colour disabled at width 0 and the corner radius for an ellipse.
//
// An agent reaches every control through the driver: dropdown options and
// colour swatches by invoke, toggles, segments, tabs, group headers and
// thumbnails by invoke, and slider values, any colour and the title text by
// the advertised edits set_value, set_color and set_text.
//
// stdout: READY, then one line per change: CHANGE <role> <value> <origin>.
package main

import "core:fmt"
import "core:os"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/controls"
import "dagda:dagda/sdlhost"

SLIDE_COUNT :: 6

// Chrome IDs (1..99).
TOOLBAR :: dagda.Object_Id(1)
MOVE_UP :: dagda.Object_Id(2)
MOVE_DOWN :: dagda.Object_Id(3)
DECK_TITLE :: dagda.Object_Id(4)
THEME_SEG :: dagda.Object_Id(5)
THEME_LIGHT :: dagda.Object_Id(6)
THEME_DARK :: dagda.Object_Id(7)
THEME_SYSTEM :: dagda.Object_Id(8)
STRIP :: dagda.Object_Id(10)
STRIP_SCROLL :: dagda.Object_Id(11)
THUMBS :: dagda.Object_Id(12)
STRIP_EDGE :: dagda.Object_Id(13)
STAGE :: dagda.Object_Id(20)
STAGE_FRAME :: dagda.Object_Id(21)
INSPECTOR :: dagda.Object_Id(30)
INSPECTOR_EDGE :: dagda.Object_Id(31)
INSPECTOR_HEAD :: dagda.Object_Id(32)
INSPECTOR_SUB :: dagda.Object_Id(33)
TABS :: dagda.Object_Id(34)
TAB_SLIDE :: dagda.Object_Id(35)
TAB_TEXT :: dagda.Object_Id(36)
TAB_SHAPE :: dagda.Object_Id(37)
INSPECTOR_SCROLL :: dagda.Object_Id(38)
SECTIONS :: dagda.Object_Id(39)
STATUS_BAR :: dagda.Object_Id(40)
STATUS_EDGE :: dagda.Object_Id(41)
STATUS :: dagda.Object_Id(42)
STATUS_RIGHT :: dagda.Object_Id(43)
INSPECTOR_GROUP :: dagda.Object_Id(44) // the focus scope of the inspector's controls

// Collapsible groups: headers are GROUP0 + group.
Group :: enum u8 {
	Layout,
	Background,
	Transition,
	Title,
	Body,
	Fill,
	Border,
	Corners,
	Effects,
}
GROUP0 :: dagda.Object_Id(200)
GROUP_NAMES := [Group]string{
	.Layout = "Layout", .Background = "Background", .Transition = "Transition",
	.Title = "Title", .Body = "Body", .Fill = "Fill", .Border = "Border",
	.Corners = "Corners", .Effects = "Effects",
}
GROUP_ROLES := [Group]string{
	.Layout = "group.slide.layout", .Background = "group.slide.background", .Transition = "group.slide.transition",
	.Title = "group.text.title", .Body = "group.text.body", .Fill = "group.shape.fill", .Border = "group.shape.border",
	.Corners = "group.shape.corners", .Effects = "group.shape.effects",
}

// Dropdown options: one per enum value (the value is the identity).
LAYOUT_OPT0 :: dagda.Object_Id(400)
TRANSITION_OPT0 :: dagda.Object_Id(410)
FONT_OPT0 :: dagda.Object_Id(420)

// A row's caption is CAPTION0 + its control's ID.
CAPTION0 :: dagda.Object_Id(3000)

// The canvas slide, and each thumbnail: thumb_id(uid) is the row, + n its parts.
CANVAS0 :: dagda.Object_Id(6000)
thumb_id :: proc(uid: int) -> dagda.Object_Id {
	return dagda.Object_Id(10000 + 100 * uid)
}

Model :: struct {
	ui:            controls.Ui,
	slides:        [SLIDE_COUNT]Slide, // in deck order
	selected:      int,                // index into slides
	tab:           int,
	open:          [Group]bool,
	scheme:        controls.Scheme,
	follow_system: bool,
	// What an open colour picker is previewing, per PICKERS entry.
	preview:       [len(PICKERS)]Maybe(dagda.Color),
	rev:           dagda.Revision, // one revision for the whole document
	via:           Maybe(sdlhost.Action_Origin),

	// Host tables, refreshed in every build (borrowed by the App).
	swatches:    [len(PICKERS)][len(PALETTE)]dagda.Color_Swatch,
	pickers:     [len(PICKERS)]dagda.Color_Picker,
	dropdowns:   [3]dagda.Dropdown,
	layout_opts: [len(Layout)]dagda.Dropdown_Option,
	trans_opts:  [len(Transition)]dagda.Dropdown_Option,
	font_opts:   [len(Font)]dagda.Dropdown_Option,
	tooltips:    [len(SLIDERS) + len(PICKERS) + 4]dagda.Tooltip,
	gradients:   [SLIDE_COUNT + 2]dagda.Element_Gradient,
	stops:       [SLIDE_COUNT + 2][2]dagda.Gradient_Stop,
	n_gradients: int,
	edits:       [len(SLIDERS) + len(PICKERS) + 1]dagda.Advertised_Edit,
	fonts:       [2]sdlhost.Font_Family,
	n_fonts:     int,

	// The inspector's standalone controls, as one Group focus scope.
	group_members: [48]dagda.Object_Id,
	n_members:     int,

	hex_bufs:   [len(PICKERS)][9]u8,
	num_bufs:   [SLIDE_COUNT][4]u8,
	status_buf: [160]u8,
	right_buf:  [96]u8,
	sub_buf:    [128]u8,
}

current :: proc(m: ^Model) -> ^Slide {
	return &m.slides[m.selected]
}

say :: proc(format: string, args: ..any) {
	fmt.printf(format, ..args)
	fmt.println()
	_ = os.flush(os.stdout)
}

// origin is where the change being made came from. The host reports it only
// inside handle, on_color and on_dropdown; on_key, on_pointer and
// on_focus_change are always the person, and an advertised edit always a
// driver, so those callbacks say so themselves (m.via).
origin :: proc(m: ^Model) -> sdlhost.Action_Origin {
	if v, ok := m.via.?; ok {
		return v
	}
	return sdlhost.current_action_origin()
}

changed :: proc(m: ^Model, role: string, value: any) {
	m.rev += 1
	say("CHANGE %s %v %v", role, value, origin(m))
}

// --- the one place each kind of change happens ------------------------------------

select_slide :: proc(m: ^Model, index: int) -> bool {
	if index < 0 || index >= SLIDE_COUNT || index == m.selected {
		return false
	}
	m.selected = index
	m.preview = {}
	changed(m, "slide.selected", m.slides[index].uid)
	return true
}

move_slide :: proc(m: ^Model, delta: int) -> bool {
	to := m.selected + delta
	if to < 0 || to >= SLIDE_COUNT {
		return false
	}
	m.slides[m.selected], m.slides[to] = m.slides[to], m.slides[m.selected]
	m.selected = to
	changed(m, "slide.order", to + 1)
	return true
}

set_slider :: proc(m: ^Model, id: dagda.Object_Id, v: f32) -> bool {
	s := current(m)
	spec, ok := slider_spec(id)
	if !ok || !control_enabled(s, id) {
		return false
	}
	p := slider_value(s, id)
	nv := snap_value(v, spec.lo, spec.hi, spec.step)
	if p^ == nv {
		return false
	}
	p^ = nv
	changed(m, spec.role, nv)
	return true
}

set_color :: proc(m: ^Model, id: dagda.Object_Id, c: dagda.Color) -> bool {
	s := current(m)
	i := picker_index(id)
	if i < 0 || !control_enabled(s, id) {
		return false
	}
	m.preview[i] = nil
	p := picker_value(s, id)
	opaque := dagda.Color{c.r, c.g, c.b, 255}
	p^ = opaque
	buf: [9]u8
	changed(m, PICKERS[i].role, hex_of(buf[:], opaque))
	return true
}

set_title :: proc(m: ^Model, text: string) -> bool {
	s := current(m)
	t := strings.trim_space(text)
	if len(t) == 0 || t == slide_title(s) {
		return false
	}
	slide_set_title(s, t)
	changed(m, "text.title.text", slide_title(s))
	return true
}

// choose handles every enumerated choice: dropdown options, segments, toggles.
choose :: proc(m: ^Model, id: dagda.Object_Id, on := false) -> bool {
	s := current(m)
	switch {
	case id >= LAYOUT_OPT0 && id < LAYOUT_OPT0 + len(Layout):
		v := Layout(id - LAYOUT_OPT0)
		if s.layout == v { return false }
		s.layout = v
		changed(m, "slide.layout", LAYOUT_NAMES[v])
	case id >= TRANSITION_OPT0 && id < TRANSITION_OPT0 + len(Transition):
		v := Transition(id - TRANSITION_OPT0)
		if s.transition == v { return false }
		s.transition = v
		changed(m, "slide.transition", TRANSITION_NAMES[v])
	case id >= FONT_OPT0 && id < FONT_OPT0 + len(Font):
		v := Font(id - FONT_OPT0)
		if s.font == v { return false }
		s.font = v
		changed(m, "text.font", FONT_NAMES[v])
	case id == BG_SOLID || id == BG_GRADIENT:
		v: Background = id == BG_SOLID ? .Solid : .Gradient
		if s.background == v { return false }
		s.background = v
		m.preview = {}
		changed(m, "slide.background.kind", v)
	case id == ALIGN_LEFT || id == ALIGN_CENTER || id == ALIGN_RIGHT:
		v := Align(id - ALIGN_LEFT)
		if s.align == v { return false }
		s.align = v
		changed(m, "text.align", v)
	case id == SHAPE_RECT || id == SHAPE_ELLIPSE:
		v: Shape_Kind = id == SHAPE_RECT ? .Rectangle : .Ellipse
		if s.shape_kind == v { return false }
		s.shape_kind = v
		changed(m, "shape.kind", v)
	case id == BOLD:
		if s.bold == on { return false }
		s.bold = on
		changed(m, "text.title.bold", on)
	case id == SHADOW:
		if s.shadow == on { return false }
		s.shadow = on
		changed(m, "shape.shadow", on)
	case:
		return false
	}
	return true
}

// --- input --------------------------------------------------------------------

apply_event :: proc(m: ^Model, ev: controls.Event) -> bool {
	switch ev.kind {
	case .None, .Dismissed:
		return false
	case .Pressed:
		switch ev.item {
		case MOVE_UP:   return move_slide(m, -1)
		case MOVE_DOWN: return move_slide(m, 1)
		}
		return false
	case .Toggled:
		return choose(m, ev.item, ev.checked)
	case .Tab_Selected:
		switch ev.control {
		case TABS:
			if m.tab == ev.index { return false }
			m.tab = ev.index
			return true
		case THEME_SEG:
			return set_theme_choice(m, ev.item)
		}
		return choose(m, ev.item)
	case .Row_Selected:
		if ev.control == THUMBS {
			for s, i in m.slides {
				if thumb_id(s.uid) == ev.item {
					return select_slide(m, i)
				}
			}
		}
		return false
	case .Row_Expanded:
		for g in Group {
			if ev.item == GROUP0 + dagda.Object_Id(g) {
				m.open[g] = ev.checked
				return true
			}
		}
		return false
	case .Value_Changed:
		return set_slider(m, ev.item, ev.value)
	}
	return false
}

set_theme_choice :: proc(m: ^Model, id: dagda.Object_Id) -> bool {
	switch id {
	case THEME_LIGHT: m.scheme, m.follow_system = .Light, false
	case THEME_DARK:  m.scheme, m.follow_system = .Dark, false
	case THEME_SYSTEM: m.follow_system = true
	case: return false
	}
	return true
}

handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	m := (^Model)(user_data)
	ev, ok := controls.activate(&m.ui, id)
	if !ok {
		return false
	}
	return apply_event(m, ev)
}

on_key :: proc(user_data: rawptr, key: sdlhost.Key, mods: sdlhost.Key_Mods, repeat: bool) -> bool {
	m := (^Model)(user_data)
	m.via = .Local
	defer m.via = nil
	focused := sdlhost.current_focused_button()
	// Alt+Up / Alt+Down on a thumbnail move the slide (focus follows it: the
	// row's ID is the slide's, not its position's).
	if mods == {.Alt} && (key == .Up || key == .Down) && focused.focused && focused.id == thumb_id(current(m).uid) {
		return move_slide(m, key == .Up ? -1 : 1)
	}
	ev, ok := controls.key(&m.ui, key, mods, focused)
	if !ok {
		return false
	}
	return apply_event(m, ev)
}

on_focus_change :: proc(user_data: rawptr, change: sdlhost.Focus_Change) -> bool {
	m := (^Model)(user_data)
	m.via = .Local
	defer m.via = nil
	ev, ok := controls.focus_changed(&m.ui, change)
	if !ok {
		return false
	}
	return apply_event(m, ev)
}

on_pointer :: proc(user_data: rawptr, ev: sdlhost.Pointer_Event) -> bool {
	m := (^Model)(user_data)
	m.via = .Local
	defer m.via = nil
	// A disabled slider keeps its hit record; its model state decides.
	if ev.has_target && slider_value(current(m), ev.target_id) != nil && !control_enabled(current(m), ev.target_id) {
		return false
	}
	out, ok := controls.pointer(&m.ui, ev)
	if !ok {
		return false
	}
	return apply_event(m, out)
}

on_dropdown :: proc(user_data: rawptr, choice: sdlhost.Dropdown_Choice) -> sdlhost.Dropdown_Result {
	m := (^Model)(user_data)
	if choice.kind != .Option {
		return .Refused
	}
	if choice.dropdown_id == TRANSITION || choice.dropdown_id == LAYOUT || choice.dropdown_id == FONT {
		_ = choose(m, choice.option_id)
		return .Accepted
	}
	return .Refused
}

on_color :: proc(user_data: rawptr, ev: sdlhost.Color_Event) -> sdlhost.Color_Result {
	m := (^Model)(user_data)
	i := picker_index(ev.picker_id)
	if i < 0 {
		return .Refused
	}
	switch ev.kind {
	case .Preview:
		m.preview[i] = ev.color
	case .Commit:
		c, ok := ev.color.?
		if !ok || !set_color(m, ev.picker_id, c) {
			m.preview[i] = nil
		}
	case .Cancel:
		m.preview[i] = nil
	}
	return .Accepted
}

on_commit :: proc(user_data: rawptr, id: dagda.Object_Id, text: string) -> bool {
	m := (^Model)(user_data)
	if id != TITLE_TEXT {
		return false
	}
	// The field commits on every keystroke; the title follows it.
	slide_set_title(current(m), text)
	m.rev += 1
	return true
}

// Advertised edits: what an agent uses for what has no driver action of its
// own (a slider value, a colour off the palette, typed text).
edit_handle :: proc(user_data: rawptr, target: dagda.Action_Target, edit: string, arg: dagda.Edit_Argument) -> dagda.Edit_Result {
	m := (^Model)(user_data)
	m.via = .Driver
	defer m.via = nil
	if target.base_revision != m.rev {
		return .Stale_Revision
	}
	s := current(m)
	switch edit {
	case "set_value":
		spec, ok := slider_spec(target.id)
		if !ok { return .Unknown_Object }
		v, num := parse_number(arg.text)
		if !num || v < spec.lo - 0.0001 || v > spec.hi + 0.0001 || !control_enabled(s, target.id) {
			return .Not_Handled
		}
		if !set_slider(m, target.id, v) && slider_value(s, target.id)^ != snap_value(v, spec.lo, spec.hi, spec.step) {
			return .Not_Handled
		}
		return .Applied
	case "set_color":
		if picker_index(target.id) < 0 { return .Unknown_Object }
		c, ok := dagda.color_parse_hex(strings.trim_space(arg.text))
		if !ok || !control_enabled(s, target.id) {
			return .Not_Handled
		}
		_ = set_color(m, target.id, c)
		return .Applied
	case "set_text":
		if target.id != TITLE_TEXT { return .Unknown_Object }
		if len(strings.trim_space(arg.text)) == 0 {
			return .Not_Handled
		}
		_ = set_title(m, arg.text)
		return .Applied
	}
	return .Unknown_Edit
}

edit_revision :: proc(user_data: rawptr, id: dagda.Object_Id) -> (dagda.Revision, bool) {
	m := (^Model)(user_data)
	for e in m.edits {
		if e.object_id == id {
			return m.rev, true
		}
	}
	return 0, false
}

on_ready :: proc(user_data: rawptr, h: sdlhost.Rebuild_Handle) {
	say("READY")
}

// --- startup --------------------------------------------------------------------

SERIF_PATHS :: [?][2]string{
	{"/usr/share/fonts/liberation/LiberationSerif-Regular.ttf", "/usr/share/fonts/liberation/LiberationSerif-Bold.ttf"},
	{"/usr/share/fonts/truetype/liberation/LiberationSerif-Regular.ttf", "/usr/share/fonts/truetype/liberation/LiberationSerif-Bold.ttf"},
	{"/usr/share/fonts/TTF/DejaVuSerif.ttf", "/usr/share/fonts/TTF/DejaVuSerif-Bold.ttf"},
	{"/usr/share/fonts/truetype/dejavu/DejaVuSerif.ttf", "/usr/share/fonts/truetype/dejavu/DejaVuSerif-Bold.ttf"},
	{"/System/Library/Fonts/Supplemental/Georgia.ttf", "/System/Library/Fonts/Supplemental/Georgia Bold.ttf"},
	{"C:/Windows/Fonts/georgia.ttf", "C:/Windows/Fonts/georgiab.ttf"},
}

MONO_PATHS :: [?][2]string{
	{"/usr/share/fonts/liberation/LiberationMono-Regular.ttf", "/usr/share/fonts/liberation/LiberationMono-Bold.ttf"},
	{"/usr/share/fonts/truetype/liberation/LiberationMono-Regular.ttf", "/usr/share/fonts/truetype/liberation/LiberationMono-Bold.ttf"},
	{"/usr/share/fonts/TTF/DejaVuSansMono.ttf", "/usr/share/fonts/TTF/DejaVuSansMono-Bold.ttf"},
	{"/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf", "/usr/share/fonts/truetype/dejavu/DejaVuSansMono-Bold.ttf"},
	{"/System/Library/Fonts/Menlo.ttc", ""},
	{"C:/Windows/Fonts/consola.ttf", "C:/Windows/Fonts/consolab.ttf"},
}

register_fonts :: proc(m: ^Model) {
	add :: proc(m: ^Model, name: string, paths: [][2]string) {
		for p in paths {
			if os.exists(p[0]) {
				bold := len(p[1]) > 0 && os.exists(p[1]) ? p[1] : ""
				m.fonts[m.n_fonts] = {name = name, regular = p[0], bold = bold}
				m.n_fonts += 1
				return
			}
		}
	}
	serif := SERIF_PATHS
	mono := MONO_PATHS
	add(m, FONT_FAMILIES[.Serif], serif[:])
	add(m, FONT_FAMILIES[.Mono], mono[:])
}

main :: proc() {
	m := new(Model)
	deck_init(m)
	m.follow_system = true
	m.open = {.Layout = true, .Background = true, .Transition = true, .Title = true, .Body = true, .Fill = true, .Border = true, .Corners = true, .Effects = true}

	host_args := make([dynamic]string)
	args := os.args[1:]
	for i := 0; i < len(args); i += 1 {
		a := args[i]
		switch {
		case a == "--theme" && i + 1 < len(args):
			i += 1
			switch args[i] {
			case "light": m.scheme, m.follow_system = .Light, false
			case "dark":  m.scheme, m.follow_system = .Dark, false
			case:
				fmt.eprintln("slide-inspector: --theme is light or dark")
				os.exit(2)
			}
		case a == "--tab" && i + 1 < len(args):
			i += 1
			switch args[i] {
			case "slide": m.tab = 0
			case "text":  m.tab = 1
			case "shape": m.tab = 2
			}
		case a == "--slide" && i + 1 < len(args):
			i += 1
			n := 0
			for ch in args[i] {
				if ch >= '0' && ch <= '9' { n = n * 10 + int(ch - '0') }
			}
			m.selected = clamp(n - 1, 0, SLIDE_COUNT - 1)
		case:
			append(&host_args, a)
		}
	}
	opts, ok := sdlhost.parse_cli_args(host_args[:])
	if !ok {
		fmt.eprintln("usage: slide-inspector [--theme light|dark] [--tab slide|text|shape] [--slide N] [host options]")
		os.exit(2)
	}
	if !controls.ui_init(&m.ui, m.scheme) {
		fmt.eprintln("slide-inspector: out of memory")
		os.exit(1)
	}
	register_fonts(m)

	// Every edit an agent can make that has no driver action of its own.
	n := 0
	for s in SLIDERS {
		m.edits[n] = {object_id = s.id, edit = "set_value", argument = .Text}
		n += 1
	}
	for p in PICKERS {
		m.edits[n] = {object_id = p.id, edit = "set_color", argument = .Text}
		n += 1
	}
	m.edits[n] = {object_id = TITLE_TEXT, edit = "set_text", argument = .Text}

	app := sdlhost.App{
		title           = "Slide Inspector",
		width           = 1280,
		height          = 800,
		user_data       = m,
		canvas          = canvas,
		handle          = handle,
		on_key          = on_key,
		on_pointer      = on_pointer,
		on_focus_change = on_focus_change,
		on_ready        = on_ready,
		text_edit       = {on_commit = on_commit},
		dropdowns       = m.dropdowns[:],
		on_dropdown     = on_dropdown,
		color_pickers   = m.pickers[:],
		on_color        = on_color,
		tooltips        = m.tooltips[:],
		gradients       = m.gradients[:],
		font_families   = m.fonts[:m.n_fonts],
		edits           = {edits = m.edits[:], handler = edit_handle, user_data = m, revision_of = edit_revision},
	}
	controls.attach(&m.ui, &app)
	os.exit(sdlhost.run(app, opts))
}

