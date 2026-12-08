#+test
package sdlhost

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

@(private = "file")
test_multi_dispatch_driver :: proc(
	srv: ^driver.Server,
	sess: ^Window_Session,
	line: string,
) -> (
	reply: string,
	applied: bool,
	rebuild_ctx: rawptr,
	rebuild_frame: proc(ctx: rawptr) -> bool,
) {
	prev_host := dispatch_host
	prev_cb := callback_host
	prev_wid := active_dispatch_window_id
	defer {
		dispatch_host = prev_host
		callback_host = prev_cb
		active_dispatch_window_id = prev_wid
		sess.routed_slot = nil
	}
	return driver.server_dispatch_line_routed(srv, sess, multi_window_resolve, line)
}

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
	r_wins, _, _, _ := test_multi_dispatch_driver(&srv, &sess, `{"op":"windows"}`)
	defer delete(r_wins)
	testing.expect(t, strings.contains(r_wins, `"active_window":1`))
	testing.expect(t, strings.contains(r_wins, `"title":"Doc A"`))
	testing.expect(t, strings.contains(r_wins, `"title":"Doc B"`))

	r_inv, applied, _, _ := test_multi_dispatch_driver(&srv, &sess, `{"op":"invoke","window":2,"id":2,"action":"activate"}`)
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
	r_close, applied, rb_ctx, rb_fn := test_multi_dispatch_driver(&srv, &sess, `{"op":"invoke","window":1,"id":2,"action":"activate"}`)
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
	r_insp, _, _, _ := test_multi_dispatch_driver(&srv, &sess, `{"op":"inspect","window":2,"role":"doc.body"}`)
	defer delete(r_insp)
	testing.expect(t, strings.contains(r_insp, `"text":"Two"`))
}

@(test)
test_multi_on_ready_self_close :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		return
	}
	defer sdl.Quit()

	Ready_Self_Close :: struct {
		elements:    [1]dagda.Canvas_Element,
		ready_calls: int,
		ready_wid:   Window_Id,
		closed_wid:  Window_Id,
		closed_n:    int,
		published:   Rebuild_Handle,
	}
	build_fn :: proc(ud: rawptr) -> dagda.Canvas {
		d := (^Ready_Self_Close)(ud)
		d.elements = {
			{info = {id = 1, role = "doc.body"}, kind = .Label, text = "SelfClose", bounds = {10, 10, 180, 30}},
		}
		return {size = {240, 120}, elements = d.elements[:]}
	}
	on_ready_fn :: proc(ud: rawptr, handle: Rebuild_Handle) {
		_ = handle
		d := (^Ready_Self_Close)(ud)
		d.ready_calls += 1
		d.ready_wid = current_window_id()
		if s := current_window_session(); s != nil {
			_ = close_window(s, current_window_id())
		}
	}

	state: Ready_Self_Close
	sess: Window_Session
	sess.next_id = 1
	sess.running = true
	sess.app = {
		user_data          = &state,
		last_window_policy = .Keep_Running,
		on_window_closed   = proc(ud: rawptr, wid: Window_Id, remaining: int) {
			_ = remaining
			d := (^Ready_Self_Close)(ud)
			d.closed_wid = wid
			d.closed_n += 1
		},
	}
	prev_sess := active_window_session
	active_window_session = &sess
	defer {
		active_window_session = prev_sess
		for i := len(sess.windows) - 1; i >= 0; i -= 1 {
			multi_window_destroy(sess.windows[i])
		}
		delete(sess.windows)
	}

	// Call open_window at dispatch_depth == 0 (the same depth as Multi_App.on_start).
	// on_ready closes the window; multi_dispatch_leave frees slot before open_window returns.
	testing.expect_value(t, sess.dispatch_depth, 0)
	id, handle, ok := open_window(&sess, {
		title          = "Transient",
		width          = 240,
		height         = 120,
		user_data      = &state,
		canvas         = build_fn,
		on_ready       = on_ready_fn,
		rebuild_handle = &state.published,
	})
	testing.expect(t, !ok)
	testing.expect_value(t, id, Window_Id(0))
	testing.expect_value(t, handle.id, u64(0))
	testing.expect_value(t, handle.event_type, u32(0))
	testing.expect_value(t, state.published.id, u64(0))
	testing.expect_value(t, state.published.event_type, u32(0))
	testing.expect_value(t, state.ready_calls, 1)
	testing.expect_value(t, state.ready_wid, Window_Id(1))
	testing.expect_value(t, state.closed_n, 1)
	testing.expect_value(t, state.closed_wid, Window_Id(1))
	testing.expect_value(t, window_count(&sess), 0)
	testing.expect_value(t, len(sess.windows), 0)
}

@(test)
test_multi_on_ready_self_close_replacement_handle :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		return
	}
	defer sdl.Quit()

	Replace_State :: struct {
		elements:         [1]dagda.Canvas_Element,
		published:        Rebuild_Handle,
		old_handle:       Rebuild_Handle,
		replacement_id:   Window_Id,
		replacement_ok:   bool,
		replacement_builds: int,
	}
	build_fn :: proc(ud: rawptr) -> dagda.Canvas {
		d := (^Replace_State)(ud)
		if current_window_id() == d.replacement_id && d.replacement_id != 0 {
			d.replacement_builds += 1
		}
		d.elements = {
			{info = {id = 1, role = "doc.body"}, kind = .Label, text = "Replace", bounds = {10, 10, 180, 30}},
		}
		return {size = {240, 120}, elements = d.elements[:]}
	}
	on_ready_close :: proc(ud: rawptr, handle: Rebuild_Handle) {
		d := (^Replace_State)(ud)
		d.old_handle = handle
		if s := current_window_session(); s != nil {
			_ = close_window(s, current_window_id())
		}
	}

	state: Replace_State
	sess: Window_Session
	sess.next_id = 1
	sess.running = true
	sess.app = {
		user_data          = &state,
		last_window_policy = .Keep_Running,
		on_window_closed   = proc(ud: rawptr, wid: Window_Id, remaining: int) {
			_ = remaining
			d := (^Replace_State)(ud)
			if wid == 1 {
				if s := current_window_session(); s != nil {
					rid, _, rok := open_window(s, {
						title          = "Replacement",
						width          = 240,
						height         = 120,
						user_data      = d,
						canvas         = build_fn,
						rebuild_handle = &d.published,
					})
					d.replacement_id = rid
					d.replacement_ok = rok
				}
			}
		},
	}
	prev_sess := active_window_session
	active_window_session = &sess
	defer {
		active_window_session = prev_sess
		for i := len(sess.windows) - 1; i >= 0; i -= 1 {
			multi_window_destroy(sess.windows[i])
		}
		delete(sess.windows)
	}

	id, handle, ok := open_window(&sess, {
		title          = "Initial",
		width          = 240,
		height         = 120,
		user_data      = &state,
		canvas         = build_fn,
		on_ready       = on_ready_close,
		rebuild_handle = &state.published,
	})
	testing.expect(t, !ok)
	testing.expect_value(t, id, Window_Id(0))
	testing.expect_value(t, handle.id, u64(0))
	testing.expect(t, state.replacement_ok)
	testing.expect_value(t, state.replacement_id, Window_Id(2))
	testing.expect(t, state.published.id != 0)
	testing.expect(t, state.published.id != state.old_handle.id)
	testing.expect(t, window_exists(&sess, state.replacement_id))

	// request_rebuild on the replacement's preserved handle must succeed and rebuild it.
	builds_before := state.replacement_builds
	testing.expect_value(t, request_rebuild(state.published), Rebuild_Result.Posted)
	ev: sdl.Event
	for sdl.PollEvent(&ev) {
		multi_dispatch_sdl_event(&sess, &ev)
	}
	testing.expect(t, state.replacement_builds > builds_before)
}

