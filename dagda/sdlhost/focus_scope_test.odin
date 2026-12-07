#+test
package sdlhost

import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

// #179 through the host's real key and mouse dispatch: tab order, a toolbar
// as one Tab stop with arrow keys inside, a modal that traps focus and returns
// it to its opener, focus notifications, pointer focus, the driver's focus op,
// and a rejected scope table.

@(private = "file") FS_TITLE :: dagda.Object_Id(1)  // editable field
@(private = "file") FS_BOLD :: dagda.Object_Id(2)   // toolbar
@(private = "file") FS_ITALIC :: dagda.Object_Id(3) // toolbar
@(private = "file") FS_SIZE :: dagda.Object_Id(4)   // toolbar
@(private = "file") FS_OPEN :: dagda.Object_Id(5)   // opens the dialog
@(private = "file") FS_HIDDEN :: dagda.Object_Id(6) // tab index -1
@(private = "file") FS_FIRST :: dagda.Object_Id(7)  // tab index 1
@(private = "file") FS_TOOLBAR :: dagda.Object_Id(20)
@(private = "file") FS_DIALOG :: dagda.Object_Id(50) // modal scope and its panel
@(private = "file") FS_NAME :: dagda.Object_Id(51)   // editable field in the dialog
@(private = "file") FS_OK :: dagda.Object_Id(52)
@(private = "file") FS_CANCEL :: dagda.Object_Id(53)
@(private = "file") FS_CONFIRM :: dagda.Object_Id(60) // nested modal scope and panel
@(private = "file") FS_YES :: dagda.Object_Id(61)

@(private = "file")
FS_App :: struct {
	title:         string,
	title_buf:     [64]u8,
	name:          string,
	name_buf:      [64]u8,
	dialog:        bool,
	confirm:       bool,
	elements:      [14]dagda.Canvas_Element,
	editable:      [2]dagda.Object_Id,
	toolbar:       [3]dagda.Object_Id,
	dialog_ids:    [4]dagda.Object_Id,
	confirm_ids:   [1]dagda.Object_Id,
	scopes:        [3]dagda.Focus_Scope,
	tab:           [2]dagda.Tab_Index,
	activations:   [dynamic]dagda.Object_Id,
	changes:       [dynamic]Focus_Change,
	key_calls:     int,
	key_path:      dagda.Focus_Path,
	key_focused:   bool,
}

@(private = "file")
fs_canvas :: proc(data: rawptr) -> dagda.Canvas {
	a := (^FS_App)(data)
	n := 0
	add :: proc(a: ^FS_App, n: ^int, id: dagda.Object_Id, role: string, kind: dagda.Element_Kind, text: string, r: dagda.Rect) {
		a.elements[n^] = {info = {id = id, role = role}, kind = kind, text = text, bounds = r}
		n^ += 1
	}
	add(a, &n, FS_FIRST, "doc.first", .Button, "First", {10, 10, 80, 30})
	add(a, &n, FS_TITLE, "doc.title", .Label, a.title, {100, 10, 200, 30})
	add(a, &n, FS_BOLD, "tool.bold", .Button, "B", {10, 50, 40, 30})
	add(a, &n, FS_ITALIC, "tool.italic", .Button, "I", {60, 50, 40, 30})
	add(a, &n, FS_SIZE, "tool.size", .Button, "12", {110, 50, 40, 30})
	add(a, &n, FS_OPEN, "doc.open", .Button, "Open", {10, 90, 80, 30})
	add(a, &n, FS_HIDDEN, "doc.hidden", .Button, "Hidden", {100, 90, 80, 30})
	if a.dialog {
		add(a, &n, FS_DIALOG, "dialog.panel", .Rectangle, "", {200, 120, 220, 160})
		add(a, &n, FS_NAME, "dialog.name", .Label, a.name, {210, 130, 200, 30})
		add(a, &n, FS_OK, "dialog.ok", .Button, "OK", {210, 240, 90, 30})
		add(a, &n, FS_CANCEL, "dialog.cancel", .Button, "Cancel", {310, 240, 90, 30})
		if a.confirm {
			add(a, &n, FS_CONFIRM, "confirm.panel", .Rectangle, "", {220, 170, 180, 60})
			add(a, &n, FS_YES, "confirm.yes", .Button, "Yes", {230, 180, 80, 30})
		}
	}
	return {size = {440, 300}, elements = a.elements[:n]}
}

