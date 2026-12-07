#+test
#+build !windows
package driver

import "core:fmt"
import "core:mem"
import "core:os"
import "core:sys/posix"
import "core:strings"
import "core:testing"
import "dagda:dagda"

Test_Counter :: struct {
	count:     int,
	label_buf: [32]u8,
	elements:  [2]dagda.Element,
}

test_counter_view :: proc(c: ^Test_Counter) -> dagda.View {
	text := fmt.bprintf(c.label_buf[:], "%d", c.count)
	c.elements = {
		{info = {id = 1, role = "counter.value"}, kind = .Label, text = text},
		{info = {id = 2, role = "counter.increment"}, kind = .Button, text = "Increment"},
	}
	return {elements = c.elements[:]}
}

test_counter_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	c := (^Test_Counter)(user_data)
	if id == 2 && action == .Activate {
		c.count += 1
		return true
	}
	return false
}

@(test)
test_inspect_shared_role_in_declaration_order :: proc(t: ^testing.T) {
	// Two buttons share a role with an unrelated element between
	// them: inspect emits both, in declaration order, with their
	// resolved bounds and advertised actions.
	c: Test_Counter
	elements := []dagda.Element{
		{info = {id = 10, role = "shared.action"}, kind = .Button, text = "First"},
		{info = {id = 99, role = "other.label"}, kind = .Label, text = "Between"},
		{info = {id = 20, role = "shared.action"}, kind = .Button, text = "Second"},
	}
	frame, ok := dagda.resolve({elements = elements}, {width = 320, height = 200})
	testing.expect(t, ok)
	defer dagda.frame_destroy(&frame)

	rep, applied := dispatch(frame, test_counter_handle, &c, `{"op":"inspect","role":"shared.action"}`)
	defer delete(rep)
	testing.expect_value(t, applied, false)
	testing.expect_value(t, rep, `{"ok":true,"elements":[{"id":10,"role":"shared.action","kind":"button","text":"First","bounds":{"x":16,"y":16,"width":288,"height":40},"actions":["activate"]},{"id":20,"role":"shared.action","kind":"button","text":"Second","bounds":{"x":16,"y":112,"width":288,"height":40},"actions":["activate"]}]}`)

	missing, _ := dispatch(frame, test_counter_handle, &c, `{"op":"inspect","role":"missing"}`)
	defer delete(missing)
	testing.expect_value(t, missing, `{"ok":false,"error":"Unknown_Role"}`)

	wrong_type, _ := dispatch(frame, test_counter_handle, &c, `{"op":"inspect","role":1}`)
	defer delete(wrong_type)
	testing.expect_value(t, wrong_type, `{"ok":false,"error":"Malformed_Request"}`)
}

@(test)
test_inspect_source_location :: proc(t: ^testing.T) {
	// #168: an element whose ID has a recorded declaration site reports
	// "source":{"file","line","column"}; one without omits the key entirely.
	c: Test_Counter
	elements := []dagda.Element{
		{info = {id = 1, role = "with.source"}, kind = .Label, text = "A"},
		{info = {id = 2, role = "without.source"}, kind = .Label, text = "B"},
	}
	sources := []dagda.Source_Location_Entry{{id = 1, source = {file = "app/main.odin", line = 42, column = 7}}}
	frame, ok := dagda.resolve_with_source_locations({elements = elements}, {width = 320, height = 200}, sources)
	testing.expect(t, ok)
	defer dagda.frame_destroy(&frame)
	rep, _ := dispatch(frame, test_counter_handle, &c, `{"op":"inspect"}`)
	defer delete(rep)
	when dagda.SOURCE_LOCATIONS_ENABLED {
		testing.expect(t, strings.contains(rep, `"role":"with.source","kind":"label","text":"A","bounds":{"x":16,"y":16,"width":288,"height":40},"source":{"file":"app/main.odin","line":42,"column":7},"actions":[]`))
	} else {
		testing.expect(t, !strings.contains(rep, `"source"`)) // manual entries ignored in release
	}
	testing.expect(t, !strings.contains(rep, `"without.source","kind":"label","text":"B","bounds":{"x":16,"y":64,"width":288,"height":40},"source"`))
}

@(test)
test_dispatch_inspect_and_invoke :: proc(t: ^testing.T) {
	c: Test_Counter
	frame, ok := dagda.resolve(test_counter_view(&c), {width = 360, height = 180})
	testing.expect(t, ok)
	defer dagda.frame_destroy(&frame)

	val_rep, val_app := dispatch(frame, test_counter_handle, &c, `{"op":"inspect","role":"counter.value"}`)
	defer delete(val_rep)
	testing.expect_value(t, val_app, false)
	testing.expect_value(t, val_rep, `{"ok":true,"elements":[{"id":1,"role":"counter.value","kind":"label","text":"0","bounds":{"x":16,"y":16,"width":328,"height":40},"actions":[]}]}`)

	btn_rep, btn_app := dispatch(frame, test_counter_handle, &c, `{"op":"inspect","role":"counter.increment"}`)
	defer delete(btn_rep)
	testing.expect_value(t, btn_app, false)
	testing.expect_value(t, btn_rep, `{"ok":true,"elements":[{"id":2,"role":"counter.increment","kind":"button","text":"Increment","bounds":{"x":16,"y":64,"width":328,"height":40},"actions":["activate"]}]}`)

	inv_rep, inv_app := dispatch(frame, test_counter_handle, &c, `{"op":"invoke","id":2,"action":"activate"}`)
	defer delete(inv_rep)
	testing.expect_value(t, inv_app, true)
	testing.expect_value(t, inv_rep, `{"ok":true,"id":2,"action":"activate"}`)
	testing.expect_value(t, c.count, 1)

	// Error paths
	err1, _ := dispatch(frame, test_counter_handle, &c, `{"op":"inspect","role":"missing"}`)
	defer delete(err1)
	testing.expect_value(t, err1, `{"ok":false,"error":"Unknown_Role"}`)

	err2, _ := dispatch(frame, test_counter_handle, &c, `{"op":"invoke","id":1,"action":"activate"}`)
	defer delete(err2)
	testing.expect_value(t, err2, `{"ok":false,"error":"Unsupported_Action"}`)

	err3, _ := dispatch(frame, test_counter_handle, &c, `{"op":"invoke","id":999,"action":"activate"}`)
	defer delete(err3)
	testing.expect_value(t, err3, `{"ok":false,"error":"Unknown_Object"}`)

	err4, _ := dispatch(frame, test_counter_handle, &c, `{"op":"invoke","id":2,"action":"bogus"}`)
	defer delete(err4)
	testing.expect_value(t, err4, `{"ok":false,"error":"Unknown_Action"}`)
}

@(test)
test_server_owns_socket_path_across_allocator_scopes :: proc(t: ^testing.T) {
	path := fmt.tprintf("/tmp/dagda-path-owner-%d.sock", os.get_pid())
	tracker: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracker, context.allocator)
	defer mem.tracking_allocator_destroy(&tracker)

	srv: Server
	{
		context.allocator = mem.nil_allocator()
		if !testing.expect(t, !server_start(&srv, path), "server started without owning its socket path") {
			server_stop(&srv)
			return
		}
	}
	testing.expect(t, !srv.active && !os.exists(path))
	{
		context.allocator = mem.tracking_allocator(&tracker)
		if !testing.expect(t, server_start(&srv, path)) {
			return
		}
	}
	{
		context.allocator = mem.nil_allocator()
		server_stop(&srv)
	}
	testing.expect_value(t, len(tracker.allocation_map), 0)
	testing.expect(t, !os.exists(path))
}

