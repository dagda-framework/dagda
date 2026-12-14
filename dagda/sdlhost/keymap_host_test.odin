#+test
package sdlhost

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// The #178 example in miniature: an outline (a #179 Group scope of row
// buttons, key context "outline") and an editable field (key context
// "editor") in one window, with a menu whose Move Up item performs
// outline.move_up.

@(private = "file")
KM_ROW_A :: dagda.Object_Id(201)
@(private = "file")
KM_ROW_B :: dagda.Object_Id(202)
@(private = "file")
KM_FIELD :: dagda.Object_Id(203)
@(private = "file")
KM_TOOL :: dagda.Object_Id(204)
@(private = "file")
KM_OUTLINE :: dagda.Object_Id(300)
@(private = "file")
KM_MENU_UP :: dagda.Object_Id(401)
@(private = "file")
KM_MENU_SAVE :: dagda.Object_Id(402)

@(private = "file")
KM_APP_KEYMAP :: `{"bindings": [
	{"keys": "up", "action": "outline.move_up", "context": "outline"},
	{"keys": "down", "action": "outline.move_down", "context": "outline"},
	{"keys": "ctrl-k ctrl-s", "action": "app.show_keymap"},
	{"keys": "ctrl-k", "action": "editor.kill_line", "context": "editor"},
	{"keys": "ctrl-k ctrl-c", "action": "editor.comment", "context": "editor"},
	{"keys": "f6", "action": "app.disabled"},
	{"keys": "ctrl-1", "action": "slide.go", "arg": "1"}
]}`

@(private = "file")
Km_Call :: struct {
	name:    string,
	arg:     string,
	origin:  Action_Origin,
	source:  Action_Source,
	control: dagda.Object_Id,
	repeat:  bool,
}

@(private = "file")
Km_State :: struct {
	selected:    int,
	text:        string,
	buf:         [64]u8,
	calls:       [dynamic]Km_Call,
	keys:        int,
	saves:       int,
	save_origin: Action_Origin,
	handled:     int, // every App.handle call
	statuses:    int,
	bad_status:  int,
	last_error:  int,
	elements:    [4]dagda.Canvas_Element,
	editable:    [1]dagda.Object_Id,
	members:     [2]dagda.Object_Id,
	scopes:      [1]dagda.Focus_Scope,
	contexts:    [2]Key_Context,
	controls:    [2]Action_Control,
	actions:     [7]dagda.Named_Action,
	items:       [2]Menu_Item,
	menus:       [1]Menu,
	shortcuts:   [1]Menu_Shortcut,
	tooltips:    [1]dagda.Tooltip,
}

@(private = "file")
km_host :: proc(t: ^testing.T, st: ^Km_State, h: ^Host, user_path: string = "") -> bool {
	st.text = "Title"
	st.editable = {KM_FIELD}
	st.members = {KM_ROW_A, KM_ROW_B}
	st.scopes = {{id = KM_OUTLINE, role = "outline", kind = .Group, members = st.members[:]}}
	st.contexts = {{id = KM_OUTLINE, name = "outline"}, {id = KM_FIELD, name = "editor"}}
	st.controls = {{id = KM_MENU_UP, action = "outline.move_up"}, {id = KM_TOOL, action = "slide.go", arg = "1"}}
	st.actions = {
		{name = "outline.move_up", label = "Move Up"},
		{name = "outline.move_down", label = "Move Down"},
		{name = "app.show_keymap", label = "Keyboard Shortcuts"},
		{name = "editor.kill_line", label = "Kill Line"},
		{name = "editor.comment", label = "Comment"},
		{name = "app.disabled", label = "Disabled", disabled = true},
		{name = "slide.go", label = "Go to Slide"},
	}
	st.items = {{{id = KM_MENU_UP, role = "outline.move_up"}, "Move Up", true}, {{id = KM_MENU_SAVE, role = "file.save"}, "Save", true}}
	st.menus = {{"Outline", st.items[:]}}
	st.shortcuts = {{KM_MENU_SAVE, .Save}}
	st.tooltips = {{id = KM_TOOL, text = "First slide"}}

	h.viewport = {640, 400}
	h.app = App{
		title            = "keymap",
		width            = 640,
		height           = 400,
		user_data        = st,
		canvas           = proc(data: rawptr) -> dagda.Canvas {
			s := (^Km_State)(data)
			s.elements = {
				{info = {id = KM_ROW_A, role = "outline.row"}, kind = .Button, text = "A", bounds = {20, 40, 160, 30}},
				{info = {id = KM_ROW_B, role = "outline.row"}, kind = .Button, text = "B", bounds = {20, 80, 160, 30}},
				{info = {id = KM_FIELD, role = "editor.field"}, kind = .Label, text = s.text, bounds = {220, 40, 240, 32}},
				{info = {id = KM_TOOL, role = "toolbar.first"}, kind = .Button, text = "1", bounds = {500, 40, 40, 30}},
			}
			return {size = {640, 400}, elements = s.elements[:]}
		},
		handle           = proc(data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
			s := (^Km_State)(data)
			s.handled += 1
			if id == KM_MENU_SAVE && action == .Activate {
				s.saves += 1
				s.save_origin = dispatch_action_origin
				return true
			}
			return false
		},
		text_edit        = {
			enabled = true,
			on_commit = proc(data: rawptr, id: dagda.Object_Id, proposed: string) -> bool {
				s := (^Km_State)(data)
				if len(proposed) > len(s.buf) {
					return false
				}
				copy(s.buf[:], proposed)
				s.text = string(s.buf[:len(proposed)])
				return true
			},
		},
		editable_text_targets = st.editable[:],
		focus_scopes     = st.scopes[:],
		menus            = st.menus[:],
		menu_shortcuts   = st.shortcuts[:],
		tooltips         = st.tooltips[:],
		actions          = st.actions[:],
		action_controls  = st.controls[:],
		key_contexts     = st.contexts[:],
		keymap           = KM_APP_KEYMAP,
		user_keymap_path = user_path,
		on_action        = proc(data: rawptr, inv: Action_Invocation) -> bool {
			s := (^Km_State)(data)
			append(&s.calls, Km_Call{inv.name, inv.arg, inv.origin, inv.source, inv.control, inv.repeat})
			switch inv.name {
			case "outline.move_up":
				s.selected -= 1
			case "outline.move_down":
				s.selected += 1
			}
			return true
		},
		on_key           = proc(data: rawptr, key: Key, mods: Key_Mods, repeat: bool) -> bool {
			(^Km_State)(data).keys += 1
			return false
		},
		on_keymap_status = proc(data: rawptr, status: Keymap_Status) {
			s := (^Km_State)(data)
			s.statuses += 1
			if !status.ok {
				s.bad_status += 1
				s.last_error = status.error.binding
			}
		},
	}
	if !font_init(&h.font) {
		testing.expect(t, false, "font_init failed")
		return false
	}
	return host_rebuild_frame(h)
}

