#+test
package sdlhost

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:unicode/utf8"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// The command palette and shortcut sheet (#246) over a small editor: an
// outline (key context "outline") and a field (key context "editor"), an
// Edit menu whose Move Up item performs outline.move_up and whose Save item
// claims dagda.save, and an app keymap with a sequence and a conflict.

@(private = "file") PL_ROW_A :: dagda.Object_Id(501)
@(private = "file") PL_ROW_B :: dagda.Object_Id(502)
@(private = "file") PL_FIELD :: dagda.Object_Id(503)
@(private = "file") PL_OUTLINE :: dagda.Object_Id(510)
@(private = "file") PL_MENU_UP :: dagda.Object_Id(601)
@(private = "file") PL_MENU_SAVE :: dagda.Object_Id(602)

@(private = "file")
PL_KEYMAP :: `{"bindings": [
	{"keys": "up", "action": "outline.move_up", "context": "outline"},
	{"keys": "down", "action": "outline.move_down", "context": "outline"},
	{"keys": "primary-k primary-n", "action": "app.find_next"},
	{"keys": "primary-s", "action": "app.publish"},
	{"keys": "tab", "action": "note.add", "context": "outline"}
]}`

@(private = "file")
Pl_Call :: struct {
	name, arg: string,
	origin:    Action_Origin,
	source:    Action_Source,
}

@(private = "file")
Pl_App :: struct {
	text:      string,
	buf:       [64]u8,
	calls:     [dynamic]Pl_Call,
	handled:   int,
	saves:     int,
	reopen:    bool, // on_action reopens the palette with another query
	queries:   [dynamic]string,
	elements:  [4]dagda.Canvas_Element,
	collide:   dagda.Object_Id, // an app button with this id, when set
	collided:  int,             // its activations
	editable:  [1]dagda.Object_Id,
	members:   [2]dagda.Object_Id,
	scopes:    [1]dagda.Focus_Scope,
	contexts:  [2]Key_Context,
	controls:  [1]Action_Control,
	actions:   [7]dagda.Named_Action,
	info:      [5]Palette_Action_Info,
	items:     [2]Menu_Item,
	menus:     [1]Menu,
	shortcuts: [1]Menu_Shortcut,
	modes:     [3]Palette_Mode,
	slides:    [5]Palette_Row,
	shown:     [5]Palette_Row,
}

@(private = "file")
pl_host :: proc(t: ^testing.T, a: ^Pl_App, h: ^Host, user_path := "", palette := true) -> bool {
	a.text = "Title"
	a.editable = {PL_FIELD}
	a.members = {PL_ROW_A, PL_ROW_B}
	a.scopes = {{id = PL_OUTLINE, role = "outline", kind = .Group, members = a.members[:]}}
	a.contexts = {{id = PL_OUTLINE, name = "outline"}, {id = PL_FIELD, name = "editor"}}
	a.controls = {{id = PL_MENU_UP, action = "outline.move_up"}}
	// Named_Action keeps its three positional fields (#246 adds none).
	a.actions = {
		{"outline.move_up", "Move Up", false},
		{"outline.move_down", "Move Down", false},
		{"slide.go", "Go to Slide", false},
		{"app.export", "Export", true},
		{"app.publish", "Publish", false},
		{"app.find_next", "Find Next", false},
		{"note.add", "Add Note", false},
	}
	a.info = {
		{name = "outline.move_down", category = "Outline"},
		{name = "slide.go", category = "Outline"},
		{name = "app.export", category = "File", reason = "Nothing to export"},
		{name = "app.publish", category = "File"},
		{name = "note.add", category = "Outline"},
	}
	a.items = {{{id = PL_MENU_UP, role = "edit.move_up"}, "Move Up", true}, {{id = PL_MENU_SAVE, role = "file.save"}, "Save", true}}
	a.menus = {{"Edit", a.items[:]}}
	a.shortcuts = {{PL_MENU_SAVE, .Save}}
	a.modes = {
		{prefix = ":", label = "Go to slide", action = "slide.go"},
		{prefix = ">", label = "Commands", commands = true},
		// Its one row hands the query itself back as label and arg.
		{prefix = "#", label = "Add a note", action = "note.add"},
	}
	for &s, i in a.slides {
		s = {label = fmt.aprintf("Slide %d", i + 1), arg = fmt.aprintf("%d", i + 1)}
	}
	a.slides[3].disabled, a.slides[3].reason = true, "Hidden"

	h.viewport = {640, 400}
	h.app = App{
		title = "palette", width = 640, height = 400, user_data = a,
		canvas = proc(data: rawptr) -> dagda.Canvas {
			s := (^Pl_App)(data)
			s.elements = {
				{info = {id = PL_ROW_A, role = "outline.row"}, kind = .Button, text = "A", bounds = {20, 300, 160, 30}},
				{info = {id = PL_ROW_B, role = "outline.row"}, kind = .Button, text = "B", bounds = {20, 340, 160, 30}},
				{info = {id = PL_FIELD, role = "editor.field"}, kind = .Label, text = s.text, bounds = {220, 300, 240, 32}},
				{},
			}
			if s.collide == 0 {
				return {size = {640, 400}, elements = s.elements[:3]}
			}
			s.elements[3] = {info = {id = s.collide, role = "app.collider"}, kind = .Button, text = "Collider", bounds = {20, 250, 160, 30}}
			return {size = {640, 400}, elements = s.elements[:]}
		},
		handle = proc(data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
			s := (^Pl_App)(data)
			s.handled += 1
			if id == s.collide {
				s.collided += 1
			}
			if id == PL_MENU_SAVE {
				s.saves += 1
			}
			return true
		},
		text_edit = {
			enabled = true,
			on_commit = proc(data: rawptr, id: dagda.Object_Id, proposed: string) -> bool {
				s := (^Pl_App)(data)
				if len(proposed) > len(s.buf) {
					return false
				}
				copy(s.buf[:], proposed)
				s.text = string(s.buf[:len(proposed)])
				return true
			},
		},
		editable_text_targets = a.editable[:],
		focus_scopes          = a.scopes[:],
		menus                 = a.menus[:],
		menu_shortcuts        = a.shortcuts[:],
		actions               = a.actions[:],
		action_controls       = a.controls[:],
		key_contexts          = a.contexts[:],
		keymap                = PL_KEYMAP,
		user_keymap_path      = user_path,
		on_action = proc(data: rawptr, inv: Action_Invocation) -> bool {
			s := (^Pl_App)(data)
			if s.reopen {
				// Reopening reuses the query buffer: inv.arg must not.
				h := dispatch_host
				_ = palette_open(h, .Commands)
				palette_set_query(h, "#zzzzzzzzzzzz")
			}
			append(&s.calls, Pl_Call{strings.clone(inv.name), strings.clone(inv.arg), inv.origin, inv.source})
			return true
		},
		command_palette = {
			enabled = palette,
			modes   = a.modes[:],
			info    = a.info[:],
			rows    = proc(data: rawptr, mode: Palette_Mode, query: string) -> []Palette_Row {
				s := (^Pl_App)(data)
				append(&s.queries, strings.clone(query))
				if mode.prefix == "#" {
					s.shown[0] = {label = query, arg = query}
					return s.shown[:len(query) > 0 ? 1 : 0]
				}
				n := 0
				for r in s.slides {
					if strings.has_prefix(r.arg, query) {
						s.shown[n] = r
						n += 1
					}
				}
				return s.shown[:n]
			},
		},
	}
	if !font_init(&h.font) {
		testing.expect(t, false, "font_init failed")
		return false
	}
	return host_rebuild_frame(h)
}

