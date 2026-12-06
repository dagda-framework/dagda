package sdlhost

import "dagda:dagda"

// The control popup is the host's shared path for lists and panels that a
// toolbar control opens below itself (the dropdown list today). It is separate
// from menu popups (menu.odin): a control popup belongs to one control ID,
// reports its open state on that control (expanded), and never moves keyboard
// focus or ends the focused text session, so closing it leaves focus where it
// was when it opened.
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

// control_popup_close closes any open control popup without moving focus.
control_popup_close :: proc(h: ^Host) -> bool {
	if h.popup.kind == .None {
		return false
	}
	h.popup = {highlighted = -1}
	dropdown_sync_expanded(h)
	h.needs_redraw = true
	host_sync_driver_frame(h)
	return true
}