@(test)
test_multi_hover_open_and_close_window :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		return
	}
	defer sdl.Quit()

	Hover_Doc :: struct {
		elements:            [1]dagda.Canvas_Element,
		hover_calls:         int,
		seen_wid:            Window_Id,
		pointer_shape_calls: int,
		close_self_on_hover: bool,
		open_child_on_hover: bool,
		child_doc:           ^Hover_Doc,
		opened_child_id:     Window_Id,
	}
	build_fn :: proc(ud: rawptr) -> dagda.Canvas {
		d := (^Hover_Doc)(ud)
		d.elements = {
			{info = {id = 1, role = "doc.body"}, kind = .Label, text = "Hover", bounds = {10, 10, 180, 30}},
		}
		return {size = {240, 120}, elements = d.elements[:]}
	}
	on_hover_fn :: proc(ud: rawptr, ev: Hover_Event) {
		_ = ev
		d := (^Hover_Doc)(ud)
		d.hover_calls += 1
		d.seen_wid = current_window_id()
		s := current_window_session()
		if s == nil {
			return
		}
		if d.open_child_on_hover && d.child_doc != nil {
			cid, _, ok := open_window(s, {
				title     = "Child",
				width     = 240,
				height    = 120,
				user_data = d.child_doc,
				canvas    = build_fn,
			})
			if ok {
				d.opened_child_id = cid
			}
		}
		if d.close_self_on_hover {
			_ = close_window(s, current_window_id())
		}
	}
	pointer_shape_fn :: proc(ud: rawptr, ev: Hover_Event) -> Pointer_Shape {
		_ = ev
		d := (^Hover_Doc)(ud)
		d.pointer_shape_calls += 1
		return .Default
	}

	child_doc: Hover_Doc
	doc_a := Hover_Doc{close_self_on_hover = true, open_child_on_hover = true, child_doc = &child_doc}
	doc_b: Hover_Doc

	sess: Window_Session
	sess.next_id = 1
	sess.running = true
	sess.app.last_window_policy = .Keep_Running
	prev_sess := active_window_session
	active_window_session = &sess
	defer {
		active_window_session = prev_sess
		for i := len(sess.windows) - 1; i >= 0; i -= 1 {
			multi_window_destroy(sess.windows[i])
		}
		delete(sess.windows)
	}

	id_a, _, ok_a := open_window(&sess, {
		title         = "A",
		width         = 240,
		height        = 120,
		user_data     = &doc_a,
		canvas        = build_fn,
		on_hover      = on_hover_fn,
		pointer_shape = pointer_shape_fn,
	})
	id_b, _, ok_b := open_window(&sess, {
		title         = "B",
		width         = 240,
		height        = 120,
		user_data     = &doc_b,
		canvas        = build_fn,
		on_hover      = on_hover_fn,
		pointer_shape = pointer_shape_fn,
	})
	testing.expect(t, ok_a && ok_b)

	// Queue pending hover on both A and B.
	sess.windows[0].host.hover.has_point = true
	sess.windows[0].host.hover.point = {20, 20}
	sess.windows[0].host.hover.pending = true
	sess.windows[1].host.hover.has_point = true
	sess.windows[1].host.hover.point = {20, 20}
	sess.windows[1].host.hover.pending = true

	multi_flush_hover(&sess)

	// A ran with its own Window_Id, opened Child, closed itself, and skipped pointer_shape after self-close.
	testing.expect_value(t, doc_a.hover_calls, 1)
	testing.expect_value(t, doc_a.seen_wid, id_a)
	testing.expect_value(t, doc_a.pointer_shape_calls, 0)
	testing.expect(t, doc_a.opened_child_id != 0)
	// B still ran with its own Window_Id and updated its cursor.
	testing.expect_value(t, doc_b.hover_calls, 1)
	testing.expect_value(t, doc_b.seen_wid, id_b)
	testing.expect_value(t, doc_b.pointer_shape_calls, 1)
	// A is destroyed; B and Child remain open.
	testing.expect(t, !window_exists(&sess, id_a))
	testing.expect(t, window_exists(&sess, id_b))
	testing.expect(t, window_exists(&sess, doc_a.opened_child_id))
	testing.expect_value(t, len(sess.windows), 2)
}

