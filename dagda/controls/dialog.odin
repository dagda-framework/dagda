package controls

import "dagda:dagda"
import "dagda:dagda/sdlhost"

// Dialogs (#437): modal and non-modal dialogs painted from the active skin's
// tokens (surface_raised, border, scrim, shadow_raised, radius, type), with a
// title heading, body region, pinned footer separated by a hairline rule,
// default & cancel action buttons (Return activates default, Escape dismisses),
// accessibility metadata, and focus return to the trigger on close.

Dialog :: struct {
	info:    dagda.Object_Info,
	panel:   dagda.Rect,
	body:    dagda.Rect, // where the app places its content
	footer:  dagda.Rect, // pinned footer strip at the bottom of the dialog
	buttons: f32,        // x of the next footer button, laid out right to left
	scope:   Scope_Ref,
	modal:   bool,
}

// Dialog_State is optional app-owned state for opening and closing a dialog
// while remembering the trigger element so non-modal dialogs (and dialogs
// opened programmatically) also return focus on close. Modal dialogs already
// return focus automatically through sdlhost's .Modal focus scope.
Dialog_State :: struct {
	open:       bool,
	modal:      bool,
	opener_id:  dagda.Object_Id,
	has_opener: bool,
}

// dialog_open opens a dialog and records the currently focused button (or the
// explicit opener ID when provided) so focus can return on close.
dialog_open :: proc(d: ^Dialog_State, modal := true, opener: Maybe(dagda.Object_Id) = nil) {
	d.open = true
	d.modal = modal
	if id, ok := opener.?; ok {
		d.opener_id = id
		d.has_opener = true
		return
	}
	if fb := sdlhost.current_focused_button(); fb.focused {
		d.opener_id = fb.id
		d.has_opener = true
	} else {
		d.opener_id = 0
		d.has_opener = false
	}
}

// dialog_close closes a dialog. For non-modal dialogs (which do not use a
// .Modal focus trap), it requests focus back to the recorded opener element.
dialog_close :: proc(d: ^Dialog_State) {
	was_open := d.open
	was_modal := d.modal
	d.open = false
	if was_open && !was_modal && d.has_opener {
		_ = sdlhost.request_focus(d.opener_id)
	}
}

// dialog_begin begins a modal or non-modal dialog.
//
// When modal is true (the default), a dimmed scrim covers the canvas and a
// .Modal focus scope traps Tab inside the dialog, moves initial focus to the
// default button (or to the member passed to dialog_member with initial =
// true), makes outside presses inert, and returns focus to the opener when the
// dialog leaves the frame. While a field inside a modal dialog has focus,
// Escape (and Return, in a single-line field) reaches App.on_key, where
// controls.key turns it into the cancel (default) button's event (#519).
//
// When modal is false, no scrim is painted and a .Group focus scope groups the
// dialog's controls while leaving the rest of the window interactive. origin
// places the panel's top-left corner (clamped inside the canvas); nil centers
// the panel.
dialog_begin :: proc(
	ui: ^Ui,
	info: dagda.Object_Info,
	title: string,
	size: dagda.Size,
	modal := true,
	origin: Maybe(dagda.Point) = nil,
) -> Dialog {
	t := ui.tokens
	margin := px(t, 16)
	w := min(px(t, size.width), max(ui.size.width - 2 * margin, 0))
	h := min(px(t, size.height), max(ui.size.height - 2 * margin, 0))
	px0 := (ui.size.width - w) / 2
	py0 := (ui.size.height - h) / 2
	if pt, has := origin.?; has {
		px0 = clamp(pt.x, margin, max(ui.size.width - w - margin, margin))
		py0 = clamp(pt.y, margin, max(ui.size.height - h - margin, margin))
	}
	panel := dagda.Rect{px0, py0, w, h}

	m := control_begin(ui)
	if modal {
		add_shape(ui, part_id(info.id, 1), "dialog.scrim", .Rectangle, {0, 0, ui.size.width, ui.size.height}, t.scrim)
	}
	add_shape(
		ui,
		info.id,
		info.role,
		.Rectangle,
		panel,
		t.surface_raised,
		t.border,
		1,
		px(t, t.radius * 1.5),
		role_surface(t, t.surfaces.surface_raised),
		scale_shadow(t, t.shadow_raised),
	)
	add_a11y(ui, {id = info.id, role = .Dialog, name = title})

	p := px(t, t.pad) * 1.5
	title_h := px(t, 28)
	title_id := part_id(info.id, 2)
	label(ui, {id = title_id, role = "dialog.title"}, {panel.x + p, panel.y + p * 0.6, max(panel.width - 2 * p, 0), title_h}, title, .Heading)
	add_a11y(ui, {id = title_id, role = .Heading, level = 2, name = title, parent = info.id})

	bh := px(t, t.control_h)
	footer_pad := px(t, t.pad)
	footer_h := bh + footer_pad * 1.5
	footer := dagda.Rect{panel.x, panel.y + panel.height - footer_h, panel.width, footer_h}
	add_shape(ui, part_id(info.id, 3), "", .Rectangle, {panel.x + 1, footer.y, max(panel.width - 2, 0), max(px(t, 1), 1)}, t.border)

	body_top := panel.y + p * 0.6 + title_h + px(t, t.gap)
	body := dagda.Rect{
		x      = panel.x + p,
		y      = body_top,
		width  = max(panel.width - 2 * p, 0),
		height = max(footer.y - body_top - px(t, t.gap), 0),
	}

	scope_kind: Scope_Kind = modal ? .Modal : .Group
	scope := scope_open(ui, info.id, info.role, scope_kind)
	if ui.n_open < len(ui.open) {
		ui.open[ui.n_open] = scope
		ui.n_open += 1
	} else {
		full(ui)
	}
	if !control_end(ui, m) {
		scope = {}
	}
	return {
		info    = info,
		panel   = panel,
		body    = body,
		footer  = footer,
		buttons = panel.x + panel.width - p,
		scope   = scope,
		modal   = modal,
	}
}