@(test)
test_server_socket_roundtrip_and_rebuild :: proc(t: ^testing.T) {
	Host_State :: struct {
		counter: Test_Counter,
		frame:   dagda.Frame,
	}
	hs: Host_State
	ok: bool
	hs.frame, ok = dagda.resolve(test_counter_view(&hs.counter), {width = 360, height = 180})
	testing.expect(t, ok)
	defer dagda.frame_destroy(&hs.frame)

	rebuild :: proc(ctx: rawptr) -> bool {
		s := (^Host_State)(ctx)
		dagda.frame_destroy(&s.frame)
		frame, ok := dagda.resolve(test_counter_view(&s.counter), {width = 360, height = 180})
		if !ok {
			return false
		}
		s.frame = frame
		return true
	}

	sock_dir := fmt.tprintf("/tmp/dagda-drv-unit-%d", posix.getpid())
	_ = os.make_directory(sock_dir)
	defer _ = os.remove(sock_dir)
	sock_path := fmt.tprintf("%s/app.sock", sock_dir)

	srv: Server
	testing.expect(t, server_start(&srv, sock_path))
	defer server_stop(&srv)

	fd, conn_ok := connect_unix(sock_path)
	testing.expect(t, conn_ok)
	defer posix.close(fd)

	// Pipelined invoke + inspect in one write: inspect must see count=1 after rebuild!
	testing.expect(t, write_all(fd, "{\"op\":\"invoke\",\"id\":2,\"action\":\"activate\"}\n{\"op\":\"inspect\",\"role\":\"counter.value\"}\n"))
	applied, failed := server_poll(&srv, &hs.frame, test_counter_handle, &hs.counter, &hs, rebuild)
	applied2, failed2 := server_poll(&srv, &hs.frame, test_counter_handle, &hs.counter, &hs, rebuild)
	testing.expect_value(t, applied || applied2, true)
	testing.expect_value(t, failed || failed2, false)

	r := Line_Reader{fd = fd}
	r1, ok1 := read_line(&r)
	defer delete(r1)
	testing.expect(t, ok1)
	testing.expect_value(t, r1, `{"ok":true,"id":2,"action":"activate"}`)

	r2, ok2 := read_line(&r)
	defer delete(r2)
	testing.expect(t, ok2)
	testing.expect_value(t, r2, `{"ok":true,"elements":[{"id":1,"role":"counter.value","kind":"label","text":"1","bounds":{"x":16,"y":16,"width":328,"height":40},"actions":[]}]}`)
}

@(test)
test_u64_max_id_roundtrip_and_out_of_range_rejected :: proc(t: ^testing.T) {
	MAX_ID :: dagda.Object_Id(max(u64))

	State :: struct {
		calls:    int,
		last_id:  dagda.Object_Id,
		elements: [1]dagda.Element,
	}
	st := State{
		elements = {
			{info = {id = MAX_ID, role = "btn.max"}, kind = .Button, text = "Max"},
		},
	}
	handler :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
		s := (^State)(user_data)
		s.calls += 1
		s.last_id = id
		return id == MAX_ID && action == .Activate
	}

	frame, ok := dagda.resolve({elements = st.elements[:]}, {width = 200, height = 100})
	testing.expect(t, ok)
	defer dagda.frame_destroy(&frame)

	insp, _ := dispatch(frame, handler, &st, `{"op":"inspect","role":"btn.max"}`)
	defer delete(insp)
	testing.expect_value(t, insp, `{"ok":true,"elements":[{"id":18446744073709551615,"role":"btn.max","kind":"button","text":"Max","bounds":{"x":16,"y":16,"width":168,"height":40},"actions":["activate"]}]}`)

	// Exact max(u64) round-trips through invoke.
	inv_ok, applied := dispatch(frame, handler, &st, `{"op":"invoke","id":18446744073709551615,"action":"activate"}`)
	defer delete(inv_ok)
	testing.expect_value(t, applied, true)
	testing.expect_value(t, inv_ok, `{"ok":true,"id":18446744073709551615,"action":"activate"}`)
	testing.expect_value(t, st.calls, 1)
	testing.expect_value(t, st.last_id, MAX_ID)

	// Out-of-range and non-integer IDs are rejected before calling the handler.
	bad_cases := []string{
		`{"op":"invoke","id":18446744073709551616,"action":"activate"}`,
		`{"op":"invoke","id":-1,"action":"activate"}`,
		`{"op":"invoke","id":1.5,"action":"activate"}`,
		`{"op":"invoke","id":"18446744073709551615","action":"activate"}`,
	}
	for req in bad_cases {
		rep, app := dispatch(frame, handler, &st, req)
		testing.expect_value(t, app, false)
		testing.expect_value(t, rep, `{"ok":false,"error":"Malformed_Request"}`)
		delete(rep)
	}
	testing.expect_value(t, st.calls, 1)
}

@(test)
test_failed_rebuild_stops_pipelined_requests_and_surfaces_error :: proc(t: ^testing.T) {
	Dup_App :: struct {
		triggered: bool,
		elements:  [2]dagda.Element,
		frame:     dagda.Frame,
	}
	view :: proc(a: ^Dup_App) -> dagda.View {
		if !a.triggered {
			a.elements = {
				{info = {id = 1, role = "a"}, kind = .Label, text = "ok"},
				{info = {id = 2, role = "b"}, kind = .Button, text = "Break"},
			}
		} else {
			// Duplicate IDs on second frame: dagda.resolve must reject this.
			a.elements = {
				{info = {id = 1, role = "a"}, kind = .Label, text = "dup"},
				{info = {id = 1, role = "b"}, kind = .Button, text = "dup"},
			}
		}
		return {elements = a.elements[:]}
	}
	handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
		a := (^Dup_App)(user_data)
		if id == 2 && action == .Activate {
			a.triggered = true
			return true
		}
		return false
	}
	rebuild :: proc(ctx: rawptr) -> bool {
		a := (^Dup_App)(ctx)
		dagda.frame_destroy(&a.frame)
		frame, ok := dagda.resolve(view(a), {width = 300, height = 160})
		if !ok {
			return false
		}
		a.frame = frame
		return true
	}

	app: Dup_App
	ok: bool
	app.frame, ok = dagda.resolve(view(&app), {width = 300, height = 160})
	testing.expect(t, ok)
	defer dagda.frame_destroy(&app.frame)

	sock_dir := fmt.tprintf("/tmp/dagda-drv-dup-%d", posix.getpid())
	_ = os.make_directory(sock_dir)
	defer _ = os.remove(sock_dir)
	sock_path := fmt.tprintf("%s/app.sock", sock_dir)

	srv: Server
	testing.expect(t, server_start(&srv, sock_path))
	defer server_stop(&srv)

	fd, conn_ok := connect_unix(sock_path)
	testing.expect(t, conn_ok)
	defer posix.close(fd)

	// Pipelined invoke (triggers duplicate-ID rebuild) + inspect:
	// server must report Frame_Invalid and NOT process inspect against an empty frame.
	testing.expect(t, write_all(fd, "{\"op\":\"invoke\",\"id\":2,\"action\":\"activate\"}\n{\"op\":\"inspect\"}\n"))
	_, failed1 := server_poll(&srv, &app.frame, handle, &app, &app, rebuild)
	_, failed2 := server_poll(&srv, &app.frame, handle, &app, &app, rebuild)
	testing.expect_value(t, failed1 || failed2, true)
	server_stop(&srv)

	r := Line_Reader{fd = fd}
	rep1, ok1 := read_line(&r)
	defer delete(rep1)
	testing.expect(t, ok1)
	testing.expect_value(t, rep1, `{"ok":false,"error":"Frame_Invalid"}`)

	// Second pipelined inspect must NOT produce a successful empty frame.
	_, ok2 := read_line(&r)
	testing.expect_value(t, ok2, false)
	testing.expect_value(t, os.exists(sock_path), false)
}

@(test)
test_canvas_inspect_exposes_window_and_canvas_bounds :: proc(t: ^testing.T) {
	elements := [2]dagda.Canvas_Element{
		{info = {id = 1, role = "slide.headline"}, kind = .Label, text = "Title", bounds = {x = 80, y = 60, width = 800, height = 80}},
		{info = {id = 2, role = "slide.card"}, kind = .Button, text = "Card", bounds = {x = 93.125, y = 200, width = 200.0625, height = 220}},
	}
	canvas := dagda.Canvas{
		size     = {width = 960, height = 540},
		elements = elements[:],
	}
	// 640x480 fits 960x540 at scale = 640/960 = 2/3, offset = (0, 60).
	frame, ok := dagda.resolve_canvas(canvas, {width = 640, height = 480})
	testing.expect(t, ok)
	defer dagda.frame_destroy(&frame)

	rep, applied := dispatch(frame, nil, nil, `{"op":"inspect","role":"slide.card"}`)
	defer delete(rep)
	testing.expect_value(t, applied, false)
	testing.expect_value(t, rep, `{"ok":true,"elements":[{"id":2,"role":"slide.card","kind":"button","text":"Card","bounds":{"x":62.083336,"y":193.33334,"width":133.375,"height":146.66667},"visible_canvas_bounds":{"x":93.125,"y":200,"width":200.0625,"height":220},"canvas_bounds":{"x":93.125,"y":200,"width":200.0625,"height":220},"actions":["activate"]}]}`)
}

