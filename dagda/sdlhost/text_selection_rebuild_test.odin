#+test
package sdlhost

import "core:sync"
import "core:testing"
import "dagda:dagda"

// #306: request_text_selection and restore_text_snapshot made during a
// callback must be validated against the frame rebuilt after that
// callback, the same way request_text_focus is (focus_restore.odin
// checks at apply time against the rebuilt frame). They succeed if the
// field exists in the rebuilt frame. If it does not, they report failure
// through the existing result or a later notification. Composition, the
// modal trap and grapheme-boundary rules still apply at apply time.
//
// Today host_queue_text_snapshot in text_selection_request.odin calls
// host_text_select_check(h, snap.id) when the request is queued, against
// the pre-rebuild h.frame, so a field that only appears in the rebuild
// is refused with .Not_Found at queue time. Tests 1-3 and 5 therefore
// fail on the unfixed code; test 4 already passes.

@(private = "file") RB_PAGE_A :: dagda.Object_Id(10) // field on page A
@(private = "file") RB_PAGE_B :: dagda.Object_Id(20) // field on page B
@(private = "file") RB_NOTES :: dagda.Object_Id(30)  // notes pane, hidden at first
@(private = "file") RB_LABEL :: dagda.Object_Id(40)  // passive
@(private = "file") RB_GHOST :: dagda.Object_Id(77)  // editable, never in the frame

@(private = "file")
RB_App :: struct {
	page:       int, // 0 = page A, 1 = page B
	notes_open: bool,
	notes_buf:  [32]u8,
	notes:      string,
	elements:   [3]dagda.Canvas_Element,
	editable:   [4]dagda.Object_Id,
	selections: [dynamic]Text_Selection,
}

@(private = "file")
rb_canvas :: proc(data: rawptr) -> dagda.Canvas {
	a := (^RB_App)(data)
	n := 0
	add :: proc(a: ^RB_App, n: ^int, el: dagda.Canvas_Element) {
		a.elements[n^] = el
		n^ += 1
	}
	if a.page == 0 {
		add(a, &n, {info = {id = RB_PAGE_A, role = "page.a"}, kind = .Label, text = "Alpha notes here", bounds = {10, 10, 300, 30}})
	} else {
		add(a, &n, {info = {id = RB_PAGE_B, role = "page.b"}, kind = .Label, text = "Beta page text here", bounds = {10, 10, 300, 30}})
	}
	if a.notes_open {
		add(a, &n, {info = {id = RB_NOTES, role = "notes"}, kind = .Label, text = a.notes, bounds = {10, 50, 300, 30}})
	}
	add(a, &n, {info = {id = RB_LABEL, role = "label"}, kind = .Label, text = "Label", bounds = {10, 90, 100, 30}})
	return {size = {400, 200}, elements = a.elements[:n]}
}

@(private = "file")
rb_setup :: proc(t: ^testing.T, a: ^RB_App, h: ^Host) -> bool {
	// Decomposed é: 'e' (byte 3) + U+0301 (bytes 4..6) is one grapheme
	// spanning bytes 3..6, so "plan" starts at byte 7.
	copy(a.notes_buf[:], "Cafe\xcc\x81 plan here")
	a.notes = string(a.notes_buf[:len("Cafe\xcc\x81 plan here")])
	a.editable = {RB_PAGE_A, RB_PAGE_B, RB_NOTES, RB_GHOST}
	h.viewport = {400, 200}
	h.app = App{
		user_data             = a,
		canvas                = rb_canvas,
		text_edit             = {enabled = true, on_commit = proc(data: rawptr, id: dagda.Object_Id, text: string) -> bool { return true }},
		editable_text_targets = a.editable[:],
		on_text_selection = proc(data: rawptr, sel: Text_Selection) -> bool {
			append(&(^RB_App)(data).selections, sel)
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
rb_teardown :: proc(a: ^RB_App, h: ^Host) {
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

// rb_callback runs body as a host-thread callback that asks for a
// rebuild, then rebuilds and runs the observers, as the run loop does.
@(private = "file")
rb_callback :: proc(h: ^Host, body: proc(h: ^Host) -> bool) -> bool {
	scope := focus_restore_enter(true)
	ok := body(h)
	focus_restore_leave(scope, true)
	_ = host_rebuild_frame(h)
	_ = host_sync_text_selection(h)
	return ok
}

@(private = "file")
rb_sel :: proc(h: ^Host) -> (id: dagda.Object_Id, anchor, caret: int) {
	s := host_text_selection(h)
	return s.id, s.anchor, s.caret
}

@(private = "file")
rb_app :: proc(h: ^Host) -> ^RB_App {
	return (^RB_App)(h.app.user_data)
}

@(private = "file")
rb_snapshot: Text_Focus_Snapshot

@(private = "file")
rb_saved_ok: bool

// 1. A field newly shown in the same rebuild: a notes pane that opens
// when the callback runs. The selection must be queued against the
// pre-rebuild frame (which has no notes pane) and applied to the
// rebuilt frame, focusing the field with exactly the requested range.
@(test)
test_text_selection_rebuild_newly_shown_field :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: RB_App
	h: Host
	defer rb_teardown(&a, &h)
	if !rb_setup(t, &a, &h) {
		return
	}
	_, found := dagda.find(h.frame, RB_NOTES)
	testing.expect(t, !found, "the notes pane is not in the first frame")
	testing.expect(t, rb_callback(&h, proc(h: ^Host) -> bool {
		rb_app(h).notes_open = true
		return request_text_selection(RB_NOTES, 7, 11)
	}), "the request must be queued even though the field is not in the pre-rebuild frame")
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == RB_NOTES, "the notes field must be focused after the rebuild")
	id, anchor, caret := rb_sel(&h)
	testing.expect(t, id == RB_NOTES && anchor == 7 && caret == 11, "the selection must be exactly what was requested")
	testing.expect(t, len(a.selections) > 0 && a.selections[len(a.selections) - 1] == Text_Selection{active = true, id = RB_NOTES, anchor = 7, caret = 11})
}

// 2. A field on a newly selected page: the callback switches the page,
// so the old field disappears and the new one appears in the rebuild.
// The selection is requested on the new page's field.
@(test)
test_text_selection_rebuild_new_page_field :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: RB_App
	h: Host
	defer rb_teardown(&a, &h)
	if !rb_setup(t, &a, &h) {
		return
	}
	_, found_a := dagda.find(h.frame, RB_PAGE_A)
	_, found_b := dagda.find(h.frame, RB_PAGE_B)
	testing.expect(t, found_a && !found_b, "page A is shown first")
	testing.expect(t, rb_callback(&h, proc(h: ^Host) -> bool {
		rb_app(h).page = 1
		return request_text_selection(RB_PAGE_B, 1, 5)
	}), "the request must be queued even though the field is not in the pre-rebuild frame")
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == RB_PAGE_B, "the new page's field must be focused after the rebuild")
	id, anchor, caret := rb_sel(&h)
	testing.expect(t, id == RB_PAGE_B && anchor == 1 && caret == 5, "the selection must be exactly what was requested")
	testing.expect(t, len(a.selections) > 0 && a.selections[len(a.selections) - 1] == Text_Selection{active = true, id = RB_PAGE_B, anchor = 1, caret = 5})
}

