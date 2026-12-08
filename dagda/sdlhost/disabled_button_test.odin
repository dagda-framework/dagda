#+test
package sdlhost

import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// #243 through the host's real key, mouse, driver and accessibility paths: a
// disabled .Button keeps its kind and ID, is skipped by Tab, refuses every
// activation, shows no hover or press, paints with the disabled colours, and
// a button disabled while focused or held lets go of focus and press.

@(private = "file") DB_A :: dagda.Object_Id(1)
@(private = "file") DB_UNDO :: dagda.Object_Id(2)   // disables itself on its last undo
@(private = "file") DB_C :: dagda.Object_Id(3)
@(private = "file") DB_BOLD :: dagda.Object_Id(4)   // toggle, On
@(private = "file") DB_SIZE :: dagda.Object_Id(5)   // list dropdown
@(private = "file") DB_SHAPE :: dagda.Object_Id(6)  // red, under DB_QUIET
@(private = "file") DB_QUIET :: dagda.Object_Id(7)  // styled, transparent face
@(private = "file") DB_TINTED :: dagda.Object_Id(8) // styled with disabled_fill
@(private = "file") DB_TITLE :: dagda.Object_Id(9)  // editable field
@(private = "file") DB_OPT_12 :: dagda.Object_Id(101)
@(private = "file") DB_OPT_14 :: dagda.Object_Id(102)

@(private = "file")
DB_App :: struct {
	undo_left:   int, // undo steps left; DB_UNDO is disabled at 0
	off_bold:    bool,
	off_size:    bool,
	off_quiet:   bool,
	off_tinted:  bool,
	elements:    [9]dagda.Canvas_Element,
	title:       string,
	editable:    [1]dagda.Object_Id,
	pointer:     [dynamic]Pointer_Event,
	hovers:      [dynamic]Hover_Event,
	shapes:      [dynamic]Hover_Event,
	toggles:     [1]dagda.Toggle_Button,
	options:     [2]dagda.Dropdown_Option,
	dropdowns:   [1]dagda.Dropdown,
	styles:      [3]dagda.Button_Style_Entry,
	graphics:    [1]Graphic,
	activations: [dynamic]dagda.Object_Id,
}

@(private = "file")
db_canvas :: proc(data: rawptr) -> dagda.Canvas {
	a := (^DB_App)(data)
	a.elements = {
		{info = {DB_A, "doc.a"}, kind = .Button, text = "A", bounds = {10, 10, 80, 30}},
		{info = {DB_UNDO, "doc.undo"}, kind = .Button, text = "Undo", bounds = {100, 10, 80, 30}, disabled = a.undo_left == 0},
		{info = {DB_C, "doc.c"}, kind = .Button, text = "C", bounds = {190, 10, 80, 30}},
		{info = {DB_BOLD, "doc.bold"}, kind = .Button, text = "B", bounds = {280, 10, 80, 30}, disabled = a.off_bold},
		{info = {DB_SIZE, "doc.size"}, kind = .Button, text = "12", bounds = {10, 60, 120, 30}, disabled = a.off_size},
		{info = {DB_SHAPE, "doc.shape"}, kind = .Rectangle, bounds = {150, 60, 80, 30}},
		{info = {DB_QUIET, "doc.quiet"}, kind = .Button, text = "", bounds = {150, 60, 80, 30}, disabled = a.off_quiet},
		{info = {DB_TINTED, "doc.tinted"}, kind = .Button, text = "", bounds = {250, 60, 80, 30}, disabled = a.off_tinted},
		{info = {DB_TITLE, "doc.title"}, kind = .Label, text = a.title, bounds = {10, 120, 200, 30}},
	}
	return {size = {440, 200}, elements = a.elements[:]}
}

@(private = "file")
db_handle :: proc(data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	a := (^DB_App)(data)
	append(&a.activations, id)
	if id == DB_UNDO && a.undo_left > 0 {
		a.undo_left -= 1
	}
	return true
}