Wire_Doc :: struct {
	title: string,
	rev:   dagda.Revision,
	calls: int,
}

wire_handle :: proc(user_data: rawptr, target: dagda.Action_Target, edit: string, arg: dagda.Edit_Argument) -> dagda.Edit_Result {
	doc := (^Wire_Doc)(user_data)
	doc.calls += 1
	if target.base_revision != doc.rev {
		return .Stale_Revision
	}
	delete(doc.title)
	doc.title = strings.clone(arg.text)
	doc.rev += 1
	return .Applied
}

wire_revision :: proc(user_data: rawptr, id: dagda.Object_Id) -> (dagda.Revision, bool) {
	doc := (^Wire_Doc)(user_data)
	return doc.rev, id == 1
}

@(test)
test_dispatch_edits_wire :: proc(t: ^testing.T) {
	doc := Wire_Doc{title = strings.clone("Quarterly results")}
	defer delete(doc.title)
	elements := []dagda.Element{{info = {id = 1, role = "doc.title"}, kind = .Label, text = doc.title}}
	frame, ok := dagda.resolve({elements = elements}, {width = 320, height = 120})
	testing.expect(t, ok)
	defer dagda.frame_destroy(&frame)
	source := Edit_Source{
		edits = {{object_id = 1, edit = "replace_text", argument = .Text}},
		handler = wire_handle,
		user_data = &doc,
		revision_of = wire_revision,
	}
	rep, _ := dispatch_edits(frame, nil, nil, source, `{"op":"edits","id":1}`)
	defer delete(rep)
	testing.expect_value(t, rep, `{"ok":true,"id":1,"revision":0,"edits":[{"name":"replace_text","argument":"text"}]}`)

	prev, _ := dispatch_edits(frame, nil, nil, source, `{"op":"preview","id":1,"edit":"replace_text","base_revision":0,"argument":{"kind":"text","text":"Draft"}}`)
	defer delete(prev)
	testing.expect_value(t, prev, `{"ok":true,"id":1,"edit":"replace_text","revision":0,"argument":{"kind":"text","text":"Draft"}}`)
	testing.expect_value(t, doc.title, "Quarterly results")
	testing.expect_value(t, doc.calls, 0)

	commit, applied := dispatch_edits(frame, nil, nil, source, `{"op":"commit","id":1,"edit":"replace_text","base_revision":0,"argument":{"kind":"text","text":"Draft"}}`)
	defer delete(commit)
	testing.expect(t, applied)
	testing.expect_value(t, commit, `{"ok":true,"id":1,"edit":"replace_text","revision":1}`)

	stale, _ := dispatch_edits(frame, nil, nil, source, `{"op":"commit","id":1,"edit":"replace_text","base_revision":0,"argument":{"kind":"text","text":"Late"}}`)
	defer delete(stale)
	testing.expect_value(t, stale, `{"ok":false,"error":"Stale_Revision","revision":1}`)
	wrong, _ := dispatch_edits(frame, nil, nil, source, `{"op":"commit","id":1,"edit":"replace_text","base_revision":1,"argument":{"kind":"rect","rect":{"x":1,"y":2,"width":3,"height":4}}}`)
	defer delete(wrong)
	testing.expect_value(t, wrong, `{"ok":false,"error":"Wrong_Argument"}`)
	testing.expect_value(t, doc.title, "Draft")
	testing.expect_value(t, doc.calls, 2) // commit + stale only; wrong kind never reached it
}

wire_no_revision :: proc(user_data: rawptr, id: dagda.Object_Id) -> (dagda.Revision, bool) {
	return 0, false
}

@(test)
test_preview_unknown_object_cases :: proc(t: ^testing.T) {
	// An advertised declaration is present for ID 1 in both
	// cases; preview must still report Unknown_Object when the
	// live-object lookup cannot vouch for it.
	doc := Wire_Doc{title = strings.clone("Quarterly results")}
	defer delete(doc.title)
	elements := []dagda.Element{{info = {id = 1, role = "doc.title"}, kind = .Label, text = doc.title}}
	frame, ok := dagda.resolve({elements = elements}, {width = 320, height = 120})
	testing.expect(t, ok)
	defer dagda.frame_destroy(&frame)
	edits := []dagda.Advertised_Edit{{object_id = 1, edit = "replace_text", argument = .Text}}
	request := `{"op":"preview","id":1,"edit":"replace_text","base_revision":0,"argument":{"kind":"text","text":"Draft"}}`

	no_callback := Edit_Source{edits = edits, handler = wire_handle, user_data = &doc}
	rep, _ := dispatch_edits(frame, nil, nil, no_callback, request)
	defer delete(rep)
	testing.expect_value(t, rep, `{"ok":false,"error":"Unknown_Object"}`)

	unknown_id := Edit_Source{edits = edits, handler = wire_handle, user_data = &doc, revision_of = wire_no_revision}
	rep2, _ := dispatch_edits(frame, nil, nil, unknown_id, request)
	defer delete(rep2)
	testing.expect_value(t, rep2, `{"ok":false,"error":"Unknown_Object"}`)
	testing.expect_value(t, doc.calls, 0)
}

@(test)
test_inspect_visible_canvas_bounds :: proc(t: ^testing.T) {
	c: Test_Counter
	canvas := dagda.Canvas{
		size = {width = 960, height = 540},
		elements = {
			{info = {id = 1, role = "clipped"}, kind = .Button, text = "Clipped", bounds = {x = 900, y = 480, width = 200, height = 120}},
			{info = {id = 2, role = "full"}, kind = .Label, text = "Full", bounds = {x = 10, y = 10, width = 100, height = 50}},
			{info = {id = 3, role = "fractional"}, kind = .Label, text = "Frac", bounds = {x = 93.125, y = -40, width = 200.0625, height = 620}},
			{info = {id = 4, role = "edge"}, kind = .Label, text = "Edge", bounds = {x = 960, y = 100, width = 50, height = 50}},
			{info = {id = 5, role = "outside"}, kind = .Label, text = "Out", bounds = {x = 1000, y = 600, width = 50, height = 50}},
			{info = {id = 6, role = "tiny1"}, kind = .Label, text = "Tiny1", bounds = {x = 900, y = 10, width = 0.1, height = 50}},
			{info = {id = 7, role = "tiny2"}, kind = .Label, text = "Tiny2", bounds = {x = 900, y = 100, width = 0.00001, height = 50}},
			{info = {id = 8, role = "pastx"}, kind = .Label, text = "PastX", bounds = {x = 960, y = 10, width = 0.00001, height = 50}},
			{info = {id = 9, role = "pasty"}, kind = .Label, text = "PastY", bounds = {x = 10, y = 540, width = 50, height = 0.00001}},
			{info = {id = 10, role = "thinclip"}, kind = .Label, text = "ThinClip", bounds = {x = 959.99993896484375, y = 10, width = 0.00008, height = 50}},
		},
	}
	frame, ok := dagda.resolve_canvas(canvas, {width = 1200, height = 540})
	testing.expect(t, ok)
	defer dagda.frame_destroy(&frame)

	rep, _ := dispatch(frame, test_counter_handle, &c, `{"op":"inspect"}`)
	defer delete(rep)
	testing.expect(t, strings.contains(rep, `"id":1`))
	testing.expect(t, strings.contains(rep, `"visible_canvas_bounds":{"x":900,"y":480,"width":60,"height":60}`))
	testing.expect(t, strings.contains(rep, `"visible_canvas_bounds":{"x":10,"y":10,"width":100,"height":50}`))
	testing.expect(t, strings.contains(rep, `"visible_canvas_bounds":{"x":93.125,"y":0,"width":200.0625,"height":540}`))
	// Fully contained tiny widths are preserved exactly.
	testing.expect(t, strings.contains(rep, `"visible_canvas_bounds":{"x":900,"y":10,"width":0.1,"height":50}`))
	testing.expect(t, strings.contains(rep, `"visible_canvas_bounds":{"x":900,"y":100,"width":1e-05,"height":50}`))
	// Edge-touching and entirely outside objects report null (twice).
	testing.expect(t, strings.contains(rep, `"visible_canvas_bounds":{"x":959.99994,"y":10,"width":6.1035156e-05,"height":50}`) || strings.contains(rep, `"visible_canvas_bounds":{"x":959.99994,"y":10,"width":0.00006103515625,"height":50}`))
	testing.expect_value(t, strings.count(rep, `"visible_canvas_bounds":null`), 4)
	// Existing fields are still present.
	testing.expect(t, strings.contains(rep, `"canvas_bounds":{"x":900,"y":480,"width":200,"height":120}`))
}

