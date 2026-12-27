package controls

import "dagda:dagda"
import "dagda:dagda/sdlhost"

// --- building your own controls ------------------------------------------------
//
// The procs here are the supported way for an app to build a control this
// package has no builder for (a stepper, a spreadsheet cell, a document
// surface) into the same Ui, or to adjust one the package built. Use them
// instead of writing to the Ui's tables (ui.elements, ui.button_styles and
// the rest): they keep a control whole or drop it whole when a table is
// full, keep focus scopes and dialogs working, and keep the tables valid for
// the host.
//
// A composite starts with widget_begin and ends with widget_end. Everything
// built in between, built-in controls included, is kept only if all of it
// fit:
//
//	w := controls.widget_begin(ui)
//	controls.button(ui, {MINUS, "qty.down"}, minus_rect, "-", disabled = qty <= 0)
//	controls.field(ui, {QTY, "qty.value"}, value_rect, qty_text, name = "Quantity")
//	controls.button(ui, {PLUS, "qty.up"}, plus_rect, "+")
//	controls.widget_end(ui, w)
//
// The app handles its own elements in App.handle: activate returns ok =
// false for IDs it did not build as a control, as before.

// Widget is a composite being built (widget_begin).
Widget :: struct {
	mark: Mark,
}

// widget_begin starts a composite control: what is built until widget_end
// is admitted together.
widget_begin :: proc(ui: ^Ui) -> Widget {
	return {mark = control_begin(ui)}
}

// widget_end keeps the composite if every table had room for all of it, and
// otherwise removes all of it. ok says which.
widget_end :: proc(ui: ^Ui, w: Widget) -> (ok: bool) {
	return control_end(ui, w.mark)
}

// element adds one element the app defines itself: a document surface, a
// cell, a custom button. A focusable Button joins the open dialog's focus
// trap, as built-in controls do. disabled applies to Button and Custom
// elements (#243): drawn faded by the host, not a Tab stop, no actions.
// Style it with style_button or style_label, or paint it with shape.
element :: proc(ui: ^Ui, info: dagda.Object_Info, kind: dagda.Element_Kind, rect: dagda.Rect, text := "", focus: dagda.Canvas_Focus = .Auto, disabled := false) -> (ok: bool) {
	m := control_begin(ui)
	if room(ui, 1) {
		add_element(ui, info, kind, rect, text, focus)
		disable_last(ui, disabled)
		if (kind == .Button || kind == .Custom) && !disabled && focus != .Child {
			scope_add(ui, {}, info.id)
		}
	}
	return control_end(ui, m)
}

// style_button gives a Button element its look. button_face returns the
// package's face for a variant to start from.
style_button :: proc(ui: ^Ui, id: dagda.Object_Id, style: dagda.Button_Style) -> (ok: bool) {
	m := control_begin(ui)
	add_button_style(ui, id, style)
	return control_end(ui, m)
}

// style_label gives a Label element its look.
style_label :: proc(ui: ^Ui, id: dagda.Object_Id, style: dagda.Label_Style) -> (ok: bool) {
	m := control_begin(ui)
	add_label_style(ui, id, style)
	return control_end(ui, m)
}

// button_face is the face the package gives a button of this variant, or a
// selected (pressed-in) one, at the current tokens: a starting point for
// style_button.
button_face :: proc(ui: ^Ui, variant := Button_Variant.Standard, selected := false) -> dagda.Button_Style {
	return button_style(ui.tokens, variant, selected)
}

// set_toggle gives an element a toggle state (on, off or mixed) that
// drivers and assistive technology read ("toggle":"on"), or replaces the
// state a control gave it: a list row that is the selected thumbnail, an
// icon button that stays pressed.
set_toggle :: proc(ui: ^Ui, id: dagda.Object_Id, state: dagda.Toggle_State) -> (ok: bool) {
	for &e in ui.toggles[:ui.n_toggles] {
		if e.id == id {
			e.state = state
			return true
		}
	}
	m := control_begin(ui)
	add_toggle(ui, id, state)
	return control_end(ui, m)
}