@(private = "file")
fs_handle :: proc(data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	a := (^FS_App)(data)
	append(&a.activations, id)
	switch id {
	case FS_OPEN:
		a.dialog = true
		return true
	case FS_OK, FS_CANCEL:
		a.dialog = false
		return true
	}
	return false
}

@(private = "file")
fs_commit :: proc(data: rawptr, id: dagda.Object_Id, text: string) -> bool {
	a := (^FS_App)(data)
	if id == FS_TITLE {
		a.title = string(a.title_buf[:copy(a.title_buf[:], text)])
	} else {
		a.name = string(a.name_buf[:copy(a.name_buf[:], text)])
	}
	return true
}

@(private = "file")
fs_setup :: proc(t: ^testing.T, a: ^FS_App, h: ^Host) -> bool {
	a.title = string(a.title_buf[:copy(a.title_buf[:], "Quarterly")])
	a.name = string(a.name_buf[:copy(a.name_buf[:], "report")])
	a.editable = {FS_TITLE, FS_NAME}
	a.toolbar = {FS_BOLD, FS_ITALIC, FS_SIZE}
	a.dialog_ids = {FS_NAME, FS_OK, FS_CANCEL, FS_CONFIRM}
	a.confirm_ids = {FS_YES}
	a.scopes = {
		{id = FS_TOOLBAR, role = "doc.toolbar", kind = .Toolbar, members = a.toolbar[:]},
		{id = FS_DIALOG, role = "dialog", kind = .Modal, members = a.dialog_ids[:], initial = FS_NAME, has_initial = true},
		{id = FS_CONFIRM, role = "confirm", kind = .Modal, members = a.confirm_ids[:]},
	}
	a.tab = {{id = FS_FIRST, index = 1}, {id = FS_HIDDEN, index = -1}}
	h.viewport = {440, 300}
	h.app = App{
		user_data             = a,
		canvas                = fs_canvas,
		handle                = fs_handle,
		text_edit             = {enabled = true, on_commit = fs_commit},
		editable_text_targets = a.editable[:],
		focus_scopes          = a.scopes[:],
		tab_order             = a.tab[:],
		on_focus_change = proc(data: rawptr, c: Focus_Change) -> bool {
			append(&(^FS_App)(data).changes, c)
			return false
		},
		on_key = proc(data: rawptr, key: Key, mods: Key_Mods, repeat: bool) -> bool {
			a := (^FS_App)(data)
			a.key_calls += 1
			a.key_path, a.key_focused = current_focus_path()
			if key == .Escape && a.dialog {
				a.dialog = false
				return true
			}
			return false
		},
	}
	return testing.expect(t, font_init(&h.font) && host_rebuild_frame(h))
}

@(private = "file")
fs_teardown :: proc(a: ^FS_App, h: ^Host) {
	text_edit_destroy(&h.text_edit)
	delete(h.focus_scopes)
	delete(h.open_modals)
	delete(h.toolbar_memory)
	delete(h.tooltips)
	delete(h.rotations)
	dagda.frame_destroy(&h.driver_frame)
	dagda.frame_destroy(&h.frame)
	font_destroy(&h.font)
	delete(a.activations)
	delete(a.changes)
}