@(test)
test_hit_test_op :: proc(t: ^testing.T) {
	c: Test_Counter
	canvas := dagda.Canvas{
		size = {width = 960, height = 540},
		elements = {
			{info = {id = 0, role = "under"}, kind = .Button, text = "Under", bounds = {x = 0, y = 0, width = 200, height = 200}},
			{info = {id = 2, role = "over"}, kind = .Button, text = "Over", bounds = {x = 100, y = 100, width = 200, height = 200}},
			{info = {id = 3, role = "clipped"}, kind = .Button, text = "Clipped", bounds = {x = 900, y = 480, width = 200, height = 120}},
		},
	}
	frame, ok := dagda.resolve_canvas(canvas, {width = 1200, height = 540})
	testing.expect(t, ok)
	defer dagda.frame_destroy(&frame)

	cases := [][2]string{
		{`{"op":"hit-test","x":270,"y":150}`, `{"ok":true,"id":2}`},   // overlap: last drawn wins
		{`{"op":"hit-test","x":130,"y":10}`, `{"ok":true,"id":0}`},    // ID 0 is a valid hit
		{`{"op":"hit-test","x":1079,"y":520}`, `{"ok":true,"id":3}`},  // partly clipped canvas element
		{`{"op":"hit-test","x":10,"y":270}`, `{"ok":true,"id":null}`}, // letterbox miss
		{`{"op":"hit-test","x":"10","y":270}`, `{"ok":false,"error":"Malformed_Request"}`},
		{`{"op":"hit-test","x":10}`, `{"ok":false,"error":"Malformed_Request"}`},
	}
	for caze in cases {
		rep, applied := dispatch(frame, test_counter_handle, &c, caze[0])
		defer delete(rep)
		testing.expect_value(t, applied, false)
		testing.expect_value(t, rep, caze[1])
	}
	testing.expect_value(t, c.count, 0) // the query changed no app state
}

@(test)
test_hit_test_numeric_tokens :: proc(t: ^testing.T) {
	c: Test_Counter
	canvas := dagda.Canvas{
		size = {width = 960, height = 540},
		elements = {{info = {id = 3, role = "clipped"}, kind = .Button, text = "Clipped", bounds = {x = 900, y = 480, width = 200, height = 120}}},
	}
	viewports := [][2]f32{{1200, 540}, {720, 540}}
	for viewport in viewports {
		frame, ok := dagda.resolve_canvas(canvas, {width = viewport[0], height = viewport[1]})
		testing.expect(t, ok)
		// A huge integer token that is still a finite f32 must
		// not wrap: the point is far outside and simply misses.
		huge, _ := dispatch(frame, test_counter_handle, &c, `{"op":"hit-test","x":18446744073709551746,"y":150}`)
		defer delete(huge)
		testing.expect_value(t, huge, `{"ok":true,"id":null}`)
		// Immediately inside / first outside the clipped edge.
		inside_x := viewport[0] == 1200 ? "1079" : "719"
		outside_x := viewport[0] == 1200 ? "1080" : "720"
		inside_y := viewport[0] == 1200 ? "520" : "450"
		inside_req := fmt.tprintf(`{{"op":"hit-test","x":%s,"y":%s}}`, inside_x, inside_y)
		testing.expect_value(t, inside_req, viewport[0] == 1200 ? `{"op":"hit-test","x":1079,"y":520}` : `{"op":"hit-test","x":719,"y":450}`)
		inside, _ := dispatch(frame, test_counter_handle, &c, inside_req)
		defer delete(inside)
		testing.expect_value(t, inside, `{"ok":true,"id":3}`)
		outside_req := fmt.tprintf(`{{"op":"hit-test","x":%s,"y":%s}}`, outside_x, inside_y)
		testing.expect_value(t, outside_req, viewport[0] == 1200 ? `{"op":"hit-test","x":1080,"y":520}` : `{"op":"hit-test","x":720,"y":450}`)
		outside, _ := dispatch(frame, test_counter_handle, &c, outside_req)
		defer delete(outside)
		testing.expect_value(t, outside, `{"ok":true,"id":null}`)
		// Out of finite f32 range is malformed; fractional and
		// exponent forms stay valid.
		big, _ := dispatch(frame, test_counter_handle, &c, `{"op":"hit-test","x":1e40,"y":150}`)
		defer delete(big)
		testing.expect_value(t, big, `{"ok":false,"error":"Malformed_Request"}`)
		frac, _ := dispatch(frame, test_counter_handle, &c, `{"op":"hit-test","x":1.5e2,"y":150}`)
		defer delete(frac)
		testing.expect_value(t, frac, `{"ok":true,"id":null}`)
		dagda.frame_destroy(&frame)
	}
}

@(test)
test_hit_test_f32_max_coordinates :: proc(t: ^testing.T) {
	c: Test_Counter
	frame, ok := dagda.resolve(dagda.View{elements = {{info = {id = 0, role = "a"}, kind = .Button, text = "A"}}}, {width = 1200, height = 540})
	testing.expect(t, ok)
	defer dagda.frame_destroy(&frame)
	cases := []string{
		`{"op":"hit-test","x":340282346638528859811704183484516925440,"y":150}`,
		`{"op":"hit-test","x":-340282346638528859811704183484516925440,"y":150}`,
	}
	for req in cases {
		rep, _ := dispatch(frame, test_counter_handle, &c, req)
		defer delete(rep)
		testing.expect_value(t, rep, `{"ok":true,"id":null}`)
	}
	big, _ := dispatch(frame, test_counter_handle, &c, `{"op":"hit-test","x":1e40,"y":150}`)
	defer delete(big)
	testing.expect_value(t, big, `{"ok":false,"error":"Malformed_Request"}`)
}

@(test)
test_inspect_bounds_exact_round_trip :: proc(t: ^testing.T) {
	c: Test_Counter
	canvas := dagda.Canvas{
		size = {width = 960, height = 540},
		elements = {{info = {id = 5, role = "tiny"}, kind = .Button, text = "Tiny", bounds = {x = 32.001953125, y = 10, width = 0.001953125, height = 50}}},
	}
	frame, ok := dagda.resolve_canvas(canvas, {width = 960, height = 540})
	testing.expect(t, ok)
	defer dagda.frame_destroy(&frame)
	expected_bounds := `"bounds":{"x":32.001953,"y":10,"width":0.001953125,"height":50}`
	// Role-filtered and unfiltered inspection agree exactly.
	filtered, _ := dispatch(frame, test_counter_handle, &c, `{"op":"inspect","role":"tiny"}`)
	defer delete(filtered)
	testing.expect(t, strings.contains(filtered, expected_bounds))
	all, _ := dispatch(frame, test_counter_handle, &c, `{"op":"inspect"}`)
	defer delete(all)
	testing.expect(t, strings.contains(all, expected_bounds))
	// The reported centre hits; the exact right edge misses.
	centre, _ := dispatch(frame, test_counter_handle, &c, `{"op":"hit-test","x":32.0029296875,"y":35}`)
	defer delete(centre)
	testing.expect_value(t, centre, `{"ok":true,"id":5}`)
	edge, _ := dispatch(frame, test_counter_handle, &c, `{"op":"hit-test","x":32.00390625,"y":35}`)
	defer delete(edge)
	testing.expect_value(t, edge, `{"ok":true,"id":null}`)
}

