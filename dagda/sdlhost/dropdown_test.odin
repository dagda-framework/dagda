#+test
package sdlhost

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// Issue #129: dropdowns (combo boxes) on existing controls.

@(private = "file")
DD_FIELD :: dagda.Object_Id(0)
@(private = "file")
DD_SIZE :: dagda.Object_Id(10) // .List on a button
@(private = "file")
DD_ZOOM :: dagda.Object_Id(11) // .Editable on a single-line field
@(private = "file")
DD_PLAIN :: dagda.Object_Id(12) // ordinary button
@(private = "file")
DD_LONG :: dagda.Object_Id(13) // .List with more options than fit
@(private = "file")
DD_SIZE_OPT :: dagda.Object_Id(100) // 100..104: 10 12 14 16(disabled) 18
@(private = "file")
DD_ZOOM_OPT :: dagda.Object_Id(200) // 200..202: 50% 100% 200%
@(private = "file")
DD_LONG_OPT :: dagda.Object_Id(300) // 300..339
@(private = "file")
DD_LONG_N :: 40

@(private = "file")
DD_Choice :: struct {
	choice: Dropdown_Choice,
	origin: Action_Origin,
}

@(private = "file")
DD_App :: struct {
	body:         string,
	zoom:         string,
	size_text:    string,
	size_sel:     Maybe(dagda.Object_Id),
	zoom_sel:     Maybe(dagda.Object_Id),
	size_disabled: bool,
	drop_size:    bool, // leave the size control out of the frame
	reverse_size: bool, // list size options in reverse order
	refuse:       bool,
	choices:      [dynamic]DD_Choice,
	activates:    int,
	elements:     [5]dagda.Canvas_Element,
	editable:     [2]dagda.Object_Id,
	size_opts:    [5]dagda.Dropdown_Option,
	zoom_opts:    [3]dagda.Dropdown_Option,
	long_opts:    [DD_LONG_N]dagda.Dropdown_Option,
	long_text:    [DD_LONG_N]string,
	dropdowns:    [4]dagda.Dropdown,
	keep_focus:   bool,
}

@(private = "file")
SIZE_TEXT := [5]string{"10", "12", "14", "16", "18"}

@(private = "file")
dd_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	a := (^DD_App)(user_data)
	for i in 0 ..< 5 {
		j := a.reverse_size ? 4 - i : i
		a.size_opts[i] = {info = {id = DD_SIZE_OPT + dagda.Object_Id(j), role = "size.option"}, text = SIZE_TEXT[j], disabled = j == 3}
	}
	a.zoom_opts = {
		{info = {id = DD_ZOOM_OPT, role = "zoom.option"}, text = "50%"},
		{info = {id = DD_ZOOM_OPT + 1, role = "zoom.option"}, text = "100%"},
		{info = {id = DD_ZOOM_OPT + 2, role = "zoom.option"}, text = "200%"},
	}
	for i in 0 ..< DD_LONG_N {
		a.long_opts[i] = {info = {id = DD_LONG_OPT + dagda.Object_Id(i), role = "long.option"}, text = a.long_text[i]}
	}
	a.dropdowns = {
		{}, // unbound slot: must never shadow DD_FIELD (ID 0)
		{id = DD_SIZE, kind = .List, options = a.size_opts[:], selected = a.size_sel, disabled = a.size_disabled},
		{id = DD_ZOOM, kind = .Editable, options = a.zoom_opts[:], selected = a.zoom_sel},
		{id = DD_LONG, kind = .List, options = a.long_opts[:], selected = DD_LONG_OPT},
	}
	a.elements = {
		{info = {id = DD_FIELD, role = "doc.body"}, kind = .Label, text = a.body, bounds = {x = 20, y = 200, width = 400, height = 40}},
		{info = {id = DD_SIZE, role = "fmt.size"}, kind = .Button, text = a.size_text, bounds = {x = 20, y = 20, width = 120, height = 32}},
		{info = {id = DD_ZOOM, role = "view.zoom"}, kind = .Label, text = a.zoom, bounds = {x = 200, y = 20, width = 140, height = 32}},
		{info = {id = DD_PLAIN, role = "btn.plain"}, kind = .Button, text = "OK", bounds = {x = 500, y = 20, width = 80, height = 32}},
		{info = {id = DD_LONG, role = "long"}, kind = .Button, text = "Item 0", bounds = {x = 20, y = 300, width = 120, height = 32}},
	}
	elements := a.elements[:]
	if a.drop_size {
		a.elements[1] = a.elements[4]
		elements = a.elements[:4]
	}
	return {size = {width = 640, height = 472}, elements = elements}
}

@(private = "file")
dd_commit :: proc(user_data: rawptr, id: dagda.Object_Id, new_text: string) -> bool {
	a := (^DD_App)(user_data)
	target := id == DD_ZOOM ? &a.zoom : &a.body
	delete(target^)
	target^ = strings.clone(new_text)
	return true
}

