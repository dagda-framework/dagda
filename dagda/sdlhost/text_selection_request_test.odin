#+test
package sdlhost

import "core:encoding/json"
import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/driver"

// #290: request_text_selection, save_text_focus / restore_text_snapshot
// across a find field, scroll restoration, revision-sensitive clamping,
// refusals, notifications and the text-select / text-selection driver ops.

@(private = "file") TS_DOC :: dagda.Object_Id(10)   // multiline, scrolls
@(private = "file") TS_FIND :: dagda.Object_Id(20)  // the find bar's field
@(private = "file") TS_LABEL :: dagda.Object_Id(30) // passive
@(private = "file") TS_GHOST :: dagda.Object_Id(77) // never in the frame

@(private = "file")
TS_App :: struct {
	doc:        string,
	doc_buf:    [4096]u8,
	find:       string,
	find_buf:   [64]u8,
	version:    u64,
	elements:   [3]dagda.Canvas_Element,
	editable:   [2]dagda.Object_Id,
	multi:      [1]dagda.Object_Id,
	selections: [dynamic]Text_Selection,
}

@(private = "file")
ts_canvas :: proc(data: rawptr) -> dagda.Canvas {
	a := (^TS_App)(data)
	a.elements = {
		{info = {id = TS_DOC, role = "doc"}, kind = .Label, text = a.doc, bounds = {10, 10, 300, 80}},
		{info = {id = TS_FIND, role = "find"}, kind = .Label, text = a.find, bounds = {10, 100, 200, 30}},
		{info = {id = TS_LABEL, role = "label"}, kind = .Label, text = "Find", bounds = {220, 100, 60, 30}},
	}
	return {size = {400, 200}, elements = a.elements[:]}
}