@(private = "file")
db_setup :: proc(t: ^testing.T, a: ^DB_App, h: ^Host) -> bool {
	a.undo_left = 1
	a.toggles = {{id = DB_BOLD, state = dagda.Toggle_State.On}}
	a.options = {{info = {DB_OPT_12, "size.12"}, text = "12"}, {info = {DB_OPT_14, "size.14"}, text = "14"}}
	a.dropdowns = {{id = DB_SIZE, kind = .List, options = a.options[:], selected = DB_OPT_12}}
	a.styles = {
		{id = DB_QUIET, style = {fill = dagda.Color{}, border = dagda.Color{}, hover = dagda.Color{200, 200, 200, 255}}},
		{id = DB_TINTED, style = {fill = dagda.Color{10, 200, 90, 255}, disabled_fill = dagda.Color{90, 90, 90, 255}, disabled_border = dagda.Color{90, 90, 90, 255}}},
		{id = DB_SIZE, style = {fill = dagda.Color{20, 120, 160, 255}, disabled_fill = dagda.Color{90, 40, 140, 255}}},
	}
	a.graphics = {{id = DB_SHAPE, fill = {220, 30, 30, 255}}}
	h.viewport = {440, 200}
	h.menu.highlighted = -1
	h.app = App{
		user_data      = a,
		canvas         = db_canvas,
		handle         = db_handle,
		toggle_buttons = a.toggles[:],
		dropdowns      = a.dropdowns[:],
		button_styles  = a.styles[:],
		graphics       = a.graphics[:],
	}
	return testing.expect(t, font_init(&h.font) && host_rebuild_frame(h))
}

@(private = "file")
db_teardown :: proc(a: ^DB_App, h: ^Host) {
	host_destroy_window_resources(h)
	font_destroy(&h.font)
	delete(a.activations)
	delete(a.pointer)
	delete(a.hovers)
	delete(a.shapes)
}

@(private = "file")
db_key_event :: proc(h: ^Host, key: sdl.Keycode, type: sdl.EventType, mod: sdl.Keymod = {}) {
	ev: sdl.Event
	ev.type = type
	ev.key.key = key
	ev.key.mod = mod
	rebuild, has_pending, pending := host_dispatch_key_event(h, &ev)
	if has_pending {
		dagda.edit_destroy(&h.text_edit.session, &pending)
	}
	if rebuild {
		_ = host_rebuild_frame(h)
	}
}

@(private = "file")
db_key :: proc(h: ^Host, key: sdl.Keycode, mod: sdl.Keymod = {}) {
	db_key_event(h, key, .KEY_DOWN, mod)
	db_key_event(h, key, .KEY_UP, mod)
}

@(private = "file")
db_mouse :: proc(h: ^Host, type: sdl.EventType, x, y: f32) {
	ev: sdl.Event
	ev.type = type
	ev.button.button = sdl.BUTTON_LEFT
	ev.button.clicks = 1
	ev.button.x = x
	ev.button.y = y
	_ = host_dispatch_mouse_event(h, &ev)
}

@(private = "file")
db_move :: proc(h: ^Host, x, y: f32) {
	ev: sdl.Event
	ev.type = .MOUSE_MOTION
	ev.motion.x = x
	ev.motion.y = y
	_ = host_dispatch_mouse_event(h, &ev)
}

@(private = "file")
db_focused :: proc(h: ^Host) -> dagda.Object_Id {
	id, ok := host_focused_id(h)
	return ok ? id : dagda.Object_Id(999)
}

@(private = "file")
db_count :: proc(a: ^DB_App, id: dagda.Object_Id) -> int {
	n := 0
	for x in a.activations {
		if x == id {
			n += 1
		}
	}
	return n
}

