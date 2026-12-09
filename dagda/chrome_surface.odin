package dagda

// Chrome surfaces (#313). Palette.chrome_bar_surface, chrome_popup_surface
// and chrome_highlight_surface give host chrome the surfaces (#312) buttons
// and shapes use. Chrome_Surface_Slot names one of them; the driver reports
// it as "chrome" inside an element's "surface" object.

Chrome_Surface_Slot :: enum u8 {
	None,
	Bar,       // the menu bar strip
	Popup,     // menus, submenus, lists, the colour picker, tooltips, KeyTip badges, the command palette
	Highlight, // the hovered or keyboard row, an open or KeyTip-focused menu title
}

// palette_chrome_surface returns the palette's surface for slot, if set.
palette_chrome_surface :: proc(p: Palette, slot: Chrome_Surface_Slot) -> (Surface, bool) {
	switch slot {
	case .Bar:
		return p.chrome_bar_surface.?
	case .Popup:
		return p.chrome_popup_surface.?
	case .Highlight:
		return p.chrome_highlight_surface.?
	case .None:
	}
	return {}, false
}

// palette_has_chrome_surface reports whether any chrome surface is set.
palette_has_chrome_surface :: proc(p: Palette) -> bool {
	return p.chrome_bar_surface != nil || p.chrome_popup_surface != nil || p.chrome_highlight_surface != nil
}

chrome_surface_slot_name :: proc(s: Chrome_Surface_Slot) -> string {
	switch s {
	case .Bar:
		return "bar"
	case .Popup:
		return "popup"
	case .Highlight:
		return "highlight"
	case .None:
	}
	return ""
}