@(test)
test_multi_addressed_host_ops :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		return
	}
	defer sdl.Quit()

	Scroll_Doc :: struct {
		elements:  [10]dagda.Canvas_Element,
		child_ids: [10]dagda.Object_Id,
		scrolls:   [1]dagda.Scroll_Container,
	}
	build_scroll :: proc(ud: rawptr) -> dagda.Canvas {
		d := (^Scroll_Doc)(ud)
		for i in 0 ..< len(d.elements) {
			id := dagda.Object_Id(100 + i)
			d.elements[i] = {
				info   = {id = id, role = "list.row"},
				kind   = .Button,
				text   = "Row",
				bounds = {0, f32(i) * 40, 200, 36},
			}
			d.child_ids[i] = id
		}
		d.scrolls[0] = {
			id           = 1,
			role         = "list.scroll",
			viewport     = {10, 10, 200, 100},
			content_size = {200, 400},
			child_ids    = d.child_ids[:],
		}
		return {size = {240, 140}, elements = d.elements[:]}
	}

	d1, d2: Scroll_Doc
	sess: Window_Session
	sess.next_id = 1
	sess.running = true
	sess.app.last_window_policy = .Keep_Running
	prev_sess := active_window_session
	active_window_session = &sess
	defer {
		active_window_session = prev_sess
		for i := len(sess.windows) - 1; i >= 0; i -= 1 {
			multi_window_destroy(sess.windows[i])
		}
		delete(sess.windows)
	}

	testing.expect_value(t, multi_register_host_ops(&sess), driver.Host_Op_Error.None)
	id1, _, ok1 := open_window(&sess, {title = "First", width = 240, height = 140, user_data = &d1, canvas = build_scroll, scroll_containers = d1.scrolls[:]})
	id2, _, ok2 := open_window(&sess, {title = "Second", width = 240, height = 140, user_data = &d2, canvas = build_scroll, scroll_containers = d2.scrolls[:]})
	testing.expect(t, ok1 && ok2 && id1 == 1 && id2 == 2)

	// 1. Addressed "about" returns each window's own title.
	r_ab1, _, _, _ := test_multi_dispatch_driver(&sess.srv, &sess, `{"op":"about","window":1}`)
	defer delete(r_ab1)
	r_ab2, _, _, _ := test_multi_dispatch_driver(&sess.srv, &sess, `{"op":"about","window":2}`)
	defer delete(r_ab2)
	testing.expect(t, strings.contains(r_ab1, `"title":"First"`))
	testing.expect(t, strings.contains(r_ab2, `"title":"Second"`))

	// 2. Addressed "dialog-mode" and "dialog" affect only window 2.
	r_dm2, _, _, _ := test_multi_dispatch_driver(&sess.srv, &sess, `{"op":"dialog-mode","window":2,"automated":true}`)
	defer delete(r_dm2)
	testing.expect(t, strings.contains(r_dm2, `"automated":true`))
	r_dg1, _, _, _ := test_multi_dispatch_driver(&sess.srv, &sess, `{"op":"dialog","window":1}`)
	defer delete(r_dg1)
	r_dg2, _, _, _ := test_multi_dispatch_driver(&sess.srv, &sess, `{"op":"dialog","window":2}`)
	defer delete(r_dg2)
	testing.expect(t, strings.contains(r_dg1, `"automated":false`))
	testing.expect(t, strings.contains(r_dg2, `"automated":true`))

	// 3. Addressed "scroll-set" and "scroll" mutate window 2 only; window 1 stays at offset 0.
	r_ss2, applied_ss, rb_ctx, rb_fn := test_multi_dispatch_driver(&sess.srv, &sess, `{"op":"scroll-set","window":2,"id":1,"y":120}`)
	defer delete(r_ss2)
	testing.expect(t, applied_ss)
	if rb_fn != nil {
		testing.expect(t, rb_fn(rb_ctx))
	}
	r_sc1, _, _, _ := test_multi_dispatch_driver(&sess.srv, &sess, `{"op":"scroll","window":1,"id":1}`)
	defer delete(r_sc1)
	r_sc2, _, _, _ := test_multi_dispatch_driver(&sess.srv, &sess, `{"op":"scroll","window":2,"id":1}`)
	defer delete(r_sc2)
	testing.expect(t, strings.contains(r_sc1, `"offset":{"x":0,"y":0}`))
	testing.expect(t, strings.contains(r_sc2, `"offset":{"x":0,"y":120}`))

	// 4. Addressed "input" queues marker on window 2 and advances driver_input_done on window 2 only.
	r_in2, _, _, _ := test_multi_dispatch_driver(&sess.srv, &sess, `{"op":"input","window":2,"kind":"move","x":20,"y":20}`)
	defer delete(r_in2)
	testing.expect(t, strings.contains(r_in2, `"ok":true`))
	testing.expect_value(t, sess.windows[0].host.driver_input_queued, u64(0))
	testing.expect_value(t, sess.windows[1].host.driver_input_queued, u64(1))
	ev: sdl.Event
	for sdl.PollEvent(&ev) {
		multi_dispatch_sdl_event(&sess, &ev)
	}
	testing.expect_value(t, sess.windows[0].host.driver_input_done, u64(0))
	testing.expect_value(t, sess.windows[1].host.driver_input_done, u64(1))
	r_ab2_after, _, _, _ := test_multi_dispatch_driver(&sess.srv, &sess, `{"op":"about","window":2}`)
	defer delete(r_ab2_after)
	testing.expect(t, strings.contains(r_ab2_after, `"input_done":1`))
}

@(test)
test_multi_pinch_routing_and_quit_reentrancy :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		return
	}
	defer sdl.Quit()

	Pinch_Doc :: struct {
		elements:         [1]dagda.Canvas_Element,
		pinch_calls:      int,
		last_scale:       f32,
		close_on_request: bool,
	}
	build_fn :: proc(ud: rawptr) -> dagda.Canvas {
		d := (^Pinch_Doc)(ud)
		d.elements = {
			{info = {id = 1, role = "doc.body"}, kind = .Label, text = "Pinch", bounds = {10, 10, 180, 30}},
		}
		return {size = {240, 120}, elements = d.elements[:]}
	}
	on_zoom_fn :: proc(ud: rawptr, ev: Zoom_Event) -> bool {
		d := (^Pinch_Doc)(ud)
		if ev.source == .Pinch {
			d.pinch_calls += 1
			d.last_scale = ev.scale
			return true
		}
		return false
	}
	on_close_req_fn :: proc(ud: rawptr) -> bool {
		d := (^Pinch_Doc)(ud)
		if d.close_on_request {
			if s := current_window_session(); s != nil {
				_ = close_window(s, current_window_id(), force = true)
			}
			return false
		}
		return true
	}

	d1: Pinch_Doc
	d2 := Pinch_Doc{close_on_request = true}
	sess: Window_Session
	sess.next_id = 1
	sess.running = true
	sess.app.last_window_policy = .Keep_Running
	prev_sess := active_window_session
	active_window_session = &sess
	defer {
		active_window_session = prev_sess
		for i := len(sess.windows) - 1; i >= 0; i -= 1 {
			multi_window_destroy(sess.windows[i])
		}
		delete(sess.windows)
	}

	id1, _, ok1 := open_window(&sess, {title = "A", width = 240, height = 120, user_data = &d1, canvas = build_fn, on_zoom = on_zoom_fn, on_close_request = on_close_req_fn})
	id2, _, ok2 := open_window(&sess, {title = "B", width = 240, height = 120, user_data = &d2, canvas = build_fn, on_zoom = on_zoom_fn, on_close_request = on_close_req_fn})
	testing.expect(t, ok1 && ok2 && id1 == 1 && id2 == 2)

	// Pinch on inactive window B must route to B, not active window A.
	pinch: sdl.Event
	pinch.type = .PINCH_UPDATE
	pinch.pinch.windowID = sess.windows[1].sdl_window_id
	pinch.pinch.scale = 1.25
	multi_dispatch_sdl_event(&sess, &pinch)
	testing.expect_value(t, d1.pinch_calls, 0)
	testing.expect_value(t, d2.pinch_calls, 1)
	testing.expect_value(t, d2.last_scale, f32(1.25))

	// App-wide QUIT where window 2's on_close_request closes window 2 re-entrantly:
	// guarded by dispatch_depth so iteration stays safe and window 2 is cleanly destroyed.
	quit_ev: sdl.Event
	quit_ev.type = .QUIT
	multi_dispatch_sdl_event(&sess, &quit_ev)
	testing.expect(t, !window_exists(&sess, id2))
	testing.expect(t, window_exists(&sess, id1))
	testing.expect_value(t, len(sess.windows), 1)
}