@(private = "file")
dd_choose :: proc(user_data: rawptr, choice: Dropdown_Choice) -> Dropdown_Result {
	a := (^DD_App)(user_data)
	c := choice
	c.text = strings.clone(choice.text)
	append(&a.choices, DD_Choice{c, current_action_origin()})
	if a.refuse {
		return .Refused
	}
	switch choice.kind {
	case .Option:
		if choice.dropdown_id == DD_SIZE {
			a.size_sel = choice.option_id
			a.size_text = SIZE_TEXT[int(choice.option_id - DD_SIZE_OPT)]
		}
	case .Text:
		if choice.text != "75%" {
			return .Refused
		}
		a.zoom_sel = nil
	case .Revert:
		delete(a.zoom)
		a.zoom = strings.clone("100%")
	}
	return .Accepted
}

@(private = "file")
dd_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	a := (^DD_App)(user_data)
	a.activates += 1
	return true
}

@(private = "file")
dd_keep :: proc(user_data: rawptr, hit: Hover_Event) -> bool {
	return (^DD_App)(user_data).keep_focus
}

@(private = "file")
dd_host :: proc(h: ^Host, a: ^DD_App) {
	a.body = strings.clone("Sales grew")
	a.zoom = strings.clone("100%")
	a.size_text = "12"
	a.size_sel = DD_SIZE_OPT + 1
	a.zoom_sel = DD_ZOOM_OPT + 1
	a.editable = {DD_FIELD, DD_ZOOM}
	for i in 0 ..< DD_LONG_N {
		a.long_text[i] = fmt.aprintf("Item %d", i)
	}
	h^ = Host{
		app = App{
			title                    = "Dropdown Test",
			width                    = 640,
			height                   = 472,
			user_data                = a,
			canvas                   = dd_canvas,
			handle                   = dd_handle,
			text_edit                = {enabled = true, on_commit = dd_commit},
			editable_text_targets    = a.editable[:],
			dropdowns                = a.dropdowns[:],
			on_dropdown              = dd_choose,
			keep_text_focus_on_press = dd_keep,
		},
		viewport = {width = 640, height = 472},
	}
	h.menu.highlighted = -1
}

@(private = "file")
dd_destroy :: proc(h: ^Host, a: ^DD_App) {
	text_edit_destroy(&h.text_edit)
	dagda.frame_destroy(&h.driver_frame)
	dagda.frame_destroy(&h.frame)
	font_destroy(&h.font)
	delete(h.tooltips)
	delete(h.toggle_buttons)
	delete(h.label_styles)
	delete(h.styled_texts)
	delete(h.styled_text_spans)
	delete(h.styled_text_aligns)
	delete(h.dropdown_entries)
	delete(h.dropdown_options)
	delete(h.driver_menu_checks)
	for c in a.choices {
		delete(c.choice.text)
	}
	delete(a.choices)
	for s in a.long_text {
		delete(s)
	}
	delete(a.body)
	delete(a.zoom)
}

// dd_key dispatches a key-down then its key-up, rebuilding like the event loop.
@(private = "file")
dd_key :: proc(h: ^Host, key: sdl.Keycode, mod: sdl.Keymod = {}) {
	for type in ([?]sdl.EventType{.KEY_DOWN, .KEY_UP}) {
		ev: sdl.Event
		ev.type = type
		ev.key.key = key
		ev.key.mod = mod
		rebuild, has_edit, edit := host_dispatch_key_event(h, &ev)
		if rebuild {
			_ = host_rebuild_frame(h)
			if has_edit {
				text_edit_apply_committed(&h.text_edit, h.ime_window, &h.font, h.frame, h.app.text_edit, &edit, h.app.editable_text_targets, h.app.multiline_text_targets)
			}
		}
	}
}

@(private = "file")
dd_mouse :: proc(h: ^Host, type: sdl.EventType, p: dagda.Point, button: u8 = sdl.BUTTON_LEFT) {
	ev: sdl.Event
	ev.type = type
	if type == .MOUSE_MOTION {
		ev.motion.x, ev.motion.y = p.x, p.y
	} else {
		ev.button.button = button
		ev.button.x, ev.button.y = p.x, p.y
	}
	_ = host_dispatch_mouse_event(h, &ev)
}

@(private = "file")
dd_click :: proc(h: ^Host, p: dagda.Point, button: u8 = sdl.BUTTON_LEFT) {
	dd_mouse(h, .MOUSE_BUTTON_DOWN, p, button)
	dd_mouse(h, .MOUSE_BUTTON_UP, p, button)
}

@(private = "file")
dd_centre :: proc(h: ^Host, id: dagda.Object_Id) -> dagda.Point {
	el, _ := dagda.find(host_driver_frame(h)^, id)
	return {el.bounds.x + el.bounds.width * 0.5, el.bounds.y + el.bounds.height * 0.5}
}

