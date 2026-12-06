package sdlhost

import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

@(test)
test_multi_effective_last_window_policy :: proc(t: ^testing.T) {
	testing.expect_value(t, multi_effective_last_window_policy(.Platform_Default, .Linux), Last_Window_Policy.Quit)
	testing.expect_value(t, multi_effective_last_window_policy(.Platform_Default, .Windows), Last_Window_Policy.Quit)
	testing.expect_value(t, multi_effective_last_window_policy(.Platform_Default, .Darwin), Last_Window_Policy.Keep_Running)

	// Explicit overrides work identically on every platform (e.g. macOS opt-out).
	testing.expect_value(t, multi_effective_last_window_policy(.Quit, .Darwin), Last_Window_Policy.Quit)
	testing.expect_value(t, multi_effective_last_window_policy(.Keep_Running, .Linux), Last_Window_Policy.Keep_Running)
	testing.expect_value(t, multi_effective_last_window_policy(.Keep_Running, .Windows), Last_Window_Policy.Keep_Running)
}

@(test)
test_multi_open_close_focus_and_shared_menus :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		return
	}
	defer sdl.Quit()

	Doc_Model :: struct {
		title:    string,
		body:     string,
		saves:    int,
		elements: [2]dagda.Canvas_Element,
		editable: [1]dagda.Object_Id,
		closed:   [4]Window_Id,
		closed_n: int,
	}

	build_doc :: proc(ud: rawptr) -> dagda.Canvas {
		d := (^Doc_Model)(ud)
		d.elements = {
			{info = {id = 1, role = "doc.body"}, kind = .Label, text = d.body, bounds = {16, 48, 300, 40}},
			{info = {id = 2, role = "doc.save"}, kind = .Button, text = "Save", bounds = {16, 100, 90, 32}},
		}
		return {size = {360, 180}, elements = d.elements[:]}
	}
	handle_doc :: proc(ud: rawptr, id: dagda.Object_Id, act: dagda.Action) -> bool {
		d := (^Doc_Model)(ud)
		if act == .Activate && (id == 2 || id == 10) {
			d.saves += 1
			return true
		}
		return false
	}

	shared_items := [1]Menu_Item{
		{info = {id = 10, role = "menu.file.save"}, text = "Save", enabled = true},
	}
	shared_menus := [1]Menu{
		{text = "File", items = shared_items[:]},
	}
	shared_shortcuts := [1]Menu_Shortcut{
		{item_id = 10, shortcut = .Save},
	}

	doc_a := Doc_Model{title = "Doc A", body = "Alpha", editable = {1}}
	doc_b := Doc_Model{title = "Doc B", body = "Beta", editable = {1}}

	sess: Window_Session
	sess.next_id = 1
	sess.running = true
	sess.app = {
		user_data          = &doc_a,
		shared_menus       = shared_menus[:],
		shared_shortcuts   = shared_shortcuts[:],
		last_window_policy = .Keep_Running,
		on_window_closed   = proc(ud: rawptr, wid: Window_Id, remaining: int) {
			_ = remaining
			d := (^Doc_Model)(ud)
			if d.closed_n < len(d.closed) {
				d.closed[d.closed_n] = wid
				d.closed_n += 1
			}
		},
	}
	defer {
		for i := len(sess.windows) - 1; i >= 0; i -= 1 {
			multi_window_destroy(sess.windows[i])
		}
		delete(sess.windows)
	}

	// Open two windows sharing the app-level menu bar.
	id_a, rh_a, ok_a := open_window(&sess, {
		title                 = "Doc A",
		width                 = 360,
		height                = 180,
		user_data             = &doc_a,
		canvas                = build_doc,
		handle                = handle_doc,
		text_edit             = {enabled = true},
		editable_text_targets = doc_a.editable[:],
	})
	testing.expect(t, ok_a)
	testing.expect_value(t, id_a, Window_Id(1))
	testing.expect(t, rh_a.id != 0)

	id_b, rh_b, ok_b := open_window(&sess, {
		title                 = "Doc B",
		width                 = 360,
		height                = 180,
		user_data             = &doc_b,
		canvas                = build_doc,
		handle                = handle_doc,
		text_edit             = {enabled = true},
		editable_text_targets = doc_b.editable[:],
	})
	testing.expect(t, ok_b)
	testing.expect_value(t, id_b, Window_Id(2))
	testing.expect(t, rh_b.id != rh_a.id)
	testing.expect_value(t, window_count(&sess), 2)

	// Shared menu bar inherited by both windows.
	testing.expect_value(t, len(sess.windows[0].host.app.menus), 1)
	testing.expect_value(t, len(sess.windows[1].host.app.menus), 1)

	// Focus Doc A's text field and place caret at byte 5.
	testing.expect(t, text_edit_focus_id(&sess.windows[0].host.text_edit, nil, &sess.windows[0].host.font, sess.windows[0].host.frame, sess.windows[0].host.app.text_edit, 1, doc_a.editable[:]))
	sess.windows[0].host.text_edit.session.anchor = 2
	sess.windows[0].host.text_edit.session.caret = 5

	// Route a driver invoke to inactive window 2 (Doc B); active window 1's focus & caret stay untouched!
	srv: driver.Server
	testing.expect_value(t, driver.server_register_op(&srv, {name = "windows", access = .Read, ctx = &sess, handle = multi_op_windows}), driver.Host_Op_Error.None)
	r_wins, _, _, _ := driver.server_dispatch_line_routed(&srv, &sess, multi_window_resolve, `{"op":"windows"}`)
	defer delete(r_wins)
	testing.expect(t, strings.contains(r_wins, `"active_window":1`))
	testing.expect(t, strings.contains(r_wins, `"title":"Doc A"`))
	testing.expect(t, strings.contains(r_wins, `"title":"Doc B"`))

	r_inv, applied, _, _ := driver.server_dispatch_line_routed(&srv, &sess, multi_window_resolve, `{"op":"invoke","window":2,"id":2,"action":"activate"}`)
	defer delete(r_inv)
	testing.expect(t, applied)
	testing.expect_value(t, doc_a.saves, 0)
	testing.expect_value(t, doc_b.saves, 1)
	act_id, has_act := active_window(&sess)
	testing.expect(t, has_act && act_id == id_a)
	testing.expect(t, sess.windows[0].host.text_edit.focused)
	testing.expect_value(t, sess.windows[0].host.text_edit.session.anchor, 2)
	testing.expect_value(t, sess.windows[0].host.text_edit.session.caret, 5)

	// Close window 1 while window 2 stays alive: active window transfers to window 2.
	testing.expect(t, close_window(&sess, id_a))
	testing.expect_value(t, window_count(&sess), 1)
	testing.expect(t, !window_exists(&sess, id_a))
	testing.expect(t, window_exists(&sess, id_b))
	testing.expect(t, sess.running)
	act_id, has_act = active_window(&sess)
	testing.expect(t, has_act && act_id == id_b)
	testing.expect_value(t, doc_a.closed_n, 1)
	testing.expect_value(t, doc_a.closed[0], id_a)

	// Close window 2 under .Keep_Running: stays running with 0 windows.
	testing.expect(t, close_window(&sess, id_b))
	testing.expect_value(t, window_count(&sess), 0)
	testing.expect(t, sess.running)
	_, has_act = active_window(&sess)
	testing.expect(t, !has_act)

	// Under .Quit policy, closing the last window stops the session.
	sess.app.last_window_policy = .Quit
	id_c, _, ok_c := open_window(&sess, {
		title     = "Doc C",
		width     = 360,
		height    = 180,
		user_data = &doc_a,
		canvas    = build_doc,
	})
	testing.expect(t, ok_c && id_c == Window_Id(3))
	testing.expect(t, close_window(&sess, id_c))
	testing.expect(t, !sess.running)
}