@(test)
test_multi_per_window_transition_ticks_and_cleanup :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		return
	}
	defer sdl.Quit()

	Anim_Doc :: struct {
		x:           f32,
		elements:    [1]dagda.Canvas_Element,
		transitions: [1]dagda.Element_Transition,
	}
	build_fn :: proc(ud: rawptr) -> dagda.Canvas {
		d := (^Anim_Doc)(ud)
		d.elements = {
			{info = {id = 1, role = "box"}, kind = .Rectangle, bounds = {d.x, 20, 40, 40}},
		}
		return {size = {240, 120}, elements = d.elements[:]}
	}

	d1 := Anim_Doc{
		x = 10,
		transitions = {{
			id         = 1,
			properties = {.Geometry},
			curve      = {kind = .Linear, duration_ms = 200},
		}},
	}
	d2 := Anim_Doc{
		x = 10,
		transitions = {{
			id         = 1,
			properties = {.Geometry},
			curve      = {kind = .Linear, duration_ms = 200},
		}},
	}

	sess: Window_Session
	sess.next_id = 1
	sess.running = true
	sess.app.last_window_policy = .Keep_Running
	prev_sess := active_window_session
	active_window_session = &sess
	defer {
		active_window_session = prev_sess
		for i := len(sess.windows) - 1; i >= 0; i -= 1 {
			multi_window_destroy(sess.windows[i])
		}
		delete(sess.windows)
	}

	id1, _, ok1 := open_window(&sess, {title = "A", width = 240, height = 120, user_data = &d1, canvas = build_fn, transitions = d1.transitions[:]})
	id2, _, ok2 := open_window(&sess, {title = "B", width = 240, height = 120, user_data = &d2, canvas = build_fn, transitions = d2.transitions[:]})
	testing.expect(t, ok1 && ok2 && id1 == 1 && id2 == 2)

	// Trigger a geometry transition on window 2 only.
	d2.x = 110
	testing.expect(t, host_rebuild_frame(&sess.windows[1].host))
	testing.expect(t, !transition_has_active(&sess.windows[0].host.transitions))
	testing.expect(t, transition_has_active(&sess.windows[1].host.transitions))

	// Advance 100ms via multi_tick_windows: window 2 moves midway to ~60; window 1 stays at 10.
	multi_tick_windows(&sess, 100, 100)
	b1 := transition_bounds_of(&sess.windows[0].host, 1, {10, 20, 40, 40})
	b2 := transition_bounds_of(&sess.windows[1].host, 1, {110, 20, 40, 40})
	testing.expect_value(t, b1.x, f32(10))
	testing.expect(t, b2.x > 50 && b2.x < 70)
	testing.expect(t, transition_has_active(&sess.windows[1].host.transitions))

	// Advance another 150ms: window 2 settles at 110 and finishes transition.
	multi_tick_windows(&sess, 250, 150)
	b2_end := transition_bounds_of(&sess.windows[1].host, 1, {110, 20, 40, 40})
	testing.expect_value(t, b2_end.x, f32(110))
	testing.expect(t, !transition_has_active(&sess.windows[1].host.transitions))
}

@(test)
test_multi_per_window_focus_scopes_and_notifications :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		return
	}
	defer sdl.Quit()

	Focus_Doc :: struct {
		elements:    [2]dagda.Canvas_Element,
		tb_members:  [2]dagda.Object_Id,
		scopes:      [1]dagda.Focus_Scope,
		scope_role:  string,
		enter_count: int,
		last_id:     dagda.Object_Id,
		last_wid:    Window_Id,
	}
	build_fn :: proc(ud: rawptr) -> dagda.Canvas {
		d := (^Focus_Doc)(ud)
		d.elements = {
			{info = {id = 1, role = "tb.first"}, kind = .Button, text = "First", bounds = {10, 10, 80, 30}},
			{info = {id = 2, role = "tb.second"}, kind = .Button, text = "Second", bounds = {100, 10, 80, 30}},
		}
		d.tb_members = {1, 2}
		d.scopes = {{
			id      = 50,
			role    = d.scope_role,
			kind    = .Toolbar,
			members = d.tb_members[:],
			axis    = .Horizontal,
		}}
		return {size = {240, 120}, elements = d.elements[:]}
	}
	on_focus_fn :: proc(ud: rawptr, change: Focus_Change) -> bool {
		d := (^Focus_Doc)(ud)
		if change.entered && !change.is_scope {
			d.enter_count += 1
			d.last_id = change.id
			d.last_wid = current_window_id()
		}
		return false
	}

	d1 := Focus_Doc{scope_role = "win1.toolbar"}
	d2 := Focus_Doc{scope_role = "win2.toolbar"}
	sess: Window_Session
	sess.next_id = 1
	sess.running = true
	sess.app.last_window_policy = .Keep_Running
	prev_sess := active_window_session
	active_window_session = &sess
	defer {
		active_window_session = prev_sess
		for i := len(sess.windows) - 1; i >= 0; i -= 1 {
			multi_window_destroy(sess.windows[i])
		}
		delete(sess.windows)
	}

	testing.expect_value(t, multi_register_host_ops(&sess), driver.Host_Op_Error.None)
	id1, _, ok1 := open_window(&sess, {
		title           = "Win1",
		width           = 240,
		height          = 120,
		user_data       = &d1,
		canvas          = build_fn,
		focus_scopes    = d1.scopes[:],
		on_focus_change = on_focus_fn,
	})
	id2, _, ok2 := open_window(&sess, {
		title           = "Win2",
		width           = 240,
		height          = 120,
		user_data       = &d2,
		canvas          = build_fn,
		focus_scopes    = d2.scopes[:],
		on_focus_change = on_focus_fn,
	})
	testing.expect(t, ok1 && ok2 && id1 == 1 && id2 == 2)

	// Tab in window 1 focuses tb.first inside win1.toolbar; window 2 remains unfocused.
	tab1: sdl.Event
	tab1.type = .KEY_DOWN
	tab1.key.windowID = sess.windows[0].sdl_window_id
	tab1.key.key = sdl.K_TAB
	multi_dispatch_sdl_event(&sess, &tab1)
	testing.expect_value(t, d1.enter_count, 1)
	testing.expect_value(t, d1.last_id, dagda.Object_Id(1))
	testing.expect_value(t, d1.last_wid, id1)
	testing.expect_value(t, d2.enter_count, 0)

	// Tab then Right arrow in window 2 focuses tb.second inside win2.toolbar; window 1 stays on tb.first.
	tab2 := tab1
	tab2.key.windowID = sess.windows[1].sdl_window_id
	multi_dispatch_sdl_event(&sess, &tab2)
	right2: sdl.Event
	right2.type = .KEY_DOWN
	right2.key.windowID = sess.windows[1].sdl_window_id
	right2.key.key = sdl.K_RIGHT
	multi_dispatch_sdl_event(&sess, &right2)
	testing.expect_value(t, d2.last_id, dagda.Object_Id(2))
	testing.expect_value(t, d2.last_wid, id2)
	testing.expect_value(t, d1.last_id, dagda.Object_Id(1))

	// Addressed {"op":"focus"} reports each window's independent focused path.
	r_f1, _, _, _ := test_multi_dispatch_driver(&sess.srv, &sess, `{"op":"focus","window":1}`)
	defer delete(r_f1)
	r_f2, _, _, _ := test_multi_dispatch_driver(&sess.srv, &sess, `{"op":"focus","window":2}`)
	defer delete(r_f2)
	testing.expect(t, strings.contains(r_f1, `"role":"tb.first"`))
	testing.expect(t, strings.contains(r_f1, `"role":"win1.toolbar"`))
	testing.expect(t, strings.contains(r_f2, `"role":"tb.second"`))
	testing.expect(t, strings.contains(r_f2, `"role":"win2.toolbar"`))
}

