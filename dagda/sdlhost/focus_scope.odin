package sdlhost

// Focus scopes, explicit tab order, focus notifications and the focused path
// in the host (#179). The declared types and pure path procs are in
// dagda/focus_scope.odin; docs/focus-scopes.md is the guide.
//
// - Tab order: host_tab_stops orders the window's Tab stops (buttons and
//   editable fields) by Tab_Index, collapses each Toolbar to one stop, and
//   keeps only the open modal's stops while one is open.
// - Toolbars: arrow keys (by axis), Home and End move inside the innermost
//   toolbar of a focused button; the toolbar remembers its last member.
// - Modals: when a Modal scope becomes live, focus moves into it and the
//   previous focus is kept as its opener; while it is open, focus cannot leave
//   it and pointer presses outside it are inert; when it closes, focus returns
//   to the opener.
// - Notifications: App.on_focus_change hears which elements and scopes focus
//   left and entered, after each event, rebuild or driver command.
// - Driver: the read op {"op":"focus"} reports the focused path.

import "core:fmt"
import "core:slice"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// Focus_Change is one focus notification: focus entered (or left) element or
// scope id.
Focus_Change :: struct {
	id:       dagda.Object_Id,
	is_scope: bool,
	entered:  bool,
}

// Focus_Change_Handler observes focus changes on the host thread. For one
// focus move it is called first for each element and scope focus left,
// innermost first, then for each one focus entered, outermost first. Return
// true to rebuild the frame (for example, to close a popover focus left).
Focus_Change_Handler :: proc(user_data: rawptr, change: Focus_Change) -> bool

@(private = "package")
Focus_Opener_Kind :: enum {
	None,
	Button,
	Text,
}

// What had keyboard focus when a modal opened.
@(private = "package")
Focus_Opener :: struct {
	kind:   Focus_Opener_Kind,
	id:     dagda.Object_Id,
	anchor: int,
	caret:  int,
}

@(private = "package")
Open_Modal :: struct {
	scope:  dagda.Object_Id,
	opener: Focus_Opener,
}

@(private = "package")
Toolbar_Memory :: struct {
	scope:  dagda.Object_Id,
	member: dagda.Object_Id,
}

// Bounds the notify-and-rebuild cycle when an observer's rebuild keeps
// moving focus. A change left unreported is reported at the next sync.
@(private = "file")
FOCUS_SYNC_LIMIT :: 4

// host_resolve_focus_scopes validates the app's scope table and copies the
// live scopes into the frame: a scope is live when it contains, directly or
// through child scopes, an element present in the frame (so a dialog's modal
// scope is open exactly while its elements are). An invalid table (a cycle,
// or nesting deeper than dagda.FOCUS_SCOPE_DEPTH_MAX) resolves no scopes and
// sets frame.focus_scope_error.
@(private = "package")
host_resolve_focus_scopes :: proc(h: ^Host) -> bool {
	clear(&h.focus_scopes)
	h.frame.focus_scopes = nil
	h.frame.tab_order = h.app.tab_order
	declared := h.app.focus_scopes
	err := dagda.focus_scopes_validate(declared)
	h.frame.focus_scope_error = err
	if err != h.focus_scope_error_reported && err != .None {
		fmt.eprintfln("dagda: App.focus_scopes rejected (%v); no focus scopes this frame", err)
	}
	h.focus_scope_error_reported = err
	if err != .None || len(declared) == 0 {
		return popover_append_focus_scope(h)
	}
	live, alloc_err := make([]bool, len(declared))
	if alloc_err != nil {
		return false
	}
	defer delete(live)
	scope_at :: proc(scopes: []dagda.Focus_Scope, id: dagda.Object_Id) -> int {
		for s, i in scopes {
			if s.id == id {
				return i
			}
		}
		return -1
	}
	for s, i in declared {
		if _, found := dagda.find(h.frame, s.id); found {
			live[i] = true
			continue
		}
		for m in s.members {
			if scope_at(declared, m) >= 0 {
				continue
			}
			if _, found := dagda.find(h.frame, m); found {
				live[i] = true
				break
			}
		}
	}
	// A scope with a live child is live. Validation ruled out cycles, so this
	// settles within len(declared) rounds.
	for _ in 0 ..< len(declared) {
		changed := false
		for s, i in declared {
			if live[i] {
				continue
			}
			for m in s.members {
				if j := scope_at(declared, m); j >= 0 && live[j] {
					live[i] = true
					changed = true
					break
				}
			}
		}
		if !changed {
			break
		}
	}
	for s, i in declared {
		if live[i] {
			if _, e := append(&h.focus_scopes, s); e != nil {
				clear(&h.focus_scopes)
				return false
			}
		}
	}
	h.frame.focus_scopes = h.focus_scopes[:]
	return popover_append_focus_scope(h)
}