@(test)
test_multi_reentrant_self_close_from_handle :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		return
	}
	defer sdl.Quit()

	Self_Close_Doc :: struct {
		body:     string,
		clicks:   int,
		elements: [2]dagda.Canvas_Element,
	}
	build_fn :: proc(ud: rawptr) -> dagda.Canvas {
		d := (^Self_Close_Doc)(ud)
		d.elements = {
			{info = {id = 1, role = "doc.body"}, kind = .Label, text = d.body, bounds = {10, 10, 200, 30}},
			{info = {id = 2, role = "doc.close_self"}, kind = .Button, text = "Close", bounds = {10, 50, 80, 30}},
		}
		return {size = {240, 120}, elements = d.elements[:]}
	}
	handle_fn :: proc(ud: rawptr, id: dagda.Object_Id, act: dagda.Action) -> bool {
		d := (^Self_Close_Doc)(ud)
		if act == .Activate && id == 2 {
			d.clicks += 1
			if s := current_window_session(); s != nil {
				_ = close_window(s, current_window_id())
			}
			return true
		}
		return false
	}

	d1 := Self_Close_Doc{body = "One"}
	d2 := Self_Close_Doc{body = "Two"}
	sess: Window_Session
	sess.next_id = 1
	sess.running = true
	sess.app.last_window_policy = .Quit
	prev_sess := active_window_session
	active_window_session = &sess
	defer {
		active_window_session = prev_sess
		for i := len(sess.windows) - 1; i >= 0; i -= 1 {
			multi_window_destroy(sess.windows[i])
		}
		delete(sess.windows)
	}

	id1, _, ok1 := open_window(&sess, {title = "One", width = 240, height = 120, user_data = &d1, canvas = build_fn, handle = handle_fn})
	id2, _, ok2 := open_window(&sess, {title = "Two", width = 240, height = 120, user_data = &d2, canvas = build_fn, handle = handle_fn})
	testing.expect(t, ok1 && ok2)

	// Invoke window 1's self-closing button through driver dispatch while dispatch_depth > 0.
	srv: driver.Server
	multi_dispatch_enter(&sess)
	r_close, applied, rb_ctx, rb_fn := driver.server_dispatch_line_routed(&srv, &sess, multi_window_resolve, `{"op":"invoke","window":1,"id":2,"action":"activate"}`)
	defer delete(r_close)
	testing.expect(t, applied)
	// Query semantics immediately reflect window 1 closing while slot destruction is deferred.
	testing.expect(t, !window_exists(&sess, id1))
	testing.expect_value(t, window_count(&sess), 1)
	if rb_fn != nil {
		testing.expect(t, rb_fn(rb_ctx))
	}
	multi_dispatch_leave(&sess)

	// Window 1 is cleanly destroyed; window 2 remains open, active, and inspectable.
	testing.expect_value(t, d1.clicks, 1)
	testing.expect_value(t, len(sess.windows), 1)
	testing.expect(t, window_exists(&sess, id2))
	act, has_act := active_window(&sess)
	testing.expect(t, has_act && act == id2)
	r_insp, _, _, _ := driver.server_dispatch_line_routed(&srv, &sess, multi_window_resolve, `{"op":"inspect","window":2,"role":"doc.body"}`)
	defer delete(r_insp)
	testing.expect(t, strings.contains(r_insp, `"text":"Two"`))
}