@(private = "file")
km_destroy :: proc(st: ^Km_State, h: ^Host) {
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
	delete(st.calls)
}

@(private = "file")
km_key :: proc(h: ^Host, k: sdl.Keycode, mod: sdl.Keymod = {}, repeat := false) -> bool {
	ev: sdl.Event
	ev.type = .KEY_DOWN
	ev.key.key = k
	ev.key.mod = mod
	ev.key.repeat = repeat
	rebuild, has_pe, pe := host_dispatch_key_event(h, &ev)
	if has_pe {
		delete(pe.text)
	}
	if rebuild {
		_ = host_rebuild_frame(h)
	}
	return rebuild
}

@(private = "file")
km_focus_row :: proc(h: ^Host, id: dagda.Object_Id) {
	_ = host_set_keyboard_focus(h, id)
}

@(private = "file")
km_focus_field :: proc(h: ^Host) {
	_ = host_set_keyboard_focus(h, KM_FIELD)
}

@(private = "file")
km_last :: proc(st: ^Km_State) -> Km_Call {
	if len(st.calls) == 0 {
		return {}
	}
	return st.calls[len(st.calls) - 1]
}

@(private = "file")
km_write :: proc(t: ^testing.T, path, data: string) {
	err := os.write_entire_file(path, transmute([]u8)data)
	testing.expectf(t, err == nil, "write %s: %v", path, err)
}

@(private = "file")
km_temp_path :: proc(name: string) -> string {
	dir := os.get_env("TMPDIR", context.temp_allocator)
	if len(dir) == 0 {
		when ODIN_OS == .Windows {
			dir = os.get_env("TEMP", context.temp_allocator)
		} else {
			dir = "/tmp"
		}
	}
	return fmt.tprintf("%s/dagda-keymap-%d-%s.json", dir, os.get_pid(), name)
}

@(test)
test_keymap_contexts_follow_focus_path_and_field_keeps_arrows :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		testing.expect(t, false, "SDL_Init failed")
		return
	}
	defer sdl.Quit()
	st: Km_State
	h: Host
	defer km_destroy(&st, &h)
	if !testing.expect(t, km_host(t, &st, &h)) {
		return
	}

	// Nothing focused: no context, so Up reaches on_key.
	km_key(&h, sdl.K_UP)
	testing.expect_value(t, len(st.calls), 0)
	testing.expect_value(t, st.keys, 1)

	// A row in the outline scope has focus: Up/Down are outline actions,
	// and on_key no longer sees them.
	km_focus_row(&h, KM_ROW_B)
	path, focused := host_focus_path(&h)
	testing.expect(t, focused && path.count == 2 && path.entries[1].id == KM_OUTLINE)
	km_key(&h, sdl.K_UP)
	testing.expect_value(t, km_last(&st).name, "outline.move_up")
	testing.expect_value(t, km_last(&st).source, Action_Source.Key)
	testing.expect_value(t, km_last(&st).origin, Action_Origin.Local)
	km_key(&h, sdl.K_DOWN)
	testing.expect_value(t, km_last(&st).name, "outline.move_down")
	testing.expect_value(t, st.keys, 1)
	testing.expect_value(t, st.selected, 0)

	// Holding Down repeats the command.
	km_key(&h, sdl.K_DOWN, {}, true)
	testing.expect(t, km_last(&st).repeat)
	testing.expect_value(t, st.selected, 1)

	// The menu row for Move Up shows its active binding; Save keeps its
	// standard shortcut, now through the dagda.save action.
	testing.expect_value(t, menu_item_shortcut_label(&h, KM_MENU_UP), "Up")
	when ODIN_OS == .Darwin {
		testing.expect_value(t, menu_item_shortcut_label(&h, KM_MENU_SAVE), "Cmd+S")
	} else {
		testing.expect_value(t, menu_item_shortcut_label(&h, KM_MENU_SAVE), "Ctrl+S")
	}

	// The field has focus: Up moves its caret, never the outline, and the
	// menu no longer claims Up for Move Up.
	km_focus_field(&h)
	n := len(st.calls)
	km_key(&h, sdl.K_UP)
	km_key(&h, sdl.K_DOWN)
	testing.expect_value(t, len(st.calls), n)
	testing.expect_value(t, st.keys, 1)
	testing.expect_value(t, menu_item_shortcut_label(&h, KM_MENU_UP), "")

	// Choosing the menu item performs the action through on_action.
	testing.expect(t, menu_activate_local(&h, KM_MENU_UP))
	testing.expect_value(t, km_last(&st).source, Action_Source.Control)
	testing.expect_value(t, km_last(&st).control, KM_MENU_UP)

	// The standard Save shortcut still activates its item through handle.
	primary := ODIN_OS == .Darwin ? sdl.KMOD_LGUI : sdl.KMOD_LCTRL
	km_key(&h, sdl.K_S, primary)
	testing.expect_value(t, st.saves, 1)
	// A disabled action owns its key and does nothing.
	n = len(st.calls)
	km_key(&h, sdl.K_F6)
	testing.expect_value(t, len(st.calls), n)
	testing.expect_value(t, st.keys, 1)
}

