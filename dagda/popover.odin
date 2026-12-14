package dagda

// Popovers (#346): an app-defined floating panel anchored to the text caret of
// a field, to an element, or to a point, for @mention and :emoji: completion,
// emoji pickers and profile cards. The app declares one in a borrowed table
// (sdlhost.App.popovers) and builds its content as ordinary elements; the host
// places the panel, keeps it inside the window, paints it with the popup
// chrome and owns its highlight, keyboard and dismissal. docs/popovers.md is
// the guide.

// Popover_Anchor says what a popover is attached to. The zero value leaves a
// table slot unbound, so a fixed backing array can clear a slot in place.
//   .Caret   — the caret of the editable field anchor_id. The field keeps
//              text focus: typing goes on in the field while Up and Down move
//              the popover's highlight.
//   .Element — the bounds of element anchor_id. Keyboard focus moves into the
//              popover when it opens and returns when it closes.
//   .Point   — point, in builder units (canvas units for a canvas, window
//              points for a view). Focus moves as for .Element.
Popover_Anchor :: enum u8 {
	None,
	Caret,
	Element,
	Point,
}

// Popover_Side is the side of the anchor the popover prefers. It flips to the
// opposite side when it does not fit there and the opposite side has more
// room, and shifts along the anchor's edge to stay inside the window.
Popover_Side :: enum u8 {
	Below,
	Above,
	Right,
	Left,
}

// Popover declares a popover by stable ID in a borrowed table.
//   info    — the popover's own ID and role. The host adds an element with this
//             ID for the panel itself, so the ID must not be used by another
//             element, menu item, dropdown option or focus scope.
//   size    — the panel's size in builder units.
//   content — IDs of frame elements shown inside the panel. Their bounds are
//             popover-local: a canvas element's rectangle is measured from the
//             panel's top-left corner, in canvas units. In a flow view they
//             keep their rows, moved to the top of the panel.
//   items   — the content rows Up and Down highlight and Enter, Tab, a press
//             or a driver invoke accepts, in order. Each must also be listed
//             in content. Leave it empty for a panel with no list.
// The popover is open while it is listed with an anchor in view; the host
// reports dismissal through sdlhost.App.on_popover and the app stops listing
// it. At most one popover is shown: the first valid entry.
Popover :: struct {
	info:      Object_Info,
	anchor:    Popover_Anchor,
	anchor_id: Object_Id,
	point:     Point,
	side:      Popover_Side,
	size:      Size,
	content:   []Object_Id,
	items:     []Object_Id,
}

// Popover_Entry is the shown popover after the host resolved it against a
// frame: where it is (bounds, in window coordinates), the anchor rectangle it
// was placed against, the side it ended up on, and the highlighted item.
// content and items borrow the app's table.
Popover_Entry :: struct {
	info:            Object_Info,
	anchor:          Popover_Anchor,
	anchor_id:       Object_Id,
	anchor_rect:     Rect,
	side:            Popover_Side,
	bounds:          Rect,
	content:         []Object_Id,
	items:           []Object_Id,
	highlighted:     Object_Id,
	has_highlighted: bool,
}

// popover_of returns the shown popover whose panel has ID id.
popover_of :: proc(frame: Frame, id: Object_Id) -> (entry: Popover_Entry, ok: bool) {
	for e in frame.popovers {
		if e.info.id == id {
			return e, true
		}
	}
	return {}, false
}

// popover_item_of reports whether id is an item of a shown popover, and
// whether it is the highlighted one.
popover_item_of :: proc(frame: Frame, id: Object_Id) -> (entry: Popover_Entry, highlighted: bool, ok: bool) {
	for e in frame.popovers {
		for it in e.items {
			if it == id {
				return e, e.has_highlighted && e.highlighted == id, true
			}
		}
	}
	return {}, false, false
}

// popover_content_of reports the shown popover that element id is content
// of (items included).
popover_content_of :: proc(frame: Frame, id: Object_Id) -> (entry: Popover_Entry, ok: bool) {
	for e in frame.popovers {
		for c in e.content {
			if c == id {
				return e, true
			}
		}
	}
	return {}, false
}

// popover_place puts a panel of size beside anchor on side, inside area. It
// flips to the opposite side when the panel does not fit on side and the
// opposite side has more room, then shifts it along the anchor's edge and
// clamps it so it stays inside area. A panel larger than area is cut to it.
popover_place :: proc(area: Rect, anchor: Rect, size: Size, side: Popover_Side, gap: f32 = 2) -> (rect: Rect, placed: Popover_Side) {
	w := min(max(size.width, 0), max(area.width, 0))
	h := min(max(size.height, 0), max(area.height, 0))
	x0, y0 := area.x, area.y
	x1, y1 := area.x + area.width, area.y + area.height
	placed = side
	vertical := side == .Below || side == .Above
	if vertical {
		below := y1 - (anchor.y + anchor.height) - gap
		above := anchor.y - y0 - gap
		if side == .Below && h > below && above > below {
			placed = .Above
		} else if side == .Above && h > above && below > above {
			placed = .Below
		}
		rect.y = placed == .Below ? anchor.y + anchor.height + gap : anchor.y - gap - h
		rect.x = anchor.x
	} else {
		right := x1 - (anchor.x + anchor.width) - gap
		left := anchor.x - x0 - gap
		if side == .Right && w > right && left > right {
			placed = .Left
		} else if side == .Left && w > left && right > left {
			placed = .Right
		}
		rect.x = placed == .Right ? anchor.x + anchor.width + gap : anchor.x - gap - w
		rect.y = anchor.y
	}
	rect.x = clamp(rect.x, x0, max(x1 - w, x0))
	rect.y = clamp(rect.y, y0, max(y1 - h, y0))
	rect.width, rect.height = w, h
	return
}
