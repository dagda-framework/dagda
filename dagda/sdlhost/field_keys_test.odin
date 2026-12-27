#+test
package sdlhost

import "core:strings"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Field-scoped Escape, Enter and Shift+Enter (#289) and blur_text_focus().

@(private = "file")
FK_BTN :: dagda.Object_Id(1)
@(private = "file")
FK_FIND :: dagda.Object_Id(2)
@(private = "file")
FK_SLIDE_BODY :: dagda.Object_Id(3)
@(private = "file")
FK_CHAT :: dagda.Object_Id(4)
@(private = "file")
FK_PLAIN :: dagda.Object_Id(5)
@(private = "file")
FK_FIND_SCOPE :: dagda.Object_Id(10)
@(private = "file")
FK_PANEL_SCOPE :: dagda.Object_Id(11)
@(private = "file")
FK_PANEL_TITLE :: dagda.Object_Id(12)
@(private = "file")
FK_PANEL_NOTES :: dagda.Object_Id(13)
@(private = "file")
FK_DD_BTN :: dagda.Object_Id(14)
@(private = "file")
FK_CP_BTN :: dagda.Object_Id(15)

@(private = "file")
FK_KEYMAP :: `{"bindings": [
	{"keys": "enter", "action": "find.next", "context": "find"},
	{"keys": "shift-enter", "action": "find.prev", "context": "find"},
	{"keys": "escape", "action": "find.close", "context": "find"},
	{"keys": "escape", "action": "editor.exit", "context": "editor"},
	{"keys": "escape", "action": "selection.clear"},
	{"keys": "enter", "action": "global.enter"},
	{"keys": "enter", "action": "panel.submit", "context": "panel"},
	{"keys": "shift-enter", "action": "panel.alt", "context": "panel"},
	{"keys": "enter", "action": "chat.send", "context": "chat"}
]}`

@(private = "file")
Fk_State :: struct {
	find_text:    string,
	body_text:    string,
	chat_text:    string,
	plain_text:   string,
	title_text:   string,
	notes_text:   string,
	find_buf:     [64]u8,
	body_buf:     [128]u8,
	chat_buf:     [128]u8,
	plain_buf:    [64]u8,
	title_buf:    [64]u8,
	notes_buf:    [128]u8,
	calls:        [dynamic]string,
	button_hits:  int,
	blur_no_rb:   bool,
	elements:     [9]dagda.Canvas_Element,
	editable:     [6]dagda.Object_Id,
	multi:        [3]dagda.Object_Id,
	find_members: [2]dagda.Object_Id,
	panel_members:[2]dagda.Object_Id,
	scopes:       [2]dagda.Focus_Scope,
	contexts:     [4]Key_Context,
	actions:      [9]dagda.Named_Action,
	items:        [1]Menu_Item,
	menus:        [1]Menu,
	dd_opts:      [1]dagda.Dropdown_Option,
	dropdowns:    [1]dagda.Dropdown,
	cp_swatches:  [1]dagda.Color_Swatch,
	color_pickers:[1]dagda.Color_Picker,
	pointer_cancels: int,
}

@(private = "file")
fk_canvas :: proc(data: rawptr) -> dagda.Canvas {
	s := (^Fk_State)(data)
	s.elements = {
		{info = {id = FK_BTN, role = "find.btn"}, kind = .Button, text = "Close", bounds = {20, 20, 80, 28}},
		{info = {id = FK_FIND, role = "find.input"}, kind = .Label, text = s.find_text, bounds = {110, 20, 200, 28}},
		{info = {id = FK_SLIDE_BODY, role = "editor.body"}, kind = .Label, text = s.body_text, bounds = {20, 70, 260, 80}},
		{info = {id = FK_CHAT, role = "chat.input"}, kind = .Label, text = s.chat_text, bounds = {300, 70, 260, 80}},
		{info = {id = FK_PLAIN, role = "plain.input"}, kind = .Label, text = s.plain_text, bounds = {20, 170, 200, 28}},
		{info = {id = FK_PANEL_TITLE, role = "panel.title"}, kind = .Label, text = s.title_text, bounds = {20, 220, 200, 28}},
		{info = {id = FK_PANEL_NOTES, role = "panel.notes"}, kind = .Label, text = s.notes_text, bounds = {20, 260, 260, 80}},
		{info = {id = FK_DD_BTN, role = "dd.btn"}, kind = .Button, text = "DD", bounds = {340, 20, 80, 28}},
		{info = {id = FK_CP_BTN, role = "cp.btn"}, kind = .Button, text = "CP", bounds = {430, 20, 80, 28}},
	}
	return {size = {640, 400}, elements = s.elements[:]}
}

@(private = "file")
fk_copy_buf :: proc(dst: []u8, src: string, out: ^string) -> bool {
	if len(src) > len(dst) {
		return false
	}
	copy(dst, src)
	out^ = string(dst[:len(src)])
	return true
}

@(private = "file")
fk_host :: proc(t: ^testing.T, s: ^Fk_State, h: ^Host) -> bool {
	s.find_text = "alpha"
	s.body_text = "Slide line"
	s.chat_text = "Hello"
	s.plain_text = "Plain"
	s.title_text = "Title"
	s.notes_text = "Note"
	s.editable = {FK_FIND, FK_SLIDE_BODY, FK_CHAT, FK_PLAIN, FK_PANEL_TITLE, FK_PANEL_NOTES}
	s.multi = {FK_SLIDE_BODY, FK_CHAT, FK_PANEL_NOTES}
	s.find_members = {FK_FIND, FK_BTN}
	s.panel_members = {FK_PANEL_TITLE, FK_PANEL_NOTES}
	s.scopes = {
		{id = FK_FIND_SCOPE, role = "find", kind = .Group, members = s.find_members[:]},
		{id = FK_PANEL_SCOPE, role = "panel", kind = .Group, members = s.panel_members[:]},
	}
	s.contexts = {
		{id = FK_FIND_SCOPE, name = "find"},
		{id = FK_SLIDE_BODY, name = "editor"},
		{id = FK_CHAT, name = "chat"},
		{id = FK_PANEL_SCOPE, name = "panel"},
	}
	s.actions = {
		{name = "find.next"},
		{name = "find.prev"},
		{name = "find.close"},
		{name = "editor.exit"},
		{name = "selection.clear"},
		{name = "global.enter"},
		{name = "panel.submit"},
		{name = "panel.alt"},
		{name = "chat.send"},
	}
	s.items = {{{id = dagda.Object_Id(50), role = "menu.item"}, "Item", true}}
	s.menus = {{"File", s.items[:]}}
	s.dd_opts = {{info = {id = dagda.Object_Id(61), role = "dd.opt"}, text = "One"}}
	s.dropdowns = {{id = FK_DD_BTN, kind = .List, options = s.dd_opts[:], selected = dagda.Object_Id(61)}}
	s.cp_swatches = {{info = {id = dagda.Object_Id(62), role = "cp.red"}, color = {255, 0, 0, 255}, name = "Red"}}
	s.color_pickers = {{id = FK_CP_BTN, kind = .Palette, swatches = s.cp_swatches[:], value = dagda.Color{255, 0, 0, 255}}}
	h.viewport = {640, 400}
	h.app = App{
		title = "field-keys", width = 640, height = 400, user_data = s,
		canvas = fk_canvas,
		handle = proc(data: rawptr, id: dagda.Object_Id, _: dagda.Action) -> bool {
			s := (^Fk_State)(data)
			if id == FK_BTN {
				s.button_hits += 1
				return true
			}
			return false
		},
		text_edit = {enabled = true, on_commit = proc(data: rawptr, id: dagda.Object_Id, proposed: string) -> bool {
			s := (^Fk_State)(data)
			switch id {
			case FK_FIND:        return fk_copy_buf(s.find_buf[:], proposed, &s.find_text)
			case FK_SLIDE_BODY:  return fk_copy_buf(s.body_buf[:], proposed, &s.body_text)
			case FK_CHAT:        return fk_copy_buf(s.chat_buf[:], proposed, &s.chat_text)
			case FK_PLAIN:       return fk_copy_buf(s.plain_buf[:], proposed, &s.plain_text)
			case FK_PANEL_TITLE: return fk_copy_buf(s.title_buf[:], proposed, &s.title_text)
			case FK_PANEL_NOTES: return fk_copy_buf(s.notes_buf[:], proposed, &s.notes_text)
			}
			return false
		}},
		editable_text_targets = s.editable[:],
		multiline_text_targets = s.multi[:],
		focus_scopes = s.scopes[:],
		menus = s.menus[:],
		dropdowns = s.dropdowns[:],
		color_pickers = s.color_pickers[:],
		on_pointer = proc(data: rawptr, ev: Pointer_Event) -> bool {
			s := (^Fk_State)(data)
			if ev.phase == .Cancel {
				s.pointer_cancels += 1
			}
			return true
		},
		actions = s.actions[:],
		key_contexts = s.contexts[:],
		keymap = FK_KEYMAP,
		command_palette = {enabled = true},
		on_action = proc(data: rawptr, inv: Action_Invocation) -> bool {
			s := (^Fk_State)(data)
			append(&s.calls, strings.clone(inv.name))
			if inv.name == "editor.exit" {
				_ = blur_text_focus()
				return !s.blur_no_rb
			}
			return true
		},
	}
	if !font_init(&h.font) {
		testing.expect(t, false, "font_init failed")
		return false
	}
	// The caller's host stays current until fk_destroy clears it; the
	// rawptr conversion tells the compiler that this escape is intended.
	callback_host = (^Host)(rawptr(h))
	if !host_rebuild_frame(h) {
		callback_host = nil
		return false
	}
	return true
}

@(private = "file")
fk_destroy :: proc(s: ^Fk_State, h: ^Host) {
	callback_host = nil
	text_edit_destroy(&h.text_edit)
	delete(h.driver_menu_checks)
	delete(h.driver_menu_tree)
	delete(h.menu_walk_levels)
	delete(h.tooltips)
	delete(h.focus_scopes)
	delete(h.open_modals)
	delete(h.toolbar_memory)
	delete(h.dropdown_entries)
	delete(h.dropdown_options)
	delete(h.color_entries)
	delete(h.color_swatches)
	dagda.frame_destroy(&h.driver_frame)
	dagda.frame_destroy(&h.frame)
	font_destroy(&h.font)
	keymap_state_destroy(&h.keymap)
	palette_destroy(h)
	for c in s.calls { delete(c) }
	delete(s.calls)
}

@(private = "file")
fk_focus :: proc(h: ^Host, id: dagda.Object_Id) -> bool {
	return text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, id, h.app.editable_text_targets, h.app.multiline_text_targets)
}