@(test)
test_keymap_context_menu_hint_label_and_width :: proc(t: ^testing.T) {
	// #252: a context-menu row mapped in action_controls shows the active
	// named-action binding (including a binding with an argument), and the
	// context popup reserves the shortcut column just like a menu bar.
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		testing.expect(t, false, "SDL_Init failed")
		return
	}
	defer sdl.Quit()
	st: Km_State
	h: Host
	defer km_destroy(&st, &h)
	if !testing.expect(t, km_host(t, &st, &h)) { return }
	km_focus_row(&h, KM_ROW_A)
	testing.expect_value(t, keymap_control_label(&h, KM_TOOL), "Ctrl+1") // slide.go, arg "1"
	h.menu.kind = .Context
	testing.expect_value(t, menu_item_shortcut_label(&h, KM_MENU_UP), "Up")
	ctx_w := menu_items_width(&h, st.items[:])
	h.menu.kind = .Menu_Bar
	testing.expect_value(t, menu_items_width(&h, st.items[:]), ctx_w)
	// Without the binding the same (long) context row is narrower: the
	// shortcut column is reserved only for the mapped row.
	bound := [1]Menu_Item{{{id = KM_MENU_UP, role = "outline.move_up"}, "Move the selection up one row", true}}
	plain := [1]Menu_Item{{{id = dagda.Object_Id(999), role = "plain"}, "Move the selection up one row", true}}
	h.menu.kind = .Context
	testing.expect(t, menu_items_width(&h, plain[:]) < menu_items_width(&h, bound[:]))
}

@(test)
test_keymap_sequences_fallback_timeout_and_ime :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		testing.expect(t, false, "SDL_Init failed")
		return
	}
	defer sdl.Quit()
	st: Km_State
	h: Host
	defer km_destroy(&st, &h)
	if !testing.expect(t, km_host(t, &st, &h)) {
		return
	}

	// Ctrl+K Ctrl+S anywhere.
	km_key(&h, sdl.K_K, sdl.KMOD_LCTRL)
	testing.expect_value(t, h.keymap.pending_count, 1)
	testing.expect_value(t, keymap_pending_label(&h), "Ctrl+K")
	km_key(&h, sdl.K_LCTRL, sdl.KMOD_LCTRL) // a modifier press keeps it going
	km_key(&h, sdl.K_S, sdl.KMOD_LCTRL)
	testing.expect_value(t, km_last(&st).name, "app.show_keymap")
	testing.expect_value(t, h.keymap.pending_count, 0)

	// A key that continues nothing is spent and runs nothing.
	n := len(st.calls)
	km_key(&h, sdl.K_K, sdl.KMOD_LCTRL)
	km_key(&h, sdl.K_X)
	testing.expect_value(t, len(st.calls), n)
	testing.expect_value(t, h.keymap.pending_count, 0)

	// In the field, the second key never types into it.
	km_focus_field(&h)
	km_key(&h, sdl.K_K, sdl.KMOD_LCTRL)
	testing.expect_value(t, h.keymap.pending_count, 1)
	ev: sdl.Event
	km_key(&h, sdl.K_C, sdl.KMOD_LCTRL)
	testing.expect_value(t, km_last(&st).name, "editor.comment")
	testing.expect_value(t, st.text, "Title")

	// Ctrl+K alone is the editor's command once the sequence times out.
	km_key(&h, sdl.K_K, sdl.KMOD_LCTRL)
	testing.expect_value(t, h.keymap.pending_count, 1)
	testing.expect(t, keymap_tick(&h, h.keymap.pending_deadline))
	testing.expect_value(t, km_last(&st).name, "editor.kill_line")
	testing.expect_value(t, h.keymap.pending_count, 0)

	// ...or as soon as the next key continues nothing; that key then runs
	// normally (Ctrl+1 is a command of its own).
	km_key(&h, sdl.K_K, sdl.KMOD_LCTRL)
	km_key(&h, sdl.K_1, sdl.KMOD_LCTRL)
	testing.expect_value(t, st.calls[len(st.calls) - 2].name, "editor.kill_line")
	testing.expect_value(t, km_last(&st).name, "slide.go")
	testing.expect_value(t, km_last(&st).arg, "1")

	// An IME composition owns its keys: no sequence starts, none continues.
	_ = dagda.begin_composition(&h.text_edit.session, "kanji", 0, 5)
	n = len(st.calls)
	km_key(&h, sdl.K_K, sdl.KMOD_LCTRL)
	km_key(&h, sdl.K_S, sdl.KMOD_LCTRL)
	testing.expect_value(t, h.keymap.pending_count, 0)
	testing.expect_value(t, len(st.calls), n)
	_ = dagda.cancel_composition(&h.text_edit.session)
	// A started sequence ends when a composition begins.
	km_key(&h, sdl.K_K, sdl.KMOD_LCTRL)
	testing.expect_value(t, h.keymap.pending_count, 1)
	_ = dagda.begin_composition(&h.text_edit.session, "kanji", 0, 5)
	km_key(&h, sdl.K_S, sdl.KMOD_LCTRL)
	testing.expect_value(t, h.keymap.pending_count, 0)
	testing.expect_value(t, len(st.calls), n)
	_ = dagda.cancel_composition(&h.text_edit.session)

	// Losing window focus ends a sequence without running it.
	km_key(&h, sdl.K_K, sdl.KMOD_LCTRL)
	ev.type = .WINDOW_FOCUS_LOST
	_, _, _ = host_dispatch_key_event(&h, &ev)
	testing.expect_value(t, h.keymap.pending_count, 0)
	testing.expect(t, !keymap_tick(&h, sdl.GetTicks() + 10 * KEYMAP_SEQUENCE_TIMEOUT_MS))
	testing.expect_value(t, len(st.calls), n)
}

