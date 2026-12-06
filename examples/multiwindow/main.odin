package main

import "core:fmt"
import "core:os"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/driver"
import "dagda:dagda/sdlhost"

// Two-document multi-window example for issue #180.
// Both windows reuse the same per-window Object_Ids (1, 2, 3, 10, 11) to
// demonstrate per-window Object_Id scoping, independent focus/caret/undo/Save,
// shared menu bar inheritance, and driver edits targeting the inactive window.

ID_BODY       :: dagda.Object_Id(1)
ID_SAVE       :: dagda.Object_Id(2)
ID_STATUS     :: dagda.Object_Id(3)
ID_MENU_SAVE  :: dagda.Object_Id(10)
ID_MENU_CLOSE :: dagda.Object_Id(11)

Doc_State :: struct {
	name:       string,
	window_id:  sdlhost.Window_Id,
	body:       string,
	undo_stack: [dynamic]string,
	revision:   dagda.Revision,
	saves:      int,
	status_buf: [128]u8,
	elements:   [3]dagda.Canvas_Element,
	editable:   [1]dagda.Object_Id,
	edit_decls: [1]dagda.Advertised_Edit,
}

doc_destroy :: proc(d: ^Doc_State) {
	delete(d.body)
	for prev in d.undo_stack {
		delete(prev)
	}
	delete(d.undo_stack)
}

doc_set_body :: proc(d: ^Doc_State, new_text: string) {
	append(&d.undo_stack, strings.clone(d.body))
	delete(d.body)
	d.body = strings.clone(new_text)
	d.revision += 1
}

doc_build_canvas :: proc(ud: rawptr) -> dagda.Canvas {
	d := (^Doc_State)(ud)
	status := fmt.bprintf(d.status_buf[:], "%s saved=%d rev=%d", d.name, d.saves, d.revision)
	d.elements = {
		{
			info   = {id = ID_BODY, role = "doc.body"},
			kind   = .Label,
			bounds = {x = 20, y = 48, width = 440, height = 40},
			text   = d.body,
		},
		{
			info   = {id = ID_SAVE, role = "doc.save"},
			kind   = .Button,
			bounds = {x = 20, y = 104, width = 100, height = 36},
			text   = "Save",
		},
		{
			info   = {id = ID_STATUS, role = "doc.status"},
			kind   = .Label,
			bounds = {x = 136, y = 104, width = 324, height = 36},
			text   = status,
		},
	}
	return {
		size     = {width = 480, height = 180},
		elements = d.elements[:],
	}
}

doc_on_commit :: proc(ud: rawptr, id: dagda.Object_Id, text: string) -> bool {
	if id != ID_BODY {
		return false
	}
	d := (^Doc_State)(ud)
	doc_set_body(d, text)
	fmt.printf("EDIT window=%d doc=%s rev=%d text=%s\n", d.window_id, d.name, d.revision, d.body)
	_ = os.flush(os.stdout)
	return true
}

doc_on_undo :: proc(ud: rawptr) -> bool {
	d := (^Doc_State)(ud)
	if len(d.undo_stack) == 0 {
		return false
	}
	prev := pop(&d.undo_stack)
	delete(d.body)
	d.body = prev
	d.revision += 1
	fmt.printf("UNDO window=%d doc=%s rev=%d text=%s\n", d.window_id, d.name, d.revision, d.body)
	_ = os.flush(os.stdout)
	return true
}

doc_on_text_undo :: proc(ud: rawptr, id: dagda.Object_Id) -> bool {
	if id != ID_BODY {
		return false
	}
	return doc_on_undo(ud)
}

doc_handle :: proc(ud: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	if action != .Activate {
		return false
	}
	d := (^Doc_State)(ud)
	switch id {
	case ID_SAVE, ID_MENU_SAVE:
		d.saves += 1
		fmt.printf("SAVE window=%d doc=%s saves=%d text=%s\n", d.window_id, d.name, d.saves, d.body)
		_ = os.flush(os.stdout)
		return true
	case ID_MENU_CLOSE:
		if sess := sdlhost.current_window_session(); sess != nil {
			return sdlhost.close_window(sess, d.window_id)
		}
		return false
	}
	return false
}

doc_revision_of :: proc(ud: rawptr, id: dagda.Object_Id) -> (dagda.Revision, bool) {
	if id != ID_BODY {
		return 0, false
	}
	d := (^Doc_State)(ud)
	return d.revision, true
}