// host_focused_id is the element with keyboard focus: the focused editable
// field, else the focused button.
@(private = "package")
host_focused_id :: proc(h: ^Host) -> (id: dagda.Object_Id, ok: bool) {
	if h.text_edit.focused {
		return h.text_edit.active_id, true
	}
	if h.focus.has_focus {
		if is_focusable_id(h.frame, h.focus.focused_id) {
			return h.focus.focused_id, true
		}
	}
	return 0, false
}

// host_focus_path is the window's focused path, innermost first (see
// dagda.Focus_Path). It reads live focus, so during key dispatch it reflects
// any blur or focus change an earlier stage made for the same event. It does
// not allocate.
@(private = "package")
host_focus_path :: proc(h: ^Host) -> (path: dagda.Focus_Path, focused: bool) {
	id, ok := host_focused_id(h)
	if !ok {
		return {}, false
	}
	if link, is_link := dagda.text_link_find_action(h.frame, id); is_link {
		path.entries[0] = {id = link.action_id, role = link.role, is_scope = false}
		path.count = 1
		if el_path, el_ok := dagda.focus_path_of(h.frame, link.id); el_ok {
			for i := 1; i < el_path.count && path.count < len(path.entries); i += 1 {
				path.entries[path.count] = el_path.entries[i]
				path.count += 1
			}
		}
		return path, true
	}
	return dagda.focus_path_of(h.frame, id)
}

// current_focus_path reports the window's focused path, innermost first:
// entries[0] is the focused editable field or button, then the scopes that
// contain it, outward. focused is false when nothing has keyboard focus, or
// when called off the host thread. Call it on the host thread: from
// App.handle, on_key, on_focus_change, a menu command, or a builder.
current_focus_path :: proc() -> (path: dagda.Focus_Path, focused: bool) {
	h := callback_host
	if h == nil {
		h = dispatch_host
	}
	if h == nil {
		return {}, false
	}
	return host_focus_path(h)
}

// host_set_keyboard_focus gives keyboard focus to element id: an editable
// field gets a text session, a button the focus ring.
@(private = "package")
host_set_keyboard_focus :: proc(h: ^Host, id: dagda.Object_Id) -> bool {
	if text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, id) {
		if h.text_edit.focused && h.text_edit.active_id == id {
			return focus_clear(&h.focus)
		}
		c1 := focus_clear(&h.focus)
		c2 := text_edit_focus_id(&h.text_edit, h.ime_window, &h.font, h.frame, h.app.text_edit, id, h.app.editable_text_targets, h.app.multiline_text_targets)
		return c1 || c2
	}
	c1 := text_edit_blur(&h.text_edit, h.ime_window)
	c2 := focus_cancel_pending_space(&h.focus)
	// A button took keyboard focus: the field's session is not coming back.
	h.text_edit.has_saved = false
	if !h.focus.has_focus || h.focus.focused_id != id {
		h.focus.has_focus = true
		h.focus.focused_id = id
		return true
	}
	return c1 || c2
}