@(test)
test_keymap_user_file_live_reload_and_invalid_replacement :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		testing.expect(t, false, "SDL_Init failed")
		return
	}
	defer sdl.Quit()
	path := km_temp_path("reload")
	defer os.remove(path)
	km_write(t, path, `{"bindings": [
		{"keys": "alt-up", "action": "outline.move_up", "context": "outline"},
		{"keys": "up", "action": null, "context": "outline"},
		{"keys": "primary-alt-p", "action": "dagda.save"},
		{"keys": "primary-s", "action": null}
	]}`)
	st: Km_State
	h: Host
	defer km_destroy(&st, &h)
	if !testing.expect(t, km_host(t, &st, &h, path)) {
		return
	}
	testing.expect_value(t, st.bad_status, 0)
	km_focus_row(&h, KM_ROW_A)

	alt_up := ODIN_OS == .Darwin ? "Option+Up" : "Alt+Up"
	primary := ODIN_OS == .Darwin ? sdl.KMOD_LGUI : sdl.KMOD_LCTRL
	save_label := ODIN_OS == .Darwin ? "Cmd+Option+P" : "Ctrl+Alt+P"
	check_rebound :: proc(t: ^testing.T, st: ^Km_State, h: ^Host, alt_up, save_label: string, primary: sdl.Keymod, loc := #caller_location) {
		n := len(st.calls)
		keys := st.keys
		km_key(h, sdl.K_UP)
		testing.expect_value(t, len(st.calls), n, loc)
		testing.expect_value(t, st.keys, keys + 1, loc)
		km_key(h, sdl.K_UP, sdl.KMOD_LALT)
		testing.expect_value(t, km_last(st).name, "outline.move_up", loc)
		testing.expect_value(t, menu_item_shortcut_label(h, KM_MENU_UP), alt_up, loc)
		testing.expect_value(t, menu_item_shortcut_label(h, KM_MENU_SAVE), save_label, loc)
		saves := st.saves
		km_key(h, sdl.K_S, primary)
		testing.expect_value(t, st.saves, saves, loc)
		km_key(h, sdl.K_P, primary | sdl.KMOD_LALT)
		testing.expect_value(t, st.saves, saves + 1, loc)
	}
	check_rebound(t, &st, &h, alt_up, save_label, primary)

	// An invalid replacement keeps every rebinding and label.
	km_write(t, path, `{"bindings": [{"keys": "hyper-up", "action": "outline.move_up"}]}`)
	testing.expect(t, !keymap_poll_user(&h, 0, true))
	testing.expect_value(t, st.bad_status, 1)
	testing.expect_value(t, st.last_error, 0)
	check_rebound(t, &st, &h, alt_up, save_label, primary)
	km_write(t, path, "{not json")
	testing.expect(t, !keymap_poll_user(&h, 0, true))
	testing.expect_value(t, st.bad_status, 2)
	check_rebound(t, &st, &h, alt_up, save_label, primary)

	// Repeated reloads, good and bad, keep working and leak nothing.
	for i in 0 ..< 40 {
		if i % 2 == 0 {
			km_write(t, path, fmt.tprintf(`{{"bindings": [
				{{"keys": "alt-up", "action": "outline.move_up", "context": "outline"}},
				{{"keys": "up", "action": null, "context": "outline"}},
				{{"keys": "primary-alt-p", "action": "dagda.save"}},
				{{"keys": "primary-s", "action": null}},
				{{"keys": "f%d", "action": "app.show_keymap"}}
			]}}`, 1 + i % 12))
			testing.expect(t, keymap_poll_user(&h, 0, true))
		} else {
			km_write(t, path, `{"bindings": [{"keys": "up"}]}`)
			testing.expect(t, !keymap_poll_user(&h, 0, true))
		}
		check_rebound(t, &st, &h, alt_up, save_label, primary)
	}

	// Removing the file restores the defaults.
	os.remove(path)
	testing.expect(t, keymap_poll_user(&h, 0, true))
	km_key(&h, sdl.K_UP)
	testing.expect_value(t, km_last(&st).name, "outline.move_up")
	testing.expect_value(t, menu_item_shortcut_label(&h, KM_MENU_UP), "Up")
	saves := st.saves
	km_key(&h, sdl.K_S, primary)
	testing.expect_value(t, st.saves, saves + 1)

	// A changed file is picked up by polling, without force.
	km_write(t, path, `{"bindings": [{"keys": "shift-up", "action": "outline.move_up", "context": "outline"}]}`)
	testing.expect(t, keymap_poll_user(&h, h.keymap.user_next_poll))
	km_key(&h, sdl.K_UP, sdl.KMOD_LSHIFT)
	testing.expect_value(t, km_last(&st).name, "outline.move_up")
	testing.expect(t, !keymap_poll_user(&h, h.keymap.user_next_poll)) // unchanged
}