@(private = "file")
fk_key :: proc(h: ^Host, k: sdl.Keycode, mod: sdl.Keymod = {}) {
	ev: sdl.Event
	ev.type = .KEY_DOWN
	ev.key.key = k
	ev.key.mod = mod
	rebuild, has_pe, pe := host_dispatch_key_event(h, &ev)
	if rebuild {
		_ = host_rebuild_frame(h)
		if has_pe {
			text_edit_apply_committed(&h.text_edit, h.ime_window, &h.font, h.frame, h.app.text_edit, &pe, h.app.editable_text_targets, h.app.multiline_text_targets)
		}
	} else if has_pe {
		dagda.edit_destroy(&h.text_edit.session, &pe)
	}
}

@(private = "file")
fk_window_key :: proc(h: ^Host, k: sdl.Keycode, mod: sdl.Keymod = {}) {
	ev: sdl.Event
	ev.type = .KEY_DOWN
	ev.key.key = k
	ev.key.mod = mod
	_, _ = host_dispatch_window_event_body(h, &ev, "dummy", nil)
}

@(test)
test_field_keys_find_bar_and_button :: proc(t: ^testing.T) {
	s: Fk_State
	h: Host
	if !fk_host(t, &s, &h) { return }
	defer fk_destroy(&s, &h)

	// Focus the Find field (inside FK_FIND_SCOPE with context "find").
	testing.expect(t, fk_focus(&h, FK_FIND), "focus find field")
	fk_key(&h, sdl.K_RETURN)
	fk_key(&h, sdl.K_KP_ENTER)
	fk_key(&h, sdl.K_RETURN, sdl.KMOD_SHIFT)
	// Modified Escape must not trigger unmodified escape binding.
	fk_key(&h, sdl.K_ESCAPE, sdl.KMOD_CTRL)
	fk_key(&h, sdl.K_ESCAPE, sdl.KMOD_SHIFT)
	// Field kept focus across Enter / Shift+Enter.
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == FK_FIND, "find field keeps text focus on Enter/Shift+Enter")
	fk_key(&h, sdl.K_ESCAPE)

	testing.expect_value(t, len(s.calls), 4)
	if len(s.calls) == 4 {
		testing.expect_value(t, s.calls[0], "find.next")
		testing.expect_value(t, s.calls[1], "find.next")
		testing.expect_value(t, s.calls[2], "find.prev")
		testing.expect_value(t, s.calls[3], "find.close")
	}

	// Focused button inside the same "find" scope still activates on Enter.
	_ = text_edit_blur(&h.text_edit, nil)
	h.focus.has_focus = true
	h.focus.focused_id = FK_BTN
	fk_key(&h, sdl.K_RETURN)
	testing.expect_value(t, s.button_hits, 1)
	testing.expect_value(t, len(s.calls), 4)
}