// Every input path refuses a disabled button, and re-enabling it (only the
// flag changes: same kind and ID) restores every path.
@(test)
test_disabled_button_refuses_every_path :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: DB_App
	h: Host
	defer db_teardown(&a, &h)
	if !db_setup(t, &a, &h) {
		return
	}
	a.undo_left = 0
	testing.expect(t, host_rebuild_frame(&h))
	el, found := dagda.find(h.frame, DB_UNDO)
	testing.expect(t, found && el.kind == .Button && el.disabled && el.actions == {})

	// Pointer: no activation, no focus, no press shown.
	db_mouse(&h, .MOUSE_BUTTON_DOWN, 140, 25)
	testing.expect(t, !h.focus.has_focus)
	db_mouse(&h, .MOUSE_BUTTON_UP, 140, 25)
	testing.expect_value(t, len(a.activations), 0)

	// Tab skips it, both ways.
	for want in ([?]dagda.Object_Id{DB_A, DB_C, DB_BOLD, DB_SIZE}) {
		db_key(&h, sdl.K_TAB)
		testing.expect_value(t, db_focused(&h), want)
	}
	db_key(&h, sdl.K_TAB, sdl.KMOD_LSHIFT)
	testing.expect_value(t, db_focused(&h), DB_BOLD)

	// Driver: marked disabled, refused, handler untouched.
	inspect, _ := driver.dispatch(h.frame, db_handle, &a, `{"op":"inspect","role":"doc.undo"}`)
	defer delete(inspect)
	testing.expect(t, strings.contains(inspect, `"kind":"button"`) && strings.contains(inspect, `"disabled":true,"actions":[]`), inspect)
	refused, applied := driver.dispatch(h.frame, db_handle, &a, `{"op":"invoke","id":2,"action":"activate"}`)
	defer delete(refused)
	testing.expect_value(t, refused, `{"ok":false,"error":"Unsupported_Action"}`)
	testing.expect(t, !applied)
	testing.expect_value(t, len(a.activations), 0)

	// Accessibility: shown, disabled, neither focusable nor pressable.
	node := a11y_resolve_element(&h, el)
	testing.expect(t, .Disabled in node.states && .Enabled not_in node.states && .Sensitive not_in node.states)
	testing.expect(t, .Focusable not_in node.states && .Showing in node.states)
	testing.expect(t, !node.can_activate)
	testing.expect_value(t, node.role, Accessibility_Role.Button)

	// Re-enabled: the same element works through each path again.
	a.undo_left = 2
	testing.expect(t, host_rebuild_frame(&h))
	el, _ = dagda.find(h.frame, DB_UNDO)
	testing.expect(t, !el.disabled && el.actions == {.Activate})
	node = a11y_resolve_element(&h, el)
	testing.expect(t, .Enabled in node.states && .Focusable in node.states && node.can_activate)
	db_mouse(&h, .MOUSE_BUTTON_DOWN, 140, 25)
	db_mouse(&h, .MOUSE_BUTTON_UP, 140, 25)
	testing.expect_value(t, db_count(&a, DB_UNDO), 1)
	h.focus = {}
	db_key(&h, sdl.K_TAB)
	db_key(&h, sdl.K_TAB)
	testing.expect_value(t, db_focused(&h), DB_UNDO)
}

// The focused button disables itself on Enter (its last undo step): focus
// leaves it, Enter and Space then do nothing, and Tab continues from its
// place rather than starting over. Shift+Tab does the same backwards.
@(test)
test_disabled_button_focused_lets_go :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: DB_App
	h: Host
	defer db_teardown(&a, &h)
	if !db_setup(t, &a, &h) {
		return
	}
	db_key(&h, sdl.K_TAB)
	db_key(&h, sdl.K_TAB)
	testing.expect_value(t, db_focused(&h), DB_UNDO)
	db_key(&h, sdl.K_RETURN)
	testing.expect_value(t, db_count(&a, DB_UNDO), 1)
	testing.expect_value(t, a.undo_left, 0)
	testing.expect(t, !h.focus.has_focus, "a disabled button keeps no keyboard focus")
	db_key(&h, sdl.K_RETURN)
	db_key(&h, sdl.K_SPACE)
	testing.expect_value(t, db_count(&a, DB_UNDO), 1)
	db_key(&h, sdl.K_TAB)
	testing.expect_value(t, db_focused(&h), DB_C)

	// Backwards from the same place.
	a.undo_left = 1
	testing.expect(t, host_rebuild_frame(&h))
	db_key(&h, sdl.K_TAB, sdl.KMOD_LSHIFT)
	testing.expect_value(t, db_focused(&h), DB_UNDO)
	a.undo_left = 0
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, !h.focus.has_focus)
	db_key(&h, sdl.K_TAB, sdl.KMOD_LSHIFT)
	testing.expect_value(t, db_focused(&h), DB_A)

	// Re-enabling does not take focus back by itself.
	a.undo_left = 1
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, db_focused(&h), DB_A)
}

