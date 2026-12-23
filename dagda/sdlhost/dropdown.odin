package sdlhost

import "core:math"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Dropdowns (combo boxes) bind an option list to an existing control element
// through App.dropdowns (see dagda.Dropdown and docs/dropdowns.md). The app
// owns the options, the selection, and the control's displayed text; the host
// owns the list's open state, highlight and scroll position, and reports each
// choice to App.on_dropdown.

// Dropdown_Choice_Kind says what the person (or a driver) did.
//   .Option — chose an option (option_id); the list closes if the app accepts.
//   .Text   — pressed Enter in an .Editable dropdown's field: text is the
//             field's current text, which the app validates.
//   .Revert — pressed Escape in an .Editable dropdown's field with the list
//             closed: the app should restore the field to the current value.
Dropdown_Choice_Kind :: enum {
	Option,
	Text,
	Revert,
}

Dropdown_Choice :: struct {
	dropdown_id: dagda.Object_Id,
	kind:        Dropdown_Choice_Kind,
	option_id:   dagda.Object_Id, // .Option only
	text:        string,          // .Text only; borrowed for the call
}

// Dropdown_Result is the app's verdict on a choice. The host rebuilds the
// frame after every local choice whatever the verdict, so the app can show a
// corrected or restored value. Refusing an option keeps the list open;
// refusing typed text keeps the field focused with its text.
Dropdown_Result :: enum {
	Refused,
	Accepted,
}

DROPDOWN_CHEVRON_W :: f32(22)

// host_resolve_dropdowns rebuilds frame.dropdowns from App.dropdowns. It keeps
// the first entry for each control ID whose kind is bound and whose element
// fits that kind: an ordinary .Button (not window chrome) for .List, or an
// eligible single-line editable .Label for .Editable. Options are copied into
// host storage, dropping any whose ID is already used by a frame element, a
// menu item, or an earlier option. selected is kept only when it names a kept
// option. A disabled .List control loses .Activate in this frame, so it is
// neither focusable nor activatable. Returns false if allocation fails.
@(private = "package")
host_resolve_dropdowns :: proc(h: ^Host) -> bool {
	clear(&h.dropdown_entries)
	clear(&h.dropdown_options)
	h.frame.dropdowns = nil
	if len(h.app.dropdowns) == 0 {
		return true
	}
	// Reserve all storage up front so the appends below never reallocate:
	// each entry can then slice its options as soon as they are copied, and a
	// short or failed allocation fails the rebuild before anything is used.
	total_options := 0
	for d in h.app.dropdowns {
		total_options += len(d.options)
	}
	if err := reserve(&h.dropdown_options, total_options); err != nil || cap(h.dropdown_options) < total_options {
		return host_resolve_dropdowns_fail(h)
	}
	if err := reserve(&h.dropdown_entries, len(h.app.dropdowns)); err != nil || cap(h.dropdown_entries) < len(h.app.dropdowns) {
		return host_resolve_dropdowns_fail(h)
	}
	outer: for d in h.app.dropdowns {
		if d.kind != .List && d.kind != .Editable {
			continue
		}
		for seen in h.dropdown_entries {
			if seen.id == d.id {
				continue outer
			}
		}
		el_index := -1
		for el, i in h.frame.elements {
			if el.info.id == d.id {
				el_index = i
				break
			}
		}
		if el_index < 0 {
			continue
		}
		el := h.frame.elements[el_index]
		switch d.kind {
		case .None:
			continue outer
		case .List:
			if el.kind != .Button || el.window_overlay {
				continue outer
			}
		case .Editable:
			if el.kind != .Label || el.window_overlay ||
			   !text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, d.id) ||
			   text_edit_is_multiline(h.app.text_edit, h.app.editable_text_targets, h.app.multiline_text_targets, d.id) {
				continue outer
			}
		}
		start := len(h.dropdown_options)
		opts: for o in d.options {
			if menu_id_used_host(h, h.frame.elements, o.info.id) {
				continue
			}
			for prev in h.dropdown_options {
				if prev.info.id == o.info.id {
					continue opts
				}
			}
			prev_len := len(h.dropdown_options)
			if n, err := append(&h.dropdown_options, o); err != nil || n != 1 || len(h.dropdown_options) != prev_len + 1 {
				return host_resolve_dropdowns_fail(h)
			}
		}
		selected: Maybe(dagda.Object_Id)
		if sel, ok := d.selected.?; ok {
			for o in h.dropdown_options[start:] {
				if o.info.id == sel {
					selected = sel
					break
				}
			}
		}
		entry := dagda.Dropdown_Entry{
			id       = d.id,
			kind     = d.kind,
			options  = h.dropdown_options[start:len(h.dropdown_options)],
			selected = selected,
			// A disabled .Button control (#243) is a disabled dropdown.
			disabled = d.disabled || el.disabled,
		}
		prev_entries := len(h.dropdown_entries)
		if n, err := append(&h.dropdown_entries, entry); err != nil || n != 1 || len(h.dropdown_entries) != prev_entries + 1 {
			return host_resolve_dropdowns_fail(h)
		}
		if d.disabled && d.kind == .List {
			h.frame.elements[el_index].actions -= {.Activate}
		}
	}
	h.frame.dropdowns = h.dropdown_entries[:]
	dropdown_sync_expanded(h)
	return true
}