// fs_key dispatches a key down and up as the run loop does: rebuild when
// asked, then the observers (focus notifications).
@(private = "file")
fs_key :: proc(h: ^Host, key: sdl.Keycode, mod: sdl.Keymod = {}) {
	for type in ([?]sdl.EventType{.KEY_DOWN, .KEY_UP}) {
		ev: sdl.Event
		ev.type = type
		ev.key.key = key
		ev.key.mod = mod
		rebuild, has_pending, pending := host_dispatch_key_event(h, &ev)
		if has_pending {
			dagda.edit_destroy(&h.text_edit.session, &pending)
		}
		if rebuild {
			_ = host_rebuild_frame(h)
		}
		_ = host_sync_text_selection(h)
	}
}

@(private = "file")
fs_click :: proc(h: ^Host, x, y: f32) {
	for type in ([?]sdl.EventType{.MOUSE_BUTTON_DOWN, .MOUSE_BUTTON_UP}) {
		ev: sdl.Event
		ev.type = type
		ev.button.button = sdl.BUTTON_LEFT
		ev.button.clicks = 1
		ev.button.x = x
		ev.button.y = y
		_ = host_dispatch_mouse_event(h, &ev)
	}
	_ = host_sync_text_selection(h)
}

@(private = "file")
fs_focused :: proc(h: ^Host) -> dagda.Object_Id {
	id, ok := host_focused_id(h)
	return ok ? id : dagda.Object_Id(999)
}

@(test)
test_focus_scopes_tab_order_and_toolbar :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: FS_App
	h: Host
	defer fs_teardown(&a, &h)
	if !fs_setup(t, &a, &h) {
		return
	}
	// Tab: index 1 first, then declaration order; the toolbar is one stop;
	// index -1 is skipped; wraps.
	for want in ([?]dagda.Object_Id{FS_FIRST, FS_TITLE, FS_BOLD, FS_OPEN, FS_FIRST}) {
		fs_key(&h, sdl.K_TAB)
		testing.expect_value(t, fs_focused(&h), want)
	}
	testing.expect(t, h.text_edit.focused == false)
	for want in ([?]dagda.Object_Id{FS_OPEN, FS_BOLD, FS_TITLE}) {
		fs_key(&h, sdl.K_TAB, sdl.KMOD_LSHIFT)
		testing.expect_value(t, fs_focused(&h), want)
	}
	testing.expect(t, h.text_edit.focused, "Tab reached the field as a text session")

	// Toolbar: arrows move inside and wrap; Home/End; on_key never sees them.
	fs_key(&h, sdl.K_TAB)
	testing.expect_value(t, fs_focused(&h), FS_BOLD)
	calls := a.key_calls
	for step in ([?]struct{key: sdl.Keycode, want: dagda.Object_Id}{
		{sdl.K_RIGHT, FS_ITALIC}, {sdl.K_RIGHT, FS_SIZE}, {sdl.K_RIGHT, FS_BOLD},
		{sdl.K_LEFT, FS_SIZE}, {sdl.K_HOME, FS_BOLD}, {sdl.K_END, FS_SIZE},
	}) {
		fs_key(&h, step.key)
		testing.expect_value(t, fs_focused(&h), step.want)
	}
	testing.expect_value(t, a.key_calls, calls)
	// Up and Down are not on a horizontal toolbar's axis: they reach on_key,
	// which sees the focused path innermost first.
	fs_key(&h, sdl.K_DOWN)
	testing.expect_value(t, a.key_calls, calls + 1)
	testing.expect(t, a.key_focused && a.key_path.count == 2)
	testing.expect_value(t, a.key_path.entries[0].id, FS_SIZE)
	testing.expect_value(t, a.key_path.entries[1].id, FS_TOOLBAR)
	testing.expect(t, a.key_path.entries[1].is_scope && a.key_path.entries[1].kind == .Toolbar)
	// Leaving and coming back lands on the remembered member.
	fs_key(&h, sdl.K_TAB)
	testing.expect_value(t, fs_focused(&h), FS_OPEN)
	fs_key(&h, sdl.K_TAB, sdl.KMOD_LSHIFT)
	testing.expect_value(t, fs_focused(&h), FS_SIZE)
}

