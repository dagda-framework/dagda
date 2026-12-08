#+test
package sdlhost

import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

// #276: an editable field's own Context_Menu opens where the pointer or the
// caret is, and merges with the spelling menu on a misspelled word.

@(private = "file") FM_FIELD :: dagda.Object_Id(1) // editable, spell-checked, own menu
@(private = "file") FM_OTHER :: dagda.Object_Id(2) // editable, spell-checked, no menu
@(private = "file") FM_SHAPE :: dagda.Object_Id(3) // not editable, own menu
@(private = "file") FM_NOTES :: dagda.Object_Id(4) // editable, spell-checked, own menu: a second document field
@(private = "file") FM_ROW :: dagda.Object_Id(5) // editable, not spell-checked, own menu: a slide row
@(private = "file") FM_ROW_CMD :: dagda.Object_Id(300)
@(private = "file") FM_CUT :: dagda.Object_Id(100)
@(private = "file") FM_BOLD :: dagda.Object_Id(101)
@(private = "file") FM_FORMAT :: dagda.Object_Id(102)
@(private = "file") FM_LOCKED :: dagda.Object_Id(103)
@(private = "file") FM_UPPER :: dagda.Object_Id(110)
@(private = "file") FM_LOWER :: dagda.Object_Id(111)
@(private = "file") FM_SHAPE_DEL :: dagda.Object_Id(200)
@(private = "file") FM_WORDS :: "the\nreceive\nrelieve\nreport\nplan\n"
@(private = "file") FM_TEXT :: "Recieve the report"

@(private = "file")
FM_App :: struct {
	field, other:  string,
	bufs:          [2][128]u8,
	cur:           int,
	version:       u64,
	commits:       int,
	elements:      [5]dagda.Canvas_Element,
	editable:      [4]dagda.Object_Id,
	spelled:       [3]dagda.Object_Id,
	items:         [4]Menu_Item,
	format_items:  [2]Menu_Item,
	shape_items:   [1]Menu_Item,
	row_items:     [1]Menu_Item,
	contexts:      [4]Context_Menu,
	submenus:      [1]Submenu,
	checks:        [1]dagda.Menu_Check,
	// The last App.handle call and what current_context_menu_text said then.
	activations:   int,
	last_id:       dagda.Object_Id,
	last_origin:   Action_Origin,
	last_text:     Context_Menu_Text,
	last_has_text: bool,
}

@(private = "file")
fm_set :: proc(a: ^FM_App, text: string) {
	a.cur = 1 - a.cur
	n := copy(a.bufs[a.cur][:], text)
	a.field = string(a.bufs[a.cur][:n])
	a.version += 1
}

@(private = "file")
fm_canvas :: proc(data: rawptr) -> dagda.Canvas {
	a := (^FM_App)(data)
	a.elements = {
		{info = {id = FM_FIELD, role = "doc.field"}, kind = .Label, text = a.field, bounds = {20, 20, 600, 40}},
		{info = {id = FM_OTHER, role = "doc.other"}, kind = .Label, text = a.other, bounds = {20, 80, 600, 40}},
		{info = {id = FM_SHAPE, role = "doc.shape"}, kind = .Button, text = "Shape", bounds = {20, 140, 120, 40}},
		{info = {id = FM_NOTES, role = "doc.notes"}, kind = .Label, text = "Notes about the plan", bounds = {20, 200, 600, 40}},
		{info = {id = FM_ROW, role = "doc.row"}, kind = .Label, text = "Slide row", bounds = {20, 260, 600, 40}},
	}
	return {size = {800, 600}, elements = a.elements[:]}
}

@(private = "file")
fm_commit :: proc(data: rawptr, id: dagda.Object_Id, text: string) -> bool {
	a := (^FM_App)(data)
	if id != FM_FIELD {
		return false
	}
	a.commits += 1
	fm_set(a, text)
	return true
}

@(private = "file")
fm_version :: proc(data: rawptr, id: dagda.Object_Id) -> (u64, bool) {
	a := (^FM_App)(data)
	return a.version, id == FM_FIELD
}