// On failure no resolved dropdown survives: the frame carries none, an open
// list is closed, and the host fails the rebuild through its normal path.
@(private = "file")
host_resolve_dropdowns_fail :: proc(h: ^Host) -> bool {
	clear(&h.dropdown_entries)
	clear(&h.dropdown_options)
	h.frame.dropdowns = nil
	h.popup = {highlighted = -1}
	return false
}

// dropdown_sync_expanded mirrors the popup's open state onto the resolved
// entries that painting, inspect and adapters read.
@(private = "package")
dropdown_sync_expanded :: proc(h: ^Host) {
	for &e in h.dropdown_entries {
		e.expanded = h.popup.kind == .Dropdown && h.popup.owner_id == e.id
	}
}

@(private = "package")
dropdown_find :: proc(h: ^Host, id: dagda.Object_Id) -> (^dagda.Dropdown_Entry, bool) {
	for &e in h.dropdown_entries {
		if e.id == id {
			return &e, true
		}
	}
	return nil, false
}

// dropdown_owner_of_option finds the dropdown that lists option_id.
@(private = "package")
dropdown_owner_of_option :: proc(h: ^Host, option_id: dagda.Object_Id) -> (^dagda.Dropdown_Entry, int, bool) {
	for &e in h.dropdown_entries {
		for o, i in e.options {
			if o.info.id == option_id {
				return &e, i, true
			}
		}
	}
	return nil, -1, false
}

@(private = "package")
dropdown_option_choosable :: proc(e: ^dagda.Dropdown_Entry, index: int) -> bool {
	return !e.disabled && index >= 0 && index < len(e.options) && !e.options[index].disabled
}

@(private = "package")
dropdown_open_entry :: proc(h: ^Host) -> (^dagda.Dropdown_Entry, bool) {
	if h.popup.kind != .Dropdown {
		return nil, false
	}
	return dropdown_find(h, h.popup.owner_id)
}

// dropdown_chevron_zone is the part of an .Editable control that opens the
// list on a press (the rest of the field places the caret as usual); a .List
// control opens anywhere in its bounds.
@(private = "package")
dropdown_chevron_zone :: proc(bounds: dagda.Rect) -> dagda.Rect {
	w := min(DROPDOWN_CHEVRON_W, bounds.width * 0.5)
	return {x = bounds.x + bounds.width - w, y = bounds.y, width = w, height = bounds.height}
}