@(private = "file")
pl_destroy :: proc(a: ^Pl_App, h: ^Host) {
	palette_destroy(h)
	text_edit_destroy(&h.text_edit)
	delete(h.driver_menu_checks)
	delete(h.driver_menu_tree)
	delete(h.menu_walk_levels)
	delete(h.tooltips)
	delete(h.focus_scopes)
	dagda.frame_destroy(&h.driver_frame)
	dagda.frame_destroy(&h.frame)
	font_destroy(&h.font)
	keymap_state_destroy(&h.keymap)
	for c in a.calls {
		delete(c.name)
		delete(c.arg)
	}
	delete(a.calls)
	for q in a.queries {
		delete(q)
	}
	delete(a.queries)
	for s in a.slides {
		delete(s.label)
		delete(s.arg)
	}
}

@(private = "file")
pl_key :: proc(h: ^Host, k: sdl.Keycode, mod: sdl.Keymod = {}, repeat := false, up := false) {
	ev: sdl.Event
	ev.type = up ? .KEY_UP : .KEY_DOWN
	ev.key.key = k
	ev.key.mod = mod
	ev.key.repeat = repeat
	prev := dispatch_host
	dispatch_host = h
	defer dispatch_host = prev
	rebuild, has_pe, pe := host_dispatch_key_event(h, &ev)
	if has_pe {
		delete(pe.text)
	}
	if rebuild {
		_ = host_rebuild_frame(h)
	}
}

@(private = "file")
pl_text :: proc(h: ^Host, text: string, preedit := false) {
	ev: sdl.Event
	c := strings.clone_to_cstring(text, context.temp_allocator)
	if preedit {
		ev.type = .TEXT_EDITING
		ev.edit.text = c
		ev.edit.start = i32(len(text))
	} else {
		ev.type = .TEXT_INPUT
		ev.text.text = c
	}
	_ = host_dispatch_text_event(h, &ev)
}

@(private = "file")
pl_mouse :: proc(h: ^Host, type: sdl.EventType, x, y: f32) -> bool {
	ev: sdl.Event
	ev.type = type
	ev.button.button = sdl.BUTTON_LEFT
	ev.button.x, ev.button.y = x, y
	ev.button.down = type == .MOUSE_BUTTON_DOWN
	return host_dispatch_mouse_event(h, &ev)
}

@(private = "file")
pl_op :: proc(t: ^testing.T, h: ^Host, line: string) -> (reply: string, applied: bool) {
	req, ok := driver.parse_request(line, context.temp_allocator)
	testing.expect(t, ok, line)
	prev := dispatch_host
	dispatch_host = h
	defer dispatch_host = prev
	return palette_driver_op(h, h.frame, req)
}

@(private = "file")
pl_last :: proc(a: ^Pl_App) -> Pl_Call {
	return len(a.calls) > 0 ? a.calls[len(a.calls) - 1] : {}
}

@(private = "file")
pl_find :: proc(h: ^Host, name: string, kind := Palette_Entry_Kind.Action) -> (e: Palette_Entry, index: int) {
	for x, i in h.cmd_palette.entries {
		if x.kind == kind && x.name == name {
			return x, i
		}
	}
	return {}, -1
}

@(private = "file")
pl_setup :: proc(t: ^testing.T) -> bool {
	return testing.expect(t, sdl.Init({.VIDEO}), "SDL_Init")
}

// The platform's primary modifier (Cmd on macOS, Ctrl elsewhere), as keys
// and as labels: the standard bindings are written "primary-...".
@(private = "file")
pl_open :: proc() -> sdl.Keymod {
	return primary_modifier() | sdl.KMOD_LSHIFT
}

@(private = "file")
PL_P :: "Cmd+" when ODIN_OS == .Darwin else "Ctrl+"
@(private = "file")
PL_ALT :: "Option+" when ODIN_OS == .Darwin else "Alt+"

// pl_entry reads a row without a bounds check failure: a test that failed
// to open the palette must fail, not panic while it holds sdl_test_mu and
// leave every later SDL test waiting on it.
@(private = "file")
pl_entry :: proc(h: ^Host, i: int) -> Palette_Entry {
	if i < 0 || i >= len(h.cmd_palette.entries) {
		return {}
	}
	return h.cmd_palette.entries[i]
}