// Space is armed on the focused button, then it is disabled before the key
// comes up: the pending press is dropped and the release activates nothing,
// even after it is enabled again.
@(test)
test_disabled_button_pending_space_dropped :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: DB_App
	h: Host
	defer db_teardown(&a, &h)
	if !db_setup(t, &a, &h) {
		return
	}
	db_key(&h, sdl.K_TAB)
	db_key(&h, sdl.K_TAB)
	testing.expect_value(t, db_focused(&h), DB_UNDO)
	db_key_event(&h, sdl.K_SPACE, .KEY_DOWN)
	testing.expect(t, h.focus.has_space_pending)
	a.undo_left = 0
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, !h.focus.has_space_pending)
	a.undo_left = 1
	testing.expect(t, host_rebuild_frame(&h))
	db_key_event(&h, sdl.K_SPACE, .KEY_UP)
	testing.expect_value(t, len(a.activations), 0)
}

// A press activates on the way down; the handler disables the button while
// the pointer still holds it. The press is let go at once and stays let go
// if the button is enabled again before the release, which activates nothing.
@(test)
test_disabled_button_held_press_dropped :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: DB_App
	h: Host
	defer db_teardown(&a, &h)
	if !db_setup(t, &a, &h) {
		return
	}
	db_mouse(&h, .MOUSE_BUTTON_DOWN, 140, 25)
	testing.expect_value(t, db_count(&a, DB_UNDO), 1)
	testing.expect_value(t, a.undo_left, 0)
	testing.expect(t, !h.has_pressed, "a button disabled while held shows no press")
	a.undo_left = 1
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, !h.has_pressed)
	db_mouse(&h, .MOUSE_BUTTON_UP, 140, 25)
	testing.expect_value(t, db_count(&a, DB_UNDO), 1)
}

// A disabled list dropdown control is a disabled dropdown: it does not open
// and inspect reports it disabled, both as a button and as a dropdown. A
// disabled toggle keeps its state for inspect and accessibility.
@(test)
test_disabled_button_dropdown_and_toggle :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: DB_App
	h: Host
	defer db_teardown(&a, &h)
	if !db_setup(t, &a, &h) {
		return
	}
	a.off_size = true
	a.off_bold = true
	testing.expect(t, host_rebuild_frame(&h))
	dd, ok := dagda.dropdown_of(h.frame, DB_SIZE)
	testing.expect(t, ok && dd.disabled)
	db_mouse(&h, .MOUSE_BUTTON_DOWN, 60, 75)
	db_mouse(&h, .MOUSE_BUTTON_UP, 60, 75)
	dd, _ = dagda.dropdown_of(h.frame, DB_SIZE)
	testing.expect(t, !dd.expanded, "a disabled dropdown control does not open")
	reply, _ := driver.dispatch(h.frame, db_handle, &a, `{"op":"inspect","role":"doc.size"}`)
	defer delete(reply)
	testing.expect(t, strings.contains(reply, `"disabled":true`) && strings.contains(reply, `"enabled":false`), reply)

	bold, _ := dagda.find(h.frame, DB_BOLD)
	state, has := dagda.toggle_state_of(h.frame, DB_BOLD)
	testing.expect(t, has && state == .On)
	node := a11y_resolve_element(&h, bold)
	testing.expect(t, node.is_toggle && .Checked in node.states && .Disabled in node.states)
	testing.expect_value(t, len(a.activations), 0)

	a.off_size = false
	testing.expect(t, host_rebuild_frame(&h))
	dd, _ = dagda.dropdown_of(h.frame, DB_SIZE)
	testing.expect(t, !dd.disabled)
}