// 3. Restoring a snapshot taken from a field that was on a different
// page, after switching back to that page in the same callback.
@(test)
test_text_snapshot_rebuild_restore_after_page_return :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: RB_App
	h: Host
	defer rb_teardown(&a, &h)
	if !rb_setup(t, &a, &h) {
		return
	}
	// Select on page A, then save the snapshot.
	testing.expect(t, rb_callback(&h, proc(h: ^Host) -> bool { return request_text_selection(RB_PAGE_A, 2, 6) }))
	testing.expect(t, rb_callback(&h, proc(h: ^Host) -> bool {
		snap, ok := save_text_focus()
		rb_snapshot = snap
		rb_saved_ok = ok
		return ok
	}))
	testing.expect(t, rb_saved_ok && rb_snapshot.id == RB_PAGE_A && rb_snapshot.anchor == 2 && rb_snapshot.caret == 6)
	// Switch to page B: page A's field leaves the frame.
	testing.expect(t, rb_callback(&h, proc(h: ^Host) -> bool {
		rb_app(h).page = 1
		return true
	}))
	testing.expect(t, !host_text_selection(&h).active, "no field has text focus on page B")
	// Switch back and restore in the same callback: at queue time the
	// frame is still page B, so the field is only in the rebuilt frame.
	testing.expect(t, rb_callback(&h, proc(h: ^Host) -> bool {
		rb_app(h).page = 0
		return restore_text_snapshot(rb_snapshot)
	}), "the restore must be queued even though the field is not in the pre-rebuild frame")
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == RB_PAGE_A, "the restored field must be focused after the rebuild")
	id, anchor, caret := rb_sel(&h)
	testing.expect(t, id == RB_PAGE_A && anchor == 2 && caret == 6, "the snapshot's selection must be restored exactly")
}

// 4. A field that does not exist after the rebuild either. The request
// must fail cleanly: no focus change, no crash, and a failure reported.
//
// Assumed failure form: the queue-time result may stay .Ok (the request
// is queued) and the failure is only observable later, because the
// queue can no longer know whether the rebuilt frame will contain the
// field. This test therefore asserts the observable outcome (focus and
// selection unchanged) and does not assert the queue-time return value,
// which may legitimately be true once validation moves to apply time.
@(test)
test_text_selection_rebuild_missing_field_fails_cleanly :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: RB_App
	h: Host
	defer rb_teardown(&a, &h)
	if !rb_setup(t, &a, &h) {
		return
	}
	testing.expect(t, rb_callback(&h, proc(h: ^Host) -> bool { return request_text_selection(RB_PAGE_A, 0, 2) }))
	id, anchor, caret := rb_sel(&h)
	testing.expect(t, id == RB_PAGE_A && anchor == 0 && caret == 2)
	// RB_GHOST is an editable target but never appears, before or after.
	_ = rb_callback(&h, proc(h: ^Host) -> bool { return request_text_selection(RB_GHOST, 0, 1) })
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == RB_PAGE_A, "focus must stay on the old field")
	id, anchor, caret = rb_sel(&h)
	testing.expect(t, id == RB_PAGE_A && anchor == 0 && caret == 2, "the existing selection must be unchanged")
}

// 5. A request into a field that appears in the rebuild, with a range
// that falls inside a grapheme (decomposed é: U+0065 U+0301, bytes
// 3..6). The grapheme-boundary rule is still enforced at apply time, so
// the forward end rounds up to the whole é, as in
// test_text_selection_direction_and_graphemes.
@(test)
test_text_selection_rebuild_grapheme_boundary_at_apply :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: RB_App
	h: Host
	defer rb_teardown(&a, &h)
	if !rb_setup(t, &a, &h) {
		return
	}
	testing.expect(t, rb_callback(&h, proc(h: ^Host) -> bool {
		rb_app(h).notes_open = true
		return request_text_selection(RB_NOTES, 0, 4)
	}), "the request must be queued even though the field is not in the pre-rebuild frame")
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == RB_NOTES, "the notes field must be focused after the rebuild")
	id, anchor, caret := rb_sel(&h)
	testing.expect(t, id == RB_NOTES && anchor == 0 && caret == 6, "the forward end must round up to the whole é at apply time")
}