@(test)
test_command_palette_runs_action_from_field_and_keeps_focus :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !pl_setup(t) { return }
	defer sdl.Quit()
	a: Pl_App
	h: Host
	defer pl_destroy(&a, &h)
	if !testing.expect(t, pl_host(t, &a, &h)) { return }

	_ = host_set_keyboard_focus(&h, PL_FIELD)
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == PL_FIELD)
	caret := h.text_edit.session.caret

	// Primary+Shift+P opens it from inside the field (a standard binding,
	// before the field's keys); the field keeps focus and caret.
	pl_key(&h, sdl.K_P, pl_open())
	testing.expect_value(t, h.cmd_palette.surface, Palette_Surface.Commands)
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == PL_FIELD)

	// Every known action is listed, but not the palette itself; the
	// disabled one is greyed with its reason and the highlight skips it.
	_, self := pl_find(&h, PALETTE_ACTION)
	testing.expect_value(t, self, -1)
	ex, ex_at := pl_find(&h, "app.export")
	testing.expect(t, ex_at >= 0 && !ex.enabled && ex.reason == "Nothing to export")
	sv, sv_at := pl_find(&h, "dagda.save")
	testing.expect(t, sv_at >= 0 && sv.label == "Save")
	sheet, sheet_at := pl_find(&h, KEYMAP_SHEET_ACTION)
	testing.expect(t, sheet_at >= 0 && sheet.keys == PL_P + "/")
	testing.expect(t, h.cmd_palette.highlighted >= 0 && pl_entry(&h, h.cmd_palette.highlighted).enabled)

	// Modal: Tab and arrows never move the app's focus while it is open.
	pl_key(&h, sdl.K_TAB)
	pl_key(&h, sdl.K_TAB, sdl.KMOD_LSHIFT)
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == PL_FIELD)
	testing.expect_value(t, h.cmd_palette.surface, Palette_Surface.Commands)

	// Typing filters, fuzzily, by label or name; it never reaches the field.
	pl_text(&h, "mv dn")
	testing.expect_value(t, palette_query(&h), "mv dn")
	testing.expect(t, len(h.cmd_palette.entries) >= 1 && pl_entry(&h, 0).name == "outline.move_down")
	testing.expect_value(t, a.text, "Title")
	pl_key(&h, sdl.K_BACKSPACE)
	testing.expect_value(t, palette_query(&h), "mv d")

	// Enter runs it through on_action, source .Palette, and closes.
	pl_key(&h, sdl.K_RETURN)
	testing.expect_value(t, h.cmd_palette.surface, Palette_Surface.Closed)
	testing.expect_value(t, len(a.calls), 1)
	c := pl_last(&a)
	testing.expect(t, c.name == "outline.move_down" && c.source == .Palette && c.origin == .Local)
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == PL_FIELD && h.text_edit.session.caret == caret)
	testing.expect_value(t, a.text, "Title")

	// Reopened: the recent action leads, marked recent.
	pl_key(&h, sdl.K_P, pl_open())
	testing.expect(t, pl_entry(&h, 0).name == "outline.move_down" && pl_entry(&h, 0).recent)
	second := pl_entry(&h, 1).name
	pl_key(&h, sdl.K_DOWN)
	pl_key(&h, sdl.K_RETURN)
	testing.expect_value(t, pl_last(&a).name, second)
	pl_key(&h, sdl.K_P, pl_open())
	testing.expect(t, pl_entry(&h, 0).name == second && pl_entry(&h, 1).name == "outline.move_down")

	// A standard action activates its menu item, as its shortcut would.
	saves := a.saves
	pl_text(&h, "save")
	_, at := pl_find(&h, "dagda.save")
	testing.expect(t, at >= 0)
	h.cmd_palette.highlighted = at
	pl_key(&h, sdl.K_RETURN)
	testing.expect_value(t, a.saves, saves + 1)

	// Escape closes without running anything.
	n := len(a.calls)
	pl_key(&h, sdl.K_P, pl_open())
	pl_key(&h, sdl.K_ESCAPE)
	testing.expect_value(t, h.cmd_palette.surface, Palette_Surface.Closed)
	testing.expect_value(t, len(a.calls), n)
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == PL_FIELD)
}

@(test)
test_command_palette_ime_composition_owns_input :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !pl_setup(t) { return }
	defer sdl.Quit()
	a: Pl_App
	h: Host
	defer pl_destroy(&a, &h)
	if !testing.expect(t, pl_host(t, &a, &h)) { return }

	// A field composes: the open binding does not run, and the driver may
	// neither open nor run through it.
	_ = host_set_keyboard_focus(&h, PL_FIELD)
	pl_text(&h, "か", preedit = true)
	testing.expect(t, menu_is_composing(&h))
	pl_key(&h, sdl.K_P, pl_open())
	testing.expect_value(t, h.cmd_palette.surface, Palette_Surface.Closed)
	for line in ([?]string{
		`{"op":"palette-set","surface":"commands"}`,
		`{"op":"palette-set","surface":"keymap","query":"x","run":true}`,
	}) {
		r, applied := pl_op(t, &h, line)
		testing.expectf(t, strings.contains(r, `"error":"Composing"`) && !applied, "%s -> %s", line, r)
		delete(r)
	}
	testing.expect_value(t, h.cmd_palette.surface, Palette_Surface.Closed)
	testing.expect(t, h.text_edit.session.composing)
	// The composition ends (cancelled); now it opens.
	pl_text(&h, "", preedit = true)
	testing.expect(t, !menu_is_composing(&h))
	pl_key(&h, sdl.K_P, pl_open())
	testing.expect_value(t, h.cmd_palette.surface, Palette_Surface.Commands)

	// The search field composes: preedit shows; Enter, Escape and arrows
	// belong to the composition; the driver may neither edit, move, run nor
	// close through it.
	pl_text(&h, "move up")
	pl_text(&h, "すら", preedit = true)
	testing.expect_value(t, string(h.cmd_palette.preedit[:h.cmd_palette.preedit_len]), "すら")
	hi := h.cmd_palette.highlighted
	pl_key(&h, sdl.K_RETURN)
	pl_key(&h, sdl.K_ESCAPE)
	pl_key(&h, sdl.K_DOWN)
	testing.expect_value(t, h.cmd_palette.surface, Palette_Surface.Commands)
	testing.expect_value(t, h.cmd_palette.highlighted, hi)
	for line in ([?]string{
		`{"op":"palette-set","run":true}`,
		`{"op":"palette-set","query":"save"}`,
		`{"op":"palette-set","highlight":0}`,
		`{"op":"palette-set","surface":"closed"}`,
		`{"op":"palette-set","surface":"keymap"}`,
	}) {
		r, applied := pl_op(t, &h, line)
		testing.expectf(t, strings.contains(r, `"error":"Composing"`) && !applied, "%s -> %s", line, r)
		delete(r)
	}
	testing.expect_value(t, len(a.calls), 0)
	testing.expect_value(t, palette_query(&h), "move up")
	// Reading is still allowed, and shows the preedit.
	r, _ := pl_op(t, &h, `{"op":"palette"}`)
	testing.expect(t, strings.contains(r, `"preedit":"すら"`), r)
	delete(r)

	// The commit joins the query; Backspace removes whole characters.
	pl_text(&h, "スライド")
	testing.expect_value(t, h.cmd_palette.preedit_len, 0)
	testing.expect_value(t, palette_query(&h), "move upスライド")
	pl_key(&h, sdl.K_BACKSPACE)
	testing.expect_value(t, palette_query(&h), "move upスライ")
	pl_key(&h, sdl.K_BACKSPACE, sdl.KMOD_LCTRL)
	pl_key(&h, sdl.K_BACKSPACE, sdl.KMOD_LCTRL)
	testing.expect_value(t, palette_query(&h), "")

	// A long multi-byte preedit or query is cut at a character boundary.
	long := strings.repeat("あ", 200, context.temp_allocator) // 600 bytes
	pl_text(&h, long, preedit = true)
	testing.expect(t, h.cmd_palette.preedit_len <= PALETTE_QUERY_MAX && h.cmd_palette.preedit_len % 3 == 0)
	testing.expect(t, utf8.valid_string(string(h.cmd_palette.preedit[:h.cmd_palette.preedit_len])))
	pl_text(&h, long)
	testing.expect(t, utf8.valid_string(palette_query(&h)) && h.cmd_palette.query_len % 3 == 0)
	palette_set_query(&h, long)
	testing.expect(t, utf8.valid_string(palette_query(&h)) && h.cmd_palette.query_len == 255)

	pl_key(&h, sdl.K_ESCAPE)
	testing.expect_value(t, h.cmd_palette.surface, Palette_Surface.Closed)
	testing.expect_value(t, a.text, "Title")
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == PL_FIELD)
}