@(private = "file")
db_pixel :: proc(r: ^sdl.Renderer, x, y: i32) -> [4]u8 {
	rect := sdl.Rect{x = x, y = y, w = 1, h = 1}
	surf := sdl.RenderReadPixels(r, &rect)
	if surf == nil {
		return {}
	}
	defer sdl.DestroySurface(surf)
	out: [4]u8
	_ = sdl.ReadSurfacePixel(surf, 0, 0, &out[0], &out[1], &out[2], &out[3])
	return out
}

// db_brightest is the largest r+g+b inside a rect: the text colour's
// brightness on a dark face, as anti-aliasing only darkens it.
@(private = "file")
db_brightest :: proc(r: ^sdl.Renderer, rect: sdl.Rect) -> int {
	rect := rect
	surf := sdl.RenderReadPixels(r, &rect)
	if surf == nil {
		return -1
	}
	defer sdl.DestroySurface(surf)
	best := 0
	for y in 0 ..< rect.h {
		for x in 0 ..< rect.w {
			c: [4]u8
			_ = sdl.ReadSurfacePixel(surf, x, y, &c[0], &c[1], &c[2], &c[3])
			best = max(best, int(c[0]) + int(c[1]) + int(c[2]))
		}
	}
	return best
}

@(private = "file")
db_draw :: proc(h: ^Host) {
	host_draw(h)
	_ = sdl.RenderPresent(h.renderer)
}

// Colours: the built-in disabled face and muted text, no hover or press on a
// disabled button, a Palette override, a transparent styled face staying
// transparent, a style's own disabled_fill, and the enabled colours coming
// back on re-enable.
@(test)
test_disabled_button_pixels :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO}), "SDL_Init(VIDEO)") {
		return
	}
	defer sdl.Quit()
	a: DB_App
	h: Host
	defer db_teardown(&a, &h)
	if !testing.expect(t, sdl.CreateWindowAndRenderer("disabled-button", 440, 200, {.HIDDEN}, &h.window, &h.renderer)) {
		return
	}
	if !db_setup(t, &a, &h) {
		return
	}
	// Default button colours follow the platform row (#171); headless
	// tests run the dark scheme.
	pd := platform_defaults(host_platform_kind(), false)
	ENABLED := [4]u8{pd.button_fill.r, pd.button_fill.g, pd.button_fill.b, pd.button_fill.a}
	HOVER := [4]u8{pd.button_hover.r, pd.button_hover.g, pd.button_hover.b, pd.button_hover.a}
	OFF_FACE :: [4]u8{40, 44, 54, 255}
	text_box := sdl.Rect{x = 104, y = 14, w = 72, h = 22} // inside Undo, clear of the border
	MUTED_SUM :: 120 + 128 + 146

	db_draw(&h)
	testing.expect_value(t, db_pixel(h.renderer, 104, 14), ENABLED)
	testing.expect(t, db_brightest(h.renderer, text_box) > MUTED_SUM + 200, "enabled text is bright")

	// Disabled, then hovered and pressed: always the disabled face.
	a.undo_left = 0
	testing.expect(t, host_rebuild_frame(&h))
	db_draw(&h)
	testing.expect_value(t, db_pixel(h.renderer, 104, 14), OFF_FACE)
	testing.expect_value(t, db_pixel(h.renderer, 100, 10), [4]u8{70, 78, 94, 255})
	bright := db_brightest(h.renderer, text_box)
	testing.expect(t, bright > 40 + 44 + 54 && bright <= MUTED_SUM, "disabled text is the muted colour")
	db_move(&h, 140, 25)
	testing.expect(t, h.has_hovered && h.hovered_id == DB_UNDO)
	db_draw(&h)
	testing.expect_value(t, db_pixel(h.renderer, 104, 14), OFF_FACE)
	db_mouse(&h, .MOUSE_BUTTON_DOWN, 140, 25)
	db_draw(&h)
	testing.expect_value(t, db_pixel(h.renderer, 104, 14), OFF_FACE)
	db_mouse(&h, .MOUSE_BUTTON_UP, 140, 25)

	// The app's palette sets the disabled face.
	pal := dagda.Palette{button_disabled_fill = dagda.Color{200, 201, 202, 255}}
	h.app.palette = &pal
	db_draw(&h)
	testing.expect_value(t, db_pixel(h.renderer, 104, 14), [4]u8{200, 201, 202, 255})
	h.app.palette = nil

	// Styled: a transparent face stays transparent when disabled and shows no
	// hover; a style's disabled_fill wins over its fill.
	a.off_quiet, a.off_tinted = true, true
	testing.expect(t, host_rebuild_frame(&h))
	db_move(&h, 190, 75)
	db_draw(&h)
	testing.expect_value(t, db_pixel(h.renderer, 190, 75), [4]u8{220, 30, 30, 255})
	testing.expect_value(t, db_pixel(h.renderer, 290, 75), [4]u8{90, 90, 90, 255})
	a.off_quiet, a.off_tinted = false, false
	testing.expect(t, host_rebuild_frame(&h))
	db_draw(&h)
	testing.expect_value(t, db_pixel(h.renderer, 190, 75), [4]u8{200, 200, 200, 255})
	testing.expect_value(t, db_pixel(h.renderer, 290, 75), [4]u8{10, 200, 90, 255})

	// Enabled again, with the pointer on it: hover comes back.
	a.undo_left = 1
	testing.expect(t, host_rebuild_frame(&h))
	db_move(&h, 140, 25)
	db_draw(&h)
	testing.expect_value(t, db_pixel(h.renderer, 104, 14), HOVER)
	db_move(&h, 420, 190)
	db_draw(&h)
	testing.expect_value(t, db_pixel(h.renderer, 104, 14), ENABLED)
	testing.expect(t, db_brightest(h.renderer, text_box) > MUTED_SUM + 200)
}