@(test)
test_multi_per_window_appearance_init_op_and_broadcast :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		return
	}
	defer sdl.Quit()

	Ap_Doc :: struct {
		elements:  [1]dagda.Canvas_Element,
		changes:   int,
		last_wid:  Window_Id,
		last_ap:   dagda.System_Appearance,
	}
	build_fn :: proc(ud: rawptr) -> dagda.Canvas {
		d := (^Ap_Doc)(ud)
		d.elements = {
			{info = {id = 1, role = "doc.body"}, kind = .Label, text = "Theme", bounds = {10, 10, 180, 30}},
		}
		return {size = {240, 120}, elements = d.elements[:]}
	}
	on_ap_fn :: proc(ud: rawptr, ap: dagda.System_Appearance) {
		d := (^Ap_Doc)(ud)
		d.changes += 1
		d.last_wid = current_window_id()
		d.last_ap = ap
	}

	d1, d2: Ap_Doc
	sess: Window_Session
	sess.next_id = 1
	sess.running = true
	sess.video_driver = string(sdl.GetCurrentVideoDriver())
	sess.app.last_window_policy = .Keep_Running
	prev_sess := active_window_session
	active_window_session = &sess
	defer {
		active_window_session = prev_sess
		for i := len(sess.windows) - 1; i >= 0; i -= 1 {
			multi_window_destroy(sess.windows[i])
		}
		delete(sess.windows)
	}

	testing.expect_value(t, multi_register_host_ops(&sess), driver.Host_Op_Error.None)
	id1, _, ok1 := open_window(&sess, {title = "A", width = 240, height = 120, user_data = &d1, canvas = build_fn, on_appearance = on_ap_fn})
	id2, _, ok2 := open_window(&sess, {title = "B", width = 240, height = 120, user_data = &d2, canvas = build_fn, on_appearance = on_ap_fn})
	testing.expect(t, ok1 && ok2 && id1 == 1 && id2 == 2)
	testing.expect(t, sess.windows[0].host.appearance.initialized)
	testing.expect(t, sess.windows[1].host.appearance.initialized)

	// Per-window appearance change on window 2 only.
	{
		prev_cb := callback_host
		prev_wid := active_dispatch_window_id
		callback_host = &sess.windows[1].host
		active_dispatch_window_id = id2
		changed, ok_ap := appearance_apply_control_line(&sess.windows[1].host, "scheme=light")
		callback_host = prev_cb
		active_dispatch_window_id = prev_wid
		testing.expect(t, ok_ap && changed)
		testing.expect(t, host_rebuild_frame(&sess.windows[1].host))
	}
	testing.expect_value(t, d1.changes, 0)
	testing.expect_value(t, d2.changes, 1)
	testing.expect_value(t, d2.last_wid, id2)
	testing.expect_value(t, d2.last_ap.color_scheme, dagda.Color_Scheme.Light)

	// Addressed {"op":"appearance"} reports each window's own appearance independently.
	r_ap1, _, _, _ := test_multi_dispatch_driver(&sess.srv, &sess, `{"op":"appearance","window":1}`)
	defer delete(r_ap1)
	r_ap2, _, _, _ := test_multi_dispatch_driver(&sess.srv, &sess, `{"op":"appearance","window":2}`)
	defer delete(r_ap2)
	testing.expect(t, strings.contains(r_ap1, `"color_scheme":"dark"`))
	testing.expect(t, strings.contains(r_ap2, `"color_scheme":"light"`))

	// App-level SYSTEM_THEME_CHANGED broadcasts across all live windows safely.
	theme_ev: sdl.Event
	theme_ev.type = .SYSTEM_THEME_CHANGED
	multi_dispatch_sdl_event(&sess, &theme_ev)
	testing.expect(t, sess.running)
}