@(private = "file")
ts_setup :: proc(t: ^testing.T, a: ^TS_App, h: ^Host) -> bool {
	b := strings.builder_from_bytes(a.doc_buf[:])
	for i in 0 ..< 20 {
		strings.write_string(&b, i == 0 ? "Café 👨‍👩‍👧 plan" : "\nline of the plan")
	}
	a.doc = strings.to_string(b)
	a.find = string(a.find_buf[:copy(a.find_buf[:], "plan")])
	a.version = 1
	a.editable = {TS_DOC, TS_FIND}
	a.multi = {TS_DOC}
	h.viewport = {400, 200}
	h.app = App{
		user_data              = a,
		canvas                 = ts_canvas,
		text_edit              = {enabled = true, on_commit = proc(data: rawptr, id: dagda.Object_Id, text: string) -> bool { return true }},
		editable_text_targets  = a.editable[:],
		multiline_text_targets = a.multi[:],
		text_version_of = proc(data: rawptr, id: dagda.Object_Id) -> (u64, bool) {
			return (^TS_App)(data).version, id == TS_DOC
		},
		on_text_selection = proc(data: rawptr, sel: Text_Selection) -> bool {
			append(&(^TS_App)(data).selections, sel)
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
ts_teardown :: proc(a: ^TS_App, h: ^Host) {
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

// ts_callback runs body as a host-thread callback that asks for a rebuild,
// then rebuilds and runs the observers, as the run loop does.
@(private = "file")
ts_callback :: proc(h: ^Host, body: proc(h: ^Host) -> bool) -> bool {
	scope := focus_restore_enter(true)
	ok := body(h)
	focus_restore_leave(scope, true)
	_ = host_rebuild_frame(h)
	_ = host_sync_text_selection(h)
	return ok
}

@(private = "file")
ts_sel :: proc(h: ^Host) -> (id: dagda.Object_Id, anchor, caret: int) {
	s := host_text_selection(h)
	return s.id, s.anchor, s.caret
}

@(test)
test_text_selection_direction_and_graphemes :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: TS_App
	h: Host
	defer ts_teardown(&a, &h)
	if !ts_setup(t, &a, &h) {
		return
	}
	// "Café" is 6 bytes; e + U+0301 (bytes 3..6) is one grapheme. The
	// family emoji starts at byte 7 and is 18 bytes long.
	testing.expect(t, ts_callback(&h, proc(h: ^Host) -> bool { return request_text_selection(TS_DOC, 0, 4) }))
	id, anchor, caret := ts_sel(&h)
	testing.expect(t, id == TS_DOC && anchor == 0 && caret == 6, "the forward end rounds up to the whole é")
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == TS_DOC)
	testing.expect(t, len(a.selections) > 0 && a.selections[len(a.selections) - 1] == Text_Selection{active = true, id = TS_DOC, anchor = 0, caret = 6})

	// Backward, both ends inside graphemes: the direction is kept and the
	// selection grows outward.
	testing.expect(t, ts_callback(&h, proc(h: ^Host) -> bool { return request_text_selection(TS_DOC, 10, 4) }))
	id, anchor, caret = ts_sel(&h)
	testing.expect_value(t, anchor, 25)
	testing.expect_value(t, caret, 3)
	// Collapsed inside a grapheme rounds down; past the end clamps.
	testing.expect(t, ts_callback(&h, proc(h: ^Host) -> bool { return request_text_selection(TS_DOC, 9, 9) }))
	_, anchor, caret = ts_sel(&h)
	testing.expect(t, anchor == 7 && caret == 7)
	testing.expect(t, ts_callback(&h, proc(h: ^Host) -> bool { return request_text_selection(TS_DOC, 1 << 20, -5) }))
	_, anchor, caret = ts_sel(&h)
	testing.expect(t, anchor == len(a.doc) && caret == 0)
}

@(private = "file")
ts_snapshot: Text_Focus_Snapshot

@(test)
test_text_selection_find_bar_round_trip :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: TS_App
	h: Host
	defer ts_teardown(&a, &h)
	if !ts_setup(t, &a, &h) {
		return
	}
	// The person selects backward near the end: the field scrolls down.
	end := len(a.doc)
	ts_end = end
	testing.expect(t, ts_callback(&h, proc(h: ^Host) -> bool { return request_text_selection(TS_DOC, ts_end, ts_end - 4) }))
	scrolled := h.text_edit.scroll_offsets[TS_DOC]
	testing.expect(t, scrolled[1] > 0, "the caret near the end scrolled the field")

	// Primary+F: save, then the find field takes text focus.
	testing.expect(t, ts_callback(&h, proc(h: ^Host) -> bool {
		snap, ok := save_text_focus()
		ts_snapshot = snap
		return ok && request_text_focus(TS_FIND)
	}))
	testing.expect(t, ts_snapshot.id == TS_DOC && ts_snapshot.anchor == end && ts_snapshot.caret == end - 4)
	testing.expect_value(t, ts_snapshot.scroll, scrolled)
	testing.expect(t, h.text_edit.active_id == TS_FIND)
	// restore_text_focus cannot bring it back: another field took focus.
	testing.expect(t, !ts_callback(&h, proc(h: ^Host) -> bool { return restore_text_focus(TS_DOC) }))

	// Find next: the first "plan" is selected in the document, at the top.
	testing.expect(t, ts_callback(&h, proc(h: ^Host) -> bool { return request_text_selection(TS_DOC, 26, 30) }))
	id, anchor, caret := ts_sel(&h)
	testing.expect(t, id == TS_DOC && anchor == 26 && caret == 30)
	testing.expect_value(t, h.text_edit.scroll_offsets[TS_DOC][1], 0)
	// Back to the find field, then close the bar: everything comes back.
	testing.expect(t, ts_callback(&h, proc(h: ^Host) -> bool { return request_text_focus(TS_FIND) }))
	clear(&a.selections)
	testing.expect(t, ts_callback(&h, proc(h: ^Host) -> bool { return restore_text_snapshot(ts_snapshot) }))
	id, anchor, caret = ts_sel(&h)
	testing.expect(t, id == TS_DOC && anchor == end && caret == end - 4, "the backward selection is back")
	testing.expect_value(t, h.text_edit.scroll_offsets[TS_DOC], scrolled)
	testing.expect(t, len(a.selections) == 1 && a.selections[0] == Text_Selection{active = true, id = TS_DOC, anchor = end, caret = end - 4})

	// Replace shortened the text: a new revision, so the offsets clamp to
	// the new text and the caret is scrolled into view.
	a.doc = a.doc[:end - 10]
	a.version = 2
	_ = host_rebuild_frame(&h)
	testing.expect(t, ts_callback(&h, proc(h: ^Host) -> bool { return restore_text_snapshot(ts_snapshot) }))
	_, anchor, caret = ts_sel(&h)
	testing.expect(t, anchor == end - 10 && caret == end - 10, "both ends clamp to the shorter text")
}

@(private = "file")
ts_end: int

@(test)
test_text_selection_refusals :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: TS_App
	h: Host
	defer ts_teardown(&a, &h)
	if !ts_setup(t, &a, &h) {
		return
	}
	testing.expect(t, ts_callback(&h, proc(h: ^Host) -> bool { return request_text_selection(TS_DOC, 0, 2) }))
	for id in ([?]dagda.Object_Id{TS_LABEL, TS_GHOST}) {
		ts_target = id
		testing.expect(t, !ts_callback(&h, proc(h: ^Host) -> bool { return request_text_selection(ts_target, 0, 1) }))
	}
	_, anchor, caret := ts_sel(&h)
	testing.expect(t, anchor == 0 && caret == 2)
	// Outside a callback.
	callback_host = nil
	testing.expect(t, !request_text_selection(TS_DOC, 1, 1))
	testing.expect(t, !restore_text_snapshot({id = TS_DOC}))
	callback_host = &h
	// A composition in the find field refuses a selection in the document
	// and keeps the preedit; save_text_focus refuses too.
	testing.expect(t, ts_callback(&h, proc(h: ^Host) -> bool { return request_text_focus(TS_FIND) }))
	testing.expect_value(t, dagda.begin_composition(&h.text_edit.session, "かな", 0, 2), dagda.Edit_Error.None)
	testing.expect(t, !ts_callback(&h, proc(h: ^Host) -> bool { return request_text_selection(TS_DOC, 0, 1) }))
	testing.expect(t, !ts_callback(&h, proc(h: ^Host) -> bool { _, ok := save_text_focus(); return ok }))
	testing.expect(t, dagda.is_composing(&h.text_edit.session) && h.text_edit.active_id == TS_FIND)
	_ = dagda.cancel_composition(&h.text_edit.session)
	// A request dropped because its callback asked for no rebuild.
	scope := focus_restore_enter(true)
	testing.expect(t, request_text_selection(TS_DOC, 3, 3))
	focus_restore_leave(scope, false)
	_ = host_rebuild_frame(&h)
	testing.expect_value(t, h.text_edit.active_id, TS_FIND)
}