@(private = "file")
fm_handle :: proc(data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	a := (^FM_App)(data)
	if action != .Activate {
		return false
	}
	a.activations += 1
	a.last_id = id
	a.last_origin = current_action_origin()
	a.last_text, a.last_has_text = current_context_menu_text()
	return true
}

@(private = "file")
fm_setup :: proc(t: ^testing.T, h: ^Host, a: ^FM_App) -> bool {
	fm_set(a, FM_TEXT)
	a.other = "Teh plan"
	a.editable = {FM_FIELD, FM_OTHER, FM_NOTES, FM_ROW}
	a.spelled = {FM_FIELD, FM_OTHER, FM_NOTES}
	a.items = {
		{info = {id = FM_CUT, role = "field.cut"}, text = "Cut", enabled = true},
		{info = {id = FM_BOLD, role = "field.bold"}, text = "Bold", enabled = true},
		{info = {id = FM_FORMAT, role = "field.format"}, text = "Format", enabled = true},
		{info = {id = FM_LOCKED, role = "field.locked"}, text = "Locked", enabled = false},
	}
	a.format_items = {
		{info = {id = FM_UPPER, role = "field.upper"}, text = "Upper Case", enabled = true},
		{info = {id = FM_LOWER, role = "field.lower"}, text = "Lower Case", enabled = true},
	}
	a.shape_items = {{info = {id = FM_SHAPE_DEL, role = "shape.delete"}, text = "Delete", enabled = true}}
	a.row_items = {{info = {id = FM_ROW_CMD, role = "row.mark"}, text = "Mark", enabled = true}}
	a.contexts = {
		{target_id = FM_FIELD, items = a.items[:]},
		{target_id = FM_SHAPE, items = a.shape_items[:]},
		{target_id = FM_NOTES, items = a.items[:]},
		{target_id = FM_ROW, items = a.row_items[:]},
	}
	a.submenus = {{item_id = FM_FORMAT, items = a.format_items[:]}}
	a.checks = {{id = FM_BOLD, checked = true}}
	h.viewport = {800, 600}
	h.menu.highlighted = -1
	h.app = App{
		user_data             = a,
		canvas                = fm_canvas,
		handle                = fm_handle,
		text_edit             = {enabled = true, on_commit = fm_commit},
		editable_text_targets = a.editable[:],
		text_version_of       = fm_version,
		context_menus         = a.contexts[:],
		submenus              = a.submenus[:],
		menu_checks           = a.checks[:],
		spell_check           = {
			targets  = a.spelled[:],
			provider = .Bundled,
			fallback = transmute([]u8)string(FM_WORDS),
		},
	}
	if !testing.expect(t, font_init(&h.font)) {
		return false
	}
	return testing.expect(t, host_rebuild_frame(h))
}

@(private = "file")
fm_teardown :: proc(h: ^Host) {
	host_destroy_window_resources(h)
	font_destroy(&h.font)
}

// fm_point is a point in field id whose text offset is off.
@(private = "file")
fm_point :: proc(t: ^testing.T, h: ^Host, id: dagda.Object_Id, off: int) -> dagda.Point {
	el, found := dagda.find(h.frame, id)
	testing.expect(t, found)
	y := el.bounds.y + el.bounds.height / 2
	for x := el.bounds.x + 1; x < el.bounds.x + el.bounds.width; x += 0.5 {
		if spell_offset_at(h, el, {x, y}) == off {
			// The middle of the run of x that maps to off.
			x1 := x
			for x1 + 0.5 < el.bounds.x + el.bounds.width && spell_offset_at(h, el, {x1 + 0.5, y}) == off {
				x1 += 0.5
			}
			return {(x + x1) / 2, y}
		}
	}
	testing.expectf(t, false, "no point for offset %d", off)
	return {}
}

@(private = "file")
fm_mouse :: proc(h: ^Host, p: dagda.Point, button: u8) {
	ev: sdl.Event
	ev.type = .MOUSE_BUTTON_DOWN
	ev.button.button = button
	ev.button.down = true
	ev.button.x, ev.button.y = p.x, p.y
	_ = host_dispatch_mouse_event(h, &ev)
	ev.type = .MOUSE_BUTTON_UP
	ev.button.down = false
	_ = host_dispatch_mouse_event(h, &ev)
}