@(private = "file")
dropdown_set_highlight :: proc(h: ^Host, e: ^dagda.Dropdown_Entry, index: int) {
	if dropdown_option_choosable(e, index) {
		h.popup.highlighted = index
		h.popup.has_highlighted = true
		h.popup.highlighted_id = e.options[index].info.id
	} else {
		h.popup.highlighted = -1
		h.popup.has_highlighted = false
		h.popup.highlighted_id = 0
	}
	first := h.popup.first_row
	dropdown_scroll_to_highlight(h, e)
	h.needs_redraw = true
	if h.popup.first_row != first {
		// Driver rows report the bounds of the options scrolled into view.
		host_sync_driver_frame(h)
	}
}

// dropdown_open opens the list below (or above) the control. The highlight
// starts on the selected option when it can be chosen, otherwise on the first
// option that can be. Focus and the text session are untouched.
@(private = "package")
dropdown_open :: proc(h: ^Host, e: ^dagda.Dropdown_Entry) {
	if e.disabled {
		return
	}
	_ = menu_close(h)
	h.popup = {kind = .Dropdown, owner_id = e.id, highlighted = -1}
	start := -1
	if sel, ok := e.selected.?; ok {
		for o, i in e.options {
			if o.info.id == sel && dropdown_option_choosable(e, i) {
				start = i
			}
		}
	}
	if start < 0 {
		start = dropdown_step(e, -1, +1)
	}
	dropdown_set_highlight(h, e, start)
	dropdown_sync_expanded(h)
	overlay_fade_open(h, &h.overlay_motion.dropdown)
	host_sync_driver_frame(h)
}

// dropdown_step moves from index by delta options (no wrap), skipping options
// that cannot be chosen; from no highlight, +1 starts at the first and -1 at
// the last. It stays put when there is nothing further in that direction.
@(private = "package")
dropdown_step :: proc(e: ^dagda.Dropdown_Entry, index: int, delta: int) -> int {
	n := len(e.options)
	if n == 0 || delta == 0 {
		return index
	}
	if index < 0 || index >= n {
		i := delta > 0 ? 0 : n - 1
		step := delta > 0 ? 1 : -1
		for ; i >= 0 && i < n; i += step {
			if dropdown_option_choosable(e, i) {
				return i
			}
		}
		return -1
	}
	step := delta > 0 ? 1 : -1
	best := index
	moved := 0
	for i := index + step; i >= 0 && i < n && moved < abs(delta); i += step {
		if dropdown_option_choosable(e, i) {
			best = i
			moved += 1
		}
	}
	return best
}

@(private = "package")
dropdown_popup_rect :: proc(h: ^Host) -> (rect: dagda.Rect, visible_rows: int) {
	e, ok := dropdown_open_entry(h)
	if !ok {
		return {}, 0
	}
	el, found := dagda.find(h.frame, e.id)
	if !found {
		return {}, 0
	}
	lm := popup_list_metrics(h)
	w := el.bounds.width
	for o in e.options {
		w = max(w, math.ceil(font_measure_width_face(&h.font, o.text, lm.font_px, lm.face)) + 2 * lm.pad_x + 8)
	}
	return control_popup_place(h.viewport, el.bounds, w, max(len(e.options), 1), lm.row_h, lm.pad_y)
}

@(private = "file")
dropdown_scroll_to_highlight :: proc(h: ^Host, e: ^dagda.Dropdown_Entry) {
	_, rows := dropdown_popup_rect(h)
	n := len(e.options)
	if rows <= 0 {
		h.popup.first_row = 0
		return
	}
	if h.popup.has_highlighted {
		if h.popup.highlighted < h.popup.first_row {
			h.popup.first_row = h.popup.highlighted
		} else if h.popup.highlighted >= h.popup.first_row + rows {
			h.popup.first_row = h.popup.highlighted - rows + 1
		}
	}
	h.popup.first_row = clamp(h.popup.first_row, 0, max(n - rows, 0))
}