@(private = "file")
Tab_Candidate :: struct {
	id:      dagda.Object_Id,
	index:   int,
	decl:    int,
	toolbar: int, // outermost toolbar scope index, or -1
}

// host_in_modal reports whether element id may take focus while the active
// modal (if any) is open.
@(private = "package")
host_in_modal :: proc(h: ^Host, id: dagda.Object_Id) -> bool {
	modal, has_modal := dagda.focus_active_modal(h.frame)
	if !has_modal {
		return true
	}
	if link, is_link := dagda.text_link_find_action(h.frame, id); is_link {
		return dagda.focus_scope_contains(h.frame, modal, link.id)
	}
	return dagda.focus_scope_contains(h.frame, modal, id)
}

// host_toolbar_stop is the member a Toolbar's single Tab stop focuses: the
// focused member, else the one it last had, else its initial member, else
// fallback (its first member in tab order).
@(private = "file")
host_toolbar_stop :: proc(h: ^Host, ti: int, fallback: dagda.Object_Id) -> dagda.Object_Id {
	scope := h.frame.focus_scopes[ti]
	usable :: proc(h: ^Host, ti: int, id: dagda.Object_Id) -> bool {
		el, found := dagda.find(h.frame, id)
		return found && is_tab_target(el, h.app.text_edit, h.app.editable_text_targets) &&
			dagda.focus_toolbar_member(h.frame, ti, id) && host_in_modal(h, id)
	}
	if cur, ok := host_focused_id(h); ok && usable(h, ti, cur) {
		return cur
	}
	for m in h.toolbar_memory {
		if m.scope == scope.id && usable(h, ti, m.member) {
			return m.member
		}
	}
	if scope.has_initial && usable(h, ti, scope.initial) {
		return scope.initial
	}
	return fallback
}

// host_tab_stops appends the window's Tab stops in order: buttons and
// editable fields by tab index (positive first, ascending; then 0 in
// declaration order; negative left out), each Toolbar collapsed to one stop,
// and only the active modal's stops while a modal is open. With no scopes and
// no tab order this is declaration order, as before #179.
//
// anchor, when set, is a disabled button (#243) placed among the stops as if
// it still were one (its own stop even inside a Toolbar), so Tab can step
// from it; the caller never focuses it.
@(private = "package")
host_tab_stops :: proc(h: ^Host, out: ^[dynamic]dagda.Object_Id, anchor: Maybe(dagda.Object_Id) = nil) -> bool {
	cands := make([dynamic]Tab_Candidate, 0, 32)
	defer delete(cands)
	scoped := len(h.frame.focus_scopes) > 0
	anchor_id, has_anchor := anchor.?
	for el, i in h.frame.elements {
		is_anchor := has_anchor && el.info.id == anchor_id
		is_target := is_tab_target(el, h.app.text_edit, h.app.editable_text_targets)
		has_links := el.kind == .Label && !el.disabled && len(h.frame.text_links) > 0 && dagda.text_has_links(h.frame, el.info.id)
		if !is_anchor && !is_target && !has_links {
			continue
		}
		index := dagda.tab_index_of(h.frame, el.info.id)
		toolbar := scoped && !is_anchor && is_target ? dagda.focus_outer_toolbar(h.frame, el.info.id) : -1
		if is_anchor && index < 0 && scoped && dagda.focus_outer_toolbar(h.frame, el.info.id) >= 0 {
			index = 0 // a toolbar member out of Tab order: its toolbar's place
		}
		// A toolbar member out of Tab order still makes its toolbar a stop.
		if index < 0 && toolbar < 0 {
			continue
		}
		if scoped && !host_in_modal(h, el.info.id) {
			continue
		}
		if is_anchor || is_target {
			if _, err := append(&cands, Tab_Candidate{el.info.id, max(index, 0), i, toolbar}); err != nil {
				return false
			}
		}
		if has_links && index >= 0 {
			for link in h.frame.text_links {
				if link.id != el.info.id {
					continue
				}
				if _, err := append(&cands, Tab_Candidate{link.action_id, max(index, 0), i, -1}); err != nil {
					return false
				}
			}
		}
	}
	slice.stable_sort_by(cands[:], proc(a, b: Tab_Candidate) -> bool {
		// index > 0 first, ascending; then 0. Stable: declaration order.
		if (a.index > 0) != (b.index > 0) {
			return a.index > 0
		}
		return a.index > 0 && a.index < b.index
	})
	emitted := make([dynamic]int, 0, 4)
	defer delete(emitted)
	outer: for c in cands {
		id := c.id
		if c.toolbar >= 0 {
			for t in emitted {
				if t == c.toolbar {
					continue outer
				}
			}
			if _, err := append(&emitted, c.toolbar); err != nil {
				return false
			}
			id = host_toolbar_stop(h, c.toolbar, c.id)
		}
		if _, err := append(out, id); err != nil {
			return false
		}
	}
	return true
}

