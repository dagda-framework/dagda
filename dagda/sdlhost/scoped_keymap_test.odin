#+test
package sdlhost

import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Scoped Tab / Ctrl+Enter actions and request_text_focus (#251).

@(private = "file")
SK_SLIDE :: dagda.Object_Id(1)
@(private = "file")
SK_FIELD_A :: dagda.Object_Id(2)
@(private = "file")
SK_FIELD_B :: dagda.Object_Id(3)
@(private = "file")
SK_DECK :: dagda.Object_Id(10)
@(private = "file")
SK_DIALOG :: dagda.Object_Id(40)

@(private = "file")
SK_KEYMAP :: `{"bindings": [
	{"keys": "tab", "action": "deck.cycle", "context": "deck"},
	{"keys": "shift-tab", "action": "deck.cycle_back", "context": "deck"},
	{"keys": "ctrl-enter", "action": "editor.next", "context": "editor"}
]}`

@(private = "file")
Sk_State :: struct {
	dialog_modal:   bool,
	next_opens_dialog, next_closes_dialog: bool,
	text_a, text_b: string,
	buf_a, buf_b:   [64]u8,
	calls:          [dynamic]string,
	members:        [1]dagda.Object_Id,
	dialog_members: [1]dagda.Object_Id,
	elements:       [3]dagda.Canvas_Element,
	editable:       [2]dagda.Object_Id,
	multi:          [2]dagda.Object_Id,
	tab_targets:    [1]dagda.Object_Id,
	scopes:         [dynamic]dagda.Focus_Scope,
	contexts:       [3]Key_Context,
	actions:        [3]dagda.Named_Action,
	items:          [1]Menu_Item,
	menus:          [1]Menu,
}

@(private = "file")
sk_canvas :: proc(data: rawptr) -> dagda.Canvas {
	s := (^Sk_State)(data)
	if len(s.scopes) > 1 {
		s.scopes[1].kind = s.dialog_modal ? .Modal : .Group
	}
	s.elements = {
		{info = {id = SK_SLIDE, role = "deck.slide"}, kind = .Button, text = "Slide", bounds = {20, 40, 160, 30}},
		{info = {id = SK_FIELD_A, role = "editor.a"}, kind = .Label, text = s.text_a, bounds = {220, 40, 240, 32}},
		{info = {id = SK_FIELD_B, role = "editor.b"}, kind = .Label, text = s.text_b, bounds = {220, 90, 240, 32}},
	}
	return {size = {640, 400}, elements = s.elements[:]}
}

@(private = "file")
sk_host :: proc(t: ^testing.T, s: ^Sk_State, h: ^Host, modal: bool) -> bool {
	s.text_a, s.text_b = "Title", "Body"
	s.editable = {SK_FIELD_A, SK_FIELD_B}
	s.multi = {SK_FIELD_A, SK_FIELD_B}
	s.tab_targets = {SK_FIELD_A}
	s.contexts = {{id = SK_DECK, name = "deck"}, {id = SK_FIELD_A, name = "editor"}, {id = SK_FIELD_B, name = "editor"}}
	s.actions = {{name = "deck.cycle"}, {name = "deck.cycle_back"}, {name = "editor.next"}}
	s.items = {{{id = dagda.Object_Id(50), role = "deck.item"}, "Item", true}}
	s.menus = {{"Deck", s.items[:]}}
	s.members = {SK_SLIDE}
	s.dialog_members = {SK_FIELD_B}
	s.dialog_modal = modal
	append(&s.scopes, dagda.Focus_Scope{id = SK_DECK, role = "deck", kind = .Group, members = s.members[:]})
	append(&s.scopes, dagda.Focus_Scope{id = SK_DIALOG, role = "dialog", kind = .Group, members = s.dialog_members[:]})
	h.viewport = {640, 400}
	h.app = App{
		title = "scoped", width = 640, height = 400, user_data = s,
		canvas = sk_canvas,
		text_edit = {enabled = true, on_commit = proc(data: rawptr, id: dagda.Object_Id, proposed: string) -> bool {
			s := (^Sk_State)(data)
			switch id {
			case SK_FIELD_A:
				if len(proposed) > len(s.buf_a) { return false }
				copy(s.buf_a[:], proposed); s.text_a = string(s.buf_a[:len(proposed)])
			case SK_FIELD_B:
				if len(proposed) > len(s.buf_b) { return false }
				copy(s.buf_b[:], proposed); s.text_b = string(s.buf_b[:len(proposed)])
			case:
				return false
			}
			return true
		}},
		editable_text_targets = s.editable[:],
		multiline_text_targets = s.multi[:],
		tab_text_targets = s.tab_targets[:],
		focus_scopes = s.scopes[:],
		menus = s.menus[:],
		actions = s.actions[:],
		key_contexts = s.contexts[:],
		keymap = SK_KEYMAP,
		on_action = proc(data: rawptr, inv: Action_Invocation) -> bool {
			s := (^Sk_State)(data)
			append(&s.calls, strings.clone(inv.name))
			if inv.name == "editor.next" {
				focus, ok := saved_text_focus()
				target := (ok && focus.id == SK_FIELD_A) ? SK_FIELD_B : SK_FIELD_A
				queued := request_text_focus(target)
				if s.next_opens_dialog { s.dialog_modal = true }
				if s.next_closes_dialog { s.dialog_modal = false }
				return queued
			}
			return true
		},
	}
	if !font_init(&h.font) {
		testing.expect(t, false, "font_init failed")
		return false
	}
	callback_host = h // as sdlhost.run sets for host-thread callbacks
	return host_rebuild_frame(h)
}

@(private = "file")
sk_destroy :: proc(s: ^Sk_State, h: ^Host) {
	callback_host = nil
	text_edit_destroy(&h.text_edit)
	delete(h.driver_menu_checks)
	delete(h.driver_menu_tree)
	delete(h.menu_walk_levels)
	delete(h.tooltips)
	delete(h.focus_scopes)
	delete(h.open_modals)
	delete(h.toolbar_memory)
	dagda.frame_destroy(&h.driver_frame)
	dagda.frame_destroy(&h.frame)
	font_destroy(&h.font)
	keymap_state_destroy(&h.keymap)
	delete(s.scopes)
	for c in s.calls { delete(c) }
	delete(s.calls)
}

@(private = "file")
sk_key :: proc(h: ^Host, k: sdl.Keycode, mod: sdl.Keymod = {}) {
	ev: sdl.Event
	ev.type = .KEY_DOWN
	ev.key.key = k
	ev.key.mod = mod
	rebuild, has_pe, pe := host_dispatch_key_event(h, &ev)
	if has_pe { delete(pe.text) }
	if rebuild { _ = host_rebuild_frame(h) }
}

@(private = "file")
sk_text :: proc(h: ^Host, text: string) {
	ev: sdl.Event
	ev.type = .TEXT_INPUT
	ev.text.text = strings.unsafe_string_to_cstring(text)
	_ = host_dispatch_text_event(h, &ev)
	_ = host_rebuild_frame(h)
}

@(test)
test_scoped_tab_ctrl_enter_and_unclaimed_paths :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) { testing.expect(t, false, "SDL_Init failed"); return }
	defer sdl.Quit()
	s: Sk_State
	h: Host
	defer sk_destroy(&s, &h)
	if !sk_host(t, &s, &h, false) { return }

	// Scoped Tab on the slide claims deck.cycle (no traversal, no other call).
	_ = host_set_keyboard_focus(&h, SK_SLIDE)
	sk_key(&h, sdl.K_TAB)
	testing.expect_value(t, len(s.calls), 1)
	testing.expect_value(t, s.calls[0], "deck.cycle")
	testing.expect(t, h.focus.has_focus && h.focus.focused_id == SK_SLIDE)
	sk_key(&h, sdl.K_TAB, sdl.KMOD_SHIFT)
	testing.expect_value(t, s.calls[1], "deck.cycle_back")

	// Ctrl+Enter in field A moves editing focus to field B by direct
	// transfer; typing then lands in B, and the caret started at its end.
	_ = host_set_keyboard_focus(&h, SK_FIELD_A)
	sk_key(&h, sdl.K_RETURN, sdl.KMOD_CTRL)
	testing.expect_value(t, s.calls[2], "editor.next")
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == SK_FIELD_B)
	testing.expect_value(t, h.text_edit.session.caret, len("Body"))
	sk_text(&h, "X")
	testing.expect_value(t, s.text_b, "BodyX")
	testing.expect_value(t, s.text_a, "Title")

	// Outside its context a scoped binding cannot consume Tab: in field A
	// (editor context, a tab_text_target) unclaimed Tab indents instead,
	// and in field B (editor, not a tab target) it traverses away.
	_ = host_set_keyboard_focus(&h, SK_FIELD_A)
	n := len(s.calls)
	sk_key(&h, sdl.K_TAB)
	testing.expect_value(t, len(s.calls), n)
	testing.expect_value(t, s.text_a, "Title\t") // tab inserted at the caret (end)
	_ = host_set_keyboard_focus(&h, SK_FIELD_B)
	sk_key(&h, sdl.K_TAB)
	testing.expect_value(t, len(s.calls), n)
	testing.expect(t, !h.text_edit.focused || h.text_edit.active_id != SK_FIELD_B)

	// An open menu keeps precedence: F10 opens it, Tab does not cycle.
	_ = host_set_keyboard_focus(&h, SK_SLIDE)
	sk_key(&h, sdl.K_F10)
	testing.expect(t, menu_is_open(&h.menu))
	sk_key(&h, sdl.K_TAB)
	testing.expect_value(t, len(s.calls), n)
	sk_key(&h, sdl.K_ESCAPE)
}