// dropdown_row_rect is option index's row while it is scrolled into view, or
// a zero rect.
@(private = "package")
dropdown_row_rect :: proc(h: ^Host, popup: dagda.Rect, rows: int, index: int) -> dagda.Rect {
	row := index - h.popup.first_row
	if row < 0 || row >= rows || popup.width <= 0 {
		return {}
	}
	lm := popup_list_metrics(h)
	return {
		x      = popup.x + 2,
		y      = popup.y + lm.pad_y + f32(row) * lm.row_h,
		width  = max(popup.width - 4, 0),
		height = lm.row_h,
	}
}

// dropdown_reconcile runs after each rebuild: the list closes when its control
// leaves the frame, loses its dropdown, or becomes disabled; the highlight
// follows its option ID and clears when that option is removed or disabled.
@(private = "package")
dropdown_reconcile :: proc(h: ^Host) {
	if h.popup.kind != .Dropdown {
		return
	}
	e, ok := dropdown_find(h, h.popup.owner_id)
	if !ok || e.disabled {
		swallow := h.popup.swallow_up
		_ = control_popup_close(h)
		h.popup.swallow_up = swallow
		return
	}
	index := -1
	if h.popup.has_highlighted {
		for o, i in e.options {
			if o.info.id == h.popup.highlighted_id {
				index = i
				break
			}
		}
	}
	dropdown_set_highlight(h, e, index)
}

// dropdown_dispatch delivers one choice to App.on_dropdown with the given
// origin visible through current_action_origin(). A restore_text_focus queued
// by the callback applies on the rebuild that follows.
@(private = "package")
dropdown_dispatch :: proc(h: ^Host, choice: Dropdown_Choice, origin: Action_Origin) -> Dropdown_Result {
	if h.app.on_dropdown == nil {
		return .Refused
	}
	prev := dispatch_action_origin
	dispatch_action_origin = origin
	defer dispatch_action_origin = prev
	scope := focus_restore_enter(true)
	result := h.app.on_dropdown(h.app.user_data, choice)
	focus_restore_leave(scope, true)
	return result
}

// dropdown_choose_local chooses option index of the open list. Accepted closes
// the list; either way the frame is rebuilt.
@(private = "file")
dropdown_choose_local :: proc(h: ^Host, e: ^dagda.Dropdown_Entry, index: int) -> (needs_rebuild: bool) {
	if !dropdown_option_choosable(e, index) {
		return false
	}
	choice := Dropdown_Choice{dropdown_id = e.id, kind = .Option, option_id = e.options[index].info.id}
	if dropdown_dispatch(h, choice, .Local) == .Accepted {
		_ = control_popup_close(h)
	}
	return true
}

@(private = "file")
dropdown_commit_text :: proc(h: ^Host, e: ^dagda.Dropdown_Entry, kind: Dropdown_Choice_Kind) -> (needs_rebuild: bool) {
	text := ""
	if el, ok := dagda.find(h.frame, e.id); ok {
		text = el.text
	}
	if dropdown_dispatch(h, {dropdown_id = e.id, kind = kind, text = kind == .Text ? text : ""}, .Local) == .Accepted && kind == .Text {
		_ = control_popup_close(h)
	}
	return true
}

// dropdown_driver_choose is the driver path: invoking an option's .Activate
// reports it with origin .Driver. It never opens, closes, or scrolls the
// person's list, and never moves focus.
@(private = "package")
dropdown_driver_choose :: proc(h: ^Host, option_id: dagda.Object_Id) -> (handled: bool, accepted: bool) {
	e, index, ok := dropdown_owner_of_option(h, option_id)
	if !ok {
		return false, false
	}
	if !dropdown_option_choosable(e, index) {
		return true, false
	}
	return true, dropdown_dispatch(h, {dropdown_id = e.id, kind = .Option, option_id = option_id}, .Driver) == .Accepted
}

// dropdown_key_owner is the dropdown the keyboard is on: the focused
// .Editable field, or the keyboard-focused .List button.
@(private = "file")
dropdown_key_owner :: proc(h: ^Host) -> (^dagda.Dropdown_Entry, bool) {
	if h.text_edit.focused {
		if e, ok := dropdown_find(h, h.text_edit.active_id); ok && e.kind == .Editable {
			return e, true
		}
		return nil, false
	}
	if h.focus.has_focus {
		if e, ok := dropdown_find(h, h.focus.focused_id); ok && e.kind == .List {
			return e, true
		}
	}
	return nil, false
}