@(test)
test_field_keys_editor_escape_blur_and_second_escape :: proc(t: ^testing.T) {
	s: Fk_State
	h: Host
	if !fk_host(t, &s, &h) { return }
	defer fk_destroy(&s, &h)

	// blur_text_focus returns false when no field is focused or outside scope.
	testing.expect(t, !blur_text_focus(), "blur_text_focus fails outside callback scope")

	testing.expect(t, fk_focus(&h, FK_SLIDE_BODY), "focus slide body")
	testing.expect(t, !blur_text_focus(), "blur_text_focus still fails outside callback scope even when focused")

	// Callback returning false (no rebuild) drops the blur request.
	s.blur_no_rb = true
	fk_key(&h, sdl.K_ESCAPE)
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == FK_SLIDE_BODY, "blur dropped when callback returns false")
	testing.expect_value(t, len(s.calls), 1)
	testing.expect_value(t, s.calls[0], "editor.exit")

	// Callback returning true blurs the field and saves caret for restore.
	s.blur_no_rb = false
	fk_key(&h, sdl.K_ESCAPE)
	testing.expect(t, !h.text_edit.focused, "first Escape blurred slide body")
	saved, has_saved := saved_text_focus()
	testing.expect(t, has_saved && saved.id == FK_SLIDE_BODY, "blur_text_focus saves text focus")

	// Second Escape now reaches the global canvas binding.
	fk_key(&h, sdl.K_ESCAPE)
	testing.expect_value(t, len(s.calls), 3)
	if len(s.calls) == 3 {
		testing.expect_value(t, s.calls[1], "editor.exit")
		testing.expect_value(t, s.calls[2], "selection.clear")
	}
}