@(test)
test_scoped_request_respects_modal_trap :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) { testing.expect(t, false, "SDL_Init failed"); return }
	defer sdl.Quit()
	s: Sk_State
	h: Host
	defer sk_destroy(&s, &h)
	if !sk_host(t, &s, &h, true) { return }

	// Field B is inside the modal dialog. Ctrl+Enter's action requests
	// field A (outside the modal): refused, focus stays trapped in B.
	_ = host_set_keyboard_focus(&h, SK_FIELD_B)
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == SK_FIELD_B)
	sk_key(&h, sdl.K_RETURN, sdl.KMOD_CTRL)
	testing.expect_value(t, len(s.calls), 1) // the action ran...
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == SK_FIELD_B) // ...but could not move focus out
	sk_text(&h, "Y")
	testing.expect_value(t, s.text_b, "BodyY")
	testing.expect_value(t, s.text_a, "Title")
}

@(test)
test_scoped_request_across_modal_open_and_close :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) { testing.expect(t, false, "SDL_Init failed"); return }
	defer sdl.Quit()
	s: Sk_State
	h: Host
	defer sk_destroy(&s, &h)
	if !sk_host(t, &s, &h, false) { return }

	// The Ctrl+Enter action requests field B and opens the modal dialog
	// (containing B) on the same rebuild: the explicit target is inside
	// the trap, so it is focused there with its caret at the end.
	_ = host_set_keyboard_focus(&h, SK_FIELD_A)
	s.next_opens_dialog = true
	sk_key(&h, sdl.K_RETURN, sdl.KMOD_CTRL)
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == SK_FIELD_B)
	testing.expect_value(t, h.text_edit.session.caret, len("Body"))

	// The next Ctrl+Enter requests field A and closes the modal on the
	// same rebuild: close-time opener restoration must not overwrite the
	// explicit target — after exit, A is focused, caret at its end, and
	// typing lands in A.
	s.next_opens_dialog = false
	s.next_closes_dialog = true
	sk_key(&h, sdl.K_RETURN, sdl.KMOD_CTRL)
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == SK_FIELD_A)
	testing.expect_value(t, h.text_edit.session.caret, len("Title"))
	sk_text(&h, "!")
	testing.expect_value(t, s.text_a, "Title!")
	testing.expect_value(t, s.text_b, "Body")
}

@(test)
test_scoped_request_refused_across_modal_opening :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) { testing.expect(t, false, "SDL_Init failed"); return }
	defer sdl.Quit()
	s: Sk_State
	h: Host
	defer sk_destroy(&s, &h)
	if !sk_host(t, &s, &h, false) { return }

	// The action requests field A (outside) while the modal opens on the
	// same rebuild: the resolved trap refuses it, focus stays in B.
	_ = host_set_keyboard_focus(&h, SK_FIELD_B)
	s.next_opens_dialog = true
	sk_key(&h, sdl.K_RETURN, sdl.KMOD_CTRL)
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == SK_FIELD_B)
	sk_text(&h, "Y")
	testing.expect_value(t, s.text_b, "BodyY")
	testing.expect_value(t, s.text_a, "Title")
}