@(test)
test_dispatch_edits_optional_validator :: proc(t: ^testing.T) {
	Val_Doc :: struct {
		text:           string,
		rev:            dagda.Revision,
		undo_depth:     int,
		composing:      bool,
		validate_calls: int,
		handler_calls:  int,
	}
	rev_of :: proc(user_data: rawptr, id: dagda.Object_Id) -> (dagda.Revision, bool) {
		doc := (^Val_Doc)(user_data)
		return doc.rev, id == 1
	}
	validate_fn :: proc(user_data: rawptr, target: dagda.Action_Target, edit: string, arg: dagda.Edit_Argument) -> dagda.Edit_Result {
		doc := (^Val_Doc)(user_data)
		doc.validate_calls += 1
		if edit != "rename" || arg.kind != .Text {
			return .Not_Handled
		}
		if arg.text == doc.text || len(arg.text) == 0 {
			return .Not_Handled
		}
		return .Applied
	}
	handle_fn :: proc(user_data: rawptr, target: dagda.Action_Target, edit: string, arg: dagda.Edit_Argument) -> dagda.Edit_Result {
		doc := (^Val_Doc)(user_data)
		doc.handler_calls += 1
		if target.base_revision != doc.rev {
			return .Stale_Revision
		}
		if doc.composing {
			return .Busy_Composing
		}
		if arg.text == doc.text || len(arg.text) == 0 {
			return .Not_Handled
		}
		delete(doc.text)
		doc.text = strings.clone(arg.text)
		doc.rev += 1
		doc.undo_depth += 1
		return .Applied
	}

	doc := Val_Doc{text = strings.clone("Report")}
	defer delete(doc.text)
	elements := []dagda.Element{{info = {id = 1, role = "heading"}, kind = .Label, text = doc.text}}
	frame, ok := dagda.resolve({elements = elements}, {width = 320, height = 120})
	testing.expect(t, ok)
	defer dagda.frame_destroy(&frame)

	edits := []dagda.Advertised_Edit{{object_id = 1, edit = "rename", argument = .Text}}

	// 1. Nil validator preserves existing behavior: no-op previews ok, commit returns Not_Handled.
	no_val := Edit_Source{edits = edits, handler = handle_fn, user_data = &doc, revision_of = rev_of}
	p0, app0 := dispatch_edits(frame, nil, nil, no_val, `{"op":"preview","id":1,"edit":"rename","base_revision":0,"argument":{"kind":"text","text":"Report"}}`)
	defer delete(p0)
	testing.expect_value(t, app0, false)
	testing.expect_value(t, p0, `{"ok":true,"id":1,"edit":"rename","revision":0,"argument":{"kind":"text","text":"Report"}}`)
	c0, appc0 := dispatch_edits(frame, nil, nil, no_val, `{"op":"commit","id":1,"edit":"rename","base_revision":0,"argument":{"kind":"text","text":"Report"}}`)
	defer delete(c0)
	testing.expect_value(t, appc0, false)
	testing.expect_value(t, c0, `{"ok":false,"error":"Not_Handled"}`)
	testing.expect_value(t, doc.handler_calls, 1)
	doc.handler_calls = 0

	// 2. With validator installed, preview and commit share identical precondition order:
	//    live object + revision first (even when edit name or argument is also invalid),
	//    then declaration and argument checks, then validate.
	with_val := Edit_Source{edits = edits, handler = handle_fn, validate = validate_fn, user_data = &doc, revision_of = rev_of}
	for req_and_err in ([?]struct{ req, want: string }{
		// Stale revision takes precedence over Unknown_Edit and Wrong_Argument on both preview and commit.
		{`{"op":"preview","id":1,"edit":"bogus","base_revision":9,"argument":{"kind":"none"}}`, `{"ok":false,"error":"Stale_Revision","revision":0}`},
		{`{"op":"commit","id":1,"edit":"bogus","base_revision":9,"argument":{"kind":"none"}}`, `{"ok":false,"error":"Stale_Revision","revision":0}`},
		{`{"op":"preview","id":1,"edit":"rename","base_revision":9,"argument":{"kind":"none"}}`, `{"ok":false,"error":"Stale_Revision","revision":0}`},
		{`{"op":"commit","id":1,"edit":"rename","base_revision":9,"argument":{"kind":"none"}}`, `{"ok":false,"error":"Stale_Revision","revision":0}`},
		// Unknown object (revision_of reports unknown) returns Unknown_Object on both preview and commit.
		{`{"op":"preview","id":99,"edit":"rename","base_revision":0,"argument":{"kind":"text","text":"New"}}`, `{"ok":false,"error":"Unknown_Object"}`},
		{`{"op":"commit","id":99,"edit":"rename","base_revision":0,"argument":{"kind":"text","text":"New"}}`, `{"ok":false,"error":"Unknown_Object"}`},
		// At current revision, declaration and argument checks still run before validate.
		{`{"op":"preview","id":1,"edit":"bogus","base_revision":0,"argument":{"kind":"text","text":"New"}}`, `{"ok":false,"error":"Unknown_Edit"}`},
		{`{"op":"commit","id":1,"edit":"bogus","base_revision":0,"argument":{"kind":"text","text":"New"}}`, `{"ok":false,"error":"Unknown_Edit"}`},
		{`{"op":"preview","id":1,"edit":"rename","base_revision":0,"argument":{"kind":"none"}}`, `{"ok":false,"error":"Wrong_Argument"}`},
		{`{"op":"commit","id":1,"edit":"rename","base_revision":0,"argument":{"kind":"none"}}`, `{"ok":false,"error":"Wrong_Argument"}`},
		{`{"op":"preview","id":1,"edit":"rename","base_revision":9,"argument":{"kind":"text","text":"New"}}`, `{"ok":false,"error":"Stale_Revision","revision":0}`},
		{`{"op":"commit","id":1,"edit":"rename","base_revision":9,"argument":{"kind":"text","text":"New"}}`, `{"ok":false,"error":"Stale_Revision","revision":0}`},
	}) {
		rep, app := dispatch_edits(frame, nil, nil, with_val, req_and_err.req)
		testing.expect_value(t, app, false)
		testing.expect_value(t, rep, req_and_err.want)
		delete(rep)
	}
	// When revision_of is absent (nil), both preview and validator-enabled commit return Unknown_Object
	// before either validate or handler runs.
	no_rev := Edit_Source{edits = edits, handler = handle_fn, validate = validate_fn, user_data = &doc, revision_of = nil}
	for req in ([?]string{
		`{"op":"preview","id":1,"edit":"rename","base_revision":0,"argument":{"kind":"text","text":"New"}}`,
		`{"op":"commit","id":1,"edit":"rename","base_revision":0,"argument":{"kind":"text","text":"New"}}`,
	}) {
		rep, app := dispatch_edits(frame, nil, nil, no_rev, req)
		testing.expect_value(t, app, false)
		testing.expect_value(t, rep, `{"ok":false,"error":"Unknown_Object"}`)
		delete(rep)
	}
	testing.expect_value(t, doc.validate_calls, 0)
	testing.expect_value(t, doc.handler_calls, 0)

	// 3. Unchanged state gives the same refusal at preview and commit; handler is not called.
	p1, app1 := dispatch_edits(frame, nil, nil, with_val, `{"op":"preview","id":1,"edit":"rename","base_revision":0,"argument":{"kind":"text","text":"Report"}}`)
	defer delete(p1)
	testing.expect_value(t, app1, false)
	testing.expect_value(t, p1, `{"ok":false,"error":"Not_Handled"}`)
	c1, appc1 := dispatch_edits(frame, nil, nil, with_val, `{"op":"commit","id":1,"edit":"rename","base_revision":0,"argument":{"kind":"text","text":"Report"}}`)
	defer delete(c1)
	testing.expect_value(t, appc1, false)
	testing.expect_value(t, c1, `{"ok":false,"error":"Not_Handled"}`)
	testing.expect_value(t, doc.validate_calls, 2)
	testing.expect_value(t, doc.handler_calls, 0)

	// 4. Commit-time Busy_Composing remains available while preview still succeeds during composition.
	doc.composing = true
	p_comp, _ := dispatch_edits(frame, nil, nil, with_val, `{"op":"preview","id":1,"edit":"rename","base_revision":0,"argument":{"kind":"text","text":"Draft"}}`)
	defer delete(p_comp)
	testing.expect_value(t, p_comp, `{"ok":true,"id":1,"edit":"rename","revision":0,"argument":{"kind":"text","text":"Draft"}}`)
	c_comp, app_comp := dispatch_edits(frame, nil, nil, with_val, `{"op":"commit","id":1,"edit":"rename","base_revision":0,"argument":{"kind":"text","text":"Draft"}}`)
	defer delete(c_comp)
	testing.expect_value(t, app_comp, false)
	testing.expect_value(t, c_comp, `{"ok":false,"error":"Busy_Composing"}`)
	testing.expect_value(t, doc.text, "Report")
	testing.expect_value(t, doc.rev, dagda.Revision(0))
	testing.expect_value(t, doc.undo_depth, 0)
	doc.composing = false

	// 5. Valid preview leaves state untouched; matching commit revalidates and applies once.
	p2, app2 := dispatch_edits(frame, nil, nil, with_val, `{"op":"preview","id":1,"edit":"rename","base_revision":0,"argument":{"kind":"text","text":"Updated"}}`)
	defer delete(p2)
	testing.expect_value(t, app2, false)
	testing.expect_value(t, p2, `{"ok":true,"id":1,"edit":"rename","revision":0,"argument":{"kind":"text","text":"Updated"}}`)
	testing.expect_value(t, doc.text, "Report")
	testing.expect_value(t, doc.rev, dagda.Revision(0))
	testing.expect_value(t, doc.undo_depth, 0)

	c2, appc2 := dispatch_edits(frame, nil, nil, with_val, `{"op":"commit","id":1,"edit":"rename","base_revision":0,"argument":{"kind":"text","text":"Updated"}}`)
	defer delete(c2)
	testing.expect_value(t, appc2, true)
	testing.expect_value(t, c2, `{"ok":true,"id":1,"edit":"rename","revision":1}`)
	testing.expect_value(t, doc.text, "Updated")
	testing.expect_value(t, doc.rev, dagda.Revision(1))
	testing.expect_value(t, doc.undo_depth, 1)

	// 6. Change after preview causes commit to revalidate and report current refusal (at same revision)
	//    or Stale_Revision (when revision advanced).
	p3, _ := dispatch_edits(frame, nil, nil, with_val, `{"op":"preview","id":1,"edit":"rename","base_revision":1,"argument":{"kind":"text","text":"Target"}}`)
	defer delete(p3)
	testing.expect_value(t, p3, `{"ok":true,"id":1,"edit":"rename","revision":1,"argument":{"kind":"text","text":"Target"}}`)
	// Simulate concurrent state change matching "Target" at same revision: validator now refuses.
	delete(doc.text)
	doc.text = strings.clone("Target")
	c3, appc3 := dispatch_edits(frame, nil, nil, with_val, `{"op":"commit","id":1,"edit":"rename","base_revision":1,"argument":{"kind":"text","text":"Target"}}`)
	defer delete(c3)
	testing.expect_value(t, appc3, false)
	testing.expect_value(t, c3, `{"ok":false,"error":"Not_Handled"}`)
	// Simulate revision bump: commit reports Stale_Revision with current revision.
	doc.rev = 2
	c4, appc4 := dispatch_edits(frame, nil, nil, with_val, `{"op":"commit","id":1,"edit":"rename","base_revision":1,"argument":{"kind":"text","text":"Another"}}`)
	defer delete(c4)
	testing.expect_value(t, appc4, false)
	testing.expect_value(t, c4, `{"ok":false,"error":"Stale_Revision","revision":2}`)
}