@(private = "file")
fm_move :: proc(h: ^Host, p: dagda.Point) {
	ev: sdl.Event
	ev.type = .MOUSE_MOTION
	ev.motion.x, ev.motion.y = p.x, p.y
	_ = host_dispatch_mouse_event(h, &ev)
}

@(private = "file")
fm_key :: proc(h: ^Host, key: sdl.Keycode, mod: sdl.Keymod = {}) {
	ev: sdl.Event
	ev.type = .KEY_DOWN
	ev.key.key = key
	ev.key.mod = mod
	ev.key.down = true
	needs, _, _ := host_dispatch_key_event(h, &ev)
	if needs {
		_ = host_rebuild_frame(h)
	}
	ev.type = .KEY_UP
	ev.key.down = false
	_, _, _ = host_dispatch_key_event(h, &ev)
}

@(private = "file")
fm_row_center :: proc(h: ^Host, level: int, index: int) -> dagda.Point {
	r := menu_level_item_rect(h, level, menu_level_rect(h, level), index)
	return {r.x + r.width / 2, r.y + r.height / 2}
}

@(private = "file")
fm_index_of :: proc(h: ^Host, level: int, id: dagda.Object_Id) -> int {
	for item, i in menu_level_items(h, level) {
		if item.info.id == id {
			return i
		}
	}
	return -1
}

@(private = "file")
fm_caret :: proc(h: ^Host) -> (anchor, caret: int) {
	return h.text_edit.session.anchor, h.text_edit.session.caret
}