@(test)
test_command_palette_modes_supply_rows_with_args :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !pl_setup(t) { return }
	defer sdl.Quit()
	a: Pl_App
	h: Host
	defer pl_destroy(&a, &h)
	if !testing.expect(t, pl_host(t, &a, &h)) { return }

	testing.expect(t, palette_open(&h, .Commands))
	pl_text(&h, ":")
	testing.expect_value(t, h.cmd_palette.mode, 0)
	testing.expect_value(t, len(h.cmd_palette.entries), 5)
	testing.expect_value(t, palette_placeholder(&h), "Go to slide")
	pl_text(&h, "4")
	testing.expect(t, len(a.queries) > 0 && a.queries[len(a.queries) - 1] == "4")
	testing.expect_value(t, len(h.cmd_palette.entries), 1)
	e := pl_entry(&h, 0)
	testing.expect(t, e.kind == .Mode && !e.enabled && e.reason == "Hidden")
	testing.expect_value(t, h.cmd_palette.highlighted, -1)
	pl_key(&h, sdl.K_RETURN) // nothing to run
	testing.expect_value(t, len(a.calls), 0)

	pl_key(&h, sdl.K_BACKSPACE)
	pl_text(&h, "3")
	pl_key(&h, sdl.K_RETURN)
	c := pl_last(&a)
	testing.expect(t, c.name == "slide.go" && c.arg == "3" && c.source == .Palette)
	testing.expect_value(t, h.cmd_palette.surface, Palette_Surface.Closed)
	testing.expect_value(t, h.cmd_palette.recent_count, 0) // a mode row is no recent command

	// ">" lists only the commands, filtered by the rest of the query.
	testing.expect(t, palette_open(&h, .Commands))
	pl_text(&h, ">move")
	testing.expect_value(t, h.cmd_palette.mode, 1)
	testing.expect(t, len(h.cmd_palette.entries) == 2 && pl_entry(&h, 0).kind == .Action)
	pl_key(&h, sdl.K_ESCAPE)

	// A mode that hands back the query itself (multi-byte) as its row: the
	// arg survives the palette closing, and on_action reopening it with
	// another query, by key and by driver.
	a.reopen = true
	testing.expect(t, palette_open(&h, .Commands))
	pl_text(&h, "#会議メモ")
	testing.expect(t, len(h.cmd_palette.entries) == 1 && pl_entry(&h, 0).arg == "会議メモ")
	pl_key(&h, sdl.K_RETURN)
	testing.expect(t, pl_last(&a).name == "note.add" && pl_last(&a).arg == "会議メモ", pl_last(&a).arg)
	testing.expect_value(t, palette_query(&h), "#zzzzzzzzzzzz") // reopened by on_action
	_ = palette_close(&h)
	testing.expect(t, palette_open(&h, .Commands))
	palette_set_query(&h, "#ノート")
	r, _ := pl_op(t, &h, `{"op":"palette-set","run":true}`)
	testing.expect(t, strings.contains(r, `"ran":{"action":"note.add","arg":"ノート"}`), r)
	delete(r)
	testing.expect(t, pl_last(&a).arg == "ノート" && pl_last(&a).origin == .Driver)
	a.reopen = false
	_ = palette_close(&h)
}

@(private = "file")
pl_temp_path :: proc(name: string) -> string {
	dir := os.get_env("TMPDIR", context.temp_allocator)
	if len(dir) == 0 {
		when ODIN_OS == .Windows {
			dir = os.get_env("TEMP", context.temp_allocator)
		} else {
			dir = "/tmp"
		}
	}
	return fmt.tprintf("%s/dagda-palette-%d-%s.json", dir, os.get_pid(), name)
}

@(test)
test_keymap_sheet_groups_marks_and_reloads :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !pl_setup(t) { return }
	defer sdl.Quit()
	path := pl_temp_path("sheet")
	_ = os.remove(path)
	defer os.remove(path)
	a: Pl_App
	h: Host
	defer pl_destroy(&a, &h)
	if !testing.expect(t, pl_host(t, &a, &h, path)) { return }

	// Primary+/ opens the sheet; bindings are those of the current focus.
	_ = host_set_keyboard_focus(&h, PL_ROW_A)
	pl_key(&h, sdl.K_SLASH, primary_modifier())
	testing.expect_value(t, h.cmd_palette.surface, Palette_Surface.Keymap)
	up, _ := pl_find(&h, "outline.move_up")
	testing.expect_value(t, up.keys, "Up")
	// Grouped: a category, else the menu holding the action's control (or
	// the item claiming a standard action), else Other; headings first.
	testing.expect_value(t, up.group, "Edit")
	save, _ := pl_find(&h, "dagda.save")
	testing.expect_value(t, save.group, "Edit")
	down, _ := pl_find(&h, "outline.move_down")
	testing.expect_value(t, down.group, "Outline")
	fnext, _ := pl_find(&h, "app.find_next")
	testing.expect_value(t, fnext.group, "Other")
	testing.expect(t, pl_entry(&h, 0).kind == .Group && pl_entry(&h, 0).label == "Edit")
	groups := 0
	for e in h.cmd_palette.entries {
		if e.kind == .Group { groups += 1 }
	}
	testing.expect_value(t, groups, 5) // Edit, Outline, File, Other, Help
	// A sequence is marked.
	testing.expect(t, fnext.chord && fnext.keys == PL_P + "K " + PL_P + "N")
	// The app binds Primary+S to Publish over the standard Save: both are marked.
	pub, _ := pl_find(&h, "app.publish")
	testing.expectf(t, pub.conflict && pub.keys == PL_P + "S" && pub.detail == "also bound to Save", "%v", pub)
	testing.expectf(t, save.conflict && save.keys == "" && save.detail == PL_P + "S runs Publish", "%v", save)
	// Searching matches keys too.
	pl_text(&h, strings.to_lower(PL_P + "k", context.temp_allocator))
	_, fat := pl_find(&h, "app.find_next")
	testing.expect(t, fat >= 0)
	_, uat := pl_find(&h, "outline.move_up")
	testing.expect_value(t, uat, -1)
	testing.expect(t, pl_entry(&h, 0).kind == .Group)
	pl_key(&h, sdl.K_BACKSPACE, sdl.KMOD_LCTRL)

	// The user file reloads live: the open sheet follows it.
	err := os.write_entire_file(path, transmute([]u8)string(`{"bindings": [{"keys": "alt-up", "action": "outline.move_up", "context": "outline"}, {"keys": "up", "action": null, "context": "outline"}]}`))
	testing.expect(t, err == nil)
	testing.expect(t, keymap_poll_user(&h, 0, true))
	testing.expect(t, host_rebuild_frame(&h))
	up, _ = pl_find(&h, "outline.move_up")
	testing.expect_value(t, up.keys, PL_ALT + "Up")

	// The other surface's binding switches to it; its own closes it.
	pl_key(&h, sdl.K_P, pl_open())
	testing.expect_value(t, h.cmd_palette.surface, Palette_Surface.Commands)
	pl_key(&h, sdl.K_P, pl_open())
	testing.expect_value(t, h.cmd_palette.surface, Palette_Surface.Closed)
	testing.expect(t, h.focus.has_focus && h.focus.focused_id == PL_ROW_A)
}