@(private = "file")
dd_expanded :: proc(h: ^Host, id: dagda.Object_Id) -> bool {
	e, ok := dagda.dropdown_of(h.frame, id)
	return ok && e.expanded
}

@(private = "file")
dd_highlight :: proc(h: ^Host) -> (dagda.Object_Id, bool) {
	return h.popup.highlighted_id, h.popup.has_highlighted
}

@(private = "file")
dd_focus_size :: proc(h: ^Host) {
	h.focus = {has_focus = true, focused_id = DD_SIZE}
}

@(private = "file")
dd_setup :: proc(t: ^testing.T, h: ^Host, a: ^DD_App) -> (ok: bool) {
	dd_host(h, a)
	if !testing.expect(t, font_init(&h.font)) { return false }
	if !testing.expect(t, host_rebuild_frame(h)) { return false }
	return true
}

@(test)
test_dropdown_resolution_and_inspect :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: DD_App
	h: Host
	ok := dd_setup(t, &h, &a)
	defer dd_destroy(&h, &a)
	if !ok { return }

	// The unbound slot never binds ID 0; the three bound ones resolve.
	_, field_bound := dagda.dropdown_of(h.frame, DD_FIELD)
	testing.expect(t, !field_bound)
	testing.expect_value(t, len(h.frame.dropdowns), 3)
	size, _ := dagda.dropdown_of(h.frame, DD_SIZE)
	testing.expect_value(t, len(size.options), 5)
	testing.expect_value(t, size.selected, Maybe(dagda.Object_Id)(DD_SIZE_OPT + 1))
	d, opt, selected, found := dagda.dropdown_option_of(h.frame, DD_SIZE_OPT + 1)
	testing.expect(t, found && d.id == DD_SIZE && opt.text == "12" && selected)

	// Inspect: the control reports kind, expanded, enabled and selected, and
	// offers no driver action; options are listed (closed: zero bounds).
	reply, _ := driver.dispatch(host_driver_frame(&h)^, nil, nil, `{"op":"inspect","role":"fmt.size"}`)
	defer delete(reply)
	testing.expect_value(t, reply, `{"ok":true,"elements":[{"id":10,"role":"fmt.size","kind":"button","text":"12","bounds":{"x":20,"y":20,"width":120,"height":32},"visible_canvas_bounds":{"x":20,"y":20,"width":120,"height":32},"canvas_bounds":{"x":20,"y":20,"width":120,"height":32},"dropdown":{"kind":"list","expanded":false,"enabled":true,"selected":101},"actions":[]}]}`)
	opts, _ := driver.dispatch(host_driver_frame(&h)^, nil, nil, `{"op":"inspect","role":"size.option"}`)
	defer delete(opts)
	testing.expect(t, strings.contains(opts, `{"id":101,"role":"size.option","kind":"button","text":"12","bounds":{"x":0,"y":0,"width":0,"height":0},"visible_canvas_bounds":null,"canvas_bounds":{"x":0,"y":0,"width":0,"height":0},"option":{"dropdown":10,"selected":true},"actions":["activate"]}`))
	// The disabled option is a label with no action.
	testing.expect(t, strings.contains(opts, `{"id":103,"role":"size.option","kind":"label","text":"16"`))
	testing.expect(t, strings.contains(opts, `"option":{"dropdown":10,"selected":false},"actions":[]}`))
	zoom, _ := driver.dispatch(host_driver_frame(&h)^, nil, nil, `{"op":"inspect","role":"view.zoom"}`)
	defer delete(zoom)
	testing.expect(t, strings.contains(zoom, `"dropdown":{"kind":"editable","expanded":false,"enabled":true,"selected":201}`))

	// Ineligible bindings are ignored: a .List on a field, an .Editable on a
	// button, colliding option IDs, a stale selection, and a repeated ID.
	bad_opts := [?]dagda.Dropdown_Option{
		{info = {id = DD_PLAIN}, text = "collides with an element"},
		{info = {id = DD_SIZE_OPT}, text = "collides with another option"},
		{info = {id = 900}, text = "kept"},
	}
	extra := [?]dagda.Dropdown{
		{id = DD_SIZE, kind = .List, options = a.size_opts[:], selected = DD_SIZE_OPT + 1},
		{id = DD_FIELD, kind = .List},
		{id = DD_PLAIN, kind = .Editable},
		{id = DD_LONG, kind = .List, options = bad_opts[:], selected = DD_SIZE_OPT},
		{id = DD_SIZE, kind = .List, disabled = true}, // repeated: first wins
	}
	h.app.dropdowns = extra[:]
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, len(h.frame.dropdowns), 2)
	long, _ := dagda.dropdown_of(h.frame, DD_LONG)
	testing.expect_value(t, len(long.options), 1)
	testing.expect_value(t, long.options[0].info.id, dagda.Object_Id(900))
	testing.expect_value(t, long.selected, nil)
	size, _ = dagda.dropdown_of(h.frame, DD_SIZE)
	testing.expect(t, !size.disabled)
}