// host_step_keyboard_focus moves the single keyboard target forward (Tab) or
// backward (Shift+Tab) through the Tab stops (host_tab_stops), wrapping at
// both ends. With nothing to focus it clears focus.
host_step_keyboard_focus :: proc(h: ^Host, backward: bool) -> bool {
	stops := make([dynamic]dagda.Object_Id, 0, 32)
	defer delete(stops)
	// A button disabled while it had focus (#243) is where Tab resumes.
	anchor: Maybe(dagda.Object_Id)
	if _, focused := host_focused_id(h); !focused && h.focus.has_anchor {
		if el, found := dagda.find(h.frame, h.focus.anchor_id); found && !is_tab_target(el, h.app.text_edit, h.app.editable_text_targets) {
			anchor = h.focus.anchor_id
		}
	}
	if !host_tab_stops(h, &stops, anchor) {
		return false
	}
	anchor_at := -1
	if a, ok := anchor.?; ok {
		for s, i in stops {
			if s == a {
				anchor_at = i
				break
			}
		}
		if anchor_at >= 0 {
			ordered_remove(&stops, anchor_at)
		}
	}
	if len(stops) == 0 {
		c1 := focus_clear(&h.focus)
		c2 := text_edit_blur(&h.text_edit, h.ime_window)
		return c1 || c2
	}
	cur := -1
	if id, ok := host_focused_id(h); ok {
		if el, found := dagda.find(h.frame, id); found && el.focus == .Composite_Part { id = el.focus_owner }
		for s, i in stops {
			if s == id {
				cur = i
				break
			}
		}
	}
	next: int
	switch {
	case cur < 0 && anchor_at >= 0:
		// The anchor sat just before stops[anchor_at] (now removed).
		next = backward ? (anchor_at - 1 + len(stops)) % len(stops) : anchor_at % len(stops)
	case cur < 0:  next = backward ? len(stops) - 1 : 0
	case backward: next = (cur - 1 + len(stops)) % len(stops)
	case:          next = (cur + 1) % len(stops)
	}
	return host_set_keyboard_focus(h, stops[next])
}

