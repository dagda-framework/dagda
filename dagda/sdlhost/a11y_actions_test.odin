#+test
package sdlhost

import "core:strings"
import "core:testing"
import "dagda:dagda"

@(private = "file")
Actions_Test_App :: struct {
	elements: [3]dagda.Canvas_Element,
	editable: [2]dagda.Object_Id,
	body:     string,
	title:    string,
	commits:  int,
	presses:  int,
}

@(private = "file")
actions_test_canvas :: proc(d: rawptr) -> dagda.Canvas {
	ap := (^Actions_Test_App)(d)
	ap.elements = {
		{info = {id = 2, role = "canvas.body"}, kind = .Label, text = ap.body, bounds = {20, 20, 200, 30}},
		{info = {id = 3, role = "canvas.title"}, kind = .Label, text = ap.title, bounds = {20, 60, 200, 30}},
		{info = {id = 4, role = "canvas.submit"}, kind = .Button, text = "Submit", bounds = {20, 100, 90, 30}},
	}
	return {size = {300, 160}, elements = ap.elements[:]}
}

@(private = "file")
actions_test_commit :: proc(d: rawptr, id: dagda.Object_Id, text: string) -> bool {
	ap := (^Actions_Test_App)(d)
	ap.commits += 1
	target := id == 2 ? &ap.body : &ap.title
	delete(target^)
	target^ = strings.clone(text)
	return true
}

@(private = "file")
actions_test_handle :: proc(d: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	ap := (^Actions_Test_App)(d)
	if id == 4 && action == .Activate {
		ap.presses += 1
		return true
	}
	return false
}

@(private = "file")
Preedit_Snapshot :: struct {
	composing:      bool,
	preedit:        string,
	preedit_start:  int,
	preedit_length: int,
	anchor, caret:  int,
	active_id:      dagda.Object_Id,
	committed:      string,
	commits:        int,
}

@(private = "file")
preedit_snapshot :: proc(h: ^Host, a: ^Actions_Test_App) -> Preedit_Snapshot {
	s := &h.text_edit.session
	return {
		composing = s.composing, preedit = s.preedit, preedit_start = s.preedit_start, preedit_length = s.preedit_length,
		anchor = s.anchor, caret = s.caret, active_id = h.text_edit.active_id, committed = a.body, commits = a.commits,
	}
}

// An assistive technology must not replace or reselect the text of the field
// that holds a live IME preedit (as the Linux AT-SPI adapter refuses): the
// preedit, its range, the caret and the committed text stay exactly as they
// were, and on_commit is not called. Activation still works, and once the
// composition ends the same writes apply normally.
@(test)
test_a11y_actions_preserve_live_preedit :: proc(t: ^testing.T) {
	a: Actions_Test_App
	a.body = strings.clone("Hello")
	a.title = strings.clone("Draft")
	a.editable = {2, 3}
	h: Host
	h.viewport = {300, 160}
	h.app = {
		user_data             = &a,
		canvas                = actions_test_canvas,
		handle                = actions_test_handle,
		text_edit             = {enabled = true, on_commit = actions_test_commit},
		editable_text_targets = a.editable[:],
	}
	defer {
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.driver_frame)
		delete(h.driver_menu_checks)
		dagda.frame_destroy(&h.frame)
		delete(a.body)
		delete(a.title)
	}
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, a11y_action_focus(&h, 2))
	dagda.set_caret(&h.text_edit.session, a.body, 5)
	testing.expect_value(t, dagda.begin_composition(&h.text_edit.session, "かな", 5, 0), dagda.Edit_Error.None)
	testing.expect(t, a11y_field_is_composing(&h, 2))
	testing.expect(t, !a11y_field_is_composing(&h, 3)) // only the active field

	before := preedit_snapshot(&h, &a)
	testing.expect(t, !a11y_action_replace(&h, 2, 0, 5, "Replaced"))  // AXValue
	testing.expect(t, !a11y_action_replace(&h, 2, 5, 5, "!"))         // AXSelectedText at the caret
	testing.expect(t, !a11y_action_select(&h, 2, 0, 2))               // AXSelectedTextRange
	testing.expect_value(t, preedit_snapshot(&h, &a), before)
	testing.expect_value(t, h.text_edit.session.preedit, "かな")

	// Activation is not a text write: it dispatches once and the preedit
	// survives the rebuild.
	testing.expect(t, a11y_action_activate(&h, 4))
	testing.expect_value(t, a.presses, 1)
	testing.expect_value(t, preedit_snapshot(&h, &a), before)

	// The composition ends: ordinary writes work again.
	testing.expect_value(t, dagda.begin_composition(&h.text_edit.session, "", 0, 0), dagda.Edit_Error.None)
	testing.expect(t, !a11y_field_is_composing(&h, 2))
	testing.expect(t, a11y_action_replace(&h, 2, 0, 5, "Hi"))
	testing.expect_value(t, a.body, "Hi")
	testing.expect_value(t, a.commits, 1)
	testing.expect(t, a11y_action_select(&h, 2, 0, 1))
	lo, hi := dagda.selection_bounds(&h.text_edit.session)
	testing.expect(t, lo == 0 && hi == 1)
}