@(private = "file")
db_watch :: proc(a: ^DB_App, h: ^Host) {
	a.title = "Quarterly"
	a.editable = {DB_TITLE}
	h.app.text_edit = {enabled = true}
	h.app.editable_text_targets = a.editable[:]
	h.app.on_pointer = proc(data: rawptr, ev: Pointer_Event) -> bool {
		append(&(^DB_App)(data).pointer, ev)
		return false
	}
	h.app.on_hover = proc(data: rawptr, ev: Hover_Event) {
		append(&(^DB_App)(data).hovers, ev)
	}
	h.app.pointer_shape = proc(data: rawptr, ev: Hover_Event) -> Pointer_Shape {
		append(&(^DB_App)(data).shapes, ev)
		return .Auto
	}
}

@(private = "file")
db_hover :: proc(h: ^Host, x, y: f32) {
	db_move(h, x, y)
	_ = hover_flush(h)
}

// A press on a disabled button is swallowed before anything sees it: the
// focused field keeps its text focus and IME preedit, App.on_pointer gets no
// gesture, nothing shows pressed, nothing activates. Hover reports no target
// over it (not the shape beneath it), while raw hit-testing still finds it.
@(test)
test_disabled_button_inert_to_pointer_and_hover :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: DB_App
	h: Host
	defer db_teardown(&a, &h)
	if !db_setup(t, &a, &h) {
		return
	}
	db_watch(&a, &h)
	testing.expect(t, host_rebuild_frame(&h))
	a.undo_left, a.off_quiet = 0, true
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, nil, h.frame, h.app.text_edit, DB_TITLE, h.app.editable_text_targets))
	pre: sdl.Event
	pre.type = .TEXT_EDITING
	pre.edit.text = "kanji"
	pre.edit.length = 5
	testing.expect(t, host_dispatch_text_event(&h, &pre))
	testing.expect(t, dagda.is_composing(&h.text_edit.session))

	db_mouse(&h, .MOUSE_BUTTON_DOWN, 140, 25)
	testing.expect(t, !h.has_pressed && !h.pointer.active)
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == DB_TITLE, "the field keeps text focus")
	testing.expect(t, dagda.is_composing(&h.text_edit.session), "the preedit survives")
	testing.expect_value(t, h.text_edit.session.preedit, "kanji")
	db_mouse(&h, .MOUSE_BUTTON_UP, 140, 25)
	testing.expect_value(t, len(a.pointer), 0)
	testing.expect_value(t, len(a.activations), 0)
	testing.expect(t, !h.focus.has_focus)

	// Raw geometry still finds it, for the driver and for blocking.
	raw, hit := dagda.hit_test(h.frame, {140, 25})
	testing.expect(t, hit && raw == DB_UNDO)
	clear(&a.hovers)
	clear(&a.shapes)
	db_hover(&h, 140, 25)
	testing.expect(t, len(a.hovers) == 1 && !a.hovers[0].has_target, "no interactive hover target")
	testing.expect(t, len(a.shapes) == 1 && !a.shapes[0].has_target)
	db_hover(&h, 190, 75) // the disabled styled button over the red shape
	testing.expect(t, len(a.hovers) == 2 && !a.hovers[1].has_target, "the shape beneath is not reported")
	raw, hit = dagda.hit_test(h.frame, {190, 75})
	testing.expect(t, hit && raw == DB_QUIET)

	// Enabled: hover and the gesture path see it again.
	a.undo_left, a.off_quiet = 1, false
	testing.expect(t, host_rebuild_frame(&h))
	db_hover(&h, 140, 25)
	if testing.expect(t, len(a.hovers) > 0) {
		last := a.hovers[len(a.hovers) - 1]
		testing.expect(t, last.has_target && last.target_id == DB_UNDO)
	}
	db_mouse(&h, .MOUSE_BUTTON_DOWN, 140, 25)
	testing.expect(t, len(a.pointer) == 1 && a.pointer[len(a.pointer) - 1].phase == .Press && a.pointer[len(a.pointer) - 1].target_id == DB_UNDO)
	db_mouse(&h, .MOUSE_BUTTON_UP, 140, 25)
	testing.expect_value(t, db_count(&a, DB_UNDO), 1)
}

