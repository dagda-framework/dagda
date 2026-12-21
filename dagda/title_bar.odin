package dagda

// Title_Bar_Role marks an element's role in an opt-in custom title bar (#448).
// Elements with .None (the default, or omitted from App.title_bar_elements)
// keep their ordinary behaviour.
Title_Bar_Role :: enum u8 {
	None,
	// Dragging moves the window; double-clicking maximizes or restores it.
	// Interactive elements drawn over a .Drag region (buttons, editable fields,
	// menus, etc.) remain clickable.
	Drag,
	// Ordinary .Button wired by the host to minimize the window on click or
	// driver invoke.
	Window_Minimize,
	// Ordinary .Button wired by the host to toggle maximize/restore on click or
	// driver invoke. On Windows 11, reported as HTMAXBUTTON so hovering shows
	// the system snap layout flyout.
	Window_Maximize,
	// Ordinary .Button wired by the host to close the window (routing through
	// App.on_close_request when set) on click or driver invoke.
	Window_Close,
	// Places the host-drawn menu bar (App.menus on Windows/Linux) inside this
	// element's bounds instead of drawing a full-width top row.
	Menu_Bar,
}

// Title_Bar_Element binds a Title_Bar_Role to a resolved element by stable ID.
// Borrowed under the same slice-borrowing contract as Label_Style_Entry and
// Button_Style_Entry: keep the backing array valid until sdlhost.run returns
// and refresh entries only from the host-thread builder.
Title_Bar_Element :: struct {
	id:   Object_Id,
	role: Title_Bar_Role,
}

// title_bar_role_of returns the Title_Bar_Role bound to id in frame, or .None
// if no entry matches. First non-.None entry wins.
title_bar_role_of :: proc(frame: Frame, id: Object_Id) -> Title_Bar_Role {
	for entry in frame.title_bar_elements {
		if entry.id == id && entry.role != .None {
			return entry.role
		}
	}
	return .None
}

// title_bar_role_name returns the canonical lowercase JSON/driver name for a
// Title_Bar_Role, or "" for .None.
title_bar_role_name :: proc(role: Title_Bar_Role) -> string {
	switch role {
	case .None:
		return ""
	case .Drag:
		return "drag"
	case .Window_Minimize:
		return "window_minimize"
	case .Window_Maximize:
		return "window_maximize"
	case .Window_Close:
		return "window_close"
	case .Menu_Bar:
		return "menu_bar"
	}
	return ""
}