@(test)
test_command_palette_driver_ops :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !pl_setup(t) { return }
	defer sdl.Quit()
	a: Pl_App
	h: Host
	defer pl_destroy(&a, &h)
	if !testing.expect(t, pl_host(t, &a, &h)) { return }

	// Queries are Read; everything that changes the palette is Mutate (an
	// inspect-only token can read it but not open, type or run).
	srv: driver.Server
	testing.expect_value(t, palette_register_ops(&srv, &h), driver.Host_Op_Error.None)
	acc, ok := driver.op_access(&srv, "palette")
	testing.expect(t, ok && acc == .Read)
	acc, ok = driver.op_access(&srv, "palette-set")
	testing.expect(t, ok && acc == .Mutate)

	check :: proc(t: ^testing.T, h: ^Host, line: string, want: string, applied: bool, loc := #caller_location) -> json.Object {
		r, ap := pl_op(t, h, line)
		defer delete(r)
		testing.expectf(t, strings.contains(r, want), "%s -> %s", line, r, loc = loc)
		testing.expect_value(t, ap, applied, loc = loc)
		v, err := json.parse_string(r, allocator = context.temp_allocator)
		testing.expect(t, err == nil, loc = loc)
		obj, _ := v.(json.Object)
		return obj
	}
	_ = check(t, &h, `{"op":"palette"}`, `"surface":"closed"`, false)
	_ = check(t, &h, `{"op":"palette-set","query":"x"}`, `"error":"Palette_Closed"`, false)
	_ = check(t, &h, `{"op":"palette-set","surface":"menu"}`, `"error":"Invalid_Surface"`, false)
	obj := check(t, &h, `{"op":"palette-set","surface":"commands","query":"exp"}`, `"surface":"commands"`, true)
	// Checked assertions only: a failed expectation must not panic here.
	row0 :: proc(obj: json.Object) -> json.Object {
		rows, _ := obj["rows"].(json.Array)
		if len(rows) == 0 {
			return nil
		}
		r, _ := rows[0].(json.Object)
		return r
	}
	str :: proc(o: json.Object, k: string) -> string {
		v, _ := o[k].(json.String)
		return v
	}
	flag :: proc(o: json.Object, k: string) -> (bool, bool) {
		v, ok := o[k].(json.Boolean)
		return v, ok
	}
	first := row0(obj)
	enabled, has_enabled := flag(first, "enabled")
	testing.expect(t, str(first, "action") == "app.export" && has_enabled && !enabled && str(first, "reason") == "Nothing to export")
	_ = check(t, &h, `{"op":"palette-set","run":0}`, `"error":"Row_Disabled"`, false)
	_ = check(t, &h, `{"op":"palette-set","run":99}`, `"error":"No_Row"`, false)
	obj = check(t, &h, `{"op":"palette-set","query":"publ"}`, `"query":"publ"`, true)
	pub := row0(obj)
	conflict, _ := flag(pub, "conflict")
	testing.expect(t, str(pub, "keys") == PL_P + "S" && conflict)
	_ = check(t, &h, `{"op":"palette-set","run":true}`, `"ran":{"action":"app.publish"}`, true)
	c := pl_last(&a)
	testing.expect(t, c.name == "app.publish" && c.origin == .Driver && c.source == .Palette)
	_ = check(t, &h, `{"op":"palette"}`, `"surface":"closed"`, false)
	_ = check(t, &h, `{"op":"palette-set","surface":"commands","query":":2","run":true}`, `"ran":{"action":"slide.go","arg":"2"}`, true)
	testing.expect(t, pl_last(&a).arg == "2")
	obj = check(t, &h, `{"op":"palette-set","surface":"keymap"}`, `"surface":"keymap"`, true)
	testing.expect(t, str(row0(obj), "kind") == "group")
	_ = check(t, &h, `{"op":"palette-set","highlight":0}`, `"error":"Row_Disabled"`, false)
	_ = check(t, &h, `{"op":"palette-set","highlight":1}`, `"highlight":1`, true)
	_ = check(t, &h, `{"op":"palette-set","surface":"closed"}`, `"surface":"closed"`, true)

	// The actions listing and perform know the two host actions.
	r, _ := keymap_driver_op(&h, h.frame, driver.Request{op = "actions"})
	testing.expect(t, strings.contains(r, `"name":"dagda.show_palette","label":"Command Palette","enabled":true`), r)
	testing.expect(t, strings.contains(r, fmt.tprintf(`"keys":"%sShift+P"`, PL_P)), r)
	delete(r)
}