@(test)
test_server_stop_and_reuse_same_instance :: proc(t: ^testing.T) {
	Host_State :: struct {
		counter: Test_Counter,
		frame:   dagda.Frame,
	}
	hs: Host_State
	ok: bool
	hs.frame, ok = dagda.resolve(test_counter_view(&hs.counter), {width = 360, height = 180})
	testing.expect(t, ok)
	defer dagda.frame_destroy(&hs.frame)

	rebuild :: proc(ctx: rawptr) -> bool {
		s := (^Host_State)(ctx)
		dagda.frame_destroy(&s.frame)
		frame, resolved := dagda.resolve(test_counter_view(&s.counter), {width = 360, height = 180})
		if !resolved {
			return false
		}
		s.frame = frame
		return true
	}

	sock_dir := fmt.tprintf("/tmp/dagda-drv-reuse-%d", os.get_pid())
	_ = os.make_directory(sock_dir)
	defer _ = os.remove(sock_dir)
	sock_path := fmt.tprintf("%s/app.sock", sock_dir)

	srv: Server
	defer server_stop(&srv)

	// Cycle 1: start, serve a client, stop while client connection was allocated, verify endpoint cleanup.
	if !testing.expect(t, server_start(&srv, sock_path)) {
		return
	}
	testing.expect(t, os.exists(sock_path))

	fd1, conn1_ok := connect_unix(sock_path)
	if !testing.expect(t, conn1_ok) {
		return
	}
	defer close_socket(fd1)

	testing.expect(t, write_all(fd1, "{\"op\":\"invoke\",\"id\":2,\"action\":\"activate\"}\n"))
	applied1 := false
	for _ in 0 ..< 8 {
		a, failed := server_poll(&srv, &hs.frame, test_counter_handle, &hs.counter, &hs, rebuild)
		testing.expect(t, !failed)
		if a {
			applied1 = true
			break
		}
	}
	testing.expect(t, applied1)

	r1 := Line_Reader{fd = fd1}
	rep1, ok1 := read_line(&r1)
	defer delete(rep1)
	testing.expect(t, ok1)
	testing.expect_value(t, rep1, `{"ok":true,"id":2,"action":"activate"}`)

	server_stop(&srv)
	testing.expect(t, !srv.active)
	testing.expect(t, len(srv.clients) == 0 && cap(srv.clients) == 0 && raw_data(srv.clients) == nil)
	testing.expect(t, !os.exists(sock_path), "endpoint must be cleaned up after first server_stop")

	// Cycle 2: restart the exact same Server instance and serve a second client.
	if !testing.expect(t, server_start(&srv, sock_path)) {
		return
	}
	testing.expect(t, os.exists(sock_path))

	fd2, conn2_ok := connect_unix(sock_path)
	if !testing.expect(t, conn2_ok) {
		return
	}
	defer close_socket(fd2)

	testing.expect(t, write_all(fd2, "{\"op\":\"inspect\",\"role\":\"counter.value\"}\n"))
	for _ in 0 ..< 8 {
		_, failed := server_poll(&srv, &hs.frame, test_counter_handle, &hs.counter, &hs, rebuild)
		testing.expect(t, !failed)
	}

	r2 := Line_Reader{fd = fd2}
	rep2, ok2 := read_line(&r2)
	defer delete(rep2)
	testing.expect(t, ok2)
	testing.expect_value(t, rep2, `{"ok":true,"elements":[{"id":1,"role":"counter.value","kind":"label","text":"1","bounds":{"x":16,"y":16,"width":328,"height":40},"actions":[]}]}`)

	server_stop(&srv)
	testing.expect(t, !srv.active)
	testing.expect(t, len(srv.clients) == 0 && cap(srv.clients) == 0 && raw_data(srv.clients) == nil)
	testing.expect(t, !os.exists(sock_path), "endpoint must be cleaned up after second server_stop")
}

@(private = "file")
Scripted_Send_Mode :: enum {
	Partial_Then_Again,
	Partial_Then_Terminal_Error,
}

@(private = "file", thread_local)
scripted_send_mode: Scripted_Send_Mode

@(private = "file", thread_local)
scripted_send_calls: int