@(test)
test_field_keys_multiline_default_vs_scoped_override :: proc(t: ^testing.T) {
	s: Fk_State
	h: Host
	if !fk_host(t, &s, &h) { return }
	defer fk_destroy(&s, &h)

	// 1. Single-line field in "panel" scope claims Enter and Shift+Enter.
	testing.expect(t, fk_focus(&h, FK_PANEL_TITLE), "focus panel title")
	fk_key(&h, sdl.K_RETURN)
	fk_key(&h, sdl.K_RETURN, sdl.KMOD_SHIFT)
	testing.expect_value(t, len(s.calls), 2)
	if len(s.calls) == 2 {
		testing.expect_value(t, s.calls[0], "panel.submit")
		testing.expect_value(t, s.calls[1], "panel.alt")
	}

	// 2. Multiline field in the same "panel" scope (context on parent, not
	// on the multiline field itself) keeps paragraph insertion on Enter and
	// Shift+Enter despite both "panel" and global "enter" bindings.
	testing.expect(t, fk_focus(&h, FK_PANEL_NOTES), "focus panel notes")
	fk_key(&h, sdl.K_RETURN)
	testing.expect_value(t, s.notes_text, "Note\n")
	fk_key(&h, sdl.K_RETURN, sdl.KMOD_SHIFT)
	testing.expect_value(t, s.notes_text, "Note\n\n")
	testing.expect_value(t, len(s.calls), 2)

	// 3. Multiline field with its OWN "chat" context claims Enter, while
	// unbound Shift+Enter still inserts a newline.
	testing.expect(t, fk_focus(&h, FK_CHAT), "focus chat input")
	fk_key(&h, sdl.K_RETURN)
	testing.expect_value(t, len(s.calls), 3)
	if len(s.calls) == 3 {
		testing.expect_value(t, s.calls[2], "chat.send")
	}
	testing.expect_value(t, s.chat_text, "Hello")
	fk_key(&h, sdl.K_RETURN, sdl.KMOD_SHIFT)
	testing.expect_value(t, s.chat_text, "Hello\n")
	testing.expect_value(t, len(s.calls), 3)
}

@(test)
test_field_keys_unbound_field_preserves_existing_behavior :: proc(t: ^testing.T) {
	s: Fk_State
	h: Host
	if !fk_host(t, &s, &h) { return }
	defer fk_destroy(&s, &h)

	// FK_PLAIN has no key_contexts; global escape & global enter must NOT fire.
	testing.expect(t, fk_focus(&h, FK_PLAIN), "focus plain field")
	fk_key(&h, sdl.K_ESCAPE)
	fk_key(&h, sdl.K_RETURN)
	fk_key(&h, sdl.K_RETURN, sdl.KMOD_SHIFT)
	testing.expect_value(t, len(s.calls), 0)
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == FK_PLAIN, "plain field stays focused")
}

