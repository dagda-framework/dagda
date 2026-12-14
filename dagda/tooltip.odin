package dagda

// Tooltip attaches optional hint text to a stable element ID in a borrowed
// table (sdlhost.App.tooltips), typically a toolbar button. command names the
// app-owned command the control performs (a menu-bar item ID); when that
// command has an active, non-conflicting standard shortcut binding, the host
// appends its platform chord (for example "Ctrl+B", or "Cmd+B" on macOS) to
// the tooltip. A nil command shows no chord. Object_Id 0 is valid, hence the
// Maybe.
Tooltip :: struct {
	id:      Object_Id,
	text:    string,
	command: Maybe(Object_Id),
}

// Tooltip_Entry is a resolved tooltip in a frame. text and shortcut are the
// element's tooltip and its current bound chord ("" when unbound or
// conflicting). visible and bounds (logical window coordinates) describe the
// popup while it is shown. Entries exist whether or not the popup is visible,
// so drivers and accessibility adapters can always read them.
Tooltip_Entry :: struct {
	id:       Object_Id,
	text:     string,
	shortcut: string,
	visible:  bool,
	bounds:   Rect,
}

// tooltip_of returns the resolved tooltip for id in frame.
tooltip_of :: proc(frame: Frame, id: Object_Id) -> (entry: Tooltip_Entry, ok: bool) {
	for e in frame.tooltips {
		if e.id == id {
			return e, true
		}
	}
	return {}, false
}

// accessible_name returns the name an accessibility adapter should expose
// for el: its own text when it has some, otherwise its tooltip text. An
// icon-only toolbar control is therefore still named while its tooltip is
// hidden.
accessible_name :: proc(frame: Frame, el: Resolved_Element) -> string {
	if !is_masked_field(frame, el.info.id) && len(el.text) > 0 {
		return el.text
	}
	if t, ok := tooltip_of(frame, el.info.id); ok {
		return t.text
	}
	return ""
}

// accessible_description returns the tooltip text when it is not already the
// name, for use as the element's accessible description. The keyboard
// shortcut is reported separately (Tooltip_Entry.shortcut) so adapters can
// expose it through their platform's shortcut property.
accessible_description :: proc(frame: Frame, el: Resolved_Element) -> string {
	if t, ok := tooltip_of(frame, el.info.id); ok && t.text != accessible_name(frame, el) {
		return t.text
	}
	return ""
}