@(private = "file")
scripted_test_send :: proc(fd: Socket_Handle, data: rawptr, length: int) -> (int, Socket_Error) {
	step := scripted_send_calls
	scripted_send_calls += 1
	switch scripted_send_mode {
	case .Partial_Then_Again:
		switch step {
		case 0:
			return socket_send(fd, data, min(length, 7))
		case 1:
			return 0, .Again
		case 2:
			return socket_send(fd, data, min(length, 9))
		case 3:
			return 0, .Again
		case:
			return socket_send(fd, data, length)
		}
	case .Partial_Then_Terminal_Error:
		switch step {
		case 0:
			return socket_send(fd, data, min(length, 5))
		case:
			return 0, .Other
		}
	}
	return 0, .Other
}

@(test)
test_server_preserves_pending_reply_on_again_and_drops_on_terminal_error :: proc(t: ^testing.T) {
	Host_State :: struct {
		counter: Test_Counter,
		frame:   dagda.Frame,
	}
	hs: Host_State
	ok: bool
	hs.frame, ok = dagda.resolve(test_counter_view(&hs.counter), {width = 360, height = 180})
	testing.expect(t, ok)
	defer dagda.frame_destroy(&hs.frame)

	rebuild :: proc(ctx: rawptr) -> bool {
		s := (^Host_State)(ctx)
		dagda.frame_destroy(&s.frame)
		frame, resolved := dagda.resolve(test_counter_view(&s.counter), {width = 360, height = 180})
		if !resolved {
			return false
		}
		s.frame = frame
		return true
	}

	sock_dir := fmt.tprintf("/tmp/dagda-drv-again-%d", os.get_pid())
	_ = os.make_directory(sock_dir)
	defer _ = os.remove(sock_dir)
	sock_path := fmt.tprintf("%s/app.sock", sock_dir)

	srv: Server
	if !testing.expect(t, server_start(&srv, sock_path)) {
		return
	}
	defer server_stop(&srv)

	defer {
		server_send_override = nil
		scripted_send_calls = 0
	}

	// 1. Partial write followed by .Again must keep the connection and unsent
	//    bytes and resume on later writable polls until the full reply arrives.
	expected_reply :: `{"ok":true,"id":2,"action":"activate"}`
	expected_wire_len :: len(expected_reply) + 1 // newline-framed

	fd1, conn1_ok := connect_unix(sock_path)
	if !testing.expect(t, conn1_ok) {
		return
	}
	defer close_socket(fd1)

	testing.expect(t, write_all(fd1, "{\"op\":\"invoke\",\"id\":2,\"action\":\"activate\"}\n"))

	scripted_send_mode = .Partial_Then_Again
	scripted_send_calls = 0
	server_send_override = scripted_test_send

	// Poll 1: accepts, reads request, runs action once, writes 7 bytes, hits .Again.
	applied1, failed1 := server_poll(&srv, &hs.frame, test_counter_handle, &hs.counter, &hs, rebuild)
	testing.expect_value(t, applied1, true)
	testing.expect_value(t, failed1, false)
	testing.expect_value(t, hs.counter.count, 1)
	testing.expect_value(t, scripted_send_calls, 2)
	if !testing.expect_value(t, len(srv.clients), 1) {
		return
	}
	testing.expect_value(t, len(srv.clients[0].out_buf), expected_wire_len - 7)
	testing.expect_value(t, srv.clients[0].out_sent, 0)

	// Poll 2 (writable): writes 9 more bytes, hits .Again a second time.
	applied2, failed2 := server_poll(&srv, &hs.frame, test_counter_handle, &hs.counter, &hs, rebuild)
	testing.expect_value(t, applied2, false)
	testing.expect_value(t, failed2, false)
	testing.expect_value(t, hs.counter.count, 1)
	testing.expect_value(t, scripted_send_calls, 4)
	if !testing.expect_value(t, len(srv.clients), 1) {
		return
	}
	testing.expect_value(t, len(srv.clients[0].out_buf), expected_wire_len - 16)
	testing.expect_value(t, srv.clients[0].out_sent, 0)

	// Poll 3 (writable): flushes the remaining bytes including the trailing '\n'.
	applied3, failed3 := server_poll(&srv, &hs.frame, test_counter_handle, &hs.counter, &hs, rebuild)
	testing.expect_value(t, applied3, false)
	testing.expect_value(t, failed3, false)
	testing.expect_value(t, hs.counter.count, 1)
	testing.expect_value(t, scripted_send_calls, 5)
	if !testing.expect_value(t, len(srv.clients), 1) {
		return
	}
	testing.expect_value(t, len(srv.clients[0].out_buf), 0)

	r1 := Line_Reader{fd = fd1}
	rep1, ok1 := read_line(&r1)
	defer delete(rep1)
	testing.expect(t, ok1)
	testing.expect_value(t, rep1, expected_reply)
	testing.expect_value(t, r1.start, r1.end) // no trailing garbage bytes

	// The same connection stays usable and reflects exactly one action execution.
	server_send_override = nil
	testing.expect(t, write_all(fd1, "{\"op\":\"inspect\",\"role\":\"counter.value\"}\n"))
	applied4, failed4 := server_poll(&srv, &hs.frame, test_counter_handle, &hs.counter, &hs, rebuild)
	testing.expect_value(t, applied4, false)
	testing.expect_value(t, failed4, false)
	rep2, ok2 := read_line(&r1)
	defer delete(rep2)
	testing.expect(t, ok2)
	testing.expect_value(t, rep2, `{"ok":true,"elements":[{"id":1,"role":"counter.value","kind":"label","text":"1","bounds":{"x":16,"y":16,"width":328,"height":40},"actions":[]}]}`)
	testing.expect_value(t, hs.counter.count, 1)

	// 2. A genuine terminal send error (.Other) still drops the connection.
	fd2, conn2_ok := connect_unix(sock_path)
	if !testing.expect(t, conn2_ok) {
		return
	}
	defer close_socket(fd2)

	testing.expect(t, write_all(fd2, "{\"op\":\"inspect\",\"role\":\"counter.value\"}\n"))
	scripted_send_mode = .Partial_Then_Terminal_Error
	scripted_send_calls = 0
	server_send_override = scripted_test_send

	_, failed5 := server_poll(&srv, &hs.frame, test_counter_handle, &hs.counter, &hs, rebuild)
	testing.expect_value(t, failed5, false)
	testing.expect_value(t, scripted_send_calls, 2)
	testing.expect_value(t, len(srv.clients), 1) // fd2 dropped; only fd1 remains

	r2 := Line_Reader{fd = fd2}
	rep3, ok3 := read_line(&r2)
	defer delete(rep3)
	testing.expect_value(t, ok3, false) // server closed fd2 after terminal send error
}

@(test)
test_inspect_label_style :: proc(t: ^testing.T) {
	// Unstyled elements serialize exactly as before; a styled one gains
	// "style" with only its explicit fields, before "actions".
	c: Test_Counter
	elements := []dagda.Element{
		{info = {id = 1, role = "plain"}, kind = .Label, text = "A"},
		{info = {id = 2, role = "styled"}, kind = .Label, text = "B"},
		{info = {id = 3, role = "full"}, kind = .Label, text = "C"},
	}
	frame, ok := dagda.resolve({elements = elements}, {width = 320, height = 200})
	testing.expect(t, ok)
	defer dagda.frame_destroy(&frame)
	frame.label_styles = []dagda.Label_Style_Entry{
		{id = 2, style = {align = .Right}},
		{id = 3, style = {box = .None, color = dagda.Color{255, 206, 84, 128}, font_size = 40.5, align = .Center, valign = .Middle}},
	}

	plain, _ := dispatch(frame, test_counter_handle, &c, `{"op":"inspect","role":"plain"}`)
	defer delete(plain)
	testing.expect_value(t, plain, `{"ok":true,"elements":[{"id":1,"role":"plain","kind":"label","text":"A","bounds":{"x":16,"y":16,"width":288,"height":40},"actions":[]}]}`)
	styled, _ := dispatch(frame, test_counter_handle, &c, `{"op":"inspect","role":"styled"}`)
	defer delete(styled)
	testing.expect_value(t, styled, `{"ok":true,"elements":[{"id":2,"role":"styled","kind":"label","text":"B","bounds":{"x":16,"y":64,"width":288,"height":40},"style":{"align":"right"},"actions":[]}]}`)
	full, _ := dispatch(frame, test_counter_handle, &c, `{"op":"inspect","role":"full"}`)
	defer delete(full)
	testing.expect_value(t, full, `{"ok":true,"elements":[{"id":3,"role":"full","kind":"label","text":"C","bounds":{"x":16,"y":112,"width":288,"height":40},"style":{"box":"none","color":{"r":255,"g":206,"b":84,"a":128},"font_size":40.5,"align":"center","valign":"middle"},"actions":[]}]}`)
}