// A gesture that began on an enabled button whose button is disabled and
// enabled again before the release: the app sees its Release, but the host
// does not activate the button.
@(test)
test_disabled_button_reenabled_while_held :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: DB_App
	h: Host
	defer db_teardown(&a, &h)
	if !db_setup(t, &a, &h) {
		return
	}
	db_watch(&a, &h)
	testing.expect(t, host_rebuild_frame(&h))
	a.undo_left = 5
	testing.expect(t, host_rebuild_frame(&h))
	db_mouse(&h, .MOUSE_BUTTON_DOWN, 140, 25)
	testing.expect(t, h.pointer.active && h.has_pressed)
	a.undo_left = 0
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, !h.has_pressed)
	a.undo_left = 5
	testing.expect(t, host_rebuild_frame(&h))
	db_mouse(&h, .MOUSE_BUTTON_UP, 140, 25)
	testing.expect(t, len(a.pointer) == 2 && a.pointer[len(a.pointer) - 1].phase == .Release)
	testing.expect_value(t, db_count(&a, DB_UNDO), 0)

	// Control: the same gesture with no disable in between activates.
	db_mouse(&h, .MOUSE_BUTTON_DOWN, 140, 25)
	db_mouse(&h, .MOUSE_BUTTON_UP, 140, 25)
	testing.expect_value(t, db_count(&a, DB_UNDO), 1)
}

// db_darkest is the smallest r+g+b inside a rect.
@(private = "file")
db_darkest :: proc(r: ^sdl.Renderer, rect: sdl.Rect) -> int {
	rect := rect
	surf := sdl.RenderReadPixels(r, &rect)
	if surf == nil {
		return -1
	}
	defer sdl.DestroySurface(surf)
	least := 3 * 255
	for y in 0 ..< rect.h {
		for x in 0 ..< rect.w {
			c: [4]u8
			_ = sdl.ReadSurfacePixel(surf, x, y, &c[0], &c[1], &c[2], &c[3])
			least = min(least, int(c[0]) + int(c[1]) + int(c[2]))
		}
	}
	return least
}