// A right-click on a misspelled word of an unfocused field focuses it, puts
// the caret at the click and opens one menu: the spelling rows, a separator,
// then the field's own items with their check, submenu and disabled state.
// Choosing an app item reaches App.handle with the clicked word.
@(test)
test_field_menu_combined_pointer :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: FM_App
	h: Host
	ok := fm_setup(t, &h, &a)
	defer fm_teardown(&h)
	if !ok {
		return
	}
	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, FM_OTHER, a.editable[:], nil))
	click := fm_point(t, &h, FM_FIELD, 3)
	fm_mouse(&h, click, sdl.BUTTON_RIGHT)

	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == FM_FIELD, "the field takes focus")
	anchor, caret := fm_caret(&h)
	testing.expect_value(t, caret, 3)
	testing.expect_value(t, anchor, 3)
	testing.expect_value(t, h.menu.kind, Menu_Popup_Kind.Context)
	testing.expect(t, h.popup.kind == .None, "no separate spelling popup")
	testing.expect(t, field_menu_combined(&h))
	items := menu_active_items(&h)
	n := h.menu.spell_rows
	testing.expect(t, n >= 3)
	testing.expect_value(t, len(items), n + 4)
	if len(items) != n + 4 {
		return
	}
	testing.expect_value(t, items[0].text, "Receive")
	testing.expect_value(t, items[0].info.role, "spelling.suggestion")
	testing.expect_value(t, items[n - 2].info.role, "spelling.ignore")
	testing.expect_value(t, items[n - 1].info.role, "spelling.add")
	testing.expect_value(t, items[n].info.id, FM_CUT)
	testing.expect_value(t, items[n + 3].info.id, FM_LOCKED)
	testing.expect(t, !items[n + 3].enabled)
	// The menu hangs from the click, with a separator before Ignore and
	// another before the field's own items.
	popup := menu_popup_rect(&h)
	testing.expect_value(t, popup.x, click.x)
	testing.expect_value(t, popup.y, click.y)
	last_spell := menu_level_item_rect(&h, 0, popup, n - 1)
	first_app := menu_level_item_rect(&h, 0, popup, n)
	testing.expect_value(t, first_app.y - last_spell.y, MENU_ITEM_HEIGHT + SPELL_MENU_SEPARATOR_H)
	ignore := menu_level_item_rect(&h, 0, popup, n - 2)
	before := menu_level_item_rect(&h, 0, popup, n - 3)
	testing.expect_value(t, ignore.y - before.y, MENU_ITEM_HEIGHT + SPELL_MENU_SEPARATOR_H)
	testing.expect_value(t, popup.height, f32(len(items)) * MENU_ITEM_HEIGHT + 2 * MENU_POPUP_PAD_Y + 2 * SPELL_MENU_SEPARATOR_H)

	// Drivers see the same menu: spelling rows with their bounds, and the
	// field's items with the check and the submenu.
	df := host_driver_frame(&h)
	row_el, found := dagda.find(df^, items[0].info.id)
	testing.expect(t, found && row_el.info.role == "spelling.suggestion")
	testing.expect_value(t, row_el.bounds, menu_level_item_rect(&h, 0, popup, 0))
	bold_el, bold_found := dagda.find(df^, FM_BOLD)
	testing.expect(t, bold_found)
	testing.expect_value(t, bold_el.bounds, menu_level_item_rect(&h, 0, popup, n + 1))
	checked, has_check := dagda.menu_check_lookup(df.menu_checks, FM_BOLD)
	testing.expect(t, has_check && checked)
	upper_el, upper_found := dagda.find(df^, FM_UPPER)
	testing.expect(t, upper_found && upper_el.bounds == {}, "a closed submenu item is listed without bounds")

	// The hover opens Format's submenu beside its row, separators included.
	fm_move(&h, fm_row_center(&h, 0, n + 2))
	testing.expect_value(t, h.menu.depth, 1)
	fmt_row := menu_level_item_rect(&h, 0, popup, n + 2)
	testing.expect_value(t, menu_level_rect(&h, 1).y, fmt_row.y - MENU_POPUP_PAD_Y)
	fm_move(&h, fm_row_center(&h, 0, n + 1))
	testing.expect_value(t, h.menu.depth, 0)

	// Choosing Bold: App.handle, Local, with the clicked word.
	fm_mouse(&h, fm_row_center(&h, 0, n + 1), sdl.BUTTON_LEFT)
	testing.expect_value(t, a.activations, 1)
	testing.expect_value(t, a.last_id, FM_BOLD)
	testing.expect_value(t, a.last_origin, Action_Origin.Local)
	testing.expect(t, a.last_has_text)
	testing.expect_value(t, a.last_text, Context_Menu_Text{field_id = FM_FIELD, offset = 3, word_start = 0, word_end = 7, has_word = true, misspelled = true, pointer = true})
	testing.expect(t, !menu_is_open(&h.menu))
	testing.expect_value(t, a.field, FM_TEXT)
	_, after_ok := current_context_menu_text()
	testing.expect(t, !after_ok, "no menu text once the menu is gone")
}