@(private = "file")
dropdown_owner_field_focused :: proc(h: ^Host, e: ^dagda.Dropdown_Entry) -> bool {
	return e.kind == .Editable && h.text_edit.focused && h.text_edit.active_id == e.id
}

// dropdown_handle_key_event runs after menus and before text editing.
//
// List open: Up/Down move the highlight, PageUp/PageDown move a page, Home/End
// go to the first/last option (in an .Editable field they move the caret
// instead), Enter chooses the highlighted option (or, in an .Editable field
// with nothing highlighted, submits the typed text), and Escape, Tab, Alt+Up,
// Alt+Down and F4 close the list without choosing. Other keys are swallowed,
// except that an .Editable field that has text focus keeps its editing keys.
//
// List closed: a focused .List control opens on Space, Enter, Alt+Down or F4;
// a focused .Editable field opens on Alt+Down or F4, submits its text on
// Enter, and asks the app to revert on Escape.
//
// An active composition takes precedence over all of these.
@(private = "package")
dropdown_handle_key_event :: proc(h: ^Host, ev: ^sdl.Event) -> (consumed: bool, needs_rebuild: bool) {
	if ev.type == .WINDOW_FOCUS_LOST {
		_ = control_popup_close(h)
		return false, false
	}
	if ev.type != .KEY_DOWN && ev.type != .KEY_UP {
		return false, false
	}
	if menu_is_composing(h) {
		return false, false
	}
	key := ev.key.key
	mod := ev.key.mod
	alt := (mod & sdl.KMOD_ALT) != {}
	plain := (mod & (sdl.KMOD_ALT | sdl.KMOD_CTRL | sdl.KMOD_GUI | sdl.KMOD_SHIFT)) == {}

	if e, open := dropdown_open_entry(h); open {
		field := dropdown_owner_field_focused(h, e)
		if ev.type != .KEY_DOWN {
			return !field, false
		}
		_, rows := dropdown_popup_rect(h)
		switch key {
		case sdl.K_ESCAPE, sdl.K_TAB, sdl.K_F4:
			_ = control_popup_close(h)
			return true, false
		case sdl.K_UP, sdl.K_DOWN:
			if alt {
				_ = control_popup_close(h)
				return true, false
			}
			dropdown_set_highlight(h, e, dropdown_step(e, h.popup.highlighted, key == sdl.K_DOWN ? 1 : -1))
			return true, false
		case sdl.K_PAGEUP, sdl.K_PAGEDOWN:
			page := max(rows - 1, 1)
			dropdown_set_highlight(h, e, dropdown_step(e, h.popup.highlighted, key == sdl.K_PAGEDOWN ? page : -page))
			return true, false
		case sdl.K_HOME, sdl.K_END:
			if field {
				return false, false
			}
			dropdown_set_highlight(h, e, dropdown_step(e, -1, key == sdl.K_HOME ? 1 : -1))
			return true, false
		case sdl.K_RETURN, sdl.K_KP_ENTER:
			if ev.key.repeat {
				return true, false
			}
			if h.popup.has_highlighted {
				return true, dropdown_choose_local(h, e, h.popup.highlighted)
			}
			if field {
				return true, dropdown_commit_text(h, e, .Text)
			}
			return true, false
		case sdl.K_BACKSPACE, sdl.K_DELETE:
			if field {
				dropdown_set_highlight(h, e, -1)
				return false, false
			}
		}
		return !field, false
	}

	if ev.type != .KEY_DOWN || ev.key.repeat {
		return false, false
	}
	e, ok := dropdown_key_owner(h)
	if !ok || e.disabled {
		return false, false
	}
	opens := (key == sdl.K_DOWN && alt && (mod & (sdl.KMOD_CTRL | sdl.KMOD_GUI)) == {}) || (key == sdl.K_F4 && plain)
	if e.kind == .List && plain && (key == sdl.K_SPACE || key == sdl.K_RETURN || key == sdl.K_KP_ENTER) {
		opens = true
	}
	if opens {
		_ = focus_cancel_pending_space(&h.focus)
		dropdown_open(h, e)
		return true, false
	}
	if e.kind == .Editable && plain {
		switch key {
		case sdl.K_RETURN, sdl.K_KP_ENTER:
			return true, dropdown_commit_text(h, e, .Text)
		case sdl.K_ESCAPE:
			return true, dropdown_commit_text(h, e, .Revert)
		}
	}
	return false, false
}