// host_toolbar_arrow moves focus inside the innermost Toolbar containing the
// focused button: Left/Right (Horizontal), Up/Down (Vertical) or both step
// and wrap, Home and End go to the ends. Members are its buttons and fields
// in declaration order. consumed is false for any other key or focus.
@(private = "package")
host_toolbar_arrow :: proc(h: ^Host, ev: ^sdl.Event) -> (consumed: bool, changed: bool) {
	if ev.type != .KEY_DOWN || h.text_edit.focused || !h.focus.has_focus || len(h.frame.focus_scopes) == 0 {
		return false, false
	}
	if (ev.key.mod & (sdl.KMOD_CTRL | sdl.KMOD_ALT | sdl.KMOD_GUI | sdl.KMOD_SHIFT)) != {} {
		return false, false
	}
	cur, ok := host_focused_id(h)
	if !ok {
		return false, false
	}
	ti := dagda.focus_inner_toolbar(h.frame, cur)
	if ti < 0 {
		return false, false
	}
	scope := h.frame.focus_scopes[ti]
	horizontal := scope.axis != .Vertical
	vertical := scope.axis != .Horizontal
	step := 0
	to_end := 0
	switch ev.key.key {
	case sdl.K_LEFT:  if horizontal { step = -1 }
	case sdl.K_RIGHT: if horizontal { step = 1 }
	case sdl.K_UP:    if vertical { step = -1 }
	case sdl.K_DOWN:  if vertical { step = 1 }
	case sdl.K_HOME:  to_end = -1
	case sdl.K_END:   to_end = 1
	}
	if step == 0 && to_end == 0 {
		return false, false
	}
	members := make([dynamic]dagda.Object_Id, 0, 16)
	defer delete(members)
	at := -1
	for el in h.frame.elements {
		id := el.info.id
		if !is_tab_target(el, h.app.text_edit, h.app.editable_text_targets) || !dagda.focus_toolbar_member(h.frame, ti, id) || !host_in_modal(h, id) {
			continue
		}
		if id == cur {
			at = len(members)
		}
		if _, err := append(&members, id); err != nil {
			return true, false
		}
	}
	if len(members) == 0 || at < 0 {
		return true, false
	}
	next := at
	switch {
	case to_end < 0: next = 0
	case to_end > 0: next = len(members) - 1
	case:            next = (at + step + len(members)) % len(members)
	}
	return true, host_set_keyboard_focus(h, members[next])
}

// host_press_blocked reports whether a primary press is inert because a modal
// is open: on an element outside it, or on no element at all (empty canvas),
// so the press can neither activate anything nor blur a field or end a
// preedit inside the modal. Host chrome (menus, popups) is never blocked.
@(private = "package")
host_press_blocked :: proc(h: ^Host, hit: bool, id: dagda.Object_Id, over_chrome: bool) -> bool {
	if _, has_modal := dagda.focus_active_modal(h.frame); !has_modal {
		return false
	}
	if over_chrome {
		return false
	}
	if !hit {
		return true
	}
	el, found := dagda.find(h.frame, id)
	if !found || el.window_overlay {
		return false
	}
	return !host_in_modal(h, id)
}

// host_press_keeps_modal_text reports whether a press inside the open modal
// on a passive element (not focusable, not editable) leaves text focus alone.
@(private = "package")
host_press_keeps_modal_text :: proc(h: ^Host, hit: bool, id: dagda.Object_Id) -> bool {
	if _, has_modal := dagda.focus_active_modal(h.frame); !has_modal || !hit {
		return false
	}
	el, found := dagda.find(h.frame, id)
	return found && !is_tab_target(el, h.app.text_edit, h.app.editable_text_targets)
}

// host_press_takes_focus reports whether a primary press on element id gives
// it keyboard focus: a focusable element inside a declared scope does. With no
// scopes a press activates without taking focus, as before #179.
@(private = "package")
host_press_takes_focus :: proc(h: ^Host, id: dagda.Object_Id) -> bool {
	el, found := dagda.find(h.frame, id)
	return found && !el.window_overlay && is_focusable(el) && dagda.focus_innermost_scope(h.frame, id) >= 0
}

@(private = "file")
host_opener :: proc(h: ^Host) -> Focus_Opener {
	if h.text_edit.focused {
		return {kind = .Text, id = h.text_edit.active_id, anchor = h.text_edit.session.anchor, caret = h.text_edit.session.caret}
	}
	if id, ok := host_focused_id(h); ok {
		return {kind = .Button, id = id}
	}
	return {}
}

