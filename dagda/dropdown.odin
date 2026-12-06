package dagda

// Dropdown_Kind selects how a control element behaves as a dropdown (combo
// box). The zero value leaves a table slot unbound, so fixed-size backing
// arrays can clear entries in place (Object_Id 0 is a valid ID).
//   .List     — an existing .Button shows the current value; activating it
//               opens the option list, and the person can only pick an option.
//   .Editable — an existing single-line editable field (a .Label listed as an
//               editable text target) holds the value; the person can type a
//               value, which the app validates, or open the list and pick one.
Dropdown_Kind :: enum u8 {
	None,
	List,
	Editable,
}

// Dropdown_Option is one entry in a dropdown's list. The ID is app-owned and
// must be unique in the frame (not shared with an element, a menu item, or an
// option of another dropdown); options that break this are dropped when the
// host resolves the table. disabled options are shown but cannot be chosen.
Dropdown_Option :: struct {
	info:     Object_Info,
	text:     string,
	disabled: bool,
}

// Dropdown binds a list of options to an existing control element by stable
// ID in a borrowed table (sdlhost.App.dropdowns), so element definitions keep
// their existing shape. The app owns the control's displayed text (the
// current value, or a typed draft for .Editable) and the selection.
//   selected — the option shown as current, or nil when the value is not one
//              of the options (for example a mixed selection or a typed 13.5).
//   disabled — the list cannot be opened and no option can be chosen; a
//              disabled .List control is also not focusable or activatable.
Dropdown :: struct {
	id:       Object_Id,
	kind:     Dropdown_Kind,
	options:  []Dropdown_Option,
	selected: Maybe(Object_Id),
	disabled: bool,
}

// Dropdown_Entry is a dropdown after the host resolved it against a frame.
// options holds only the options that passed validation (host-owned storage),
// selected is nil unless it names one of them, and expanded reports whether
// the person currently has the list open in this window.
Dropdown_Entry :: struct {
	id:       Object_Id,
	kind:     Dropdown_Kind,
	options:  []Dropdown_Option,
	selected: Maybe(Object_Id),
	disabled: bool,
	expanded: bool,
}

// dropdown_of returns the resolved dropdown bound to the control id in frame.
// Painting, driver inspect, and semantic or accessibility adapters all read
// this table: a control with a dropdown maps to a combo box whose value is the
// element text, whose expanded state is entry.expanded, and whose options are
// list items (see docs/dropdowns.md).
dropdown_of :: proc(frame: Frame, id: Object_Id) -> (entry: Dropdown_Entry, ok: bool) {
	for e in frame.dropdowns {
		if e.id == id {
			return e, true
		}
	}
	return {}, false
}

// dropdown_option_of finds a resolved option by its ID and reports the
// dropdown it belongs to and whether it is that dropdown's selected option.
dropdown_option_of :: proc(frame: Frame, option_id: Object_Id) -> (dropdown: Dropdown_Entry, option: Dropdown_Option, selected: bool, ok: bool) {
	for e in frame.dropdowns {
		for o in e.options {
			if o.info.id == option_id {
				sel, has := e.selected.?
				return e, o, has && sel == option_id, true
			}
		}
	}
	return {}, {}, false, false
}