// dropdown_text_event_allowed decides whether typing reaches a text field while
// a list is open: only the open .Editable dropdown's own focused field gets it
// (and a typed character clears the highlight, so Enter submits the text).
// Composition events always reach the composing field.
@(private = "package")
dropdown_text_event_allowed :: proc(h: ^Host, ev: ^sdl.Event) -> bool {
	e, open := dropdown_open_entry(h)
	if !open || menu_is_composing(h) {
		return true
	}
	if !dropdown_owner_field_focused(h, e) {
		return false
	}
	if ev.type == .TEXT_INPUT {
		dropdown_set_highlight(h, e, -1)
	}
	return true
}

@(private = "file")
dropdown_hit_row :: proc(h: ^Host, p: dagda.Point) -> (in_popup: bool, index: int) {
	e, ok := dropdown_open_entry(h)
	if !ok {
		return false, -1
	}
	popup, rows := dropdown_popup_rect(h)
	if !dagda.contains(popup, p) {
		return false, -1
	}
	for i in 0 ..< len(e.options) {
		if dagda.contains(dropdown_row_rect(h, popup, rows, i), p) {
			return true, i
		}
	}
	return true, -1
}

// dropdown_press_target is the closed dropdown a left press at p opens: a
// .List control anywhere in its bounds, or an .Editable control's chevron.
@(private = "file")
dropdown_press_target :: proc(h: ^Host, p: dagda.Point) -> (^dagda.Dropdown_Entry, bool) {
	id, hit := dagda.hit_test(h.frame, p)
	if !hit {
		return nil, false
	}
	e, ok := dropdown_find(h, id)
	if !ok || e.disabled {
		return nil, false
	}
	if e.kind == .Editable {
		el, _ := dagda.find(h.frame, id)
		if !dagda.contains(dropdown_chevron_zone(el.bounds), p) {
			return nil, false
		}
	}
	return e, true
}

// dropdown_handle_mouse_event: while a list is open it owns the pointer
// (hover highlights, a press on an option chooses it, a press on its control
// or anywhere else closes it, and the wheel scrolls it). While closed, a left
// press that opens a dropdown is consumed; a focused text field blurs on it
// unless App.keep_text_focus_on_press keeps it, as for any button press.
@(private = "package")
dropdown_handle_mouse_event :: proc(h: ^Host, ev: ^sdl.Event) -> (consumed: bool, needs_rebuild: bool) {
	#partial switch ev.type {
	case .MOUSE_MOTION:
		e, open := dropdown_open_entry(h)
		if !open {
			return false, false
		}
		in_popup, index := dropdown_hit_row(h, {ev.motion.x, ev.motion.y})
		if in_popup && index != h.popup.highlighted {
			dropdown_set_highlight(h, e, dropdown_option_choosable(e, index) ? index : h.popup.highlighted)
		}
		return true, false

	case .MOUSE_WHEEL:
		e, open := dropdown_open_entry(h)
		if !open {
			return false, false
		}
		popup, rows := dropdown_popup_rect(h)
		if dagda.contains(popup, {ev.wheel.mouse_x, ev.wheel.mouse_y}) && ev.wheel.y != 0 {
			step := ev.wheel.y > 0 ? -1 : 1
			h.popup.first_row = clamp(h.popup.first_row + step, 0, max(len(e.options) - rows, 0))
			h.needs_redraw = true
			host_sync_driver_frame(h)
		}
		return true, false

	case .MOUSE_BUTTON_DOWN:
		p := dagda.Point{ev.button.x, ev.button.y}
		if e, open := dropdown_open_entry(h); open {
			in_popup, index := dropdown_hit_row(h, p)
			rebuild := false
			if in_popup {
				if ev.button.button == sdl.BUTTON_LEFT {
					rebuild = dropdown_choose_local(h, e, index)
				}
			} else {
				_ = control_popup_close(h)
			}
			h.popup.swallow_up = true
			return true, rebuild
		}
		if ev.button.button != sdl.BUTTON_LEFT {
			return false, false
		}
		e, ok := dropdown_press_target(h, p)
		if !ok {
			return false, false
		}
		dropdown_focus_on_press(h, e, p)
		dropdown_open(h, e)
		h.popup.swallow_up = true
		return true, false

	case .MOUSE_BUTTON_UP:
		if h.popup.swallow_up {
			h.popup.swallow_up = false
			return true, false
		}
		return control_popup_is_open(h), false
	}
	return false, false
}