@(test)
test_command_palette_off_by_default :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !pl_setup(t) { return }
	defer sdl.Quit()
	a: Pl_App
	h: Host
	defer pl_destroy(&a, &h)
	if !testing.expect(t, pl_host(t, &a, &h, palette = false)) { return }
	pl_key(&h, sdl.K_P, pl_open())
	pl_key(&h, sdl.K_SLASH, primary_modifier())
	testing.expect_value(t, h.cmd_palette.surface, Palette_Surface.Closed)
	testing.expect(t, !palette_open(&h, .Commands))
	testing.expect_value(t, keymap_resolve_action(&h, PALETTE_ACTION).kind, Keymap_Action_Kind.Unknown)
	r, _ := pl_op(t, &h, `{"op":"palette-set","surface":"commands"}`)
	testing.expect(t, strings.contains(r, `"Palette_Disabled"`), r)
	delete(r)
	r, _ = keymap_driver_op(&h, h.frame, driver.Request{op = "actions"})
	testing.expect(t, !strings.contains(r, "dagda.show_palette"), r)
	delete(r)
}

@(private = "file")
pl_row_key :: proc(h: ^Host, name: string) -> A11y_Key {
	e, _ := pl_find(h, name)
	return {e.uid, .Palette_Row}
}

@(test)
test_command_palette_accessibility_model :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !pl_setup(t) { return }
	defer sdl.Quit()
	a: Pl_App
	h: Host
	defer pl_destroy(&a, &h)
	if !testing.expect(t, pl_host(t, &a, &h)) { return }
	m: A11y_Model
	defer a11y_model_destroy(&m)
	_ = a11y_model_update(&h, &m)

	testing.expect(t, palette_open(&h, .Commands))
	pl_text(&h, "go")
	changes := a11y_model_update(&h, &m)
	testing.expect(t, .Structure in changes && .Focus in changes)
	container := a11y_model_find(&m, {PALETTE_A11Y_ID, .Palette})
	field := a11y_model_find(&m, {PALETTE_A11Y_ID, .Palette_Field})
	testing.expect(t, container != nil && container.name == "Command Palette" && container.role == .Menu)
	testing.expect(t, field != nil && field.role == .Text_Field && field.value == "go")
	hi := h.cmd_palette.highlighted
	hk := A11y_Key{pl_entry(&h, hi).uid, .Palette_Row}
	row := a11y_model_find(&m, hk)
	testing.expect(t, row != nil && row.name == pl_entry(&h, hi).label && .Focused in row.states)
	testing.expect(t, m.has_focus && m.focus == hk)
	// Identities are distinct and none is a position.
	for e, i in h.cmd_palette.entries {
		testing.expect(t, e.uid != 0 && e.uid != dagda.Object_Id(0xFFFF_FFFF_0000_0010 + u64(i)))
		for f in h.cmd_palette.entries[:i] {
			testing.expect(t, f.uid != e.uid)
		}
	}

	// A disabled row is exposed as disabled, its reason as its value.
	pl_key(&h, sdl.K_BACKSPACE, sdl.KMOD_LCTRL)
	pl_text(&h, "export")
	_ = a11y_model_update(&h, &m)
	exn := a11y_model_find(&m, pl_row_key(&h, "app.export"))
	if testing.expect(t, exn != nil && .Disabled in exn.states && exn.value == "Nothing to export") {
		a11y_apply_request(&h, {kind = .Press, key = exn.key}, exn)
	}
	testing.expect_value(t, len(a.calls), 0)

	// Modal: an assistive focus or press on an app element is refused.
	row_a := a11y_model_find(&m, {PL_ROW_A, .Element})
	if testing.expect(t, row_a != nil) {
		a11y_apply_request(&h, {kind = .Focus, key = row_a.key}, row_a)
		a11y_apply_request(&h, {kind = .Press, key = row_a.key}, row_a)
	}
	testing.expect(t, !h.focus.has_focus || h.focus.focused_id != PL_ROW_A)
	testing.expect_value(t, h.cmd_palette.surface, Palette_Surface.Commands)
	testing.expect_value(t, a.handled, 0)

	// An assistive press on a row runs it, as Enter does.
	pl_key(&h, sdl.K_BACKSPACE, sdl.KMOD_LCTRL)
	pl_text(&h, "move up")
	_ = a11y_model_update(&h, &m)
	n := a11y_model_find(&m, pl_row_key(&h, "outline.move_up"))
	if testing.expect(t, n != nil) {
		a11y_apply_request(&h, {kind = .Press, key = n.key}, n)
	}
	testing.expect(t, pl_last(&a).name == "outline.move_up" && pl_last(&a).source == .Palette)
	_ = a11y_model_update(&h, &m)
	testing.expect(t, a11y_model_find(&m, {PALETTE_A11Y_ID, .Palette}) == nil)
}

// A press queued against one list and drained after the query changed
// reaches the same row wherever it moved, or nothing when it went away;
// never whichever row now sits where it was. Both drains are covered: the
// model resynced before the drain (macOS a11y_poll), and a stale one.
@(test)
test_command_palette_queued_press_follows_identity :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !pl_setup(t) { return }
	defer sdl.Quit()
	a: Pl_App
	h: Host
	defer pl_destroy(&a, &h)
	if !testing.expect(t, pl_host(t, &a, &h)) { return }
	m: A11y_Model
	defer a11y_model_destroy(&m)

	for resync in ([?]bool{true, false}) {
		// Queued: a press on Move Down, the second row for "move" (no recents).
		h.cmd_palette.recent_count = 0
		testing.expect(t, palette_open(&h, .Commands))
		pl_text(&h, "move")
		_ = a11y_model_update(&h, &m)
		down, at := pl_find(&h, "outline.move_down")
		testing.expect(t, at >= 0)
		queued := A11y_Request{kind = .Press, key = {down.uid, .Palette_Row}}
		// The query changes: Move Down is gone, and another row is where
		// it was (and at every index it could have been named by).
		pl_text(&h, " up")
		_, gone := pl_find(&h, "outline.move_down")
		testing.expect_value(t, gone, -1)
		if resync {
			_ = a11y_model_update(&h, &m)
		}
		n := len(a.calls)
		a11y_apply_request(&h, queued, a11y_model_find(&m, queued.key))
		testing.expectf(t, len(a.calls) == n, "resync=%v: ran %v", resync, pl_last(&a))
		testing.expect_value(t, h.cmd_palette.surface, Palette_Surface.Commands)

		// Queued again, then the list reorders: Move Down comes back first.
		pl_key(&h, sdl.K_BACKSPACE, sdl.KMOD_LCTRL)
		pl_text(&h, "move")
		_ = a11y_model_update(&h, &m)
		down, at = pl_find(&h, "outline.move_down")
		queued.key = {down.uid, .Palette_Row}
		pl_key(&h, sdl.K_BACKSPACE, sdl.KMOD_LCTRL)
		pl_text(&h, "dn")
		_, now := pl_find(&h, "outline.move_down")
		testing.expect(t, now >= 0 && now != at)
		if resync {
			_ = a11y_model_update(&h, &m)
		}
		a11y_apply_request(&h, queued, a11y_model_find(&m, queued.key))
		testing.expectf(t, len(a.calls) == n + 1 && pl_last(&a).name == "outline.move_down", "resync=%v: %v", resync, pl_last(&a))
		testing.expect_value(t, h.cmd_palette.surface, Palette_Surface.Closed)

		// Drained after the palette closed: gone, nothing runs.
		_ = a11y_model_update(&h, &m)
		a11y_apply_request(&h, queued, a11y_model_find(&m, queued.key))
		testing.expect_value(t, len(a.calls), n + 1)
	}

	// Assistive focus on a row moves the highlight to that row, by identity.
	testing.expect(t, palette_open(&h, .Commands))
	_ = a11y_model_update(&h, &m)
	key := pl_row_key(&h, "app.publish")
	if nd := a11y_model_find(&m, key); testing.expect(t, nd != nil) {
		a11y_apply_request(&h, {kind = .Focus, key = key}, nd)
	}
	testing.expect_value(t, pl_entry(&h, h.cmd_palette.highlighted).name, "app.publish")
	_ = a11y_model_update(&h, &m)
	testing.expect(t, m.has_focus && m.focus == key)
	_ = palette_close(&h)
}