@(test)
test_multiwindow_keymap_ops_tick_and_cleanup :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO}), "SDL_Init(VIDEO)") {
		return
	}
	defer sdl.Quit()

	KM_Win :: struct {
		name:            string,
		pings:           int,
		reloads:         int,
		builds:          int,
		close_on_reload: bool,
		sess:            ^Window_Session,
		win_id:          Window_Id,
		elements:        [1]dagda.Canvas_Element,
		actions:         [1]dagda.Named_Action,
		action_controls: [1]Action_Control,
	}

	build_fn :: proc(ud: rawptr) -> dagda.Canvas {
		d := (^KM_Win)(ud)
		d.builds += 1
		d.elements = {{info = {id = 1, role = "doc.ping_btn"}, kind = .Button, text = d.name, bounds = {10, 10, 120, 32}}}
		return {size = {200, 80}, elements = d.elements[:]}
	}

	action_fn :: proc(ud: rawptr, inv: Action_Invocation) -> bool {
		d := (^KM_Win)(ud)
		if inv.name == "doc.ping" {
			d.pings += 1
			return true
		}
		return false
	}

	status_fn :: proc(ud: rawptr, st: Keymap_Status) {
		d := (^KM_Win)(ud)
		if st.ok && st.layer == .User {
			d.reloads += 1
			if d.close_on_reload && d.sess != nil && d.win_id != 0 {
				_ = close_window(d.sess, d.win_id)
			}
		}
	}

	tmp_dir, _ := os.temp_dir(context.temp_allocator)
	km_path := fmt.tprintf("%s/dagda-mw-km-%d.json", tmp_dir, os.get_pid())
	_ = os.write_entire_file(km_path, transmute([]u8)string(`{"bindings":[{"keys":"primary-shift-p","action":"doc.ping"}]}`))
	defer _ = os.remove(km_path)

	sess: Window_Session
	sess.next_id = 1
	sess.running = true
	sess.app.last_window_policy = .Keep_Running
	prev_sess := active_window_session
	active_window_session = &sess
	defer {
		active_window_session = prev_sess
		for i := len(sess.windows) - 1; i >= 0; i -= 1 {
			multi_window_destroy(sess.windows[i])
		}
		delete(sess.windows)
	}
	testing.expect_value(t, multi_register_host_ops(&sess), driver.Host_Op_Error.None)

	da := KM_Win{
		name            = "A",
		actions         = {{name = "doc.ping", label = "Ping A"}},
		action_controls = {{id = 1, action = "doc.ping"}},
	}
	db := KM_Win{
		name            = "B",
		actions         = {{name = "doc.ping", label = "Ping B"}},
		action_controls = {{id = 1, action = "doc.ping"}},
	}
	id_a, _, ok_a := open_window(&sess, {
		title            = "KM A",
		width            = 200,
		height           = 80,
		user_data        = &da,
		canvas           = build_fn,
		actions          = da.actions[:],
		action_controls  = da.action_controls[:],
		on_action        = action_fn,
		keymap           = `{"bindings":[{"keys":"primary-shift-p","action":"doc.ping"}]}`,
	})
	id_b, _, ok_b := open_window(&sess, {
		title            = "KM B",
		width            = 200,
		height           = 80,
		user_data        = &db,
		canvas           = build_fn,
		actions          = db.actions[:],
		action_controls  = db.action_controls[:],
		on_action        = action_fn,
		keymap           = `{"bindings":[{"keys":"primary-shift-p","action":"doc.ping"}]}`,
		user_keymap_path = km_path,
		on_keymap_status = status_fn,
	})
	testing.expect(t, ok_a && ok_b && id_a == 1 && id_b == 2)
	sess.has_active = true
	sess.active_id = id_a

	// Addressed driver `actions`, `perform`, and `appearance` target inactive window B without touching A.
	r_act, _, _, _ := test_multi_dispatch_driver(&sess.srv, &sess, `{"op":"actions","window":2}`)
	defer delete(r_act)
	testing.expect(t, strings.contains(r_act, `"ok":true`) && strings.contains(r_act, `"doc.ping"`))

	r_perf, _, _, _ := test_multi_dispatch_driver(&sess.srv, &sess, `{"op":"perform","window":2,"action":"doc.ping"}`)
	defer delete(r_perf)
	testing.expect(t, strings.contains(r_perf, `"ok":true`))
	testing.expect_value(t, db.pings, 1)
	testing.expect_value(t, da.pings, 0)

	// Driver activate on an action_controls-mapped control in inactive B invokes B's on_action only.
	r_click, _, _, _ := test_multi_dispatch_driver(&sess.srv, &sess, `{"op":"invoke","window":2,"id":1,"action":"activate"}`)
	defer delete(r_click)
	testing.expect(t, strings.contains(r_click, `"ok":true`))
	testing.expect_value(t, db.pings, 2)
	testing.expect_value(t, da.pings, 0)

	r_ap, _, _, _ := test_multi_dispatch_driver(&sess.srv, &sess, `{"op":"appearance","window":2}`)
	defer delete(r_ap)
	testing.expect(t, strings.contains(r_ap, `"ok":true`))

	// Inactive window B live keymap reload completes via multi_tick_windows without user input.
	initial_reloads := db.reloads
	testing.expect(t, initial_reloads >= 1)
	now := sdl.GetTicks()
	wait_b := keymap_wait_ms(&sess.windows[1].host, now, 10000)
	testing.expect(t, wait_b <= 1000, "watched user keymap clamps wait_ms")
	_ = os.write_entire_file(km_path, transmute([]u8)string(`{"bindings":[{"keys":"primary-shift-o","action":"doc.ping"}]}`))
	multi_tick_windows(&sess, now + 1000, 0)
	testing.expect_value(t, db.reloads, initial_reloads + 1)

	// Closing window B from on_keymap_status during multi_tick_windows must not
	// invoke an extra canvas rebuild, and must clean up keymap state with zero leaks.
	db.sess = &sess
	db.win_id = id_b
	db.close_on_reload = true
	builds_before_close := db.builds
	_ = os.write_entire_file(km_path, transmute([]u8)string(`{"bindings":[{"keys":"primary-shift-k","action":"doc.ping"}]}`))
	multi_tick_windows(&sess, now + 2000, 0)
	testing.expect_value(t, db.reloads, initial_reloads + 2)
	testing.expect_value(t, db.builds, builds_before_close)
	testing.expect(t, !window_exists(&sess, id_b))
}

@(test)
test_multi_periodic_appearance_self_close :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO})) {
		return
	}
	defer sdl.Quit()

	Self_Close_Ap :: struct {
		builds:   int,
		changes:  int,
		close_ok: bool,
		elems:    [1]dagda.Canvas_Element,
	}
	build_fn :: proc(ud: rawptr) -> dagda.Canvas {
		d := (^Self_Close_Ap)(ud)
		d.builds += 1
		d.elems = {{info = {id = 1, role = "status"}, kind = .Label, text = "Ready", bounds = {0, 0, 50, 20}}}
		return {size = {240, 120}, elements = d.elems[:]}
	}
	on_ap_fn :: proc(ud: rawptr, ap: dagda.System_Appearance) {
		_ = ap
		d := (^Self_Close_Ap)(ud)
		d.changes += 1
		d.close_ok = close_window(current_window_session(), current_window_id(), true)
	}

	sess := Window_Session{running = true, next_id = 1}
	sess.app.last_window_policy = .Keep_Running
	prev := active_window_session
	active_window_session = &sess
	defer {
		for i := len(sess.windows) - 1; i >= 0; i -= 1 {
			multi_window_destroy(sess.windows[i])
		}
		delete(sess.windows)
		active_window_session = prev
	}

	d: Self_Close_Ap
	_, _, ok := open_window(&sess, {title = "A", width = 240, height = 120, user_data = &d, canvas = build_fn, on_appearance = on_ap_fn})
	if !testing.expect(t, ok) {
		return
	}

	h := &sess.windows[0].host
	sess.video_driver = "x11"
	h.appearance.headless = false
	h.appearance.override_mask += {.Scheme}
	h.appearance.override_val.color_scheme = .Light
	h.appearance.current.color_scheme = .Dark

	builds_before := d.builds
	multi_tick_windows(&sess, h.appearance.last_poll_ms + 2000, 0)
	testing.expect(t, d.close_ok)
	testing.expect_value(t, d.changes, 1)
	testing.expect_value(t, len(sess.windows), 0)
	testing.expect_value(t, d.builds, builds_before)
}

@(private = "file")
Close_Route_Mode :: enum {
	Allow,
	Veto,
	Self_Close,
}