@(test)
test_focus_scopes_modal_trap_and_restore :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: FS_App
	h: Host
	defer fs_teardown(&a, &h)
	if !fs_setup(t, &a, &h) {
		return
	}
	// Open from the keyboard: focus Open, Enter.
	testing.expect(t, host_set_keyboard_focus(&h, FS_OPEN))
	fs_key(&h, sdl.K_RETURN)
	testing.expect(t, a.dialog)
	// Focus moved to the modal's initial element, an editable field (IME).
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == FS_NAME)
	path, focused := host_focus_path(&h)
	testing.expect(t, focused && path.count == 2 && path.entries[1].id == FS_DIALOG && path.entries[1].kind == .Modal)
	// Tab and Shift+Tab stay inside.
	for want in ([?]dagda.Object_Id{FS_OK, FS_CANCEL, FS_NAME, FS_OK}) {
		fs_key(&h, sdl.K_TAB)
		testing.expect_value(t, fs_focused(&h), want)
	}
	fs_key(&h, sdl.K_TAB, sdl.KMOD_LSHIFT)
	fs_key(&h, sdl.K_TAB, sdl.KMOD_LSHIFT)
	testing.expect_value(t, fs_focused(&h), FS_CANCEL)
	// A press outside is inert: no activation, focus unchanged.
	n := len(a.activations)
	fs_click(&h, 30, 100) // Open
	fs_click(&h, 120, 20) // the title field
	testing.expect_value(t, len(a.activations), n)
	testing.expect_value(t, fs_focused(&h), FS_CANCEL)
	// Driver focus op: innermost first, the active modal named.
	reply, _ := host_focus_op(&h, h.frame, {})
	defer delete(reply)
	testing.expect(t, strings.contains(reply, `"path":[{"id":53,"role":"dialog.cancel","scope":false,"element_kind":"button","text_field":false},{"id":50,"role":"dialog","scope":true,"kind":"modal"}],"modal":50`), reply)
	// Escape closes it (on_key): focus returns to the opener.
	fs_key(&h, sdl.K_ESCAPE)
	testing.expect(t, !a.dialog)
	testing.expect_value(t, fs_focused(&h), FS_OPEN)
	_, still := dagda.focus_active_modal(h.frame)
	testing.expect(t, !still)

	// A field as the opener gets its selection back.
	testing.expect(t, host_set_keyboard_focus(&h, FS_TITLE))
	h.text_edit.session.anchor, h.text_edit.session.caret = 1, 4
	a.dialog = true
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, fs_focused(&h), FS_NAME)
	fs_key(&h, sdl.K_TAB)
	fs_key(&h, sdl.K_RETURN) // OK closes
	testing.expect(t, !a.dialog)
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == FS_TITLE)
	testing.expect_value(t, h.text_edit.session.anchor, 1)
	testing.expect_value(t, h.text_edit.session.caret, 4)
}

