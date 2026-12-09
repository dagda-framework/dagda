#+test
package sdlhost

import "core:sync"
import "core:testing"
import "dagda:dagda"

// #306: request_text_selection and restore_text_snapshot are checked against
// the frame rebuilt after the callback, as request_text_focus is, so they
// reach a field that appears on that rebuild: a notes pane opened by the
// same action, a field on a newly selected slide, a builder's own request.
// Composition, the modal trap and grapheme clamping still apply there.

@(private = "file") TD_SLIDE1 :: dagda.Object_Id(11) // on slide 0
@(private = "file") TD_SLIDE2 :: dagda.Object_Id(12) // on slide 1
@(private = "file") TD_NOTES :: dagda.Object_Id(13)  // shown while notes_open
@(private = "file") TD_FIND :: dagda.Object_Id(14)   // the find bar's field
@(private = "file") TD_DIALOG :: dagda.Object_Id(90) // scope around TD_FIND

@(private = "file")
TD_App :: struct {
	slide:          int,
	notes_open:     bool,
	find_modal:     bool,
	// A selection the builder asks for while building, then clears.
	builder_select: bool,
	builder_ok:     bool,
	elements:       [4]dagda.Canvas_Element,
	count:          int,
	editable:       [4]dagda.Object_Id,
	dialog_members: [1]dagda.Object_Id,
	scopes:         [1]dagda.Focus_Scope,
	selections:     [dynamic]Text_Selection,
}

// "Café" (é is e + U+0301): bytes 3..6 are one grapheme.
@(private = "file") TD_SLIDE1_TEXT :: "first slide plan"
@(private = "file") TD_SLIDE2_TEXT :: "Cafe\u0301 plan on slide two"
@(private = "file") TD_NOTES_TEXT :: "speaker notes: plan B"

@(private = "file")
td_canvas :: proc(data: rawptr) -> dagda.Canvas {
	a := (^TD_App)(data)
	a.scopes[0].kind = a.find_modal ? .Modal : .Group
	if a.builder_select {
		a.builder_select = false
		a.builder_ok = request_text_selection(TD_SLIDE2, 7, 11)
	}
	a.count = 0
	add :: proc(a: ^TD_App, id: dagda.Object_Id, text: string, y: f32) {
		a.elements[a.count] = {info = {id = id, role = "field"}, kind = .Label, text = text, bounds = {10, y, 300, 30}}
		a.count += 1
	}
	if a.slide == 0 {
		add(a, TD_SLIDE1, TD_SLIDE1_TEXT, 10)
	} else {
		add(a, TD_SLIDE2, TD_SLIDE2_TEXT, 10)
	}
	if a.notes_open {
		add(a, TD_NOTES, TD_NOTES_TEXT, 50)
	}
	add(a, TD_FIND, "plan", 90)
	return {size = {400, 200}, elements = a.elements[:a.count]}
}

@(private = "file")
td_setup :: proc(t: ^testing.T, a: ^TD_App, h: ^Host) -> bool {
	a.editable = {TD_SLIDE1, TD_SLIDE2, TD_NOTES, TD_FIND}
	a.dialog_members = {TD_FIND}
	a.scopes = {{id = TD_DIALOG, role = "find", kind = .Group, members = a.dialog_members[:]}}
	h.viewport = {400, 200}
	h.app = App{
		user_data             = a,
		canvas                = td_canvas,
		text_edit             = {enabled = true, on_commit = proc(data: rawptr, id: dagda.Object_Id, text: string) -> bool { return true }},
		editable_text_targets = a.editable[:],
		focus_scopes          = a.scopes[:],
		on_text_selection = proc(data: rawptr, sel: Text_Selection) -> bool {
			append(&(^TD_App)(data).selections, sel)
			return false
		},
	}
	if !testing.expect(t, font_init(&h.font)) {
		return false
	}
	callback_host = h
	return testing.expect(t, host_rebuild_frame(h))
}