@(test)
test_field_keys_ime_and_drag_cancel_keep_priority :: proc(t: ^testing.T) {
	s: Fk_State
	h: Host
	if !fk_host(t, &s, &h) { return }
	defer fk_destroy(&s, &h)

	testing.expect(t, fk_focus(&h, FK_FIND), "focus find field")

	// Active IME composition: Escape cancels composition and does not call app.
	_ = dagda.begin_composition(&h.text_edit.session, "nihon", 0, 5)
	testing.expect(t, dagda.is_composing(&h.text_edit.session), "IME composing")
	fk_key(&h, sdl.K_ESCAPE)
	testing.expect(t, !dagda.is_composing(&h.text_edit.session), "Escape cancelled IME composition")
	testing.expect_value(t, len(s.calls), 0)

	// Active text drag: Escape cancels drag and does not call app.
	h.text_edit.dragging = true
	h.text_edit.drag_target_id = FK_FIND
	fk_key(&h, sdl.K_ESCAPE)
	testing.expect(t, !h.text_edit.dragging, "Escape cancelled text drag")
	testing.expect_value(t, len(s.calls), 0)

	// With neither IME nor drag active, Escape now reaches find.close.
	fk_key(&h, sdl.K_ESCAPE)
	testing.expect_value(t, len(s.calls), 1)
	if len(s.calls) == 1 {
		testing.expect_value(t, s.calls[0], "find.close")
	}
}

@(test)
test_field_keys_host_escape_consumers_keep_priority :: proc(t: ^testing.T) {
	s: Fk_State
	h: Host
	if !fk_host(t, &s, &h) { return }
	defer fk_destroy(&s, &h)

	testing.expect(t, fk_focus(&h, FK_FIND), "focus find field")

	// 1. Open menu.
	menu_open_bar(&h, 0, true, true)
	fk_key(&h, sdl.K_ESCAPE)
	testing.expect(t, !menu_is_open(&h.menu), "Escape closed menu")
	testing.expect_value(t, len(s.calls), 0)

	// 2. Open dropdown popup.
	dropdown_open(&h, &h.frame.dropdowns[0])
	fk_key(&h, sdl.K_ESCAPE)
	testing.expect(t, h.popup.kind == .None, "Escape closed dropdown")
	testing.expect_value(t, len(s.calls), 0)

	// 3. Open colour picker popup.
	h.popup = {kind = .Color, owner_id = FK_CP_BTN, highlighted = 0}
	fk_key(&h, sdl.K_ESCAPE)
	testing.expect(t, h.popup.kind == .None, "Escape closed colour picker")
	testing.expect_value(t, len(s.calls), 0)

	// 4. Open spelling popup.
	h.popup.kind = .Spelling
	fk_key(&h, sdl.K_ESCAPE)
	testing.expect(t, h.popup.kind == .None, "Escape closed spelling menu")
	testing.expect_value(t, len(s.calls), 0)

	// 5. Open command palette.
	_ = palette_open(&h, .Commands)
	testing.expect(t, palette_is_open(&h), "palette opened")
	fk_key(&h, sdl.K_ESCAPE)
	testing.expect(t, !palette_is_open(&h), "Escape closed command palette")
	testing.expect_value(t, len(s.calls), 0)

	// 6. Active pointer drag.
	h.pointer.active = true
	h.pointer.target_id = FK_BTN
	fk_key(&h, sdl.K_ESCAPE)
	testing.expect(t, !h.pointer.active, "Escape cancelled pointer drag")
	testing.expect_value(t, s.pointer_cancels, 1)
	testing.expect_value(t, len(s.calls), 0)

	// 7. Shown tooltip (handled at window event entry before key dispatch).
	h.tooltip.visible = true
	h.tooltip.has_target = true
	fk_window_key(&h, sdl.K_ESCAPE)
	testing.expect(t, !h.tooltip.visible, "Escape dismissed tooltip")
	testing.expect_value(t, len(s.calls), 0)

	// Once all host consumers are closed, Escape reaches find.close.
	fk_window_key(&h, sdl.K_ESCAPE)
	testing.expect_value(t, len(s.calls), 1)
	if len(s.calls) == 1 {
		testing.expect_value(t, s.calls[0], "find.close")
	}

	// 8. Active KeyTips (when no text field is focused) dismisses before global Escape.
	_ = text_edit_blur(&h.text_edit, nil)
	testing.expect(t, keytips_enter(&h), "enter KeyTips")
	fk_key(&h, sdl.K_ESCAPE)
	testing.expect(t, !h.keytips.active, "Escape dismissed KeyTips")
	testing.expect_value(t, len(s.calls), 1)
}