@(test)
test_dropdown_keyboard_open_choose_cancel_and_focus :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: DD_App
	h: Host
	ok := dd_setup(t, &h, &a)
	defer dd_destroy(&h, &a)
	if !ok { return }
	dd_focus_size(&h)

	// Space opens with the selected option highlighted; no activation.
	dd_key(&h, sdl.K_SPACE)
	testing.expect(t, dd_expanded(&h, DD_SIZE))
	id, has := dd_highlight(&h)
	testing.expect(t, has && id == DD_SIZE_OPT + 1)
	testing.expect_value(t, a.activates, 0)
	// Open options have row bounds below the control.
	row, _ := dagda.find(host_driver_frame(&h)^, DD_SIZE_OPT)
	testing.expect(t, row.bounds.height > 0 && row.bounds.y >= 52)

	// Down skips the disabled 16 to 18 and stops at the end (no wrap).
	dd_key(&h, sdl.K_DOWN)
	dd_key(&h, sdl.K_DOWN)
	id, _ = dd_highlight(&h)
	testing.expect_value(t, id, DD_SIZE_OPT + 4)
	dd_key(&h, sdl.K_DOWN)
	id, _ = dd_highlight(&h)
	testing.expect_value(t, id, DD_SIZE_OPT + 4)
	dd_key(&h, sdl.K_HOME)
	id, _ = dd_highlight(&h)
	testing.expect_value(t, id, DD_SIZE_OPT)

	// Escape closes without a choice; focus stays on the control.
	dd_key(&h, sdl.K_ESCAPE)
	testing.expect(t, !dd_expanded(&h, DD_SIZE))
	testing.expect_value(t, len(a.choices), 0)
	testing.expect(t, h.focus.has_focus && h.focus.focused_id == DD_SIZE)

	// Alt+Down opens; Enter chooses with origin .Local and closes.
	dd_key(&h, sdl.K_DOWN, sdl.KMOD_LALT)
	testing.expect(t, dd_expanded(&h, DD_SIZE))
	dd_key(&h, sdl.K_DOWN)
	dd_key(&h, sdl.K_RETURN)
	testing.expect(t, !dd_expanded(&h, DD_SIZE))
	if testing.expect_value(t, len(a.choices), 1) {
		c := a.choices[0]
		testing.expect_value(t, c.choice.kind, Dropdown_Choice_Kind.Option)
		testing.expect_value(t, c.choice.option_id, DD_SIZE_OPT + 2)
		testing.expect_value(t, c.origin, Action_Origin.Local)
	}
	el, _ := dagda.find(h.frame, DD_SIZE)
	testing.expect_value(t, el.text, "14")
	size, _ := dagda.dropdown_of(h.frame, DD_SIZE)
	testing.expect_value(t, size.selected, Maybe(dagda.Object_Id)(DD_SIZE_OPT + 2))
	testing.expect(t, h.focus.has_focus && h.focus.focused_id == DD_SIZE)
	testing.expect_value(t, a.activates, 0)

	// A refused option keeps the list open; F4 and Tab close it.
	a.refuse = true
	dd_key(&h, sdl.K_F4)
	dd_key(&h, sdl.K_RETURN)
	testing.expect(t, dd_expanded(&h, DD_SIZE))
	testing.expect_value(t, len(a.choices), 2)
	dd_key(&h, sdl.K_TAB)
	testing.expect(t, !dd_expanded(&h, DD_SIZE))
	testing.expect(t, h.focus.focused_id == DD_SIZE)

	// While open, other keys (and menu or app keys) are swallowed.
	dd_key(&h, sdl.K_SPACE)
	dd_key(&h, sdl.K_B, sdl.KMOD_LCTRL)
	testing.expect(t, dd_expanded(&h, DD_SIZE))
	testing.expect_value(t, a.activates, 0)
}