@(private = "file")
td_teardown :: proc(a: ^TD_App, h: ^Host) {
	callback_host = nil
	text_edit_destroy(&h.text_edit)
	delete(h.focus_scopes)
	delete(h.open_modals)
	delete(h.toolbar_memory)
	delete(h.tooltips)
	delete(h.rotations)
	dagda.frame_destroy(&h.driver_frame)
	dagda.frame_destroy(&h.frame)
	font_destroy(&h.font)
	delete(a.selections)
}

// td_callback runs body as a host-thread callback that asks for a rebuild,
// then rebuilds and runs the observers, as the run loop does.
@(private = "file")
td_callback :: proc(h: ^Host, body: proc(h: ^Host, a: ^TD_App) -> bool) -> bool {
	scope := focus_restore_enter(true)
	ok := body(h, (^TD_App)(h.app.user_data))
	focus_restore_leave(scope, true)
	_ = host_rebuild_frame(h)
	_ = host_sync_text_selection(h)
	return ok
}

@(private = "file")
td_expect_selection :: proc(t: ^testing.T, h: ^Host, id: dagda.Object_Id, anchor, caret: int, loc := #caller_location) {
	s := host_text_selection(h)
	testing.expect(t, h.text_edit.focused, "a field has text focus", loc = loc)
	testing.expect_value(t, s.id, id, loc = loc)
	testing.expect_value(t, s.anchor, anchor, loc = loc)
	testing.expect_value(t, s.caret, caret, loc = loc)
}

@(private = "file")
td_snapshot: Text_Focus_Snapshot

// The notes pane is closed; stepping to a match in it opens the pane and
// selects the match on the same rebuild (VisiDeck case 2).
@(test)
test_text_selection_in_newly_shown_field :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: TD_App
	h: Host
	defer td_teardown(&a, &h)
	if !td_setup(t, &a, &h) {
		return
	}
	testing.expect(t, td_callback(&h, proc(h: ^Host, a: ^TD_App) -> bool { return request_text_focus(TD_FIND) }))
	clear(&a.selections)
	testing.expect(t, td_callback(&h, proc(h: ^Host, a: ^TD_App) -> bool {
		a.notes_open = true
		return request_text_selection(TD_NOTES, 19, 15) // "plan" backward
	}), "a field shown by the same callback is accepted")
	td_expect_selection(t, &h, TD_NOTES, 19, 15)
	testing.expect(t, len(a.selections) == 1 && a.selections[0] == Text_Selection{active = true, id = TD_NOTES, anchor = 19, caret = 15},
		"on_text_selection hears the applied selection")
}

// Stepping to a match on another slide selects the slide and the match in
// one callback (VisiDeck case 1); offsets are clamped to grapheme
// boundaries of the new field's text, which the old frame never had.
@(test)
test_text_selection_on_newly_selected_page :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: TD_App
	h: Host
	defer td_teardown(&a, &h)
	if !td_setup(t, &a, &h) {
		return
	}
	testing.expect(t, td_callback(&h, proc(h: ^Host, a: ^TD_App) -> bool { return request_text_selection(TD_SLIDE1, 12, 16) }))
	td_expect_selection(t, &h, TD_SLIDE1, 12, 16)
	testing.expect(t, td_callback(&h, proc(h: ^Host, a: ^TD_App) -> bool {
		a.slide = 1
		return request_text_selection(TD_SLIDE2, 0, 4) // ends inside é
	}), "a field on the newly selected slide is accepted")
	td_expect_selection(t, &h, TD_SLIDE2, 0, 6)
}

// A snapshot taken on one slide is restored after the bar moved to another
// slide, by the callback that goes back to it (VisiDeck case 3).
@(test)
test_text_snapshot_restore_on_newly_selected_page :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: TD_App
	h: Host
	defer td_teardown(&a, &h)
	if !td_setup(t, &a, &h) {
		return
	}
	testing.expect(t, td_callback(&h, proc(h: ^Host, a: ^TD_App) -> bool { return request_text_selection(TD_SLIDE1, 16, 12) }))
	testing.expect(t, td_callback(&h, proc(h: ^Host, a: ^TD_App) -> bool {
		snap, ok := save_text_focus()
		td_snapshot = snap
		a.slide = 1
		return ok && request_text_selection(TD_SLIDE2, 7, 11)
	}))
	td_expect_selection(t, &h, TD_SLIDE2, 7, 11)
	testing.expect(t, td_callback(&h, proc(h: ^Host, a: ^TD_App) -> bool {
		a.slide = 0
		return restore_text_snapshot(td_snapshot)
	}), "a snapshot of a field on the newly selected slide is accepted")
	td_expect_selection(t, &h, TD_SLIDE1, 16, 12)
}