@(test)
test_field_keys_focus_request_precedence_and_rejection :: proc(t: ^testing.T) {
	s: Fk_State
	h: Host
	if !fk_host(t, &s, &h) { return }
	defer fk_destroy(&s, &h)

	// 1. Selection vs blur in both orders.
	testing.expect(t, fk_focus(&h, FK_FIND), "focus find")
	scope := focus_restore_enter(true)
	testing.expect(t, request_text_selection(FK_SLIDE_BODY, 0, 5), "queue selection")
	testing.expect(t, blur_text_focus(), "blur overrides selection")
	focus_restore_leave(scope, true)
	testing.expect(t, host_rebuild_frame(&h), "rebuild 1")
	testing.expect(t, !h.text_edit.focused, "blur won over earlier selection")

	testing.expect(t, fk_focus(&h, FK_FIND), "refocus find")
	scope = focus_restore_enter(true)
	testing.expect(t, blur_text_focus(), "queue blur")
	testing.expect(t, request_text_selection(FK_SLIDE_BODY, 1, 4), "selection overrides blur")
	focus_restore_leave(scope, true)
	testing.expect(t, host_rebuild_frame(&h), "rebuild 2")
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == FK_SLIDE_BODY, "selection won over earlier blur")
	testing.expect_value(t, h.text_edit.session.anchor, 1)
	testing.expect_value(t, h.text_edit.session.caret, 4)

	// 2. request_focus / request_text_focus vs blur in both orders.
	scope = focus_restore_enter(true)
	testing.expect(t, request_focus(FK_BTN), "queue button focus")
	testing.expect(t, blur_text_focus(), "blur overrides request_focus")
	focus_restore_leave(scope, true)
	testing.expect(t, host_rebuild_frame(&h), "rebuild 3")
	testing.expect(t, !h.text_edit.focused && !h.focus.has_focus, "blur won over earlier request_focus")

	testing.expect(t, fk_focus(&h, FK_FIND), "refocus find")
	scope = focus_restore_enter(true)
	testing.expect(t, blur_text_focus(), "queue blur")
	testing.expect(t, request_focus(FK_BTN), "request_focus overrides blur")
	focus_restore_leave(scope, true)
	testing.expect(t, host_rebuild_frame(&h), "rebuild 4")
	testing.expect(t, !h.text_edit.focused && h.focus.has_focus && h.focus.focused_id == FK_BTN, "request_focus won over earlier blur")

	testing.expect(t, fk_focus(&h, FK_SLIDE_BODY), "refocus slide body")
	scope = focus_restore_enter(true)
	testing.expect(t, request_text_focus(FK_FIND), "queue text focus")
	testing.expect(t, blur_text_focus(), "blur overrides request_text_focus")
	focus_restore_leave(scope, true)
	testing.expect(t, host_rebuild_frame(&h), "rebuild 5")
	testing.expect(t, !h.text_edit.focused, "blur won over earlier request_text_focus")

	testing.expect(t, fk_focus(&h, FK_SLIDE_BODY), "refocus slide body")
	scope = focus_restore_enter(true)
	testing.expect(t, blur_text_focus(), "queue blur")
	testing.expect(t, request_text_focus(FK_FIND), "request_text_focus overrides blur")
	focus_restore_leave(scope, true)
	testing.expect(t, host_rebuild_frame(&h), "rebuild 6")
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == FK_FIND, "request_text_focus won over earlier blur")

	// 3. Legacy restore_text_focus vs selection and request_focus in both orders.
	testing.expect(t, fk_focus(&h, FK_SLIDE_BODY), "focus slide body to save selection")
	h.text_edit.session.anchor = 2
	h.text_edit.session.caret = 5
	_ = text_edit_blur(&h.text_edit, nil)

	scope = focus_restore_enter(true)
	testing.expect(t, restore_text_focus(FK_SLIDE_BODY), "queue legacy restore")
	testing.expect(t, request_text_selection(FK_FIND, 0, 3), "selection overrides legacy restore")
	focus_restore_leave(scope, true)
	testing.expect(t, host_rebuild_frame(&h), "rebuild 7")
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == FK_FIND, "selection won over earlier legacy restore")
	testing.expect_value(t, h.text_edit.session.anchor, 0)
	testing.expect_value(t, h.text_edit.session.caret, 3)

	testing.expect(t, fk_focus(&h, FK_SLIDE_BODY), "refocus slide body to save again")
	h.text_edit.session.anchor = 2
	h.text_edit.session.caret = 5
	_ = text_edit_blur(&h.text_edit, nil)

	scope = focus_restore_enter(true)
	testing.expect(t, request_text_selection(FK_FIND, 0, 3), "queue selection")
	testing.expect(t, restore_text_focus(FK_SLIDE_BODY), "legacy restore overrides selection")
	focus_restore_leave(scope, true)
	testing.expect(t, host_rebuild_frame(&h), "rebuild 8")
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == FK_SLIDE_BODY, "legacy restore won over earlier selection")
	testing.expect_value(t, h.text_edit.session.anchor, 2)
	testing.expect_value(t, h.text_edit.session.caret, 5)

	_ = text_edit_blur(&h.text_edit, nil)
	scope = focus_restore_enter(true)
	testing.expect(t, restore_text_focus(FK_SLIDE_BODY), "queue legacy restore")
	testing.expect(t, request_focus(FK_BTN), "request_focus overrides legacy restore")
	focus_restore_leave(scope, true)
	testing.expect(t, host_rebuild_frame(&h), "rebuild 9")
	testing.expect(t, !h.text_edit.focused && h.focus.has_focus && h.focus.focused_id == FK_BTN, "request_focus won over earlier legacy restore")

	_ = focus_clear(&h.focus)
	testing.expect(t, fk_focus(&h, FK_SLIDE_BODY), "refocus slide body to save again")
	h.text_edit.session.anchor = 2
	h.text_edit.session.caret = 5
	_ = text_edit_blur(&h.text_edit, nil)

	scope = focus_restore_enter(true)
	testing.expect(t, request_focus(FK_BTN), "queue request_focus")
	testing.expect(t, restore_text_focus(FK_SLIDE_BODY), "legacy restore overrides request_focus")
	focus_restore_leave(scope, true)
	testing.expect(t, host_rebuild_frame(&h), "rebuild 10")
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == FK_SLIDE_BODY, "legacy restore won over earlier request_focus")
	testing.expect_value(t, h.text_edit.session.anchor, 2)
	testing.expect_value(t, h.text_edit.session.caret, 5)

	// 4. Rejected requests leave a pending successful request intact.
	_ = text_edit_blur(&h.text_edit, nil)
	scope = focus_restore_enter(true)
	testing.expect(t, request_text_selection(FK_FIND, 0, 3), "queue selection while unfocused")
	testing.expect(t, !blur_text_focus(), "rejected blur while unfocused")
	testing.expect(t, !request_focus(dagda.Object_Id(999)), "rejected missing request_focus")
	focus_restore_leave(scope, true)
	testing.expect(t, host_rebuild_frame(&h), "rebuild 11")
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == FK_FIND, "pending selection survived rejected calls")
	testing.expect_value(t, h.text_edit.session.anchor, 0)
	testing.expect_value(t, h.text_edit.session.caret, 3)

	scope = focus_restore_enter(true)
	testing.expect(t, blur_text_focus(), "queue blur while focused")
	testing.expect(t, !request_text_selection(FK_BTN, 0, 1), "rejected non-editable selection")
	testing.expect(t, !request_text_focus(FK_BTN), "rejected non-editable text focus")
	testing.expect(t, !request_focus(dagda.Object_Id(999)), "rejected missing request_focus")
	testing.expect(t, !restore_text_focus(FK_SLIDE_BODY), "rejected legacy restore while focused")
	focus_restore_leave(scope, true)
	testing.expect(t, host_rebuild_frame(&h), "rebuild 12")
	testing.expect(t, !h.text_edit.focused, "pending blur survived rejected calls")

	testing.expect(t, fk_focus(&h, FK_SLIDE_BODY), "save slide body for legacy restore rejection check")
	h.text_edit.session.anchor = 1
	h.text_edit.session.caret = 4
	_ = text_edit_blur(&h.text_edit, nil)
	scope = focus_restore_enter(true)
	testing.expect(t, restore_text_focus(FK_SLIDE_BODY), "queue legacy restore")
	testing.expect(t, !blur_text_focus(), "rejected blur while unfocused")
	testing.expect(t, !request_text_selection(FK_BTN, 0, 1), "rejected selection")
	testing.expect(t, !request_text_focus(FK_BTN), "rejected text focus")
	focus_restore_leave(scope, true)
	testing.expect(t, host_rebuild_frame(&h), "rebuild 13")
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == FK_SLIDE_BODY, "pending legacy restore survived rejected calls")
	testing.expect_value(t, h.text_edit.session.anchor, 1)
	testing.expect_value(t, h.text_edit.session.caret, 4)
}