// set_accessible sets what assistive technology reads for an element: its
// role and name. It replaces a node a control added for the same ID, so it
// can rename a built control ("Font size" for a field showing "12").
set_accessible :: proc(ui: ^Ui, node: sdlhost.Accessibility_Node) -> (ok: bool) {
	for &n in ui.a11y[:ui.n_a11y] {
		if n.id == node.id {
			n = node
			return true
		}
	}
	m := control_begin(ui)
	add_a11y(ui, node)
	return control_end(ui, m)
}

// The procs below return the entry a control built in this build for id,
// for an app to adjust (a trigger's alignment, an app image as a button's
// icon) right after building it. nil when there is none. The pointer is
// valid until the next ui_begin.

// element_of is the element built for id.
element_of :: proc(ui: ^Ui, id: dagda.Object_Id) -> ^dagda.Canvas_Element {
	for i := ui.n_elements - 1; i >= 0; i -= 1 {
		if ui.elements[i].info.id == id {
			return &ui.elements[i]
		}
	}
	return nil
}

// button_style_of is the Button_Style built for id.
button_style_of :: proc(ui: ^Ui, id: dagda.Object_Id) -> ^dagda.Button_Style {
	for i := ui.n_button_styles - 1; i >= 0; i -= 1 {
		if ui.button_styles[i].id == id {
			return &ui.button_styles[i].style
		}
	}
	return nil
}

// label_style_of is the Label_Style built for id.
label_style_of :: proc(ui: ^Ui, id: dagda.Object_Id) -> ^dagda.Label_Style {
	for i := ui.n_label_styles - 1; i >= 0; i -= 1 {
		if ui.label_styles[i].id == id {
			return &ui.label_styles[i].style
		}
	}
	return nil
}

// graphic_of is the paint built for id (a shape, an icon, an image).
graphic_of :: proc(ui: ^Ui, id: dagda.Object_Id) -> ^sdlhost.Graphic {
	for i := ui.n_graphics - 1; i >= 0; i -= 1 {
		if ui.graphics[i].id == id {
			return &ui.graphics[i]
		}
	}
	return nil
}

// toolbar_slot reserves room in a toolbar for an item the app builds itself
// (a font size field, a dropdown trigger), width canvas units wide, and
// makes id a member of the toolbar's focus scope, so Left and Right reach
// it. It counts as an item, like toolbar_button. ok is false, and nothing
// is reserved, when it does not fit: leave the item out and offer it
// another way, as for toolbar_button.
toolbar_slot :: proc(ui: ^Ui, tb: ^Toolbar, id: dagda.Object_Id, width: f32) -> (rect: dagda.Rect, ok: bool) {
	t := ui.tokens
	h := px(t, t.control_h) - px(t, 4)
	w := px(t, width)
	if tb.hidden > 0 || tb.x + w > tb.rect.x + tb.rect.width - px(t, 6) {
		tb.hidden += 1
		return {}, false
	}
	r := dagda.Rect{tb.x, tb.rect.y + (tb.rect.height - h) / 2, w, h}
	m := control_begin(ui)
	scope_add(ui, tb.scope, id, tb.count == 0)
	if !control_end(ui, m) {
		return r, false
	}
	tb.x += w + px(t, 4)
	tb.count += 1
	return r, true
}

// focus_group declares a Group focus scope: each member is a Tab stop, and a
// press on a member gives it keyboard focus (the host focuses a pressed
// control only when it is in a scope). Add members with group_add, in any order relative to
// building them. Declared while a dialog is open, the group is part of the
// dialog's trap.
focus_group :: proc(ui: ^Ui, info: dagda.Object_Info) -> Scope_Ref {
	return scope_open(ui, info.id, info.role, .Group)
}

// group_add makes member part of group. A disabled control should not be
// added; the zero group is ignored.
group_add :: proc(ui: ^Ui, group: Scope_Ref, member: dagda.Object_Id, initial := false) {
	if group.gen != 0 {
		scope_add(ui, group, member, initial)
	}
}