@(test)
test_focus_scopes_notifications_and_pointer :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: FS_App
	h: Host
	defer fs_teardown(&a, &h)
	if !fs_setup(t, &a, &h) {
		return
	}
	expect_changes :: proc(t: ^testing.T, a: ^FS_App, want: []Focus_Change, loc := #caller_location) {
		testing.expectf(t, len(a.changes) == len(want), "changes %v, want %v", a.changes[:], want, loc = loc)
		for w, i in want {
			if i < len(a.changes) {
				testing.expect_value(t, a.changes[i], w, loc = loc)
			}
		}
		clear(&a.changes)
	}
	fs_key(&h, sdl.K_TAB) // -> First
	expect_changes(t, &a, {{id = FS_FIRST, entered = true}})
	fs_key(&h, sdl.K_TAB) // -> Title
	fs_key(&h, sdl.K_TAB) // -> toolbar: left Title, entered the scope, then Bold
	expect_changes(t, &a, {
		{id = FS_FIRST, entered = false}, {id = FS_TITLE, entered = true},
		{id = FS_TITLE, entered = false}, {id = FS_TOOLBAR, is_scope = true, entered = true}, {id = FS_BOLD, entered = true},
	})
	fs_key(&h, sdl.K_RIGHT) // inside the toolbar: the scope is unchanged
	expect_changes(t, &a, {{id = FS_BOLD, entered = false}, {id = FS_ITALIC, entered = true}})
	fs_key(&h, sdl.K_TAB) // leaving: element, then scope, innermost first
	expect_changes(t, &a, {
		{id = FS_ITALIC, entered = false}, {id = FS_TOOLBAR, is_scope = true, entered = false}, {id = FS_OPEN, entered = true},
	})

	// Pointer: a press on a toolbar member takes focus and activates; a press
	// on a button in no scope activates without focus, as before #179.
	testing.expect(t, focus_clear(&h.focus))
	_ = host_sync_text_selection(&h)
	clear(&a.changes)
	fs_click(&h, 130, 60) // Size
	testing.expect_value(t, fs_focused(&h), FS_SIZE)
	testing.expect_value(t, a.activations[len(a.activations) - 1], FS_SIZE)
	expect_changes(t, &a, {{id = FS_TOOLBAR, is_scope = true, entered = true}, {id = FS_SIZE, entered = true}})
	testing.expect(t, focus_clear(&h.focus))
	fs_click(&h, 30, 20) // First
	testing.expect_value(t, a.activations[len(a.activations) - 1], FS_FIRST)
	_, focused := host_focused_id(&h)
	testing.expect(t, !focused, "a press outside any scope does not take focus")
}

// A rejected table (a cycle) resolves no scopes: the frame says why, the
// driver reports it, and Tab is plain declaration order.
@(test)
test_focus_scopes_rejected_table :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: FS_App
	h: Host
	defer fs_teardown(&a, &h)
	if !fs_setup(t, &a, &h) {
		return
	}
	self := [?]dagda.Object_Id{FS_TOOLBAR, FS_BOLD}
	a.scopes[0].members = self[:]
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, h.frame.focus_scope_error, dagda.Focus_Scope_Error.Cycle)
	testing.expect_value(t, len(h.frame.focus_scopes), 0)
	reply, _ := host_focus_op(&h, h.frame, {})
	defer delete(reply)
	testing.expect(t, strings.contains(reply, `"scope_error":"cycle"`), reply)
	for want in ([?]dagda.Object_Id{FS_FIRST, FS_TITLE, FS_BOLD, FS_ITALIC}) {
		fs_key(&h, sdl.K_TAB)
		testing.expect_value(t, fs_focused(&h), want)
	}
}

// Review of 9042719 (1): with a modal open, a press on empty canvas is inert
// too: the modal's field keeps text focus and its preedit survives.
@(test)
test_focus_scopes_modal_empty_press_keeps_field_and_preedit :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: FS_App
	h: Host
	defer fs_teardown(&a, &h)
	if !fs_setup(t, &a, &h) {
		return
	}
	a.dialog = true
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == FS_NAME)
	testing.expect_value(t, dagda.begin_composition(&h.text_edit.session, "かな", 0, 2), dagda.Edit_Error.None)
	n := len(a.activations)
	fs_click(&h, 420, 20) // empty canvas, outside the dialog
	fs_click(&h, 210, 200) // empty canvas inside the dialog panel, no element hit
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == FS_NAME)
	testing.expect(t, dagda.is_composing(&h.text_edit.session), "the preedit survives")
	testing.expect_value(t, len(a.activations), n)
	_ = dagda.cancel_composition(&h.text_edit.session)
	// Without a modal, an empty press still blurs the field, as before #179.
	a.dialog = false
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, host_set_keyboard_focus(&h, FS_TITLE))
	fs_click(&h, 420, 20)
	testing.expect(t, !h.text_edit.focused)
}