@(private = "file")
Close_Route_Doc :: struct {
	body:           string,
	mode:           Close_Route_Mode,
	builds:         int,
	last_build_wid: Window_Id,
	requests:       int,
	request_wid:    Window_Id,
	// Window 1's button closes this window (non-forced) from its own handler.
	close_target:   Window_Id,
	close_result:   bool,
	wid_after:      Window_Id,
	elements:       [2]dagda.Canvas_Element,
}

@(private = "file")
close_route_build :: proc(ud: rawptr) -> dagda.Canvas {
	d := (^Close_Route_Doc)(ud)
	d.builds += 1
	d.last_build_wid = current_window_id()
	d.elements = {
		{info = {id = 1, role = "doc.body"}, kind = .Label, text = d.body, bounds = {10, 10, 200, 30}},
		{info = {id = 2, role = "doc.close_other"}, kind = .Button, text = "Close other", bounds = {10, 50, 120, 30}},
	}
	return {size = {240, 120}, elements = d.elements[:]}
}

@(private = "file")
close_route_handle :: proc(ud: rawptr, id: dagda.Object_Id, act: dagda.Action) -> bool {
	d := (^Close_Route_Doc)(ud)
	if act == .Activate && id == 2 && d.close_target != 0 {
		d.close_result = close_window(current_window_session(), d.close_target)
		d.wid_after = current_window_id()
		return true
	}
	return false
}

@(private = "file")
close_route_request :: proc(ud: rawptr) -> bool {
	d := (^Close_Route_Doc)(ud)
	d.requests += 1
	d.request_wid = current_window_id()
	switch d.mode {
	case .Allow:
		return true
	case .Veto:
		d.body = "Unsaved changes"
		return false
	case .Self_Close:
		// Save, then close this window directly and decline the host's close.
		_ = close_window(current_window_session(), current_window_id(), force = true)
		return false
	}
	return true
}

@(private = "file")
close_route_open :: proc(t: ^testing.T, sess: ^Window_Session, d: ^Close_Route_Doc, title: string) -> Window_Id {
	id, _, ok := open_window(sess, {
		title            = title,
		width            = 240,
		height           = 120,
		user_data        = d,
		canvas           = close_route_build,
		handle           = close_route_handle,
		on_close_request = close_route_request,
	})
	testing.expect(t, ok)
	return id
}

@(private = "file")
close_route_on_closed :: proc(ud: rawptr, wid: Window_Id, remaining: int) {
	_ = remaining
	n := (^[dynamic]Window_Id)(ud)
	append(n, wid)
}

@(private = "file")
close_route_request_event :: proc(sess: ^Window_Session, id: Window_Id) {
	sdl_id: sdl.WindowID
	for w in sess.windows {
		if !w.closing && w.id == id {
			sdl_id = w.sdl_window_id
		}
	}
	if sdl_id == 0 {
		return
	}
	ev: sdl.Event
	ev.type = .WINDOW_CLOSE_REQUESTED
	ev.window.windowID = sdl_id
	multi_dispatch_sdl_event(sess, &ev)
}

// A native WINDOW_CLOSE_REQUESTED consults on_close_request with the closing
// window's context: allow closes it, a veto rebuilds and keeps it, and a
// request that closes its own window and returns false (as the app-wide Quit
// path allows) closes it without rebuilding the closed document.
@(test)
test_multi_native_close_request_veto_and_self_close :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO})) {
		return
	}
	defer sdl.Quit()

	closed: [dynamic]Window_Id
	defer delete(closed)
	sess := Window_Session{running = true, next_id = 1}
	sess.app = {user_data = &closed, last_window_policy = .Keep_Running, on_window_closed = close_route_on_closed}
	prev_sess := active_window_session
	active_window_session = &sess
	defer {
		active_window_session = prev_sess
		for i := len(sess.windows) - 1; i >= 0; i -= 1 {
			multi_window_destroy(sess.windows[i])
		}
		delete(sess.windows)
	}

	keep := Close_Route_Doc{body = "Keep", mode = .Veto}
	self := Close_Route_Doc{body = "Self", mode = .Self_Close}
	plain := Close_Route_Doc{body = "Plain", mode = .Allow}
	id_keep := close_route_open(t, &sess, &keep, "Keep")
	id_self := close_route_open(t, &sess, &self, "Self")
	id_plain := close_route_open(t, &sess, &plain, "Plain")
	testing.expect_value(t, window_count(&sess), 3)

	// Veto: the window stays, is rebuilt in its own context, and shows the new body.
	builds := keep.builds
	close_route_request_event(&sess, id_keep)
	testing.expect_value(t, keep.requests, 1)
	testing.expect_value(t, keep.request_wid, id_keep)
	testing.expect(t, window_exists(&sess, id_keep))
	testing.expect_value(t, keep.builds, builds + 1)
	testing.expect_value(t, keep.last_build_wid, id_keep)
	testing.expect_value(t, len(closed), 0)

	// Self-close then false: closed once, never rebuilt after closing.
	builds = self.builds
	close_route_request_event(&sess, id_self)
	testing.expect_value(t, self.requests, 1)
	testing.expect_value(t, self.request_wid, id_self)
	testing.expect(t, !window_exists(&sess, id_self))
	testing.expect_value(t, self.builds, builds)
	testing.expect_value(t, len(closed), 1)
	if len(closed) == 1 {
		testing.expect_value(t, closed[0], id_self)
	}

	// Allow: closes normally.
	close_route_request_event(&sess, id_plain)
	testing.expect_value(t, plain.requests, 1)
	testing.expect(t, !window_exists(&sess, id_plain))
	testing.expect_value(t, len(closed), 2)

	// The same self-close called directly from the top level (no outer
	// dispatch) must not touch the slot after it is destroyed.
	again := Close_Route_Doc{body = "Again", mode = .Self_Close}
	id_again := close_route_open(t, &sess, &again, "Again")
	builds = again.builds
	testing.expect(t, close_window(&sess, id_again))
	testing.expect(t, !window_exists(&sess, id_again))
	testing.expect_value(t, again.builds, builds)
	testing.expect_value(t, len(closed), 3)

	testing.expect(t, sess.running)
	testing.expect_value(t, sess.exit_code, 0)
	testing.expect_value(t, len(sess.windows), 1)
	testing.expect_value(t, current_window_id(), Window_Id(0))
	testing.expect(t, callback_host == nil)
}