@(test)
test_keymap_controls_tooltips_and_driver_ops :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		testing.expect(t, false, "SDL_Init failed")
		return
	}
	defer sdl.Quit()
	st: Km_State
	h: Host
	defer km_destroy(&st, &h)
	if !testing.expect(t, km_host(t, &st, &h)) {
		return
	}

	// The toolbar button performs slide.go 1; its tooltip shows the binding.
	tip, ok := dagda.tooltip_of(h.frame, KM_TOOL)
	testing.expect(t, ok)
	testing.expect_value(t, tip.shortcut, "Ctrl+1")
	d := Action_Dispatch{handler = h.app.handle, user_data = h.app.user_data, origin = .Driver}
	prev := dispatch_host
	dispatch_host = &h
	testing.expect(t, dagda.invoke(h.frame, KM_TOOL, .Activate, action_dispatch_trampoline, &d) == .Applied)
	dispatch_host = prev
	testing.expect_value(t, km_last(&st), Km_Call{"slide.go", "1", .Driver, .Control, KM_TOOL, false})

	// Driver discovery lists the actions, the contexts on the focused path
	// and the binding active there.
	km_focus_row(&h, KM_ROW_A)
	reply, applied := km_op(t, &h, `{"op":"actions"}`)
	defer delete(reply)
	testing.expect(t, !applied)
	// Non-panicking accessors: a failed assertion must not abort while the
	// test holds sdl_test_mu.
	v, perr := json.parse_string(reply, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
	testing.expect(t, perr == nil)
	obj, _ := v.(json.Object)
	ok_v, _ := obj["ok"].(json.Boolean)
	testing.expect(t, ok_v)
	ctxs, _ := obj["contexts"].(json.Array)
	testing.expect_value(t, len(ctxs), 1)
	if len(ctxs) == 1 {
		c0, _ := ctxs[0].(json.String)
		testing.expect_value(t, c0, "outline")
	}
	found_up, found_save, found_disabled := false, false, false
	acts, _ := obj["actions"].(json.Array)
	for a in acts {
		ao, _ := a.(json.Object)
		name, _ := ao["name"].(json.String)
		switch name {
		case "outline.move_up":
			found_up = true
			keys, _ := ao["keys"].(json.String)
			label, _ := ao["label"].(json.String)
			testing.expect_value(t, keys, "Up")
			testing.expect_value(t, label, "Move Up")
			bl, _ := ao["bindings"].(json.Array)
			testing.expect_value(t, len(bl), 1)
			if len(bl) > 0 {
				b, _ := bl[0].(json.Object)
				bctx, _ := b["context"].(json.String)
				bact, _ := b["active"].(json.Boolean)
				blayer, _ := b["layer"].(json.String)
				testing.expect_value(t, bctx, "outline")
				testing.expect(t, bact)
				testing.expect_value(t, blayer, "app")
			}
			// The menu row shows the binding active for the focused outline.
			cs, _ := ao["controls"].(json.Array)
			testing.expect_value(t, len(cs), 1)
			if len(cs) == 1 {
				c, _ := cs[0].(json.Object)
				cid, _ := c["id"].(json.Integer)
				shown, _ := c["shown"].(json.String)
				testing.expect_value(t, cid, i64(KM_MENU_UP))
				testing.expect_value(t, shown, "Up")
			}
		case "dagda.save":
			found_save = true
			item, _ := ao["item"].(json.Integer)
			testing.expect_value(t, item, i64(KM_MENU_SAVE))
			cs, _ := ao["controls"].(json.Array)
			testing.expect_value(t, len(cs), 1)
		case "app.disabled":
			found_disabled = true
			en, has := ao["enabled"].(json.Boolean)
			testing.expect(t, has && !en)
		}
	}
	testing.expect(t, found_up && found_save && found_disabled)

	// Pending sequences are visible to a driver.
	km_key(&h, sdl.K_K, sdl.KMOD_LCTRL)
	reply2, _ := km_op(t, &h, `{"op":"actions"}`)
	defer delete(reply2)
	testing.expect(t, strings.contains(reply2, `"pending":"Ctrl+K"`))
	keymap_cancel_pending(&h)

	// perform reaches on_action as a driver call; errors are named.
	reply3, applied3 := km_op(t, &h, `{"op":"perform","action":"slide.go","arg":"3"}`)
	defer delete(reply3)
	testing.expect(t, applied3)
	testing.expect_value(t, km_last(&st), Km_Call{"slide.go", "3", .Driver, .Name, 0, false})
	reply4, applied4 := km_op(t, &h, `{"op":"perform","action":"dagda.save"}`)
	defer delete(reply4)
	testing.expect(t, applied4)
	testing.expect_value(t, st.saves, 1)
	for c in ([?][2]string{
		{`{"op":"perform"}`, "Missing_Action"},
		{`{"op":"perform","action":"no.such"}`, "Unknown_Action"},
		{`{"op":"perform","action":"app.disabled"}`, "Action_Disabled"},
		{`{"op":"perform","action":"slide.go","arg":2}`, "Invalid_Arg"},
		{`{"op":"perform","action":"dagda.print"}`, "Unknown_Action"},
	}) {
		r, a := km_op(t, &h, c[0])
		testing.expectf(t, !a && strings.contains(r, c[1]), "%s -> %s", c[0], r)
		delete(r)
	}
}

@(private = "file")
km_op :: proc(t: ^testing.T, h: ^Host, line: string) -> (reply: string, applied: bool) {
	req, ok := driver.parse_request(line, context.temp_allocator)
	testing.expect(t, ok)
	prev := dispatch_host
	dispatch_host = h
	defer dispatch_host = prev
	return keymap_driver_op(h, h.frame, req)
}

@(test)
test_keymap_key_names_round_trip_sdl_and_control_names :: proc(t: ^testing.T) {
	for name in dagda.KEY_NAMES {
		k, ok := keycode_of_key_name(name)
		testing.expectf(t, ok, "no keycode for %q", name)
		ev: sdl.Event
		ev.type = .KEY_DOWN
		ev.key.key = k
		ks, named := keystroke_from_event(&ev)
		testing.expectf(t, named && ks.key == name, "%q -> %v -> %q", name, k, ks.key)
	}
	key, mod, repeat, ok := parse_keymap_control_key("ctrl+shift+k")
	testing.expect(t, ok && key == sdl.K_K && mod == sdl.KMOD_LCTRL | sdl.KMOD_LSHIFT && !repeat)
	key, mod, repeat, ok = parse_keymap_control_key("alt-up+repeat")
	testing.expect(t, ok && key == sdl.K_UP && mod == sdl.KMOD_LALT && repeat)
	key, mod, _, ok = parse_keymap_control_key("primary+f6")
	testing.expect(t, ok && key == sdl.K_F6)
	when ODIN_OS == .Darwin {
		testing.expect_value(t, mod, sdl.KMOD_LGUI)
	} else {
		testing.expect_value(t, mod, sdl.KMOD_LCTRL)
	}
	_, _, _, ok = parse_keymap_control_key("hyper+k")
	testing.expect(t, !ok)
	// Keypad Enter is Enter to a keymap.
	ev: sdl.Event
	ev.type = .KEY_DOWN
	ev.key.key = sdl.K_KP_ENTER
	ev.key.mod = sdl.KMOD_LSHIFT | sdl.KMOD_CAPS | sdl.KMOD_NUM
	ks, named := keystroke_from_event(&ev)
	testing.expect(t, named && ks.key == "enter" && ks.mods == {.Shift})
	ev.key.key = sdl.K_LSHIFT
	_, named = keystroke_from_event(&ev)
	testing.expect(t, !named)
}