// An app control whose id is any palette id (the old row band, the palette's
// own id, a live row's uid) is still the app's: refused while the palette is
// open, and never taken for a palette row.
@(test)
test_command_palette_app_id_collision_is_not_a_row :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !pl_setup(t) { return }
	defer sdl.Quit()
	a: Pl_App
	h: Host
	defer pl_destroy(&a, &h)
	if !testing.expect(t, pl_host(t, &a, &h)) { return }
	m: A11y_Model
	defer a11y_model_destroy(&m)

	testing.expect(t, palette_open(&h, .Commands))
	uid := pl_entry(&h, h.cmd_palette.highlighted).uid
	for id in ([?]dagda.Object_Id{dagda.Object_Id(0xFFFF_FFFF_0000_0010), PALETTE_A11Y_ID, uid}) {
		a.collide = id
		testing.expect(t, host_rebuild_frame(&h))
		_ = a11y_model_update(&h, &m)
		app := a11y_model_find(&m, {id, .Element})
		if !testing.expectf(t, app != nil && app.driver_role == "app.collider", "%x", u64(id)) {
			continue
		}
		n := len(a.calls)
		for kind in ([?]A11y_Request_Kind{.Press, .Focus}) {
			a11y_apply_request(&h, {kind = kind, key = app.key}, app)
		}
		testing.expectf(t, len(a.calls) == n && a.collided == 0, "%x ran %v", u64(id), pl_last(&a))
		testing.expect_value(t, h.cmd_palette.surface, Palette_Surface.Commands)
		testing.expect(t, !h.focus.has_focus || h.focus.focused_id != id)
	}

	// Closed, the same control is the app's own and activates.
	_ = palette_close(&h)
	testing.expect(t, host_rebuild_frame(&h))
	_ = a11y_model_update(&h, &m)
	if app := a11y_model_find(&m, {uid, .Element}); testing.expect(t, app != nil) {
		a11y_apply_request(&h, {kind = .Press, key = app.key}, app)
	}
	testing.expect_value(t, a.collided, 1)
}

@(private = "file")
pl_pixel :: proc(r: ^sdl.Renderer, x, y: i32) -> [4]u8 {
	rect := sdl.Rect{x, y, 1, 1}
	surf := sdl.RenderReadPixels(r, &rect)
	if surf == nil {
		return {}
	}
	defer sdl.DestroySurface(surf)
	c: [4]u8
	_ = sdl.ReadSurfacePixel(surf, 0, 0, &c[0], &c[1], &c[2], &c[3])
	return c
}

@(private = "file")
pl_rgb :: proc(c: sdl.Color) -> [4]u8 {
	return {c.r, c.g, c.b, 255}
}

@(test)
test_command_palette_pixels_pointer_and_themes :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !pl_setup(t) { return }
	defer sdl.Quit()
	a: Pl_App
	h: Host
	defer pl_destroy(&a, &h)
	defer {
		if h.renderer != nil { sdl.DestroyRenderer(h.renderer) }
		if h.window != nil { sdl.DestroyWindow(h.window) }
	}
	if !testing.expect(t, sdl.CreateWindowAndRenderer("palette", 640, 400, {.HIDDEN}, &h.window, &h.renderer)) {
		return
	}
	if !testing.expect(t, pl_host(t, &a, &h)) { return }
	h.viewport = {640, 400}

	testing.expect(t, palette_open(&h, .Commands))
	host_draw(&h)
	ch := host_chrome(&h)
	panel := palette_rect(&h)
	field := palette_field_rect(&h)
	hi := h.cmd_palette.highlighted
	row := palette_row_rect(&h, hi)
	// Panel, field and highlighted row in the chrome's colours, where no
	// text is drawn.
	testing.expect_value(t, pl_pixel(h.renderer, i32(panel.x + 3), i32(panel.y + panel.height - 3)), pl_rgb(ch.popup))
	testing.expect_value(t, pl_pixel(h.renderer, i32(field.x + field.width - 4), i32(field.y + field.height * 0.5)), pl_rgb(ch.field_bg))
	testing.expect_value(t, pl_pixel(h.renderer, i32(row.x + row.width * 0.6), i32(row.y + 3)), pl_rgb(ch.highlight))
	// The window behind is dimmed by the scrim.
	behind := pl_pixel(h.renderer, 2, 398)
	testing.expect(t, int(behind[0]) + int(behind[1]) + int(behind[2]) < 3 * 40)

	// Light appearance: the chrome's light colours.
	h.appearance.initialized = true
	h.appearance.current = dagda.appearance_default()
	h.appearance.current.color_scheme = .Light
	light := host_chrome(&h)
	testing.expect(t, light.popup != ch.popup)
	host_draw(&h)
	testing.expect_value(t, pl_pixel(h.renderer, i32(panel.x + 3), i32(panel.y + panel.height - 3)), pl_rgb(light.popup))
	testing.expect_value(t, pl_pixel(h.renderer, i32(row.x + row.width * 0.6), i32(row.y + 3)), pl_rgb(light.highlight))

	// Pointer: under the palette nothing is a hover target; hovering a row
	// highlights it, a press runs it, and its release is swallowed.
	hv, _ := hover_target(&h, {100, 315})
	testing.expect(t, !hv.has_target)
	target := hi + 1
	for target < len(h.cmd_palette.entries) && !pl_entry(&h, target).enabled {
		target += 1
	}
	tr := palette_row_rect(&h, target)
	ev: sdl.Event
	ev.type = .MOUSE_MOTION
	ev.motion.x, ev.motion.y = tr.x + 20, tr.y + 10
	_ = host_dispatch_mouse_event(&h, &ev)
	testing.expect_value(t, h.cmd_palette.highlighted, target)
	want := pl_entry(&h, target).name
	handled := a.handled
	_ = pl_mouse(&h, .MOUSE_BUTTON_DOWN, tr.x + 20, tr.y + 10)
	testing.expect_value(t, pl_last(&a).name, want)
	testing.expect_value(t, h.cmd_palette.surface, Palette_Surface.Closed)
	testing.expect(t, pl_mouse(&h, .MOUSE_BUTTON_UP, tr.x + 20, tr.y + 10))

	// A press outside closes it; nothing under it is pressed.
	testing.expect(t, palette_open(&h, .Keymap))
	n := len(a.calls)
	outside := dagda.Point{630, 395}
	testing.expect(t, !dagda.contains(palette_rect(&h), outside))
	_ = pl_mouse(&h, .MOUSE_BUTTON_DOWN, outside.x, outside.y)
	_ = pl_mouse(&h, .MOUSE_BUTTON_UP, outside.x, outside.y)
	testing.expect_value(t, h.cmd_palette.surface, Palette_Surface.Closed)
	testing.expect_value(t, len(a.calls), n)
	testing.expect_value(t, a.handled, handled)
	testing.expect(t, !h.focus.has_focus || h.focus.focused_id != PL_ROW_A)
}