// Window A's handler closes window B. B's on_close_request and its veto
// rebuild run with B's window context and B's host; A's context is restored
// when close_window returns, whether B vetoes or closes itself.
@(test)
test_multi_cross_window_close_veto_routing :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO})) {
		return
	}
	defer sdl.Quit()

	closed: [dynamic]Window_Id
	defer delete(closed)
	sess := Window_Session{running = true, next_id = 1}
	sess.app = {user_data = &closed, last_window_policy = .Keep_Running, on_window_closed = close_route_on_closed}
	prev_sess := active_window_session
	active_window_session = &sess
	defer {
		active_window_session = prev_sess
		for i := len(sess.windows) - 1; i >= 0; i -= 1 {
			multi_window_destroy(sess.windows[i])
		}
		delete(sess.windows)
	}

	a := Close_Route_Doc{body = "A", mode = .Allow}
	b := Close_Route_Doc{body = "B", mode = .Veto}
	id_a := close_route_open(t, &sess, &a, "A")
	id_b := close_route_open(t, &sess, &b, "B")
	a.close_target = id_b

	testing.expect_value(t, multi_register_host_ops(&sess), driver.Host_Op_Error.None)

	// B vetoes: B is rebuilt as B, A is not rebuilt by the veto, and A's
	// handler sees its own window id again afterwards.
	a_builds, b_builds := a.builds, b.builds
	r1, applied1, _, _ := test_multi_dispatch_driver(&sess.srv, &sess, `{"op":"invoke","window":1,"id":2,"action":"activate"}`)
	defer delete(r1)
	testing.expect(t, applied1)
	testing.expect(t, !a.close_result)
	testing.expect_value(t, a.wid_after, id_a)
	testing.expect_value(t, b.requests, 1)
	testing.expect_value(t, b.request_wid, id_b)
	testing.expect_value(t, b.builds, b_builds + 1)
	testing.expect_value(t, b.last_build_wid, id_b)
	testing.expect_value(t, a.builds, a_builds)
	testing.expect(t, window_exists(&sess, id_b))
	testing.expect_value(t, len(closed), 0)
	r_b, _, _, _ := test_multi_dispatch_driver(&sess.srv, &sess, `{"op":"inspect","window":2,"role":"doc.body"}`)
	defer delete(r_b)
	testing.expect(t, strings.contains(r_b, `"text":"Unsaved changes"`))

	// B closes itself during the request and declines: B is gone, never
	// rebuilt after closing, A keeps its context and stays open.
	b.mode = .Self_Close
	a.close_result = false
	a.wid_after = 0
	b_builds = b.builds
	r2, applied2, _, _ := test_multi_dispatch_driver(&sess.srv, &sess, `{"op":"invoke","window":1,"id":2,"action":"activate"}`)
	defer delete(r2)
	testing.expect(t, applied2)
	testing.expect(t, a.close_result)
	testing.expect_value(t, a.wid_after, id_a)
	testing.expect_value(t, b.requests, 2)
	testing.expect_value(t, b.request_wid, id_b)
	testing.expect_value(t, b.builds, b_builds)
	testing.expect(t, !window_exists(&sess, id_b))
	testing.expect(t, window_exists(&sess, id_a))
	testing.expect_value(t, len(closed), 1)
	act, has_act := active_window(&sess)
	testing.expect(t, has_act && act == id_a)

	testing.expect(t, sess.running)
	testing.expect_value(t, sess.exit_code, 0)
	testing.expect_value(t, current_window_id(), Window_Id(0))
}

@(test)
test_multi_window_releases_button_styles :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO})) {
		return
	}
	defer sdl.Quit()

	Styled_Doc :: struct {
		elems: [1]dagda.Canvas_Element,
	}
	build_fn :: proc(ud: rawptr) -> dagda.Canvas {
		d := (^Styled_Doc)(ud)
		d.elems = {{info = {id = 1, role = "button"}, kind = .Button, text = "Styled", bounds = {10, 10, 90, 40}}}
		return {size = {240, 120}, elements = d.elems[:]}
	}

	app: Styled_Doc
	styles := [1]dagda.Button_Style_Entry{{id = 1, style = {fill = {12, 34, 56, 255}}}}
	sess := Window_Session{running = true, next_id = 1}
	sess.app.last_window_policy = .Keep_Running
	defer {
		for i := len(sess.windows) - 1; i >= 0; i -= 1 {
			multi_window_destroy(sess.windows[i])
		}
		delete(sess.windows)
	}

	id, _, ok := open_window(&sess, {
		title         = "Styled",
		width         = 240,
		height        = 120,
		user_data     = &app,
		canvas        = build_fn,
		button_styles = styles[:],
	})
	if !testing.expect(t, ok) {
		return
	}
	testing.expect_value(t, len(sess.windows[0].host.button_styles), 1)
	testing.expect(t, close_window(&sess, id, true))
	testing.expect_value(t, len(sess.windows), 0)
}

@(test)
test_multi_cursor_op_per_window :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		return
	}
	defer sdl.Quit()

	testing.expect_value(t, int(Pointer_Shape.Hidden), 8)

	Doc :: struct {
		elements: [1]dagda.Canvas_Element,
	}
	build :: proc(ud: rawptr) -> dagda.Canvas {
		d := (^Doc)(ud)
		d.elements = {{info = {id = 1, role = "doc.body"}, kind = .Label, text = "Body", bounds = {16, 48, 300, 40}}}
		return {size = {360, 180}, elements = d.elements[:]}
	}

	d1, d2: Doc
	sess: Window_Session
	sess.next_id = 1
	sess.running = true
	sess.app.last_window_policy = .Keep_Running
	prev_sess := active_window_session
	active_window_session = &sess
	defer {
		active_window_session = prev_sess
		for i := len(sess.windows) - 1; i >= 0; i -= 1 {
			multi_window_destroy(sess.windows[i])
		}
		delete(sess.windows)
	}
	testing.expect_value(t, multi_register_host_ops(&sess), driver.Host_Op_Error.None)
	id1, _, ok1 := open_window(&sess, {title = "First", width = 360, height = 180, user_data = &d1, canvas = build})
	id2, _, ok2 := open_window(&sess, {title = "Second", width = 360, height = 180, user_data = &d2, canvas = build})
	testing.expect(t, ok1 && ok2 && id1 == 1 && id2 == 2)

	// Distinct shapes per window, read through the normal selector.
	testing.expect(t, hover_set_cursor(&sess.windows[0].host, .Crosshair))
	testing.expect(t, hover_set_cursor(&sess.windows[1].host, .Wait))
	r1, _, _, _ := test_multi_dispatch_driver(&sess.srv, &sess, `{"op":"cursor","window":1}`)
	defer delete(r1)
	r2, _, _, _ := test_multi_dispatch_driver(&sess.srv, &sess, `{"op":"cursor","window":2}`)
	defer delete(r2)
	testing.expect_value(t, r1, `{"ok":true,"shape":"crosshair"}`)
	testing.expect_value(t, r2, `{"ok":true,"shape":"wait"}`)

	// Unknown window target: a window error, no shape, no crash.
	r99, _, _, _ := test_multi_dispatch_driver(&sess.srv, &sess, `{"op":"cursor","window":99}`)
	defer delete(r99)
	testing.expect(t, !strings.contains(r99, `"shape"`))
	testing.expect(t, strings.contains(r99, "Unknown_Window"))
}
