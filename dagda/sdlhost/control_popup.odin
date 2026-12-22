package sdlhost

import "dagda:dagda"
import sdl "vendor:sdl3"

// The control popup is the host's shared path for lists and panels that a
// toolbar control opens below itself: the dropdown list (dropdown.odin) and
// the colour picker (color_picker.odin). It is separate
// from menu popups (menu.odin): a control popup belongs to one control ID,
// reports its open state on that control (expanded), and never moves keyboard
// focus or ends the focused text session, so closing it leaves focus where it
// was when it opened (an opening press focuses the control first, see
// control_focus_on_press).
//
// Precedence while open: an active IME composition first (TEXT_EDITING,
// TEXT_INPUT and the composition's keys go to the composing field), then the
// popup, which consumes the remaining keys, pointer presses (a press outside
// closes the popup without reaching what is under it), and the release that
// matches a consumed press. Menu bar popups are mutually exclusive with it:
// one cannot open while the other is open.
Control_Popup_Kind :: enum {
	None,
	Dropdown,
	Color,
	Spelling, // the spelling menu of a field (spell.odin, #158)
}

Control_Popup :: struct {
	kind:            Control_Popup_Kind,
	owner_id:        dagda.Object_Id,
	// Highlighted row, tracked by stable option ID across rebuilds.
	highlighted:     int,
	has_highlighted: bool,
	highlighted_id:  dagda.Object_Id,
	first_row:       int,
	// Set when a press was consumed so its release is swallowed too.
	swallow_up:      bool,
}

CONTROL_POPUP_PAD_Y :: f32(4)
CONTROL_POPUP_ROW_H :: f32(28)
CONTROL_POPUP_FONT_PX :: f32(15)
CONTROL_POPUP_PAD_X :: f32(14)
CONTROL_POPUP_GAP :: f32(2)

control_popup_is_open :: proc(h: ^Host) -> bool {
	return h.popup.kind != .None
}

// control_popup_place puts a panel of the wanted size directly below anchor,
// or above it when there is more room there, then keeps it inside the
// viewport. rows reports how many rows of row_h fit (at least one), so a long
// list scrolls instead of running off the window.
control_popup_place :: proc(viewport: dagda.Size, anchor: dagda.Rect, width: f32, rows: int, row_h, pad_y: f32) -> (rect: dagda.Rect, visible_rows: int) {
	vp_w := viewport.width > 0 ? viewport.width : 960
	vp_h := viewport.height > 0 ? viewport.height : 540
	below := vp_h - (anchor.y + anchor.height) - CONTROL_POPUP_GAP
	above := anchor.y - CONTROL_POPUP_GAP
	fit :: proc(space, row_h, pad_y: f32) -> int {
		return space <= 2 * pad_y + row_h ? 0 : int((space - 2 * pad_y) / row_h)
	}
	fit_below := fit(below, row_h, pad_y)
	fit_above := fit(above, row_h, pad_y)
	place_above := fit_below < rows && fit_above > fit_below
	visible_rows = max(min(rows, place_above ? fit_above : fit_below), 1)
	ht := min(f32(visible_rows) * row_h + 2 * pad_y, vp_h)
	w := min(width, vp_w)
	x := anchor.x
	if x + w > vp_w {
		x = vp_w - w
	}
	x = max(x, 0)
	y := place_above ? anchor.y - CONTROL_POPUP_GAP - ht : anchor.y + anchor.height + CONTROL_POPUP_GAP
	y = clamp(y, 0, max(vp_h - ht, 0))
	return {x = x, y = y, width = w, height = ht}, visible_rows
}

// control_popup_close closes any open control popup without moving focus and
// without telling the app (see color_picker_dismiss for the cancelling path).
control_popup_close :: proc(h: ^Host) -> bool {
	if h.popup.kind == .None {
		return false
	}
	if h.overlay_motion.enabled {
		if rect, ok := overlay_control_popup_bounds(h); ok {
			overlay_fade_capture_exit(h, &h.overlay_motion.dropdown, rect, overlay_draw_control_popup_cb, 0)
		}
	}
	was_color := h.popup.kind == .Color
	was_spelling := h.popup.kind == .Spelling
	h.popup = {highlighted = -1}
	if was_color {
		color_picker_end_text_input(h)
		h.color_popup = {}
	}
	if was_spelling {
		spell_menu_clear(&h.spell.menu)
	}
	dropdown_sync_expanded(h)
	color_picker_sync_entries(h)
	h.needs_redraw = true
	host_sync_driver_frame(h)
	return true
}