@(test)
test_dropdown_pointer_choose_outside_click_and_text_focus :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: DD_App
	h: Host
	ok := dd_setup(t, &h, &a)
	defer dd_destroy(&h, &a)
	if !ok { return }
	a.keep_focus = true
	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, DD_FIELD, h.app.editable_text_targets))
	dagda.set_caret(&h.text_edit.session, a.body, 6, false)
	dagda.set_caret(&h.text_edit.session, a.body, 0, true)

	// A press opens the list without moving focus or the selection.
	dd_click(&h, dd_centre(&h, DD_SIZE))
	testing.expect(t, dd_expanded(&h, DD_SIZE))
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == DD_FIELD)
	testing.expect_value(t, h.text_edit.session.anchor, 6)
	testing.expect_value(t, h.text_edit.session.caret, 0)
	testing.expect_value(t, a.activates, 0)

	// Hover highlights; a press on the disabled row does nothing; a press on
	// an option chooses it.
	dd_mouse(&h, .MOUSE_MOTION, dd_centre(&h, DD_SIZE_OPT + 4))
	id, _ := dd_highlight(&h)
	testing.expect_value(t, id, DD_SIZE_OPT + 4)
	dd_click(&h, dd_centre(&h, DD_SIZE_OPT + 3))
	testing.expect(t, dd_expanded(&h, DD_SIZE))
	testing.expect_value(t, len(a.choices), 0)
	dd_click(&h, dd_centre(&h, DD_SIZE_OPT + 4))
	testing.expect(t, !dd_expanded(&h, DD_SIZE))
	if testing.expect_value(t, len(a.choices), 1) {
		testing.expect_value(t, a.choices[0].choice.option_id, DD_SIZE_OPT + 4)
		testing.expect_value(t, a.choices[0].origin, Action_Origin.Local)
	}
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == DD_FIELD)
	testing.expect_value(t, h.text_edit.session.anchor, 6)

	// A press outside (here on another button) closes without reaching it.
	dd_click(&h, dd_centre(&h, DD_SIZE))
	testing.expect(t, dd_expanded(&h, DD_SIZE))
	dd_click(&h, dd_centre(&h, DD_PLAIN))
	testing.expect(t, !dd_expanded(&h, DD_SIZE))
	testing.expect_value(t, a.activates, 0)
	testing.expect_value(t, len(a.choices), 1)
	// Pressing the control again toggles the list closed.
	dd_click(&h, dd_centre(&h, DD_SIZE))
	dd_click(&h, dd_centre(&h, DD_SIZE))
	testing.expect(t, !dd_expanded(&h, DD_SIZE))
	// Kept text focus: after Escape the keyboard is still in the document.
	dd_click(&h, dd_centre(&h, DD_SIZE))
	dd_key(&h, sdl.K_ESCAPE)
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == DD_FIELD)
	testing.expect(t, !h.focus.has_focus)
	testing.expect_value(t, h.text_edit.session.anchor, 6)
	// Without keep_text_focus_on_press the press moves focus to the control.
	a.keep_focus = false
	dd_click(&h, dd_centre(&h, DD_SIZE))
	testing.expect(t, !h.text_edit.focused)
	testing.expect(t, h.focus.has_focus && h.focus.focused_id == DD_SIZE)
	dd_key(&h, sdl.K_ESCAPE)
}

// Review (#142): a pointer-opened list must return the keyboard to its
// control, not to the button focused before the press.
@(test)
test_dropdown_pointer_open_focuses_control :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: DD_App
	h: Host
	ok := dd_setup(t, &h, &a)
	defer dd_destroy(&h, &a)
	if !ok { return }
	h.focus = {has_focus = true, focused_id = DD_PLAIN}
	dd_click(&h, dd_centre(&h, DD_SIZE))
	testing.expect(t, dd_expanded(&h, DD_SIZE))
	testing.expect(t, h.focus.has_focus && h.focus.focused_id == DD_SIZE)
	dd_key(&h, sdl.K_ESCAPE)
	dd_key(&h, sdl.K_RETURN)
	testing.expect(t, dd_expanded(&h, DD_SIZE))
	testing.expect_value(t, a.activates, 0)
	dd_key(&h, sdl.K_ESCAPE)

	// .Editable: a chevron press gives the field text focus.
	h.focus = {has_focus = true, focused_id = DD_PLAIN}
	el, _ := dagda.find(h.frame, DD_ZOOM)
	dd_click(&h, {el.bounds.x + el.bounds.width - 4, el.bounds.y + 10})
	testing.expect(t, dd_expanded(&h, DD_ZOOM))
	testing.expect(t, !h.focus.has_focus)
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == DD_ZOOM)
	dd_key(&h, sdl.K_ESCAPE)
	dd_key(&h, sdl.K_RETURN) // now submits the field's text
	if testing.expect_value(t, len(a.choices), 1) {
		testing.expect_value(t, a.choices[0].choice.kind, Dropdown_Choice_Kind.Text)
	}
	testing.expect_value(t, a.activates, 0)
}