// Review of 1f9d34b: a sequence started in one focus must never run its
// fallback after focus moves or a composition begins, even when it times
// out with no further key; in the same focus the fallback still runs.
@(test)
test_keymap_sequence_fallback_belongs_to_its_focus :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		testing.expect(t, false, "SDL_Init failed")
		return
	}
	defer sdl.Quit()
	for which in 0 ..< 4 {
		st: Km_State
		h: Host
		if !testing.expect(t, km_host(t, &st, &h)) {
			km_destroy(&st, &h)
			return
		}
		km_focus_field(&h)
		km_key(&h, sdl.K_K, sdl.KMOD_LCTRL)
		testing.expect_value(t, h.keymap.pending_count, 1)
		testing.expect(t, h.keymap.has_fallback)
		switch which {
		case 0: km_focus_row(&h, KM_ROW_A)                                            // focus moved to the outline
		case 1: _ = dagda.begin_composition(&h.text_edit.session, "に", 0, 1)          // preedit, no key event
		case 2: menu_open_bar(&h, 0, false)                                           // a menu opened by pointer
		case 3:                                                                         // same focus: fallback runs
		}
		_ = keymap_tick(&h, h.keymap.pending_deadline + 1)
		testing.expect_value(t, h.keymap.pending_count, 0)
		if which == 3 {
			testing.expect_value(t, len(st.calls), 1)
			testing.expect_value(t, km_last(&st).name, "editor.kill_line")
		} else {
			testing.expectf(t, len(st.calls) == 0, "case %d ran %v", which, st.calls[:])
		}
		// A key after a focus change is not a continuation either.
		if which == 0 {
			km_focus_field(&h)
			km_key(&h, sdl.K_K, sdl.KMOD_LCTRL)
			km_focus_row(&h, KM_ROW_B)
			km_key(&h, sdl.K_C, sdl.KMOD_LCTRL)
			testing.expect_value(t, len(st.calls), 0)
			testing.expect_value(t, h.keymap.pending_count, 0)
		}
		km_destroy(&st, &h)
	}
}

// A missing user file is an empty layer; one that cannot be stat'ed or read
// keeps the last good bindings.
@(test)
test_keymap_user_file_missing_versus_unreadable :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		testing.expect(t, false, "SDL_Init failed")
		return
	}
	defer sdl.Quit()
	// A never-created user keymap file is treated as an empty user layer
	// without error callbacks.
	missing_st: Km_State
	missing_h: Host
	defer km_destroy(&missing_st, &missing_h)
	if !testing.expect(t, km_host(t, &missing_st, &missing_h, km_temp_path("never-created"))) {
		return
	}
	testing.expect_value(t, missing_st.bad_status, 0)
	testing.expect_value(t, missing_h.keymap.user_state, Keymap_File_State.Missing)

	dir := fmt.tprintf("%s.d", km_temp_path("perm"))
	testing.expect(t, os.make_directory(dir) == nil)
	path := fmt.tprintf("%s/keymap.json", dir)
	defer {
		when ODIN_OS != .Windows {
			_ = os.chmod(dir, {.Read_User, .Write_User, .Execute_User})
			_ = os.chmod(path, {.Read_User, .Write_User})
		}
		_ = os.remove(path)
		_ = os.remove(dir)
	}
	km_write(t, path, `{"bindings": [
		{"keys": "alt-up", "action": "outline.move_up", "context": "outline"},
		{"keys": "up", "action": null, "context": "outline"}
	]}`)
	st: Km_State
	h: Host
	defer km_destroy(&st, &h)
	if !testing.expect(t, km_host(t, &st, &h, path)) {
		return
	}
	km_focus_row(&h, KM_ROW_A)
	alt_up := ODIN_OS == .Darwin ? "Option+Up" : "Alt+Up"
	testing.expect_value(t, menu_item_shortcut_label(&h, KM_MENU_UP), alt_up)

	when ODIN_OS != .Windows {
		if os.get_uid() != 0 { // root ignores permissions
			// Directory lacks execute permission (EACCES): keep the map, report once.
			testing.expect(t, os.chmod(dir, {}) == nil)
			bad := st.bad_status
			testing.expect(t, !keymap_poll_user(&h, 0, true))
			testing.expect_value(t, h.keymap.user_state, Keymap_File_State.Error)
			testing.expect_value(t, st.bad_status, bad + 1)
			testing.expect(t, !keymap_poll_user(&h, h.keymap.user_next_poll))
			testing.expect_value(t, st.bad_status, bad + 1)
			testing.expect_value(t, menu_item_shortcut_label(&h, KM_MENU_UP), alt_up)
			km_key(&h, sdl.K_UP, sdl.KMOD_LALT)
			testing.expect_value(t, km_last(&st).name, "outline.move_up")
			testing.expect(t, os.chmod(dir, {.Read_User, .Write_User, .Execute_User}) == nil)

			// stat works but the read fails: keep the map too.
			testing.expect(t, os.chmod(path, {}) == nil)
			testing.expect(t, !keymap_poll_user(&h, 0, true))
			testing.expect_value(t, menu_item_shortcut_label(&h, KM_MENU_UP), alt_up)
			testing.expect(t, os.chmod(path, {.Read_User, .Write_User}) == nil)

			// Readable again: picked up by an ordinary poll.
			testing.expect(t, keymap_poll_user(&h, h.keymap.user_next_poll))
			testing.expect_value(t, menu_item_shortcut_label(&h, KM_MENU_UP), alt_up)
		}
	}

	// Deleted: an empty user layer, so the app default Up is back.
	testing.expect(t, os.remove(path) == nil)
	testing.expect(t, keymap_poll_user(&h, 0, true))
	testing.expect_value(t, menu_item_shortcut_label(&h, KM_MENU_UP), "Up")
}