// A builder may ask for a selection; the rebuild it runs in applies it, on
// the frame it is building (VisiDeck case 4 selects pre-filled query text
// as the bar opens).
@(test)
test_text_selection_from_builder :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: TD_App
	h: Host
	defer td_teardown(&a, &h)
	if !td_setup(t, &a, &h) {
		return
	}
	a.slide = 1
	a.builder_select = true
	testing.expect(t, host_rebuild_frame(&h))
	_ = host_sync_text_selection(&h)
	testing.expect(t, a.builder_ok, "a builder's request is accepted")
	td_expect_selection(t, &h, TD_SLIDE2, 7, 11)
}

// What the rebuilt frame decides: a field that is still absent, a modal that
// opened on the same rebuild, or one that closed on it, and a composition
// that started before the rebuild applied the request.
@(test)
test_text_selection_checked_on_rebuilt_frame :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: TD_App
	h: Host
	defer td_teardown(&a, &h)
	if !td_setup(t, &a, &h) {
		return
	}
	testing.expect(t, td_callback(&h, proc(h: ^Host, a: ^TD_App) -> bool { return request_text_focus(TD_FIND) }))
	clear(&a.selections)

	// Still absent after the rebuild: accepted, then nothing changes and
	// nothing is reported.
	testing.expect(t, td_callback(&h, proc(h: ^Host, a: ^TD_App) -> bool { return request_text_selection(TD_NOTES, 0, 3) }))
	testing.expect_value(t, h.text_edit.active_id, TD_FIND)
	testing.expect_value(t, len(a.selections), 0)
	testing.expect(t, td_callback(&h, proc(h: ^Host, a: ^TD_App) -> bool { return restore_text_snapshot({id = TD_SLIDE2, anchor = 0, caret = 1}) }))
	testing.expect_value(t, h.text_edit.active_id, TD_FIND)
	testing.expect_value(t, len(a.selections), 0)

	// A modal that opens on this rebuild traps the request.
	testing.expect(t, td_callback(&h, proc(h: ^Host, a: ^TD_App) -> bool {
		a.find_modal = true
		return request_text_selection(TD_SLIDE1, 0, 5)
	}))
	testing.expect_value(t, h.text_edit.active_id, TD_FIND)
	testing.expect_value(t, len(a.selections), 0)
	// One that closes on it lets the request out.
	testing.expect(t, td_callback(&h, proc(h: ^Host, a: ^TD_App) -> bool {
		a.find_modal = false
		return request_text_selection(TD_SLIDE1, 0, 5)
	}), "a field outside a modal closing on this rebuild is accepted")
	td_expect_selection(t, &h, TD_SLIDE1, 0, 5)

	// A composition that began after the request was queued keeps its
	// preedit: the request is refused when it applies.
	testing.expect(t, td_callback(&h, proc(h: ^Host, a: ^TD_App) -> bool { return request_text_focus(TD_FIND) }))
	scope := focus_restore_enter(true)
	testing.expect(t, request_text_selection(TD_SLIDE1, 0, 1))
	focus_restore_leave(scope, true)
	testing.expect_value(t, dagda.begin_composition(&h.text_edit.session, "か", 0, 1), dagda.Edit_Error.None)
	_ = host_rebuild_frame(&h)
	testing.expect(t, dagda.is_composing(&h.text_edit.session) && h.text_edit.active_id == TD_FIND)
	_ = dagda.cancel_composition(&h.text_edit.session)

	// Queue-time refusals that do not depend on the frame stay immediate.
	testing.expect(t, !td_callback(&h, proc(h: ^Host, a: ^TD_App) -> bool { return request_text_selection(TD_DIALOG, 0, 1) }), "not an editable field")
}