@(test)
test_inspect_toggle_buttons :: proc(t: ^testing.T) {
	// Ordinary buttons serialize identically to before (no "toggle" key).
	// Toggle buttons expose "toggle":"off"|"on"|"mixed" before "actions".
	// Non-button elements ignore toggle entries even if their ID appears.
	c: Test_Counter
	elements := []dagda.Element{
		{info = {id = 1, role = "plain"}, kind = .Button, text = "Plain"},
		{info = {id = 2, role = "bold"}, kind = .Button, text = "Bold"},
		{info = {id = 3, role = "italic"}, kind = .Button, text = "Italic"},
		{info = {id = 4, role = "under"}, kind = .Button, text = "Underline"},
		{info = {id = 5, role = "lbl"}, kind = .Label, text = "Text"},
	}
	frame, ok := dagda.resolve({elements = elements}, {width = 320, height = 300})
	testing.expect(t, ok)
	defer dagda.frame_destroy(&frame)
	frame.toggle_buttons = []dagda.Toggle_Button{
		{id = 2, state = .Off},
		{id = 3, state = .On},
		{id = 4, state = .Mixed},
		{id = 5, state = .On}, // non-button must omit "toggle"
	}

	plain, _ := dispatch(frame, test_counter_handle, &c, `{"op":"inspect","role":"plain"}`)
	defer delete(plain)
	testing.expect_value(t, plain, `{"ok":true,"elements":[{"id":1,"role":"plain","kind":"button","text":"Plain","bounds":{"x":16,"y":16,"width":288,"height":40},"actions":["activate"]}]}`)

	off_rep, _ := dispatch(frame, test_counter_handle, &c, `{"op":"inspect","role":"bold"}`)
	defer delete(off_rep)
	testing.expect_value(t, off_rep, `{"ok":true,"elements":[{"id":2,"role":"bold","kind":"button","text":"Bold","bounds":{"x":16,"y":64,"width":288,"height":40},"toggle":"off","actions":["activate"]}]}`)

	on_rep, _ := dispatch(frame, test_counter_handle, &c, `{"op":"inspect","role":"italic"}`)
	defer delete(on_rep)
	testing.expect_value(t, on_rep, `{"ok":true,"elements":[{"id":3,"role":"italic","kind":"button","text":"Italic","bounds":{"x":16,"y":112,"width":288,"height":40},"toggle":"on","actions":["activate"]}]}`)

	mix_rep, _ := dispatch(frame, test_counter_handle, &c, `{"op":"inspect","role":"under"}`)
	defer delete(mix_rep)
	testing.expect_value(t, mix_rep, `{"ok":true,"elements":[{"id":4,"role":"under","kind":"button","text":"Underline","bounds":{"x":16,"y":160,"width":288,"height":40},"toggle":"mixed","actions":["activate"]}]}`)

	lbl_rep, _ := dispatch(frame, test_counter_handle, &c, `{"op":"inspect","role":"lbl"}`)
	defer delete(lbl_rep)
	testing.expect_value(t, lbl_rep, `{"ok":true,"elements":[{"id":5,"role":"lbl","kind":"label","text":"Text","bounds":{"x":16,"y":208,"width":288,"height":40},"actions":[]}]}`)
}

@(test)
test_inspect_menu_checks :: proc(t: ^testing.T) {
	// Items with a bound state expose "checked":true|false before "actions",
	// enabled (button) or disabled (label). Everything else serializes
	// exactly as before, including an entry whose state is unbound.
	c: Test_Counter
	elements := []dagda.Element{
		{info = {id = 1, role = "light"}, kind = .Button, text = "Light"},
		{info = {id = 2, role = "dark"}, kind = .Button, text = "Dark"},
		{info = {id = 3, role = "apply"}, kind = .Button, text = "Apply"},
		{info = {id = 4, role = "hc"}, kind = .Label, text = "High Contrast"},
	}
	frame, ok := dagda.resolve({elements = elements}, {width = 320, height = 300})
	testing.expect(t, ok)
	defer dagda.frame_destroy(&frame)
	frame.menu_checks = []dagda.Menu_Check{{id = 1, checked = false}, {id = 2, checked = true}, {id = 3}, {id = 4, checked = true}}

	light, _ := dispatch(frame, test_counter_handle, &c, `{"op":"inspect","role":"light"}`)
	defer delete(light)
	testing.expect_value(t, light, `{"ok":true,"elements":[{"id":1,"role":"light","kind":"button","text":"Light","bounds":{"x":16,"y":16,"width":288,"height":40},"checked":false,"actions":["activate"]}]}`)
	dark, _ := dispatch(frame, test_counter_handle, &c, `{"op":"inspect","role":"dark"}`)
	defer delete(dark)
	testing.expect_value(t, dark, `{"ok":true,"elements":[{"id":2,"role":"dark","kind":"button","text":"Dark","bounds":{"x":16,"y":64,"width":288,"height":40},"checked":true,"actions":["activate"]}]}`)
	apply, _ := dispatch(frame, test_counter_handle, &c, `{"op":"inspect","role":"apply"}`)
	defer delete(apply)
	testing.expect_value(t, apply, `{"ok":true,"elements":[{"id":3,"role":"apply","kind":"button","text":"Apply","bounds":{"x":16,"y":112,"width":288,"height":40},"actions":["activate"]}]}`)
	hc, _ := dispatch(frame, test_counter_handle, &c, `{"op":"inspect","role":"hc"}`)
	defer delete(hc)
	testing.expect_value(t, hc, `{"ok":true,"elements":[{"id":4,"role":"hc","kind":"label","text":"High Contrast","bounds":{"x":16,"y":160,"width":288,"height":40},"checked":true,"actions":[]}]}`)
}

@(test)
test_inspect_menu_tree :: proc(t: ^testing.T) {
	// A submenu row reports "submenu":true; an item inside one reports its
	// "menu_parent"; a row that is both reports both; others are unchanged.
	c: Test_Counter
	elements := []dagda.Element{
		{info = {id = 1, role = "plain"}, kind = .Button, text = "Plain"},
		{info = {id = 2, role = "parent"}, kind = .Button, text = "Arrange"},
		{info = {id = 3, role = "both"}, kind = .Button, text = "Align"},
		{info = {id = 4, role = "leaf"}, kind = .Button, text = "Center"},
	}
	frame, ok := dagda.resolve({elements = elements}, {width = 320, height = 300})
	testing.expect(t, ok)
	defer dagda.frame_destroy(&frame)
	frame.menu_tree = []dagda.Menu_Tree_Entry{{id = 2, submenu = true}, {id = 3, parent = 2, has_parent = true, submenu = true}, {id = 4, parent = 3, has_parent = true}}
	plain, _ := dispatch(frame, test_counter_handle, &c, `{"op":"inspect","role":"plain"}`)
	defer delete(plain)
	testing.expect_value(t, plain, `{"ok":true,"elements":[{"id":1,"role":"plain","kind":"button","text":"Plain","bounds":{"x":16,"y":16,"width":288,"height":40},"actions":["activate"]}]}`)
	both, _ := dispatch(frame, test_counter_handle, &c, `{"op":"inspect","role":"both"}`)
	defer delete(both)
	testing.expect_value(t, both, `{"ok":true,"elements":[{"id":3,"role":"both","kind":"button","text":"Align","bounds":{"x":16,"y":112,"width":288,"height":40},"submenu":true,"menu_parent":2,"actions":["activate"]}]}`)
	leaf, _ := dispatch(frame, test_counter_handle, &c, `{"op":"inspect","role":"leaf"}`)
	defer delete(leaf)
	testing.expect_value(t, leaf, `{"ok":true,"elements":[{"id":4,"role":"leaf","kind":"button","text":"Center","bounds":{"x":16,"y":160,"width":288,"height":40},"menu_parent":3,"actions":["activate"]}]}`)
}