// host_restore_opener gives focus back to a closed modal's opener, a field
// with its saved selection. It does nothing if the opener is gone or outside
// the modal that is now active.
@(private = "file")
host_restore_opener :: proc(h: ^Host, o: Focus_Opener) -> bool {
	if o.kind == .None {
		return false
	}
	el, found := dagda.find(h.frame, o.id)
	if !found || !host_in_modal(h, o.id) {
		return false
	}
	if o.kind == .Text {
		if !text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, o.id) {
			return false
		}
		changed := host_set_keyboard_focus(h, o.id)
		te := &h.text_edit
		if te.focused && te.active_id == o.id {
			te.session.anchor = dagda.clamp_grapheme_boundary(el.text, clamp(o.anchor, 0, len(el.text)))
			te.session.caret = dagda.clamp_grapheme_boundary(el.text, clamp(o.caret, 0, len(el.text)))
			text_edit_update_ime_area(te, h.ime_window, &h.font, h.frame, h.app.text_edit, h.app.editable_text_targets, h.app.multiline_text_targets)
		}
		_ = changed
		return true
	}
	if !is_focusable(el) {
		return false
	}
	return host_set_keyboard_focus(h, o.id)
}

// host_modal_field_key reports a key a focused field inside the active modal
// passes on to the app (#519): unmodified Escape, and unmodified Return or
// keypad Enter in a single-line field, not repeated, with no composition or
// text drag in progress. A field outside every modal, or in a non-modal
// dialog, keeps them.
@(private = "package")
host_modal_field_key :: proc(h: ^Host, ev: ^sdl.Event) -> bool {
	if ev.type != .KEY_DOWN || ev.key.repeat || !h.text_edit.focused || h.text_edit.dragging {
		return false
	}
	if dagda.is_composing(&h.text_edit.session) {
		return false
	}
	if (ev.key.mod & (sdl.KMOD_SHIFT | sdl.KMOD_CTRL | sdl.KMOD_ALT | sdl.KMOD_GUI)) != {} {
		return false
	}
	id := h.text_edit.active_id
	switch ev.key.key {
	case sdl.K_ESCAPE:
	case sdl.K_RETURN, sdl.K_KP_ENTER:
		if text_edit_is_multiline(h.app.text_edit, h.app.editable_text_targets, h.app.multiline_text_targets, id) {
			return false
		}
	case:
		return false
	}
	if !text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, id) {
		return false
	}
	modal, has_modal := dagda.focus_active_modal(h.frame)
	return has_modal && dagda.focus_scope_contains(h.frame, modal, id)
}

// host_focus_into_modal moves focus to the active modal's initial element,
// else its first Tab stop; with neither it clears focus.
@(private = "file")
host_focus_into_modal :: proc(h: ^Host, modal: dagda.Object_Id) -> bool {
	if s, ok := dagda.focus_scope_of(h.frame, modal); ok && s.has_initial {
		if el, found := dagda.find(h.frame, s.initial); found && is_tab_target(el, h.app.text_edit, h.app.editable_text_targets) && dagda.focus_scope_contains(h.frame, modal, s.initial) {
			return host_set_keyboard_focus(h, s.initial)
		}
	}
	stops := make([dynamic]dagda.Object_Id, 0, 16)
	defer delete(stops)
	if host_tab_stops(h, &stops) && len(stops) > 0 {
		return host_set_keyboard_focus(h, stops[0])
	}
	c1 := focus_clear(&h.focus)
	c2 := text_edit_blur(&h.text_edit, h.ime_window)
	return c1 || c2
}