@(test)
test_field_keys_up_down_pageup_pagedown :: proc(t: ^testing.T) {
	s: Fk_State
	h: Host
	if !fk_host(t, &s, &h) { return }
	defer fk_destroy(&s, &h)

	nav_actions := [13]dagda.Named_Action{
		{name = "find.up"},
		{name = "find.down"},
		{name = "find.pgup"},
		{name = "find.pgdn"},
		{name = "global.up"},
		{name = "global.down"},
		{name = "panel.up"},
		{name = "panel.down"},
		{name = "panel.pgup"},
		{name = "panel.pgdn"},
		{name = "chat.up"},
		{name = "chat.down"},
		{name = "chat.pgdn"},
	}
	nav_keymap :: `{"bindings": [
		{"keys": "up", "action": "find.up", "context": "find"},
		{"keys": "down", "action": "find.down", "context": "find"},
		{"keys": "pageup", "action": "find.pgup", "context": "find"},
		{"keys": "pagedown", "action": "find.pgdn", "context": "find"},
		{"keys": "up", "action": "global.up"},
		{"keys": "down", "action": "global.down"},
		{"keys": "up", "action": "panel.up", "context": "panel"},
		{"keys": "down", "action": "panel.down", "context": "panel"},
		{"keys": "pageup", "action": "panel.pgup", "context": "panel"},
		{"keys": "pagedown", "action": "panel.pgdn", "context": "panel"},
		{"keys": "up", "action": "chat.up", "context": "chat"},
		{"keys": "down", "action": "chat.down", "context": "chat"},
		{"keys": "pagedown", "action": "chat.pgdn", "context": "chat"}
	]}`
	h.app.actions = nav_actions[:]
	h.app.keymap = nav_keymap
	keymap_state_destroy(&h.keymap)
	testing.expect(t, host_rebuild_frame(&h))

	// 1. Single-line field with context "find": unmodified up/down/pageup/pagedown fire while keeping focus.
	testing.expect(t, fk_focus(&h, FK_FIND))
	fk_key(&h, sdl.K_DOWN)
	fk_key(&h, sdl.K_UP)
	fk_key(&h, sdl.K_PAGEDOWN)
	fk_key(&h, sdl.K_PAGEUP)
	// Modified strokes must NOT trigger unmodified bindings.
	fk_key(&h, sdl.K_DOWN, sdl.KMOD_SHIFT)
	fk_key(&h, sdl.K_UP, sdl.KMOD_CTRL)
	fk_key(&h, sdl.K_PAGEDOWN, sdl.KMOD_SHIFT)
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == FK_FIND)
	testing.expect_value(t, len(s.calls), 4)
	if len(s.calls) == 4 {
		testing.expect_value(t, s.calls[0], "find.down")
		testing.expect_value(t, s.calls[1], "find.up")
		testing.expect_value(t, s.calls[2], "find.pgdn")
		testing.expect_value(t, s.calls[3], "find.pgup")
	}

	// 2. Unscoped plain field: global up/down bindings must NOT hijack the text field.
	testing.expect(t, fk_focus(&h, FK_PLAIN))
	fk_key(&h, sdl.K_UP)
	fk_key(&h, sdl.K_DOWN)
	testing.expect_value(t, len(s.calls), 4)

	// 3. Multiline field inheriting scope context ("panel"): up/down stay with the multiline field.
	testing.expect(t, fk_focus(&h, FK_PANEL_NOTES))
	fk_key(&h, sdl.K_UP)
	fk_key(&h, sdl.K_DOWN)
	testing.expect_value(t, len(s.calls), 4)

	// 4. Single-line field in the same "panel" scope DOES receive panel-scoped up/down/pageup/pagedown.
	testing.expect(t, fk_focus(&h, FK_PANEL_TITLE))
	fk_key(&h, sdl.K_DOWN)
	fk_key(&h, sdl.K_PAGEUP)
	testing.expect_value(t, len(s.calls), 6)
	if len(s.calls) == 6 {
		testing.expect_value(t, s.calls[4], "panel.down")
		testing.expect_value(t, s.calls[5], "panel.pgup")
	}

	// 5. Multiline field with context attached directly to the field itself ("chat") DOES receive them.
	testing.expect(t, fk_focus(&h, FK_CHAT))
	fk_key(&h, sdl.K_UP)
	fk_key(&h, sdl.K_DOWN)
	fk_key(&h, sdl.K_PAGEDOWN)
	testing.expect_value(t, len(s.calls), 9)
	if len(s.calls) == 9 {
		testing.expect_value(t, s.calls[6], "chat.up")
		testing.expect_value(t, s.calls[7], "chat.down")
		testing.expect_value(t, s.calls[8], "chat.pgdn")
	}
}