@(private = "file")
dropdown_focus_on_press :: proc(h: ^Host, e: ^dagda.Dropdown_Entry, p: dagda.Point) {
	control_focus_on_press(h, e.id, e.kind == .Editable, p)
}

// dropdown_draw_chevron paints the open/closed arrow centred in zone.
@(private = "package")
dropdown_draw_chevron :: proc(h: ^Host, zone: dagda.Rect, expanded: bool, color: sdl.Color, scale_x, scale_y: f32) {
	r := h.renderer
	cx := zone.x + zone.width * 0.5
	cy := zone.y + zone.height * 0.5
	half := min(zone.width, zone.height) * 0.18
	dir: f32 = expanded ? -1 : 1
	sdl.SetRenderDrawColor(r, color.r, color.g, color.b, color.a)
	for k in 0 ..< 2 {
		off := f32(k) * 0.75
		x0, y0 := (cx - half) * scale_x, (cy - dir * half * 0.5 + off) * scale_y
		x1, y1 := cx * scale_x, (cy + dir * half * 0.5 + off) * scale_y
		x2, y2 := (cx + half) * scale_x, y0
		_ = host_render_line(h, x0, y0, x1, y1)
		_ = host_render_line(h, x1, y1, x2, y2)
	}
}

// dropdown_draw_editable_chevron paints the chevron button over the right end
// of an .Editable dropdown's field.
@(private = "package")
dropdown_draw_editable_chevron :: proc(h: ^Host, el: dagda.Resolved_Element, e: dagda.Dropdown_Entry, scale_x, scale_y: f32) {
	zone := dropdown_chevron_zone(el.bounds)
	r := h.renderer
	ch := host_chrome(h)
	fill := e.disabled ? ch.inert_control : ch.control_hover
	px := scale_frect({zone.x, zone.y, zone.width, zone.height}, scale_x, scale_y)
	sdl.SetRenderDrawColor(r, fill.r, fill.g, fill.b, fill.a)
	fill_rect_snapped(r, px)
	sdl.SetRenderDrawColor(r, ch.control_border.r, ch.control_border.g, ch.control_border.b, ch.control_border.a)
	stroke_rect_snapped(r, px)
	dropdown_draw_chevron(h, zone, e.expanded, e.disabled ? ch.inert_text : ch.chevron, scale_x, scale_y)
}

DROPDOWN_CHEVRON_COLOR :: sdl.Color{226, 232, 244, 255}
DROPDOWN_DISABLED_TEXT :: sdl.Color{120, 128, 146, 255}
DROPDOWN_SELECTED_MARK :: sdl.Color{146, 224, 255, 255}