// The command palette (#246) beside KeyTip hints (#245) and scoped Tab
// bindings (#251): while the palette or its IME search owns input, neither
// Alt-tap, Ctrl+F2 nor the driver's hint-type can bring up or drive the hint
// layer behind it, and a scoped Tab binding does not run. Opening the
// palette, by key or by driver, while hints are up ends them, and they stay
// ended when it closes.
@(test)
test_command_palette_owns_input_over_keytips_and_scoped_keys :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !pl_setup(t) { return }
	defer sdl.Quit()
	a: Pl_App
	h: Host
	defer pl_destroy(&a, &h)
	if !testing.expect(t, pl_host(t, &a, &h)) { return }
	srv: driver.Server
	testing.expect_value(t, palette_register_ops(&srv, &h), driver.Host_Op_Error.None)
	testing.expect_value(t, keytips_register_driver_ops(&srv, &h), driver.Host_Op_Error.None)
	op :: proc(srv: ^driver.Server, h: ^Host, line: string) -> string {
		prev := dispatch_host
		dispatch_host = h
		defer dispatch_host = prev
		r, _ := driver.server_dispatch_line(srv, host_driver_frame(h)^, nil, nil, {}, false, line)
		out := strings.clone(r, context.temp_allocator)
		delete(r)
		return out
	}
	_ = host_set_keyboard_focus(&h, PL_ROW_A) // a slide: no text field

	for mac in ([?]bool{false, true}) {
		h.keytips.platform_override = mac ? .MacOS : .Linux_Windows
		hint_key :: proc(h: ^Host, mac: bool) {
			if mac {
				pl_key(h, sdl.K_F2, sdl.KMOD_LCTRL)
			} else {
				pl_key(h, sdl.K_LALT)
				pl_key(h, sdl.K_LALT, up = true)
			}
		}
		// Precondition: on the slide, the hint key brings hints up.
		hint_key(&h, mac)
		testing.expectf(t, h.keytips.active, "mac=%v: hints did not open", mac)
		_ = keytips_leave(&h)

		// The palette open, and then with a live composition in its search:
		// no hint layer by key or driver; Tab is the palette's.
		testing.expect(t, palette_open(&h, .Commands))
		for composing in ([?]bool{false, true}) {
			if composing {
				pl_text(&h, "すら", preedit = true)
			}
			hint_key(&h, mac)
			testing.expectf(t, !h.keytips.active, "mac=%v composing=%v: hint key opened hints", mac, composing)
			r := op(&srv, &h, `{"op":"hint-type","open":true}`)
			testing.expectf(t, strings.contains(r, `"ok":false`) && !h.keytips.active, "mac=%v composing=%v: %s", mac, composing, r)
			r = op(&srv, &h, `{"op":"hint-type","open":true,"keys":"e"}`)
			testing.expectf(t, strings.contains(r, `"ok":false`) && !h.keytips.active && !menu_is_open(&h.menu), "%s", r)
			r = op(&srv, &h, `{"op":"hints"}`)
			testing.expectf(t, strings.contains(r, `"active":false`), "%s", r)
			n := len(a.calls)
			pl_key(&h, sdl.K_TAB)
			testing.expect_value(t, len(a.calls), n)
			testing.expect_value(t, h.cmd_palette.surface, Palette_Surface.Commands)
		}
		pl_text(&h, "", preedit = true)
		_ = palette_close(&h)

		// Closed, the scoped Tab binding is live again on the slide.
		n := len(a.calls)
		pl_key(&h, sdl.K_TAB)
		testing.expect(t, len(a.calls) == n + 1 && pl_last(&a).name == "note.add" && pl_last(&a).source == .Key)

		// Hints up, then the palette's own key: hints end, the palette opens.
		_ = host_set_keyboard_focus(&h, PL_ROW_A)
		hint_key(&h, mac)
		testing.expect(t, h.keytips.active)
		pl_key(&h, sdl.K_P, pl_open())
		testing.expectf(t, !h.keytips.active && h.cmd_palette.surface == .Commands, "mac=%v: key", mac)
		pl_key(&h, sdl.K_ESCAPE)
		testing.expect(t, !h.keytips.active && h.cmd_palette.surface == .Closed)
		// Primary+/ opens the sheet from hints the same way.
		hint_key(&h, mac)
		pl_key(&h, sdl.K_SLASH, primary_modifier())
		testing.expect(t, !h.keytips.active && h.cmd_palette.surface == .Keymap)
		_ = palette_close(&h)

		// Hints up, then the driver opens the palette: hints end too.
		hint_key(&h, mac)
		testing.expect(t, h.keytips.active)
		r := op(&srv, &h, `{"op":"palette-set","surface":"commands"}`)
		testing.expectf(t, strings.contains(r, `"surface":"commands"`) && !h.keytips.active, "%s", r)
		_ = palette_close(&h)
		_ = host_rebuild_frame(&h)
		testing.expect(t, !h.keytips.active)
	}
}