// Review of 40d8f1c: keys, mapped controls and menu items, driver perform
// and the actions listing must agree on whether an action can run, and how.
@(test)
test_keymap_mapped_controls_resolve_like_perform :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		testing.expect(t, false, "SDL_Init failed")
		return
	}
	defer sdl.Quit()
	st: Km_State
	h: Host
	defer km_destroy(&st, &h)
	if !testing.expect(t, km_host(t, &st, &h)) {
		return
	}
	// The driver's own dispatch: the host travels in Action_Dispatch, so
	// nothing depends on dispatch_host being set.
	testing.expect(t, dispatch_host == nil)
	drv := Action_Dispatch{handler = h.app.handle, user_data = h.app.user_data, origin = .Driver, host = &h}
	invoke :: proc(h: ^Host, d: ^Action_Dispatch, id: dagda.Object_Id) -> dagda.Invoke_Result {
		return dagda.invoke(h.frame, id, .Activate, action_dispatch_trampoline, d)
	}
	// Driver replies are heap strings; keep a temp copy.
	op :: proc(t: ^testing.T, h: ^Host, line: string) -> (string, bool) {
		r, a := km_op(t, h, line)
		c := strings.clone(r, context.temp_allocator)
		delete(r)
		return c, a
	}
	listed :: proc(t: ^testing.T, h: ^Host, name: string) -> (found: bool, enabled: bool) {
		reply, _ := km_op(t, h, `{"op":"actions"}`)
		defer delete(reply)
		v, _ := json.parse_string(reply, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
		obj, _ := v.(json.Object)
		acts, _ := obj["actions"].(json.Array)
		for a in acts {
			ao, _ := a.(json.Object)
			if n, _ := ao["name"].(json.String); n == name {
				en, _ := ao["enabled"].(json.Boolean)
				return true, en
			}
		}
		return false, false
	}

	// 1. A toolbar button mapped to dagda.save saves through File > Save,
	// keeping the driver origin.
	st.controls[1] = {id = KM_TOOL, action = "dagda.save"}
	testing.expect_value(t, invoke(&h, &drv, KM_TOOL), dagda.Invoke_Result.Applied)
	testing.expect_value(t, st.saves, 1)
	testing.expect_value(t, st.save_origin, Action_Origin.Driver)
	testing.expect_value(t, len(st.calls), 0)
	// A local click does the same with the local origin.
	testing.expect(t, menu_activate_local(&h, KM_TOOL))
	testing.expect_value(t, st.saves, 2)
	testing.expect_value(t, st.save_origin, Action_Origin.Local)
	found, enabled := listed(t, &h, "dagda.save")
	testing.expect(t, found && enabled)

	// 2. Disabled File > Save: the mapped button, the key, perform and the
	// listing all agree, and nothing saves.
	st.items[1].enabled = false
	testing.expect(t, invoke(&h, &drv, KM_TOOL) != .Applied)
	testing.expect(t, !menu_activate_local(&h, KM_TOOL))
	km_focus_row(&h, KM_ROW_A)
	keys := st.keys
	km_key(&h, sdl.K_S, dagda.primary_key_modifier() == .Cmd ? sdl.KMOD_LGUI : sdl.KMOD_LCTRL)
	testing.expect_value(t, st.keys, keys) // consumed, not passed to on_key
	reply, applied := op(t, &h, `{"op":"perform","action":"dagda.save"}`)
	testing.expect(t, !applied && strings.contains(reply, "Action_Disabled"))
	found, enabled = listed(t, &h, "dagda.save")
	testing.expect(t, found && !enabled)
	testing.expect_value(t, st.saves, 2)
	testing.expect_value(t, len(st.calls), 0)
	st.items[1].enabled = true

	// 3. File > Save mapped to dagda.save itself is just that item: one save
	// per choice, key or perform; no recursion.
	st.controls[0] = {id = KM_MENU_SAVE, action = "dagda.save"}
	testing.expect(t, menu_activate_local(&h, KM_MENU_SAVE))
	testing.expect_value(t, st.saves, 3)
	km_key(&h, sdl.K_S, dagda.primary_key_modifier() == .Cmd ? sdl.KMOD_LGUI : sdl.KMOD_LCTRL)
	testing.expect_value(t, st.saves, 4)
	_, applied = op(t, &h, `{"op":"perform","action":"dagda.save"}`)
	testing.expect(t, applied)
	testing.expect_value(t, st.saves, 5)
	testing.expect_value(t, st.save_origin, Action_Origin.Driver)
	testing.expect(t, invoke(&h, &drv, KM_TOOL) == .Applied) // the button still reaches it
	testing.expect_value(t, st.saves, 6)

	// 4. File > Save mapped to an app action: the shortcut and perform of
	// dagda.save run that action, naming the item.
	st.controls[0] = {id = KM_MENU_SAVE, action = "outline.move_down"}
	_, applied = op(t, &h, `{"op":"perform","action":"dagda.save"}`)
	testing.expect(t, applied)
	testing.expect_value(t, st.saves, 6)
	testing.expect_value(t, km_last(&st).name, "outline.move_down")
	testing.expect_value(t, km_last(&st).control, KM_MENU_SAVE)
	testing.expect_value(t, km_last(&st).origin, Action_Origin.Driver)
	st.controls[0] = {id = KM_MENU_UP, action = "outline.move_up"}
	clear(&st.calls)

	// 5. A withdrawn or undeclared action: the button does nothing (no
	// on_action, no App.handle), like perform, and it is not listed.
	st.controls[1] = {id = KM_TOOL, action = "withdrawn.action"}
	handled := st.handled
	testing.expect(t, invoke(&h, &drv, KM_TOOL) != .Applied)
	testing.expect(t, !menu_activate_local(&h, KM_TOOL))
	testing.expect_value(t, len(st.calls), 0)
	testing.expect_value(t, st.handled, handled)
	reply, applied = op(t, &h, `{"op":"perform","action":"withdrawn.action"}`)
	testing.expect(t, !applied && strings.contains(reply, "Unknown_Action"))
	found, _ = listed(t, &h, "withdrawn.action")
	testing.expect(t, !found)
	// The same with the old dispatch_host-only dispatch the review used.
	prev := dispatch_host
	dispatch_host = &h
	legacy := Action_Dispatch{handler = h.app.handle, user_data = h.app.user_data, origin = .Driver}
	_ = invoke(&h, &legacy, KM_TOOL)
	dispatch_host = prev
	testing.expect_value(t, len(st.calls), 0)

	// 5b. File > Save standing for a withdrawn app action is disabled: the
	// key is consumed, nothing runs, perform says so.
	st.controls[0] = {id = KM_MENU_SAVE, action = "withdrawn.action"}
	handled = st.handled
	reply, applied = op(t, &h, `{"op":"perform","action":"dagda.save"}`)
	testing.expect(t, !applied && strings.contains(reply, "Action_Disabled"))
	testing.expect(t, !menu_activate_local(&h, KM_MENU_SAVE))
	testing.expect_value(t, st.handled, handled)
	testing.expect_value(t, len(st.calls), 0)
	st.controls[0] = {id = KM_MENU_UP, action = "outline.move_up"}

	// 6. Without App.on_action, app actions are unknown everywhere, while a
	// control mapped to a standard action still works through App.handle.
	h.app.on_action = nil
	st.controls[1] = {id = KM_TOOL, action = "slide.go", arg = "1"}
	handled = st.handled
	testing.expect(t, invoke(&h, &drv, KM_TOOL) != .Applied)
	testing.expect_value(t, st.handled, handled)
	reply, applied = op(t, &h, `{"op":"perform","action":"slide.go"}`)
	testing.expect(t, !applied && strings.contains(reply, "Unknown_Action"))
	st.controls[1] = {id = KM_TOOL, action = "dagda.save"}
	testing.expect(t, invoke(&h, &drv, KM_TOOL) == .Applied)
	testing.expect_value(t, st.saves, 7)
	testing.expect_value(t, len(st.calls), 0)
}