// dropdown_draw_popup paints the open list over everything but tooltips, in
// window coordinates: rows for the options scrolled into view, the highlight,
// a mark beside the selected option, and dimmed disabled options.
@(private = "package")
dropdown_draw_popup :: proc(h: ^Host, scale_x, scale_y: f32) {
	e, ok := dropdown_open_entry(h)
	if !ok {
		return
	}
	popup, rows := dropdown_popup_rect(h)
	if popup.width <= 0 || popup.height <= 0 {
		return
	}
	r := h.renderer
	win_clip := menu_window_clip_px(h, scale_x, scale_y)
	popup_px := scale_frect({popup.x, popup.y, popup.width, popup.height}, scale_x, scale_y)
	px0 := max(i32(math.floor(popup_px.x)), win_clip.x)
	py0 := max(i32(math.floor(popup_px.y)), win_clip.y)
	px1 := min(i32(math.ceil(popup_px.x + popup_px.w)), win_clip.x + win_clip.w)
	py1 := min(i32(math.ceil(popup_px.y + popup_px.h)), win_clip.y + win_clip.h)
	clip := sdl.Rect{x = px0, y = py0, w = max(px1 - px0, 0), h = max(py1 - py0, 0)}
	popup_bb := chrome_surface_prepare_blur(h, .Popup, .Dropdown, 0, popup, scale_x, scale_y, clip) // #443
	popup_shadow_draw(h, popup, win_clip, scale_x, scale_y, .Dropdown) // #310
	sdl.SetRenderClipRect(r, &clip)
	defer host_reset_clip(h)

	ch := host_chrome(h)
	popup_surface := chrome_surface_fill(h, .Popup, .Dropdown, 0, popup, scale_x, scale_y, clip, popup_bb) // #313
	if !popup_surface {
		sdl.SetRenderDrawColor(r, ch.popup.r, ch.popup.g, ch.popup.b, ch.popup.a)
		fill_rect_snapped(r, popup_px)
	}
	sel, has_sel := e.selected.?
	for o, i in e.options {
		row := dropdown_row_rect(h, popup, rows, i)
		if row.width <= 0 {
			continue
		}
		choosable := dropdown_option_choosable(e, i)
		highlighted := choosable && h.popup.has_highlighted && h.popup.highlighted == i
		row_surface := false
		if highlighted {
			row_surface = chrome_surface_fill(h, .Highlight, .Dropdown_Row, 0, row, scale_x, scale_y, clip) // #313
			if !row_surface {
				row_px := scale_frect({row.x, row.y, row.width, row.height}, scale_x, scale_y)
				sdl.SetRenderDrawColor(r, ch.highlight.r, ch.highlight.g, ch.highlight.b, ch.highlight.a)
				fill_rect_snapped(r, row_px)
			}
		}
		if has_sel && sel == o.info.id {
			mark := scale_frect({row.x + 4, row.y + 7, 3, row.height - 14}, scale_x, scale_y)
			sdl.SetRenderDrawColor(r, ch.selected_mark.r, ch.selected_mark.g, ch.selected_mark.b, ch.selected_mark.a)
			fill_rect_snapped(r, mark)
		}
		lm := popup_list_metrics(h)
		tx := row.x + lm.pad_x
		ty := optical_text_y(&h.font, row, lm.font_px, lm.face, scale_y)
		color := choosable ? (highlighted ? ch.highlight_text : ch.text) : ch.inert_text
		label_w := max(row.x + row.width - lm.pad_x - tx, 0)
		if choosable && (row_surface || (!highlighted && popup_surface)) {
			chrome_note_text(h, highlighted ? .Highlight : .Popup, "dropdown.option", o.info.id, o.text,
				highlighted ? row : popup, chrome_text_rect(h, o.text, tx, ty, label_w, lm.font_px, lm.face), lm.font_px, color)
		}
		menu_draw_fitted_label(&h.font, r, o.text, tx, ty, label_w, color, scale_x, scale_y, &clip, px = lm.font_px, face = lm.face)
	}
	if chrome_border_drawn(ch.popup_border) {
		sdl.SetRenderDrawColor(r, ch.popup_border.r, ch.popup_border.g, ch.popup_border.b, ch.popup_border.a)
		stroke_rect_snapped(r, popup_px)
	}
}