// Review of 9042719 (2): a modal that closes while its children stay in the
// frame (it became modeless) still returns focus to its opener, and nested
// modals unwind to each opener in turn.
@(test)
test_focus_scopes_modal_close_with_live_children :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: FS_App
	h: Host
	defer fs_teardown(&a, &h)
	if !fs_setup(t, &a, &h) {
		return
	}
	testing.expect(t, host_set_keyboard_focus(&h, FS_OPEN))
	fs_key(&h, sdl.K_RETURN) // opens the dialog: opener Open
	fs_key(&h, sdl.K_TAB)
	testing.expect_value(t, fs_focused(&h), FS_OK)
	a.confirm = true // nested modal: opener OK
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, fs_focused(&h), FS_YES)
	path, _ := host_focus_path(&h)
	testing.expect(t, path.count == 3 && path.entries[1].id == FS_CONFIRM && path.entries[2].id == FS_DIALOG)
	// The confirm turns modeless; Yes is still in the frame and focused, but
	// focus returns to its opener, OK, inside the dialog that stays open.
	a.scopes[2].kind = .Group
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, fs_focused(&h), FS_OK)
	m, _ := dagda.focus_active_modal(h.frame)
	testing.expect_value(t, m, FS_DIALOG)
	// The dialog turns modeless too, children all live: back to Open.
	a.scopes[1].kind = .Group
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, fs_focused(&h), FS_OPEN)
	testing.expect_value(t, len(h.open_modals), 0)

	// Both nested modals close in one rebuild: the lowest one's opener wins.
	a.scopes[1].kind, a.scopes[2].kind = .Modal, .Modal
	a.confirm = false
	testing.expect(t, host_rebuild_frame(&h)) // dialog reopens (elements still drawn): opener Open
	testing.expect_value(t, fs_focused(&h), FS_NAME)
	a.confirm = true
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, fs_focused(&h), FS_YES)
	a.scopes[1].kind, a.scopes[2].kind = .Group, .Group
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, fs_focused(&h), FS_OPEN)
}

// The two minimal reproductions from the 9042719 review, kept verbatim in
// shape: reconcile with a live child, and an empty press inside a modal.
@(test)
test_focus_scopes_review_minimal_cases :: proc(t: ^testing.T) {
	{
		h: Host
		els := [2]dagda.Resolved_Element{
			{info = {id = 1}, kind = .Button, actions = {.Activate}},
			{info = {id = 2}, kind = .Button, actions = {.Activate}},
		}
		h.frame.elements = els[:]
		h.focus.has_focus = true
		h.focus.focused_id = 2
		append(&h.open_modals, Open_Modal{scope = 3, opener = {kind = .Button, id = 1}})
		defer delete(h.open_modals)
		host_reconcile_modals(&h)
		testing.expect_value(t, h.focus.focused_id, dagda.Object_Id(1))
	}
	{
		h: Host
		els := [1]dagda.Resolved_Element{{info = {id = 2}, kind = .Label, bounds = {0, 0, 50, 50}}}
		members := [1]dagda.Object_Id{2}
		scopes := [1]dagda.Focus_Scope{{id = 3, kind = .Modal, members = members[:]}}
		h.frame.elements = els[:]
		h.frame.focus_scopes = scopes[:]
		h.app.text_edit.enabled = true
		h.app.editable_text_targets = members[:]
		h.text_edit.focused = true
		h.text_edit.active_id = 2
		ev: sdl.Event
		ev.type = .MOUSE_BUTTON_DOWN
		ev.button.button = sdl.BUTTON_LEFT
		ev.button.x, ev.button.y = 150, 150
		_ = host_dispatch_mouse_event(&h, &ev)
		testing.expect(t, h.text_edit.focused)
	}
}