// The spelling rows of the combined menu work from the keyboard and the
// pointer as in the spelling menu; a disabled item is skipped; a submenu
// item reaches App.handle.
@(test)
test_field_menu_combined_keyboard :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: FM_App
	h: Host
	ok := fm_setup(t, &h, &a)
	defer fm_teardown(&h)
	if !ok {
		return
	}
	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, FM_FIELD, a.editable[:], nil))
	dagda.set_caret(&h.text_edit.session, a.field, 2)

	// Shift+F10 in "Recieve": the combined menu below the caret, first row
	// highlighted.
	fm_key(&h, sdl.K_F10, sdl.KMOD_LSHIFT)
	testing.expect(t, field_menu_combined(&h))
	testing.expect(t, h.menu.has_highlighted && h.menu.highlighted == 0)
	text, has := h.menu.text, h.menu.has_text
	testing.expect(t, has)
	testing.expect_value(t, text, Context_Menu_Text{field_id = FM_FIELD, offset = 2, word_start = 0, word_end = 7, has_word = true, misspelled = true})
	field, _ := dagda.find(h.frame, FM_FIELD)
	testing.expect(t, h.menu.anchor.y > field.bounds.y && h.menu.anchor.y <= field.bounds.y + field.bounds.height)
	n := h.menu.spell_rows
	// Up wraps past the disabled Locked row to Format; Right opens it and
	// Enter chooses Upper Case.
	fm_key(&h, sdl.K_UP)
	testing.expect_value(t, h.menu.highlighted, n + 2)
	fm_key(&h, sdl.K_RIGHT)
	testing.expect_value(t, h.menu.depth, 1)
	fm_key(&h, sdl.K_RETURN)
	testing.expect_value(t, a.last_id, FM_UPPER)
	testing.expect(t, a.last_has_text && a.last_text.misspelled && !a.last_text.pointer)
	testing.expect(t, !menu_is_open(&h.menu))

	// Enter on the first suggestion replaces the word through on_commit.
	fm_key(&h, sdl.K_APPLICATION)
	testing.expect(t, field_menu_combined(&h))
	fm_key(&h, sdl.K_RETURN)
	testing.expect_value(t, a.field, "Receive the report")
	testing.expect_value(t, a.commits, 1)
	testing.expect(t, !menu_is_open(&h.menu))
	testing.expect_value(t, a.activations, 1) // a suggestion never reaches App.handle

	// On a correct word the keys open the field's own menu, with the word.
	dagda.set_caret(&h.text_edit.session, a.field, 14)
	fm_key(&h, sdl.K_F10, sdl.KMOD_LSHIFT)
	testing.expect_value(t, h.menu.kind, Menu_Popup_Kind.Context)
	testing.expect_value(t, h.menu.spell_rows, 0)
	testing.expect_value(t, h.menu.highlighted, 0)
	testing.expect_value(t, h.menu.text, Context_Menu_Text{field_id = FM_FIELD, offset = 14, word_start = 12, word_end = 18, has_word = true})
	fm_key(&h, sdl.K_ESCAPE)
	testing.expect(t, !menu_is_open(&h.menu))
	testing.expect(t, !h.menu.has_text)
}

// A secondary click keeps a selection it lands in, and otherwise moves the
// caret to the click before the field's own menu opens.
@(test)
test_field_menu_caret_and_selection :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: FM_App
	h: Host
	ok := fm_setup(t, &h, &a)
	defer fm_teardown(&h)
	if !ok {
		return
	}
	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, FM_FIELD, a.editable[:], nil))
	dagda.set_caret(&h.text_edit.session, a.field, 12)
	dagda.set_caret(&h.text_edit.session, a.field, 18, true)

	fm_mouse(&h, fm_point(t, &h, FM_FIELD, 14), sdl.BUTTON_RIGHT)
	anchor, caret := fm_caret(&h)
	testing.expect_value(t, anchor, 12)
	testing.expect_value(t, caret, 18)
	testing.expect_value(t, h.menu.kind, Menu_Popup_Kind.Context)
	testing.expect_value(t, h.menu.spell_rows, 0)
	testing.expect_value(t, h.menu.text.offset, 14)

	// A right-click outside the selection, while the menu is open, moves the
	// caret and opens the menu again there.
	fm_mouse(&h, fm_point(t, &h, FM_FIELD, 9), sdl.BUTTON_RIGHT)
	anchor, caret = fm_caret(&h)
	testing.expect_value(t, anchor, 9)
	testing.expect_value(t, caret, 9)
	testing.expect_value(t, h.menu.kind, Menu_Popup_Kind.Context)
	testing.expect_value(t, h.menu.text, Context_Menu_Text{field_id = FM_FIELD, offset = 9, word_start = 8, word_end = 11, has_word = true, pointer = true})

	// Cut then acts on the clicked spot, as the app sees it.
	fm_mouse(&h, fm_row_center(&h, 0, 0), sdl.BUTTON_LEFT)
	testing.expect_value(t, a.last_id, FM_CUT)
	testing.expect_value(t, a.last_text.offset, 9)
	ts := host_text_command_state(&h)
	testing.expect(t, ts.has_field && ts.field_id == FM_FIELD && !ts.has_selection)
}