// #243 with #238's chrome: a disabled .Button bound to a dropdown paints its
// Button_Style.disabled_fill, refuses activation and keeps its ID; without a
// disabled fill it falls back to the appearance's inert colours (dark and
// light), with the chevron still drawn in the inert text colour. An ordinary
// disabled button follows the same appearance.
@(test)
test_disabled_button_trigger_chrome_pixels :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO}), "SDL_Init(VIDEO)") {
		return
	}
	defer sdl.Quit()
	a: DB_App
	h: Host
	defer db_teardown(&a, &h)
	if !testing.expect(t, sdl.CreateWindowAndRenderer("disabled-trigger", 440, 200, {.HIDDEN}, &h.window, &h.renderer)) {
		return
	}
	if !db_setup(t, &a, &h) {
		return
	}
	a.off_size, a.undo_left = true, 0
	testing.expect(t, host_rebuild_frame(&h))
	el, found := dagda.find(h.frame, DB_SIZE)
	testing.expect(t, found && el.kind == .Button && el.info.id == DB_SIZE && el.disabled)
	dd, _ := dagda.dropdown_of(h.frame, DB_SIZE)
	testing.expect(t, dd.disabled)

	db_draw(&h)
	testing.expect_value(t, db_pixel(h.renderer, 14, 64), [4]u8{90, 40, 140, 255})
	db_mouse(&h, .MOUSE_BUTTON_DOWN, 60, 75)
	db_mouse(&h, .MOUSE_BUTTON_UP, 60, 75)
	dd, _ = dagda.dropdown_of(h.frame, DB_SIZE)
	testing.expect(t, !dd.expanded)
	testing.expect_value(t, dagda.invoke(h.frame, DB_SIZE, .Activate, db_handle, &a), dagda.Invoke_Result.Unsupported_Action)
	testing.expect_value(t, len(a.activations), 0)

	chevron := dropdown_chevron_zone({10, 60, 120, 30})
	zone := sdl.Rect{i32(chevron.x), i32(chevron.y) + 4, i32(chevron.width), i32(chevron.height) - 8}

	// No disabled fill: the dark inert face; the chevron is lighter than it.
	a.styles[2].style.disabled_fill = nil
	testing.expect(t, host_rebuild_frame(&h)) // style tables resolve per rebuild
	db_draw(&h)
	dark := CHROME_DARK
	testing.expect_value(t, db_pixel(h.renderer, 14, 64), [4]u8{dark.inert_control.r, dark.inert_control.g, dark.inert_control.b, 255})
	testing.expect_value(t, db_pixel(h.renderer, 104, 14), [4]u8{dark.inert_control.r, dark.inert_control.g, dark.inert_control.b, 255})
	testing.expect(t, db_brightest(h.renderer, zone) > int(dark.inert_control.r) + int(dark.inert_control.g) + int(dark.inert_control.b) + 60, "dark chevron readable")

	// Light appearance: the light inert face, a darker chevron on it.
	h.appearance.initialized = true
	h.appearance.current = dagda.appearance_default()
	h.appearance.current.color_scheme = .Light
	ch := host_chrome(&h)
	light := [4]u8{ch.inert_control.r, ch.inert_control.g, ch.inert_control.b, 255}
	testing.expect(t, light != [4]u8{dark.inert_control.r, dark.inert_control.g, dark.inert_control.b, 255})
	db_draw(&h)
	testing.expect_value(t, db_pixel(h.renderer, 14, 64), light)
	testing.expect_value(t, db_pixel(h.renderer, 104, 14), light)
	testing.expect(t, db_darkest(h.renderer, zone) < int(light[0]) + int(light[1]) + int(light[2]) - 60, "light chevron readable")

	// Enabled again: the style's own face, same ID.
	a.off_size = false
	testing.expect(t, host_rebuild_frame(&h))
	db_draw(&h)
	testing.expect_value(t, db_pixel(h.renderer, 14, 64), [4]u8{20, 120, 160, 255})
	el, _ = dagda.find(h.frame, DB_SIZE)
	testing.expect(t, el.info.id == DB_SIZE && !el.disabled && el.actions == {.Activate})
}
