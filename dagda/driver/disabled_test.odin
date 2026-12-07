#+test
package driver

import "core:testing"
import "dagda:dagda"

// #243: inspect marks a disabled button "disabled":true with no actions, and
// invoke refuses it with Unsupported_Action (as a disabled menu item or
// dropdown option) without reaching the handler. Enabled buttons omit the key.
@(test)
test_dispatch_disabled_button :: proc(t: ^testing.T) {
	calls := 0
	handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
		(^int)(user_data)^ += 1
		return true
	}
	elems := [2]dagda.Element{
		{info = {id = 1, role = "doc.undo"}, kind = .Button, text = "Undo", disabled = true},
		{info = {id = 2, role = "doc.redo"}, kind = .Button, text = "Redo"},
	}
	frame, ok := dagda.resolve({elements = elems[:]}, {width = 360, height = 180})
	testing.expect(t, ok)
	defer dagda.frame_destroy(&frame)

	off, _ := dispatch(frame, handle, &calls, `{"op":"inspect","role":"doc.undo"}`)
	defer delete(off)
	testing.expect_value(t, off, `{"ok":true,"elements":[{"id":1,"role":"doc.undo","kind":"button","text":"Undo","bounds":{"x":16,"y":16,"width":328,"height":40},"disabled":true,"actions":[]}]}`)
	on, _ := dispatch(frame, handle, &calls, `{"op":"inspect","role":"doc.redo"}`)
	defer delete(on)
	testing.expect_value(t, on, `{"ok":true,"elements":[{"id":2,"role":"doc.redo","kind":"button","text":"Redo","bounds":{"x":16,"y":64,"width":328,"height":40},"actions":["activate"]}]}`)

	refused, applied := dispatch(frame, handle, &calls, `{"op":"invoke","id":1,"action":"activate"}`)
	defer delete(refused)
	testing.expect_value(t, refused, `{"ok":false,"error":"Unsupported_Action"}`)
	testing.expect(t, !applied)
	testing.expect_value(t, calls, 0)
}