doc_edit_handler :: proc(
	ud: rawptr,
	target: dagda.Action_Target,
	edit: string,
	arg: dagda.Edit_Argument,
) -> dagda.Edit_Result {
	d := (^Doc_State)(ud)
	if target.id != ID_BODY || edit != "set_body" {
		return .Unknown_Edit
	}
	if target.base_revision != d.revision {
		return .Stale_Revision
	}
	if arg.kind != .Text {
		return .Wrong_Argument
	}
	doc_set_body(d, arg.text)
	fmt.printf("DRIVER_COMMIT window=%d doc=%s rev=%d text=%s\n", d.window_id, d.name, d.revision, d.body)
	_ = os.flush(os.stdout)
	return .Applied
}

App_Context :: struct {
	doc_a: Doc_State,
	doc_b: Doc_State,
}

make_doc_app :: proc(d: ^Doc_State, title: string) -> sdlhost.App {
	d.editable = {ID_BODY}
	d.edit_decls = {{object_id = ID_BODY, edit = "set_body", argument = .Text}}
	return sdlhost.App{
		title                 = title,
		width                 = 480,
		height                = 180,
		user_data             = d,
		canvas                = doc_build_canvas,
		handle                = doc_handle,
		on_undo               = doc_on_undo,
		text_edit             = {enabled = true, on_commit = doc_on_commit, on_undo = doc_on_text_undo},
		editable_text_targets = d.editable[:],
		edits                 = {
			user_data   = d,
			edits       = d.edit_decls[:],
			revision_of = doc_revision_of,
			handler     = doc_edit_handler,
		},
	}
}

main :: proc() {
	policy := sdlhost.Last_Window_Policy.Platform_Default
	filtered := make([dynamic]string, 0, len(os.args))
	for arg in os.args[1:] {
		if arg == "--last-window-policy=platform" {
			policy = .Platform_Default
		} else if arg == "--last-window-policy=quit" {
			policy = .Quit
		} else if arg == "--last-window-policy=keep" {
			policy = .Keep_Running
		} else {
			append(&filtered, arg)
		}
	}

	opts, ok := sdlhost.parse_cli_args(filtered[:])
	delete(filtered)
	if !ok {
		fmt.eprintln("usage: multiwindow [--last-window-policy=platform|quit|keep] [--socket PATH] [--control-stdin]")
		os.exit(2)
	}

	ctx: App_Context
	ctx.doc_a.name = "DocA"
	ctx.doc_a.body = strings.clone("Doc A initial")
	ctx.doc_b.name = "DocB"
	ctx.doc_b.body = strings.clone("Doc B initial")

	shared_items := [2]sdlhost.Menu_Item{
		{info = {id = ID_MENU_SAVE, role = "menu.file.save"}, text = "Save", enabled = true},
		{info = {id = ID_MENU_CLOSE, role = "menu.file.close"}, text = "Close Window", enabled = true},
	}
	shared_menus := [1]sdlhost.Menu{
		{text = "File", items = shared_items[:]},
	}
	shared_shortcuts := [1]sdlhost.Menu_Shortcut{
		{item_id = ID_MENU_SAVE, shortcut = .Save},
	}

	mapp := sdlhost.Multi_App{
		user_data          = &ctx,
		shared_menus       = shared_menus[:],
		shared_shortcuts   = shared_shortcuts[:],
		last_window_policy = policy,
		on_start           = proc(ud: rawptr, sess: ^sdlhost.Window_Session) -> bool {
			c := (^App_Context)(ud)
			id_a, _, ok_a := sdlhost.open_window(sess, make_doc_app(&c.doc_a, "Document A"))
			if !ok_a {
				return false
			}
			c.doc_a.window_id = id_a
			id_b, _, ok_b := sdlhost.open_window(sess, make_doc_app(&c.doc_b, "Document B"))
			if !ok_b {
				return false
			}
			c.doc_b.window_id = id_b
			fmt.printf("READY win_a=%d win_b=%d\n", id_a, id_b)
			_ = os.flush(os.stdout)
			return true
		},
		on_window_closed   = proc(ud: rawptr, wid: sdlhost.Window_Id, remaining: int) {
			_ = ud
			fmt.printf("CLOSED window=%d remaining=%d\n", wid, remaining)
			_ = os.flush(os.stdout)
		},
	}

	code := sdlhost.run_multi(mapp, opts)
	doc_destroy(&ctx.doc_a)
	doc_destroy(&ctx.doc_b)
	os.exit(code)
}