// A Modal is a boundary for toolbars (review of b4829b6): Toolbar 44 lists
// button 11 and Modal 55; the modal holds buttons 12 and 13 and its own
// Toolbar 66 (14, 15). The outer toolbar must not collapse the modal's
// buttons into one stop, nor steer them with its arrows, while the toolbar
// inside the modal is still one stop with arrows inside it.
@(test)
test_focus_scopes_modal_inside_toolbar :: proc(t: ^testing.T) {
	h: Host
	defer delete(h.toolbar_memory)
	els := [?]dagda.Resolved_Element{
		{info = {id = 11}, kind = .Button, actions = {.Activate}}, {info = {id = 12}, kind = .Button, actions = {.Activate}}, {info = {id = 13}, kind = .Button, actions = {.Activate}},
		{info = {id = 14}, kind = .Button, actions = {.Activate}}, {info = {id = 15}, kind = .Button, actions = {.Activate}},
	}
	outer := [?]dagda.Object_Id{11, 55}
	dialog := [?]dagda.Object_Id{12, 13, 66}
	inner := [?]dagda.Object_Id{14, 15}
	scopes := [?]dagda.Focus_Scope{
		{id = 44, kind = .Toolbar, members = outer[:]},
		{id = 55, kind = .Modal, members = dialog[:]},
		{id = 66, kind = .Toolbar, members = inner[:]},
	}
	h.frame.elements = els[:]
	h.frame.focus_scopes = scopes[:]
	focused :: proc(h: ^Host) -> dagda.Object_Id {
		id, ok := host_focused_id(h)
		return ok ? id : 0
	}
	arrow :: proc(h: ^Host, key: sdl.Keycode) -> bool {
		ev: sdl.Event
		ev.type = .KEY_DOWN
		ev.key.key = key
		consumed, _ := host_toolbar_arrow(h, &ev)
		return consumed
	}

	testing.expect_value(t, dagda.focus_outer_toolbar(h.frame, 12), -1)
	testing.expect_value(t, dagda.focus_inner_toolbar(h.frame, 12), -1)
	testing.expect_value(t, dagda.focus_outer_toolbar(h.frame, 14), 2)
	testing.expect_value(t, dagda.focus_outer_toolbar(h.frame, 11), 0)
	testing.expect(t, !dagda.focus_toolbar_member(h.frame, 0, 12), "the outer toolbar stops at the modal")

	// Forward: 12, 13, the inner toolbar's one stop (14), then wrap to 12.
	_ = host_set_keyboard_focus(&h, 12)
	for want in ([?]dagda.Object_Id{13, 14, 12, 13}) {
		_ = host_step_keyboard_focus(&h, false)
		testing.expect_value(t, focused(&h), want)
	}
	// Arrows on a modal button not in an inner toolbar: not the outer toolbar's.
	_ = host_set_keyboard_focus(&h, 12)
	for key in ([?]sdl.Keycode{sdl.K_RIGHT, sdl.K_LEFT, sdl.K_HOME, sdl.K_END}) {
		testing.expect(t, !arrow(&h, key), "outer toolbar arrows must not consume keys on modal buttons")
		testing.expect_value(t, focused(&h), 12)
	}
	// Inside the inner toolbar: arrows wrap over 14 and 15 only.
	_ = host_set_keyboard_focus(&h, 14)
	for step in ([?]struct{key: sdl.Keycode, want: dagda.Object_Id}{
		{sdl.K_RIGHT, 15}, {sdl.K_RIGHT, 14}, {sdl.K_LEFT, 15}, {sdl.K_HOME, 14}, {sdl.K_END, 15},
	}) {
		testing.expect(t, arrow(&h, step.key), "inner toolbar arrows")
		testing.expect_value(t, focused(&h), step.want)
	}
	// Reverse from 12: the inner toolbar's stop (14), 13, 12, and wrap.
	_ = host_set_keyboard_focus(&h, 12)
	for want in ([?]dagda.Object_Id{14, 13, 12, 14}) {
		_ = host_step_keyboard_focus(&h, true)
		testing.expect_value(t, focused(&h), want)
	}

	// With the modal closed, the outer toolbar is one Tab stop again.
	h.frame.elements = els[:1]
	h.frame.focus_scopes = scopes[:1] // the host resolves only live scopes
	_ = host_set_keyboard_focus(&h, 11)
	_ = host_step_keyboard_focus(&h, false)
	testing.expect_value(t, focused(&h), 11)
}