// IME composition keeps precedence: neither key opens a menu while the
// field composes, and a right-click does not move the caret or merge the
// spelling rows.
@(test)
test_field_menu_ime_precedence :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: FM_App
	h: Host
	ok := fm_setup(t, &h, &a)
	defer fm_teardown(&h)
	if !ok {
		return
	}
	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, FM_FIELD, a.editable[:], nil))
	dagda.set_caret(&h.text_edit.session, a.field, 2)
	pre: sdl.Event
	pre.type = .TEXT_EDITING
	pre.edit.text = "ka"
	testing.expect(t, host_dispatch_text_event(&h, &pre))
	testing.expect(t, dagda.is_composing(&h.text_edit.session))

	fm_key(&h, sdl.K_F10, sdl.KMOD_LSHIFT)
	fm_key(&h, sdl.K_APPLICATION)
	testing.expect(t, !menu_is_open(&h.menu))
	testing.expect(t, h.popup.kind == .None)
	testing.expect(t, dagda.is_composing(&h.text_edit.session))

	// No menu at all on the composing field, nor on another document
	// field; the press changes nothing.
	fm_mouse(&h, fm_point(t, &h, FM_FIELD, 3), sdl.BUTTON_RIGHT)
	testing.expect(t, !menu_is_open(&h.menu), "the composing field's menu opened")
	testing.expect(t, h.popup.kind == .None)
	fm_mouse(&h, fm_point(t, &h, FM_NOTES, 2), sdl.BUTTON_RIGHT)
	testing.expect(t, !menu_is_open(&h.menu), "another document field's menu opened")
	testing.expect(t, h.popup.kind == .None)
	testing.expect(t, h.text_edit.active_id == FM_FIELD && dagda.is_composing(&h.text_edit.session))
	anchor, caret := fm_caret(&h)
	testing.expect(t, anchor == 2 && caret == 2)
	testing.expect_value(t, a.activations, 0)

	// A slide row still opens its menu and leaves the composition alone.
	fm_mouse(&h, fm_point(t, &h, FM_ROW, 2), sdl.BUTTON_RIGHT)
	testing.expect_value(t, h.menu.kind, Menu_Popup_Kind.Context)
	testing.expect_value(t, h.menu.context_id, FM_ROW)
	testing.expect(t, h.text_edit.active_id == FM_FIELD && dagda.is_composing(&h.text_edit.session))
	_ = menu_close(&h)
	_ = dagda.cancel_composition(&h.text_edit.session)
}

// Defaults stay: a field without its own menu gets the spelling popup alone,
// and a non-editable element's menu does not touch text focus. The driver
// chooses spelling rows and app items of the combined menu, and an edit from
// elsewhere closes it.
@(test)
test_field_menu_defaults_driver_and_stale :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: FM_App
	h: Host
	ok := fm_setup(t, &h, &a)
	defer fm_teardown(&h)
	if !ok {
		return
	}
	fm_mouse(&h, fm_point(t, &h, FM_OTHER, 1), sdl.BUTTON_RIGHT)
	testing.expect(t, h.popup.kind == .Spelling, "no menu of its own: the spelling popup alone")
	testing.expect(t, !menu_is_open(&h.menu))
	fm_key(&h, sdl.K_ESCAPE)
	testing.expect(t, h.popup.kind == .None)

	anchor0, caret0 := fm_caret(&h)
	fm_mouse(&h, {60, 160}, sdl.BUTTON_RIGHT)
	testing.expect_value(t, h.menu.kind, Menu_Popup_Kind.Context)
	testing.expect_value(t, h.menu.context_id, FM_SHAPE)
	testing.expect(t, !h.menu.has_text)
	testing.expect(t, h.text_edit.active_id == FM_OTHER)
	anchor1, caret1 := fm_caret(&h)
	testing.expect(t, anchor0 == anchor1 && caret0 == caret1)
	fm_key(&h, sdl.K_ESCAPE)

	// Driver: Ignore through the combined menu, then an app item invoked
	// while the field's menu is open sees the clicked offset.
	fm_mouse(&h, fm_point(t, &h, FM_FIELD, 3), sdl.BUTTON_RIGHT)
	testing.expect(t, field_menu_combined(&h))
	ignore := h.spell.menu.rows[h.menu.spell_ignore_row].id
	handled, accepted := spell_driver_choose(&h, ignore)
	testing.expect(t, handled && accepted)
	testing.expect(t, !menu_is_open(&h.menu))
	testing.expect(t, host_rebuild_frame(&h))
	e, _ := dagda.spelling_of(h.frame, FM_FIELD)
	testing.expect_value(t, len(e.words), 0)

	fm_mouse(&h, fm_point(t, &h, FM_FIELD, 15), sdl.BUTTON_RIGHT)
	testing.expect_value(t, h.menu.spell_rows, 0)
	d := Action_Dispatch{handler = h.app.handle, user_data = h.app.user_data, origin = .Driver, host = &h}
	testing.expect(t, action_dispatch_trampoline(&d, FM_BOLD, .Activate))
	testing.expect_value(t, a.last_origin, Action_Origin.Driver)
	testing.expect(t, a.last_has_text && a.last_text.offset == 15 && a.last_text.word_start == 12)
	_ = menu_close(&h)

	// A stale combined menu closes when the text changes elsewhere.
	fm_set(&a, "Recieve teh report")
	testing.expect(t, host_rebuild_frame(&h))
	fm_mouse(&h, fm_point(t, &h, FM_FIELD, 9), sdl.BUTTON_RIGHT)
	testing.expect(t, field_menu_combined(&h))
	fm_set(&a, "Recieve teh report!")
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, !menu_is_open(&h.menu))
	testing.expect_value(t, h.menu.spell_rows, 0)
}