// host_reconcile_modals runs at the end of every frame rebuild, after focus
// and text-session reconciliation. A modal closes when its scope is no longer
// a live Modal (its elements left the frame, or it became modeless while its
// elements stay). While a modal is open the trap keeps focus inside the
// topmost one, so when the topmost modals close, focus returns to the opener
// of the lowest of them, the one whose opener is outside all of them, even if
// a child still has focus. An explicit restore_text_focus applied by the same
// rebuild (app_restored) wins. A modal below an open one that closes is just
// forgotten. Modals that opened are pushed with the current focus as their
// opener, and focus is kept inside the active modal.
@(private = "package")
host_reconcile_modals :: proc(h: ^Host, app_restored := false) {
	declared :: proc(h: ^Host, scope: dagda.Object_Id) -> bool {
		s, ok := dagda.focus_scope_of(h.frame, scope)
		return ok && s.kind == .Modal
	}
	restore: Focus_Opener
	top := true
	for i := len(h.open_modals) - 1; i >= 0; i -= 1 {
		if declared(h, h.open_modals[i].scope) {
			top = false
			continue
		}
		if top {
			restore = h.open_modals[i].opener
		}
		ordered_remove(&h.open_modals, i)
	}
	if restore.kind != .None && !app_restored {
		if host_restore_opener(h, restore) {
			h.needs_redraw = true
		}
	}
	opened := false
	for s in h.frame.focus_scopes {
		if s.kind != .Modal {
			continue
		}
		known := false
		for m in h.open_modals {
			if m.scope == s.id {
				known = true
				break
			}
		}
		if known {
			continue
		}
		opener := host_opener(h)
		if opener.kind != .None && dagda.focus_scope_contains(h.frame, s.id, opener.id) {
			opener = {}
		}
		if _, err := append(&h.open_modals, Open_Modal{scope = s.id, opener = opener}); err != nil {
			break
		}
		opened = true
	}
	modal, has_modal := dagda.focus_active_modal(h.frame)
	if !has_modal {
		return
	}
	// A modal that just opened, or focus that is missing or outside the
	// active modal: move focus in.
	_ = opened
	cur, focused := host_focused_id(h)
	if !focused || !host_in_modal(h, cur) {
		if host_focus_into_modal(h, modal) {
			h.needs_redraw = true
		}
	}
}

// host_remember_toolbar records the focused member of every scope on the
// focused path, and forgets scopes no longer present. Tab returns to a
// Toolbar's member; request_focus on any scope returns to its member (#284).
@(private = "file")
host_remember_toolbar :: proc(h: ^Host, path_in: dagda.Focus_Path, focused: bool) {
	path := path_in
	for i := len(h.toolbar_memory) - 1; i >= 0; i -= 1 {
		if _, ok := dagda.focus_scope_of(h.frame, h.toolbar_memory[i].scope); !ok {
			unordered_remove(&h.toolbar_memory, i)
		}
	}
	if !focused {
		return
	}
	member := path.entries[0].id
	outer: for e in path.entries[1:path.count] {
		if !e.is_scope {
			continue
		}
		for &m in h.toolbar_memory {
			if m.scope == e.id {
				m.member = member
				continue outer
			}
		}
		_, _ = append(&h.toolbar_memory, Toolbar_Memory{scope = e.id, member = member})
	}
}

@(private = "file")
path_has :: proc(path_in: dagda.Focus_Path, e: dagda.Focus_Path_Entry) -> bool {
	path := path_in
	for x in path.entries[:path.count] {
		if x.id == e.id && x.is_scope == e.is_scope {
			return true
		}
	}
	return false
}