@(private = "file")
ts_target: dagda.Object_Id

@(test)
test_text_selection_driver_ops :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: TS_App
	h: Host
	defer ts_teardown(&a, &h)
	if !ts_setup(t, &a, &h) {
		return
	}
	op :: proc(h: ^Host, line: string) -> (reply: json.Object, applied: bool, value: json.Value) {
		req, ok := driver.parse_request(line)
		if !ok {
			return nil, false, nil
		}
		defer driver.request_destroy(&req)
		text: string
		text, applied = host_text_selection_op(h, h.frame, req)
		defer delete(text)
		if applied {
			_ = host_rebuild_frame(h)
			_ = host_sync_text_selection(h)
		}
		value, _ = json.parse_string(text)
		reply, _ = value.(json.Object)
		return
	}
	reply, applied, v := op(&h, `{"op":"text-selection"}`)
	testing.expect(t, !applied && reply["active"].(json.Boolean) == false)
	json.destroy_value(v)
	reply, applied, v = op(&h, `{"op":"text-select","id":10,"anchor":10,"caret":4}`)
	testing.expect(t, applied && reply["active"].(json.Boolean) == true)
	testing.expect(t, reply["anchor"].(json.Float) == 25 && reply["caret"].(json.Float) == 3)
	json.destroy_value(v)
	testing.expect(t, len(a.selections) == 1, "on_text_selection heard the driver's selection")
	reply, applied, v = op(&h, `{"op":"text-selection"}`)
	testing.expect(t, reply["id"].(json.Float) == 10 && reply["caret"].(json.Float) == 3)
	json.destroy_value(v)
	for c in ([?]struct{line: string, reason: string}{
		{`{"op":"text-select","id":30,"anchor":0,"caret":1}`, "not_editable"},
		{`{"op":"text-select","id":77,"anchor":0,"caret":1}`, "not_editable"},
	}) {
		reply, applied, v = op(&h, c.line)
		testing.expect(t, !applied && reply["ok"].(json.Boolean) == false)
		testing.expect_value(t, reply["reason"].(json.String), c.reason)
		json.destroy_value(v)
	}
	reply, applied, v = op(&h, `{"op":"text-select","id":10,"anchor":-1,"caret":1}`)
	testing.expect_value(t, reply["error"].(json.String), "Malformed_Request")
	json.destroy_value(v)
	_ = dagda.begin_composition(&h.text_edit.session, "か", 0, 1)
	reply, applied, v = op(&h, `{"op":"text-select","id":10,"anchor":0,"caret":1}`)
	testing.expect_value(t, reply["reason"].(json.String), "composing")
	json.destroy_value(v)
	_ = dagda.cancel_composition(&h.text_edit.session)
}