@(test)
test_dropdown_editable_text_revert_and_composition :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: DD_App
	h: Host
	ok := dd_setup(t, &h, &a)
	defer dd_destroy(&h, &a)
	if !ok { return }
	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, DD_ZOOM, h.app.editable_text_targets))
	dagda.select_all(&h.text_edit.session, a.zoom)

	type :: proc(h: ^Host, s: string) {
		ev: sdl.Event
		ev.type = .TEXT_INPUT
		ev.text.text = strings.clone_to_cstring(s, context.temp_allocator)
		_ = host_dispatch_text_event(h, &ev)
	}
	// Invalid typed text is refused: the field keeps focus and its text.
	type(&h, "abc")
	testing.expect_value(t, a.zoom, "abc")
	dd_key(&h, sdl.K_RETURN)
	if testing.expect_value(t, len(a.choices), 1) {
		testing.expect_value(t, a.choices[0].choice.kind, Dropdown_Choice_Kind.Text)
		testing.expect_value(t, a.choices[0].choice.text, "abc")
	}
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == DD_ZOOM)
	// Escape asks the app to revert.
	dd_key(&h, sdl.K_ESCAPE)
	testing.expect_value(t, a.choices[1].choice.kind, Dropdown_Choice_Kind.Revert)
	testing.expect_value(t, a.zoom, "100%")
	el, _ := dagda.find(h.frame, DD_ZOOM)
	testing.expect_value(t, el.text, "100%")

	// Alt+Down opens; typing while open reaches the field and clears the
	// highlight, so Enter submits the typed text (accepted, list closes).
	dd_key(&h, sdl.K_DOWN, sdl.KMOD_LALT)
	testing.expect(t, dd_expanded(&h, DD_ZOOM))
	// With the list open, keys the field keeps never reach the menus.
	items := [1]Menu_Item{{info = {id = 900, role = "cmd"}, text = "Cmd", enabled = true}}
	menus := [1]Menu{{text = "Edit", items = items[:]}}
	h.app.menus = menus[:]
	dd_key(&h, sdl.K_F10)
	testing.expect(t, !menu_is_open(&h.menu))
	testing.expect(t, dd_expanded(&h, DD_ZOOM))
	h.app.menus = nil
	_, has := dd_highlight(&h)
	testing.expect(t, has)
	dagda.select_all(&h.text_edit.session, a.zoom)
	type(&h, "75%")
	_, has = dd_highlight(&h)
	testing.expect(t, !has)
	dd_key(&h, sdl.K_RETURN)
	testing.expect(t, !dd_expanded(&h, DD_ZOOM))
	testing.expect_value(t, a.choices[2].choice.text, "75%")
	zoom, _ := dagda.dropdown_of(h.frame, DD_ZOOM)
	testing.expect_value(t, zoom.selected, nil)
	// A press in the chevron zone opens; elsewhere in the field it does not.
	el, _ = dagda.find(h.frame, DD_ZOOM)
	dd_click(&h, {el.bounds.x + 10, el.bounds.y + 10})
	testing.expect(t, !dd_expanded(&h, DD_ZOOM))
	dd_click(&h, {el.bounds.x + el.bounds.width - 4, el.bounds.y + 10})
	testing.expect(t, dd_expanded(&h, DD_ZOOM))
	// Choosing an option with the pointer reports it.
	dd_click(&h, dd_centre(&h, DD_ZOOM_OPT + 2))
	testing.expect_value(t, a.choices[3].choice.option_id, DD_ZOOM_OPT + 2)
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == DD_ZOOM)

	// An active composition keeps Enter, Escape and Alt+Down.
	pre: sdl.Event
	pre.type = .TEXT_EDITING
	pre.edit.text, pre.edit.start, pre.edit.length = "日本", 0, 2
	testing.expect(t, host_dispatch_text_event(&h, &pre))
	testing.expect(t, dagda.is_composing(&h.text_edit.session))
	n := len(a.choices)
	dd_key(&h, sdl.K_DOWN, sdl.KMOD_LALT)
	testing.expect(t, !dd_expanded(&h, DD_ZOOM))
	dd_key(&h, sdl.K_RETURN)
	testing.expect_value(t, len(a.choices), n)
	testing.expect(t, dagda.is_composing(&h.text_edit.session))
	dd_key(&h, sdl.K_ESCAPE) // cancels the composition, not a revert
	testing.expect(t, !dagda.is_composing(&h.text_edit.session))
	testing.expect_value(t, len(a.choices), n)
}

