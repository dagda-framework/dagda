package controls

import "dagda:dagda"

// Description is what describe reports about one control.
Description :: struct {
	role:  string, // the element's role, as drivers see it
	kind:  string, // a friendly kind: "Slider", "Switch", "Text field", "List row"
	value: string, // its value as shown: "40%", "On", the field's text, "Selected"
	disabled: bool, // shown but unavailable
}

// describe names the control the Ui built for id and its current value, for
// an inspector or status bar. It reads the same build drivers see, so the
// answer is the control's, not the app's idea of it. ok is false for an ID
// this Ui did not build as a control.
describe :: proc(ui: ^Ui, id: dagda.Object_Id) -> (d: Description, ok: bool) {
	for el in ui.elements[:ui.n_elements] {
		if el.info.id == id {
			d.role = el.info.role
			d.value = el.text
			break
		}
	}
	for e in ui.edit_targets[:ui.n_edit_targets] {
		if e == id {
			d.kind = "Text field"
			return d, true
		}
	}
	// A disabled field is styled as a field but is not an edit target.
	for fs in ui.field_styles[:ui.n_field_styles] {
		if fs.id == id {
			d.kind, d.disabled = "Text field", true
			return d, true
		}
	}
	d.value = ""
	h := find_hit(ui, id) or_return
	d.kind = h.name
	d.disabled = h.disabled
	if len(d.kind) == 0 {
		switch h.kind {
		case .Button, .Dialog_Button: d.kind = "Button"
		case .Toggle:                 d.kind = "Toggle"
		case .Tab:                    d.kind = "Tab"
		case .Row:                    d.kind = "List row"
		case .Disclosure:             d.kind = "Disclosure"
		case .Sidebar_Section:        d.kind = "Section"
		case .Slider:                 d.kind = "Slider"
		case .Divider:                d.kind = "Divider"
		}
	}
	switch h.kind {
	case .Toggle, .Disclosure, .Sidebar_Section:
		d.value = h.checked ? "On" : "Off"
	case .Tab, .Row:
		d.value = h.checked ? "Selected" : ""
	case .Slider:
		d.value = h.text
	case .Divider:
		d.value = ""
	case .Button, .Dialog_Button:
	}
	return d, true
}