// control_focus_on_press moves focus to the control a press opens, so the
// keyboard returns there when its popup closes: keyboard focus on a button,
// text focus on an editable field (editable). The one exception is a focused
// text field that App.keep_text_focus_on_press keeps for this press (a toolbar
// over a document): it keeps focus, caret, selection and preedit.
@(private = "package")
control_focus_on_press :: proc(h: ^Host, id: dagda.Object_Id, editable: bool, p: dagda.Point) {
	if h.text_edit.focused && h.text_edit.active_id == id {
		return
	}
	if h.text_edit.focused {
		hover, _ := hover_target(h, p)
		if h.app.keep_text_focus_on_press != nil && h.app.keep_text_focus_on_press(h.app.user_data, hover) {
			return
		}
	}
	h.needs_redraw = true
	if editable {
		_ = focus_clear(&h.focus)
		_ = text_edit_focus_id(&h.text_edit, h.ime_window, &h.font, h.frame, h.app.text_edit, id, h.app.editable_text_targets, h.app.multiline_text_targets)
		return
	}
	_ = text_edit_blur(&h.text_edit, h.ime_window)
	_ = focus_cancel_pending_space(&h.focus)
	h.focus.has_focus = true
	h.focus.focused_id = id
}

// The host calls these; each popup kind handles its own open state, and a
// closed popup lets each kind look for a control to open.

control_popup_handle_key_event :: proc(h: ^Host, ev: ^sdl.Event) -> (consumed: bool, needs_rebuild: bool) {
	switch h.popup.kind {
	case .Dropdown:
		return dropdown_handle_key_event(h, ev)
	case .Color:
		return color_picker_handle_key_event(h, ev)
	case .Spelling:
		return spell_handle_key_event(h, ev)
	case .None:
	}
	consumed, needs_rebuild = dropdown_handle_key_event(h, ev)
	if consumed {
		return
	}
	return color_picker_handle_key_event(h, ev)
}

control_popup_handle_mouse_event :: proc(h: ^Host, ev: ^sdl.Event) -> (consumed: bool, needs_rebuild: bool) {
	switch h.popup.kind {
	case .Dropdown:
		return dropdown_handle_mouse_event(h, ev)
	case .Color:
		return color_picker_handle_mouse_event(h, ev)
	case .Spelling:
		return spell_handle_mouse_event(h, ev)
	case .None:
	}
	consumed, needs_rebuild = dropdown_handle_mouse_event(h, ev)
	if consumed {
		return
	}
	return color_picker_handle_mouse_event(h, ev)
}

// control_popup_text_event filters TEXT_EDITING/TEXT_INPUT while a popup is
// open. It returns false when the event must not reach a text field.
control_popup_text_event :: proc(h: ^Host, ev: ^sdl.Event) -> (allowed: bool, needs_rebuild: bool) {
	switch h.popup.kind {
	case .Dropdown:
		return dropdown_text_event_allowed(h, ev), false
	case .Color:
		return color_picker_text_event(h, ev)
	case .Spelling:
		return spell_text_event_allowed(h, ev), false
	case .None:
	}
	return true, false
}

control_popup_reconcile :: proc(h: ^Host) {
	dropdown_reconcile(h)
	color_picker_reconcile(h)
	spell_menu_reconcile(h)
}

control_popup_draw :: proc(h: ^Host, scale_x, scale_y: f32) {
	slot := &h.overlay_motion.dropdown
	if h.popup.kind != .None {
		if rect, ok := overlay_control_popup_bounds(h); ok {
			if overlay_fade_draw_entering(h, slot, rect, scale_x, scale_y, overlay_draw_control_popup_cb, 0) {
				return
			}
		}
		dropdown_draw_popup(h, scale_x, scale_y)
		color_picker_draw_popup(h, scale_x, scale_y)
		spell_menu_draw(h, scale_x, scale_y)
	} else if slot.exiting && slot.alpha > 0.001 {
		overlay_fade_draw_exiting(h, slot)
	}
}