// A spell-checked document field without text focus takes focus and the
// caret on a correct word too. A slide row (not spell-checked, not listed)
// keeps the earlier behaviour: its menu opens at the click and reports the
// clicked word, while text focus, caret and selection stay with the field
// being edited. App.context_menu_focus_targets makes it a document field.
@(test)
test_field_menu_unfocused_default_and_take_focus :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: FM_App
	h: Host
	ok := fm_setup(t, &h, &a)
	defer fm_teardown(&h)
	if !ok {
		return
	}
	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, FM_OTHER, a.editable[:], nil))
	dagda.set_caret(&h.text_edit.session, a.other, 2)
	fm_mouse(&h, fm_point(t, &h, FM_FIELD, 15), sdl.BUTTON_RIGHT)
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == FM_FIELD, "a spell-checked field takes focus")
	anchor, caret := fm_caret(&h)
	testing.expect(t, anchor == 15 && caret == 15)
	testing.expect_value(t, h.menu.context_id, FM_FIELD)
	testing.expect_value(t, h.menu.spell_rows, 0)
	testing.expect_value(t, h.menu.text, Context_Menu_Text{field_id = FM_FIELD, offset = 15, word_start = 12, word_end = 18, has_word = true, pointer = true})
	fm_key(&h, sdl.K_ESCAPE)
	testing.expect(t, !menu_is_open(&h.menu) && !h.menu.has_text)

	fm_mouse(&h, fm_point(t, &h, FM_ROW, 2), sdl.BUTTON_RIGHT)
	testing.expect_value(t, h.menu.kind, Menu_Popup_Kind.Context)
	testing.expect_value(t, h.menu.context_id, FM_ROW)
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == FM_FIELD, "focus stays with the field being edited")
	anchor, caret = fm_caret(&h)
	testing.expect(t, anchor == 15 && caret == 15)
	testing.expect_value(t, h.menu.text, Context_Menu_Text{field_id = FM_ROW, offset = 2, word_start = 0, word_end = 5, has_word = true, pointer = true})
	fm_key(&h, sdl.K_ESCAPE)

	focus_targets := [1]dagda.Object_Id{FM_ROW}
	h.app.context_menu_focus_targets = focus_targets[:]
	fm_mouse(&h, fm_point(t, &h, FM_ROW, 2), sdl.BUTTON_RIGHT)
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == FM_ROW, "a listed field takes focus")
	anchor, caret = fm_caret(&h)
	testing.expect(t, anchor == 2 && caret == 2)
	testing.expect_value(t, h.menu.context_id, FM_ROW)
	testing.expect(t, h.menu.has_text && h.menu.text.offset == 2)
}