@(test)
test_dropdown_live_bindings_across_rebuilds :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: DD_App
	h: Host
	ok := dd_setup(t, &h, &a)
	defer dd_destroy(&h, &a)
	if !ok { return }
	dd_focus_size(&h)
	dd_key(&h, sdl.K_SPACE)
	dd_key(&h, sdl.K_DOWN) // 14

	// Reordered options: the highlight follows its option ID.
	a.reverse_size = true
	testing.expect(t, host_rebuild_frame(&h))
	id, has := dd_highlight(&h)
	testing.expect(t, has && id == DD_SIZE_OPT + 2)
	testing.expect_value(t, h.popup.highlighted, 2)
	// A driver choice updates the selection but leaves the person's list open.
	driver_action := Action_Dispatch{handler = h.app.handle, user_data = h.app.user_data, origin = .Driver}
	dispatch_host = &h
	rep, applied := driver.dispatch(host_driver_frame(&h)^, action_dispatch_trampoline, &driver_action, `{"op":"invoke","id":104,"action":"activate"}`)
	delete(rep)
	testing.expect(t, applied)
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, dd_expanded(&h, DD_SIZE))
	if testing.expect_value(t, len(a.choices), 1) {
		testing.expect_value(t, a.choices[0].origin, Action_Origin.Driver)
	}
	size, _ := dagda.dropdown_of(h.frame, DD_SIZE)
	testing.expect_value(t, size.selected, Maybe(dagda.Object_Id)(DD_SIZE_OPT + 4))
	id, _ = dd_highlight(&h)
	testing.expect_value(t, id, DD_SIZE_OPT + 2)
	// Driver: a disabled option and the control itself are not invokable.
	rep, applied = driver.dispatch(host_driver_frame(&h)^, action_dispatch_trampoline, &driver_action, `{"op":"invoke","id":103,"action":"activate"}`)
	testing.expect_value(t, rep, `{"ok":false,"error":"Unsupported_Action"}`)
	delete(rep)
	rep, applied = driver.dispatch(host_driver_frame(&h)^, action_dispatch_trampoline, &driver_action, `{"op":"invoke","id":10,"action":"activate"}`)
	testing.expect_value(t, rep, `{"ok":false,"error":"Unsupported_Action"}`)
	delete(rep)
	dispatch_host = nil
	testing.expect_value(t, a.activates, 0)

	// Disabling the control closes the list and drops its focus.
	a.size_disabled = true
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, !dd_expanded(&h, DD_SIZE))
	testing.expect(t, !h.focus.has_focus)
	dd_click(&h, dd_centre(&h, DD_SIZE))
	testing.expect(t, !dd_expanded(&h, DD_SIZE))
	testing.expect_value(t, a.activates, 0)
	a.size_disabled = false
	testing.expect(t, host_rebuild_frame(&h))

	// Removing the control closes the list.
	dd_click(&h, dd_centre(&h, DD_SIZE))
	testing.expect(t, dd_expanded(&h, DD_SIZE))
	a.drop_size = true
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, !control_popup_is_open(&h))
}

@(test)
test_dropdown_long_list_scrolls :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: DD_App
	h: Host
	ok := dd_setup(t, &h, &a)
	defer dd_destroy(&h, &a)
	if !ok { return }
	h.focus = {has_focus = true, focused_id = DD_LONG}
	dd_key(&h, sdl.K_SPACE)
	popup, rows := dropdown_popup_rect(&h)
	testing.expect(t, rows > 1 && rows < DD_LONG_N)
	testing.expect(t, popup.y >= 0 && popup.y + popup.height <= 472)
	// End scrolls the last option into view; only visible rows have bounds.
	dd_key(&h, sdl.K_END)
	last, _ := dagda.find(host_driver_frame(&h)^, DD_LONG_OPT + DD_LONG_N - 1)
	first, _ := dagda.find(host_driver_frame(&h)^, DD_LONG_OPT)
	testing.expect(t, last.bounds.height > 0)
	testing.expect(t, first.bounds.height == 0)
	testing.expect_value(t, h.popup.first_row, DD_LONG_N - rows)
	// PageUp moves a page; the wheel scrolls without moving the highlight.
	dd_key(&h, sdl.K_PAGEUP)
	testing.expect_value(t, h.popup.highlighted, DD_LONG_N - 1 - (rows - 1))
	ev: sdl.Event
	ev.type = .MOUSE_WHEEL
	ev.wheel.y = 1
	ev.wheel.mouse_x, ev.wheel.mouse_y = popup.x + 4, popup.y + 4
	before := h.popup.first_row
	_ = host_dispatch_mouse_event(&h, &ev)
	testing.expect_value(t, h.popup.first_row, before - 1)
}

// Review: a short or failed allocation must fail the rebuild safely.
@(test)
test_dropdown_resolution_allocation_failure_is_safe :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: DD_App
	h: Host
	ok := dd_setup(t, &h, &a)
	defer dd_destroy(&h, &a)
	if !ok { return }
	h.focus = {has_focus = true, focused_id = DD_LONG}
	dd_key(&h, sdl.K_SPACE)
	testing.expect(t, control_popup_is_open(&h))
	delete(h.dropdown_options)
	h.dropdown_options = make([dynamic]dagda.Dropdown_Option, mem.nil_allocator())
	testing.expect(t, !host_rebuild_frame(&h))
	testing.expect_value(t, len(h.frame.dropdowns), 0)
	testing.expect(t, !control_popup_is_open(&h))
	delete(h.dropdown_entries)
	h.dropdown_options = make([dynamic]dagda.Dropdown_Option)
	h.dropdown_entries = make([dynamic]dagda.Dropdown_Entry, mem.nil_allocator())
	testing.expect(t, !host_rebuild_frame(&h))
	testing.expect_value(t, len(h.frame.dropdowns), 0)
	h.dropdown_entries = make([dynamic]dagda.Dropdown_Entry)
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, len(h.frame.dropdowns), 3)
}