// dialog_button adds a pinned footer button, laid out right to left (add the
// default action first). is_default makes it the primary button and initial
// focus unless dialog_member chose another (activated on Return); is_cancel
// makes activating it (and Escape) report .Dismissed.
dialog_button :: proc(ui: ^Ui, d: ^Dialog, info: dagda.Object_Info, text: string, is_default := false, is_cancel := false, variant := Button_Variant.Standard) {
	t := ui.tokens
	bh := px(t, t.control_h)
	w := max(f32(len(text)) * px(t, t.font_body) * 0.62 + px(t, 28), px(t, 84))
	d.buttons -= w
	r := dagda.Rect{d.buttons, d.footer.y + (d.footer.height - bh) / 2, w, bh}
	d.buttons -= px(t, t.gap)
	m := control_begin(ui)
	defer control_end(ui, m)
	if !room(ui, 1) {
		return
	}
	v := variant
	if is_default && v == .Standard {
		v = .Primary
	}
	add_element(ui, info, .Button, r, text)
	add_button_style(ui, info.id, button_style(t, v))
	add_hit(ui, {id = info.id, kind = .Dialog_Button, control = d.info.id, cancel = is_cancel, is_default = is_default})
	add_a11y(ui, {id = info.id, role = .Button, name = text, parent = d.info.id})
	if scope_valid(ui, d.scope) {
		// A member the app chose as initial focus (#518) keeps it.
		scope_add(ui, d.scope, info.id, is_default && !scope_has_initial(ui, d.scope))
	}
}

// dialog_member lists an app element placed in the body (a field, a checkbox)
// as part of the dialog's focus scope. A control built between dialog_begin
// and dialog_end is already a member; listing it again changes nothing.
//
// initial makes id the dialog's initial focus in place of the default button
// (#518): a field then opens with the caret in it, and Return in it still
// presses the default button. Call it before or after building the element
// and the buttons; the last member named initial wins.
dialog_member :: proc(ui: ^Ui, d: ^Dialog, id: dagda.Object_Id, initial := false) {
	if scope_valid(ui, d.scope) {
		m := control_begin(ui)
		if initial {
			scope_set_initial(ui, d.scope, id)
		} else if !scope_lists(ui, d.scope, id) {
			scope_add(ui, d.scope, id)
		}
		control_end(ui, m)
	}
}

// dialog_end closes the dialog: what is built after it is outside its scope.
dialog_end :: proc(ui: ^Ui, d: ^Dialog) {
	for i := ui.n_open - 1; i >= 0; i -= 1 {
		if ui.open[i] == d.scope {
			ui.n_open = i
			break
		}
	}
}

// dialog_default_button returns the innermost open dialog's default button
// event, if any. Return in a single-line field of a modal dialog already
// reaches controls.key as the default button's event (#519).
dialog_default_button :: proc(ui: ^Ui) -> (ev: Event, ok: bool) {
	for i := ui.n_hits - 1; i >= 0; i -= 1 {
		h := ui.hits[i]
		if h.kind == .Dialog_Button && h.is_default {
			return {kind = .Pressed, control = h.control, item = h.id}, true
		}
	}
	return {}, false
}

// dialog_cancel_button returns the innermost open dialog's cancel button
// event, if any.
dialog_cancel_button :: proc(ui: ^Ui) -> (ev: Event, ok: bool) {
	for i := ui.n_hits - 1; i >= 0; i -= 1 {
		h := ui.hits[i]
		if h.kind == .Dialog_Button && h.cancel {
			return {kind = .Dismissed, control = h.control, item = h.id}, true
		}
	}
	return {}, false
}

// dialog_action translates unhandled keymap actions from focused controls
// (such as combobox.accept / combobox.close when the combobox popup is already
// closed) into the innermost open dialog's default or cancel button event.
dialog_action :: proc(ui: ^Ui, inv: sdlhost.Action_Invocation) -> (ev: Event, ok: bool) {
	switch inv.name {
	case "combobox.accept":
		return dialog_default_button(ui)
	case "combobox.close":
		return dialog_cancel_button(ui)
	}
	return {}, false
}