// host_sync_focus remembers toolbar members and reports focus changes to
// App.on_focus_change: what focus left (innermost first), then what it entered
// (outermost first), rebuilding when the observer asks. It runs wherever the
// selection observer runs (host_sync_text_selection). Returns false only if a
// requested rebuild failed.
@(private = "package")
host_sync_focus :: proc(h: ^Host) -> bool {
	host_sync_masked_input(h)
	host_sync_unfocused_text_input(h)
	for _ in 0 ..< FOCUS_SYNC_LIMIT {
		path, focused := host_focus_path(h)
		if !focused {
			path = {}
		}
		host_remember_toolbar(h, path, focused)
		prev := h.reported_focus_path
		same := prev.count == path.count
		for i in 0 ..< min(prev.count, path.count) {
			a, b := prev.entries[i], path.entries[i]
			if a.id != b.id || a.is_scope != b.is_scope {
				same = false
				break
			}
		}
		if same {
			h.reported_focus_path = path // roles may have changed
			return true
		}
		h.reported_focus_path = path
		if h.app.on_focus_change == nil {
			return true
		}
		rebuild := false
		for e in prev.entries[:prev.count] {
			if !path_has(path, e) {
				if h.app.on_focus_change(h.app.user_data, {id = e.id, is_scope = e.is_scope, entered = false}) {
					rebuild = true
				}
			}
		}
		#reverse for e in path.entries[:path.count] {
			if !path_has(prev, e) {
				if h.app.on_focus_change(h.app.user_data, {id = e.id, is_scope = e.is_scope, entered = true}) {
					rebuild = true
				}
			}
		}
		if !rebuild {
			return true
		}
		if !host_rebuild_frame(h) {
			return false
		}
	}
	return true
}

// host_focus_op answers the driver's read op {"op":"focus"}:
//
//   {"ok":true,"focused":true,
//    "path":[{"id":12,"role":"dialog.ok","scope":false,"element_kind":"button","text_field":false},
//            {"id":100,"role":"dialog.export","scope":true,"kind":"modal"}],
//    "modal":100}
//
// The path is innermost first, as dagda.Focus_Path. "modal" is the active
// modal scope or null; "scope_error" appears when the declared scope table was
// rejected ("cycle" or "too_deep").
@(private = "package")
host_focus_op :: proc(ctx: rawptr, frame: dagda.Frame, req: driver.Request) -> (reply: string, applied: bool) {
	h := (^Host)(ctx)
	b: strings.Builder
	strings.builder_init(&b)
	path, focused := host_focus_path(h)
	fmt.sbprintf(&b, `{{"ok":true,"focused":%v,"path":[`, focused)
	if focused {
		for e, i in path.entries[:path.count] {
			if i > 0 {
				strings.write_byte(&b, ',')
			}
			fmt.sbprintf(&b, `{{"id":%d,"role":`, u64(e.id))
			driver.write_json_string(&b, e.role)
			if e.is_scope {
				kind := "group"
				switch e.kind {
				case .Group:   kind = "group"
				case .Toolbar: kind = "toolbar"
				case .Modal:   kind = "modal"
				}
				fmt.sbprintf(&b, `,"scope":true,"kind":"%s"}}`, kind)
			} else {
				el_kind := "element"
				if _, is_link := dagda.text_link_find_action(h.frame, e.id); is_link {
					el_kind = "link"
				} else if el, ok := dagda.find(h.frame, e.id); ok {
					switch el.kind {
					case .Label:     el_kind = "label"
					case .Button:    el_kind = "button"
					case .Frame:     el_kind = "frame"
					case .Handle:    el_kind = "handle"
					case .Rectangle: el_kind = "rectangle"
					case .Ellipse:   el_kind = "ellipse"
					case .Line:      el_kind = "line"
					case .Image:     el_kind = "image"
					case .Path:      el_kind = "path"
					case .Custom:      el_kind = "custom"
					}
				}
				text := text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, e.id)
				fmt.sbprintf(&b, `,"scope":false,"element_kind":"%s","text_field":%v}}`, el_kind, text)
			}
		}
	}
	strings.write_string(&b, `],"modal":`)
	if modal, ok := dagda.focus_active_modal(h.frame); ok {
		fmt.sbprintf(&b, "%d", u64(modal))
	} else {
		strings.write_string(&b, "null")
	}
	switch h.frame.focus_scope_error {
	case .None:
	case .Cycle:    strings.write_string(&b, `,"scope_error":"cycle"`)
	case .Too_Deep: strings.write_string(&b, `,"scope_error":"too_deep"`)
	}
	strings.write_byte(&b, '}')
	return strings.to_string(b), false
}