@(private = "file")
dd_px :: proc(surface: ^sdl.Surface, x, y: i32) -> sdl.Color {
	p := ([^]u8)(surface.pixels)[y * surface.pitch + x * 4:]
	return {p[0], p[1], p[2], p[3]}
}

// The open list paints at the same logical place on 1x and 2x surfaces, with
// the highlight row, popup border, selected mark and chevron.
@(test)
test_dropdown_rendering_two_scales :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	for scale in ([?]i32{1, 2}) {
		surface := sdl.CreateSurface(640 * scale, 472 * scale, .RGBA32)
		if !testing.expect(t, surface != nil) { return }
		defer sdl.DestroySurface(surface)
		r := sdl.CreateSoftwareRenderer(surface)
		if !testing.expect(t, r != nil) { return }
		defer sdl.DestroyRenderer(r)
		a: DD_App
		h: Host
		ok := dd_setup(t, &h, &a)
		defer dd_destroy(&h, &a)
		if !ok { return }
		h.renderer = r
		dd_focus_size(&h)
		dd_key(&h, sdl.K_SPACE)
		dd_key(&h, sdl.K_DOWN)
		testing.expect(t, host_render(&h))
		popup, rows := dropdown_popup_rect(&h)
		s := f32(scale)
		at :: proc(surface: ^sdl.Surface, x, y, s: f32) -> sdl.Color {
			return dd_px(surface, i32(x * s), i32(y * s))
		}
		testing.expect_value(t, at(surface, popup.x, popup.y + popup.height * 0.5, s), MENU_POPUP_BORDER)
		hi := dropdown_row_rect(&h, popup, rows, h.popup.highlighted)
		testing.expect_value(t, at(surface, hi.x + hi.width - 6, hi.y + 3, s), MENU_ITEM_HIGHLIGHT_BG)
		plain := dropdown_row_rect(&h, popup, rows, 0)
		testing.expect_value(t, at(surface, plain.x + plain.width - 6, plain.y + 3, s), MENU_POPUP_BG)
		sel := dropdown_row_rect(&h, popup, rows, 1)
		testing.expect_value(t, at(surface, sel.x + 5, sel.y + sel.height * 0.5, s), DROPDOWN_SELECTED_MARK)
	}
}

// Merge with #138: one driver frame reports a checked menu item and a
// dropdown with its options, through full inspect, inspect by role, and
// lookup by ID.
@(test)
test_dropdown_and_menu_checks_in_one_driver_frame :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: DD_App
	h: Host
	dd_host(&h, &a)
	defer dd_destroy(&h, &a)
	items := [1]Menu_Item{{info = {id = 900, role = "view.ruler"}, text = "Ruler", enabled = true}}
	menus := [1]Menu{{text = "View", items = items[:]}}
	checks := [1]dagda.Menu_Check{{id = 900, checked = true}}
	h.app.menus = menus[:]
	h.app.menu_checks = checks[:]
	if !testing.expect(t, font_init(&h.font)) { return }
	if !testing.expect(t, host_rebuild_frame(&h)) { return }

	frame := host_driver_frame(&h)^
	checked, has_check := dagda.menu_check_of(frame, 900)
	testing.expect(t, has_check && checked)
	_, opt, selected, has_opt := dagda.dropdown_option_of(frame, DD_SIZE_OPT + 1)
	testing.expect(t, has_opt && selected && opt.text == "12")
	_, found_item := dagda.find(frame, 900)
	_, found_opt := dagda.find(frame, DD_SIZE_OPT + 1)
	testing.expect(t, found_item && found_opt)

	all, _ := driver.dispatch(frame, nil, nil, `{"op":"inspect"}`)
	defer delete(all)
	testing.expect(t, strings.contains(all, `"role":"view.ruler","kind":"button","text":"Ruler","bounds":{"x":0,"y":0,"width":0,"height":0},"visible_canvas_bounds":null,"canvas_bounds":{"x":0,"y":0,"width":0,"height":0},"checked":true,"actions":["activate"]}`))
	testing.expect(t, strings.contains(all, `"dropdown":{"kind":"list","expanded":false,"enabled":true,"selected":101},"actions":[]}`))
	testing.expect(t, strings.contains(all, `"option":{"dropdown":10,"selected":true},"actions":["activate"]}`))
	ruler, _ := driver.dispatch(frame, nil, nil, `{"op":"inspect","role":"view.ruler"}`)
	defer delete(ruler)
	testing.expect(t, strings.contains(ruler, `"checked":true`))
	size, _ := driver.dispatch(frame, nil, nil, `{"op":"inspect","role":"fmt.size"}`)
	defer delete(size)
	testing.expect(t, strings.contains(size, `"dropdown":{"kind":"list"`))
}