@(test)
test_keymap_reload_same_size_same_mtime_and_no_spam :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		testing.expect(t, false, "SDL_Init failed")
		return
	}
	defer sdl.Quit()

	path := km_temp_path("same-stamp")
	defer _ = os.remove(path)

	// All four payloads have the exact same byte length (59 bytes).
	payload_a := `{"bindings":[{"keys":"ctrl-shift-a","action":"dagda.save"}]}`
	payload_b := `{"bindings":[{"keys":"ctrl-shift-b","action":"dagda.save"}]}`
	payload_bad := `{"bindings":[{"keys":"hyper-xxxx-b","action":"dagda.save"}]}`
	payload_c := `{"bindings":[{"keys":"ctrl-shift-c","action":"dagda.save"}]}`
	testing.expect_value(t, len(payload_a), len(payload_b))
	testing.expect_value(t, len(payload_a), len(payload_bad))
	testing.expect_value(t, len(payload_a), len(payload_c))

	km_write(t, path, payload_a)
	// Apply a whole-second mtime before capturing the reference stat so
	// os.chtimes (microsecond precision on macOS) matches identically across
	// Linux, macOS, and Windows.
	fixed_mtime := time.Time{_nsec = 1_700_000_000 * i64(time.Second)}
	testing.expect(t, os.chtimes(path, fixed_mtime, fixed_mtime) == nil)
	orig_fi, orig_err := os.stat(path, context.allocator)
	testing.expect(t, orig_err == nil)
	orig_size := orig_fi.size
	orig_mtime := orig_fi.modification_time
	os.file_info_delete(orig_fi, context.allocator)

	st: Km_State
	h: Host
	defer km_destroy(&st, &h)
	if !testing.expect(t, km_host(t, &st, &h, path)) {
		return
	}

	// 1. Unchanged valid file must not reload or spam callbacks.
	base_statuses := st.statuses
	base_bad := st.bad_status
	testing.expect(t, !keymap_poll_user(&h, h.keymap.user_next_poll))
	testing.expect(t, !keymap_poll_user(&h, h.keymap.user_next_poll))
	testing.expect_value(t, st.statuses, base_statuses)
	testing.expect_value(t, st.bad_status, base_bad)

	// 2. Same-size, same-mtime valid replacement reloads on the next poll.
	km_write(t, path, payload_b)
	testing.expect(t, os.chtimes(path, orig_mtime, orig_mtime) == nil)
	fi_b, err_b := os.stat(path, context.allocator)
	testing.expect(t, err_b == nil && fi_b.size == orig_size && fi_b.modification_time == orig_mtime)
	os.file_info_delete(fi_b, context.allocator)
	testing.expect(t, keymap_poll_user(&h, h.keymap.user_next_poll))
	testing.expect_value(t, st.statuses, base_statuses + 1)
	testing.expect_value(t, st.bad_status, base_bad)
	saves := st.saves
	km_key(&h, sdl.K_B, sdl.KMOD_LCTRL | sdl.KMOD_LSHIFT)
	testing.expect_value(t, st.saves, saves + 1)

	// 3. Same-size, same-mtime invalid replacement keeps last-good bindings
	//    and reports the error once; repeated polls do not spam callbacks.
	km_write(t, path, payload_bad)
	testing.expect(t, os.chtimes(path, orig_mtime, orig_mtime) == nil)
	fi_bad, err_bad := os.stat(path, context.allocator)
	testing.expect(t, err_bad == nil && fi_bad.size == orig_size && fi_bad.modification_time == orig_mtime)
	os.file_info_delete(fi_bad, context.allocator)
	testing.expect(t, !keymap_poll_user(&h, h.keymap.user_next_poll))
	testing.expect_value(t, st.statuses, base_statuses + 2)
	testing.expect_value(t, st.bad_status, base_bad + 1)
	testing.expect(t, !keymap_poll_user(&h, h.keymap.user_next_poll))
	testing.expect(t, !keymap_poll_user(&h, h.keymap.user_next_poll))
	testing.expect_value(t, st.statuses, base_statuses + 2)
	testing.expect_value(t, st.bad_status, base_bad + 1)
	// Last-good binding (ctrl-shift-b) still works.
	km_key(&h, sdl.K_B, sdl.KMOD_LCTRL | sdl.KMOD_LSHIFT)
	testing.expect_value(t, st.saves, saves + 2)

	// 4. Same-size, same-mtime valid recovery reloads immediately.
	km_write(t, path, payload_c)
	testing.expect(t, os.chtimes(path, orig_mtime, orig_mtime) == nil)
	fi_c, err_c := os.stat(path, context.allocator)
	testing.expect(t, err_c == nil && fi_c.size == orig_size && fi_c.modification_time == orig_mtime)
	os.file_info_delete(fi_c, context.allocator)
	testing.expect(t, keymap_poll_user(&h, h.keymap.user_next_poll))
	testing.expect_value(t, st.statuses, base_statuses + 3)
	testing.expect_value(t, st.bad_status, base_bad + 1)
	km_key(&h, sdl.K_C, sdl.KMOD_LCTRL | sdl.KMOD_LSHIFT)
	testing.expect_value(t, st.saves, saves + 3)
}
