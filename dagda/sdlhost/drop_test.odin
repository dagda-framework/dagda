#+test
package sdlhost

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// Tests for GH #131: file drops, canvas/letterbox mapping, optional drop hover,
// multi-file batches, and DROP_TEXT coexistence with editable fields.

@(private = "file")
DRP_SLIDE_ID :: dagda.Object_Id(1)
@(private = "file")
DRP_PANEL_ID :: dagda.Object_Id(2)
@(private = "file")
DRP_FIELD_ID :: dagda.Object_Id(3)

@(private = "file")
Drop_Test_App :: struct {
	field_text:    string,
	field_buf:     [128]u8,
	editable:      [1]dagda.Object_Id,
	elements:      [3]dagda.Canvas_Element,
	drop_calls:    int,
	last_point:    dagda.Point,
	last_in_canvas: bool,
	last_has_tgt:  bool,
	last_tgt:      dagda.Object_Id,
	last_origin:   Action_Origin,
	dropped_paths: [dynamic]string,
	hover_phases:  [dynamic]Drop_Phase,
	hover_targets: [dynamic]dagda.Object_Id,
	hover_in_cvs:  [dynamic]bool,
	commits:       int,
}

@(private = "file")
drop_test_destroy :: proc(a: ^Drop_Test_App) {
	for p in a.dropped_paths {
		delete(p)
	}
	delete(a.dropped_paths)
	delete(a.hover_phases)
	delete(a.hover_targets)
	delete(a.hover_in_cvs)
}

@(private = "file")
drop_test_canvas :: proc(data: rawptr) -> dagda.Canvas {
	a := (^Drop_Test_App)(data)
	a.elements = {
		{info = {id = DRP_PANEL_ID, role = "drop.panel"}, kind = .Button, text = "Panel", bounds = {0, 0, 100, 200}},
		{info = {id = DRP_SLIDE_ID, role = "drop.slide"}, kind = .Button, text = "Slide", bounds = {100, 0, 300, 200}},
		{info = {id = DRP_FIELD_ID, role = "drop.field"}, kind = .Label, text = a.field_text, bounds = {120, 40, 200, 40}},
	}
	return {size = {400, 200}, elements = a.elements[:]}
}

@(private = "file")
drop_test_commit :: proc(data: rawptr, id: dagda.Object_Id, new_text: string) -> bool {
	a := (^Drop_Test_App)(data)
	if id != DRP_FIELD_ID || len(new_text) > len(a.field_buf) {
		return false
	}
	copy(a.field_buf[:], new_text)
	a.field_text = string(a.field_buf[:len(new_text)])
	a.commits += 1
	return true
}

@(private = "file")
drop_test_on_file :: proc(data: rawptr, ev: File_Drop_Event) -> bool {
	a := (^Drop_Test_App)(data)
	a.drop_calls += 1
	a.last_point = ev.point
	a.last_in_canvas = ev.in_canvas
	a.last_has_tgt = ev.has_target
	a.last_tgt = ev.target_id
	a.last_origin = current_action_origin()
	for p in a.dropped_paths {
		delete(p)
	}
	clear(&a.dropped_paths)
	for p in ev.paths {
		append(&a.dropped_paths, strings.clone(p))
	}
	return true
}

@(private = "file")
drop_test_on_hover :: proc(data: rawptr, ev: Drop_Hover_Event) -> bool {
	a := (^Drop_Test_App)(data)
	append(&a.hover_phases, ev.phase)
	append(&a.hover_targets, ev.has_target ? ev.target_id : 0)
	append(&a.hover_in_cvs, ev.in_canvas)
	return false
}

@(test)
test_file_drop_canvas_letterbox_batch_hover_and_text_coexistence :: proc(t: ^testing.T) {
	a: Drop_Test_App
	a.field_text = "Hi "
	a.editable = {DRP_FIELD_ID}
	defer drop_test_destroy(&a)

	// Canvas is 400x200 (2:1). Viewport is 600x200 -> scale=1.0, offset=(100, 0).
	// Left letterbox: x in [0, 100); fitted canvas: x in [100, 500); right letterbox: [500, 600).
	h: Host
	h.viewport = {600, 200}
	h.app = {
		user_data             = &a,
		canvas                = drop_test_canvas,
		text_edit             = {enabled = true, on_commit = drop_test_commit},
		editable_text_targets = a.editable[:],
		on_file_drop          = drop_test_on_file,
		on_drop_hover         = drop_test_on_hover,
	}
	defer {
		drop_destroy(&h.drop)
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}
	testing.expect(t, host_rebuild_frame(&h))

	send_drop :: proc(h: ^Host, kind: sdl.EventType, x: f32 = 0, y: f32 = 0, data: cstring = nil) -> bool {
		ev: sdl.Event
		ev.type = kind
		ev.drop.x = x
		ev.drop.y = y
		ev.drop.data = data
		return host_dispatch_drop_event(h, &ev)
	}

	// 1. Multi-file batch with hover tracking:
	//    Enter in left letterbox (win x=20 -> canvas x=-80, in_canvas=false, target=0),
	//    Move onto panel (win x=150 -> canvas x=50, target=DRP_PANEL_ID),
	//    Move onto slide (win x=350 -> canvas x=250, target=DRP_SLIDE_ID),
	//    Drop two paths, Complete -> Leave + single batched callback with both paths on slide.
	testing.expect(t, send_drop(&h, .DROP_BEGIN))
	testing.expect(t, send_drop(&h, .DROP_POSITION, 20, 100))
	testing.expect(t, send_drop(&h, .DROP_POSITION, 150, 100))
	testing.expect(t, send_drop(&h, .DROP_POSITION, 350, 120))
	testing.expect(t, send_drop(&h, .DROP_FILE, 350, 120, "/tmp/photo.png"))
	testing.expect(t, send_drop(&h, .DROP_FILE, 350, 120, "/tmp/deck.vdeck"))
	testing.expect(t, send_drop(&h, .DROP_COMPLETE))

	testing.expect_value(t, len(a.hover_phases), 4)
	testing.expect_value(t, a.hover_phases[0], Drop_Phase.Enter)
	testing.expect_value(t, a.hover_in_cvs[0], false)
	testing.expect_value(t, a.hover_targets[0], dagda.Object_Id(0))
	testing.expect_value(t, a.hover_phases[1], Drop_Phase.Move)
	testing.expect_value(t, a.hover_in_cvs[1], true)
	testing.expect_value(t, a.hover_targets[1], DRP_PANEL_ID)
	testing.expect_value(t, a.hover_phases[2], Drop_Phase.Move)
	testing.expect_value(t, a.hover_targets[2], DRP_SLIDE_ID)
	testing.expect_value(t, a.hover_phases[3], Drop_Phase.Leave)

	testing.expect_value(t, a.drop_calls, 1)
	testing.expect_value(t, len(a.dropped_paths), 2)
	testing.expect_value(t, a.dropped_paths[0], "/tmp/photo.png")
	testing.expect_value(t, a.dropped_paths[1], "/tmp/deck.vdeck")
	testing.expect(t, math.abs(a.last_point.x - 250) < 0.01 && math.abs(a.last_point.y - 120) < 0.01)
	testing.expect(t, a.last_in_canvas)
	testing.expect(t, a.last_has_tgt)
	testing.expect_value(t, a.last_tgt, DRP_SLIDE_ID)
	testing.expect_value(t, a.last_origin, Action_Origin.None)

	// 2. Drop in right letterbox (win x=550 -> canvas x=450, in_canvas=false, has_target=false)
	//    with on_drop_hover == nil (optional hover omitted).
	h.app.on_drop_hover = nil
	testing.expect(t, send_drop(&h, .DROP_BEGIN))
	testing.expect(t, send_drop(&h, .DROP_POSITION, 550, 80))
	testing.expect(t, send_drop(&h, .DROP_FILE, 550, 80, "/tmp/margin.png"))
	testing.expect(t, send_drop(&h, .DROP_COMPLETE))

	testing.expect_value(t, a.drop_calls, 2)
	testing.expect_value(t, len(a.dropped_paths), 1)
	testing.expect_value(t, a.dropped_paths[0], "/tmp/margin.png")
	testing.expect(t, math.abs(a.last_point.x - 450) < 0.01)
	testing.expect(t, !a.last_in_canvas)
	testing.expect(t, !a.last_has_tgt)

	// 3. Standalone DROP_FILE without DROP_BEGIN delivers immediately.
	testing.expect(t, send_drop(&h, .DROP_FILE, 150, 50, "/tmp/standalone.pptx"))
	testing.expect_value(t, a.drop_calls, 3)
	testing.expect_value(t, a.dropped_paths[0], "/tmp/standalone.pptx")
	testing.expect_value(t, a.last_tgt, DRP_PANEL_ID)

	// 4. DROP_TEXT preserves preexisting v0.4.0 behavior: neither mutates the
	//    focused editable field nor invokes on_file_drop.
	testing.expect(t, text_edit_focus_id(&h.text_edit, h.ime_window, &h.font, h.frame, h.app.text_edit, DRP_FIELD_ID, h.app.editable_text_targets, nil))
	testing.expect(t, send_drop(&h, .DROP_BEGIN))
	testing.expect(t, send_drop(&h, .DROP_TEXT, 250, 60, "dropped"))
	testing.expect(t, send_drop(&h, .DROP_COMPLETE))
	testing.expect_value(t, a.drop_calls, 3) // unchanged
	testing.expect_value(t, a.field_text, "Hi ")
	testing.expect_value(t, a.commits, 0)

	// 5. DROP_FILE at {0, 0} after a nonzero DROP_POSITION uses {0, 0} (left
	//    letterbox -> canvas x=-100, in_canvas=false, has_target=false) and
	//    never retains the previous nonzero position.
	testing.expect(t, send_drop(&h, .DROP_BEGIN))
	testing.expect(t, send_drop(&h, .DROP_POSITION, 350, 120))
	testing.expect(t, send_drop(&h, .DROP_FILE, 0, 0, "/tmp/origin.png"))
	testing.expect(t, send_drop(&h, .DROP_COMPLETE))
	testing.expect_value(t, a.drop_calls, 4)
	testing.expect(t, math.abs(a.last_point.x - (-100)) < 0.01 && math.abs(a.last_point.y) < 0.01)
	testing.expect(t, !a.last_in_canvas)
	testing.expect(t, !a.last_has_tgt)

	// 6. When on_file_drop is nil, DROP_FILE does not allocate or buffer paths.
	saved_cb := h.app.on_file_drop
	h.app.on_file_drop = nil
	testing.expect(t, send_drop(&h, .DROP_BEGIN))
	testing.expect(t, send_drop(&h, .DROP_FILE, 150, 50, "/tmp/ignored.png"))
	testing.expect_value(t, len(h.drop.paths), 0)
	testing.expect(t, send_drop(&h, .DROP_COMPLETE))
	h.app.on_file_drop = saved_cb

	// 7. Failing allocator during multi-path batch drops cleanly with no leak
	//    and delivers no partial batch.
	fail_alloc := mem.Allocator{
		procedure = proc(_: rawptr, mode: mem.Allocator_Mode, _: int, _: int, _: rawptr, _: int, _: runtime.Source_Code_Location) -> ([]byte, mem.Allocator_Error) {
			if mode == .Free || mode == .Free_All {
				return nil, nil
			}
			return nil, .Out_Of_Memory
		},
	}
	drop_destroy(&h.drop)
	h.drop.paths.allocator = fail_alloc
	testing.expect(t, send_drop(&h, .DROP_BEGIN))
	testing.expect(t, send_drop(&h, .DROP_FILE, 150, 50, "/tmp/oom1.png"))
	testing.expect(t, send_drop(&h, .DROP_FILE, 150, 50, "/tmp/oom2.png"))
	testing.expect(t, send_drop(&h, .DROP_COMPLETE))
	testing.expect_value(t, a.drop_calls, 4) // no partial batch delivered
	drop_destroy(&h.drop)

	// 8. Partial batch cleaned up without leaks on drop_destroy.
	testing.expect(t, send_drop(&h, .DROP_BEGIN))
	testing.expect(t, send_drop(&h, .DROP_FILE, 150, 50, "/tmp/aborted.png"))
	testing.expect_value(t, len(h.drop.paths), 1)
}

@(test)
test_file_drop_host_run_and_driver :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	Run_State :: struct {
		app:        Drop_Test_App,
		handle:     Rebuild_Handle,
		done:       bool,
		sock_path:  string,
		connected:  bool,
		inspect_ok: bool,
		worker:     ^thread.Thread,
		watchdog:   ^thread.Thread,
	}
	rs: Run_State
	rs.app.field_text = "Body"
	rs.app.editable = {DRP_FIELD_ID}
	defer drop_test_destroy(&rs.app)

	tmp_dir, _ := os.temp_dir(context.temp_allocator)
	sock_dir := fmt.tprintf("%s/dagda-drp-%d", tmp_dir, os.get_pid())
	_ = os.make_directory(sock_dir)
	defer _ = os.remove(sock_dir)
	rs.sock_path = fmt.tprintf("%s/x.sock", sock_dir)
	defer _ = os.remove(rs.sock_path)

	app := App{
		title                 = "File Drop Test",
		width                 = 400,
		height                = 200,
		user_data             = &rs,
		canvas                = proc(d: rawptr) -> dagda.Canvas { return drop_test_canvas(&(^Run_State)(d).app) },
		text_edit             = {enabled = true, on_commit = proc(d: rawptr, id: dagda.Object_Id, s: string) -> bool { return drop_test_commit(&(^Run_State)(d).app, id, s) }},
		editable_text_targets = rs.app.editable[:],
		on_file_drop          = proc(d: rawptr, ev: File_Drop_Event) -> bool {
			s := (^Run_State)(d)
			res := drop_test_on_file(&s.app, ev)
			sync.atomic_store_explicit(&s.done, true, .Release)
			request_close(s.handle)
			return res
		},
		on_ready = proc(d: rawptr, handle: Rebuild_Handle) {
			s := (^Run_State)(d)
			s.handle = handle
			s.watchdog = thread.create_and_start_with_data(s, proc(p: rawptr) {
				st := (^Run_State)(p)
				for _ in 0 ..< 200 {
					if sync.atomic_load_explicit(&st.done, .Acquire) {
						return
					}
					time.sleep(10 * time.Millisecond)
				}
				request_close(st.handle)
			})
			s.worker = thread.create_and_start_with_data(s, proc(p: rawptr) {
				st := (^Run_State)(p)
				fd, ok := driver.connect_unix(st.sock_path)
				if !ok {
					sync.atomic_store_explicit(&st.done, true, .Release)
					request_close(st.handle)
					return
				}
				st.connected = true
				defer driver.close_socket(fd)

				if driver.write_all(fd, "{\"op\":\"inspect\",\"role\":\"drop.slide\"}\n") {
					reader := driver.Line_Reader{fd = fd}
					if line, rok := driver.read_line(&reader); rok {
						st.inspect_ok = strings.contains(line, `"ok":true`) && strings.contains(line, `"id":1`)
						delete(line)
					}
				}

				push_drop :: proc(kind: sdl.EventType, x: f32 = 0, y: f32 = 0, data: cstring = nil) {
					ev: sdl.Event
					ev.type = kind
					ev.drop.x = x
					ev.drop.y = y
					ev.drop.data = data
					_ = sdl.PushEvent(&ev)
				}
				push_drop(.DROP_BEGIN)
				push_drop(.DROP_POSITION, 250, 120)
				push_drop(.DROP_FILE, 250, 120, "/tmp/slide-img-1.png")
				push_drop(.DROP_FILE, 250, 120, "/tmp/slide-img-2.png")
				push_drop(.DROP_COMPLETE)
			})
		},
	}

	code := run(app, {socket_path = rs.sock_path})
	sync.atomic_store_explicit(&rs.done, true, .Release)
	if rs.worker != nil {
		thread.join(rs.worker)
		thread.destroy(rs.worker)
	}
	if rs.watchdog != nil {
		thread.join(rs.watchdog)
		thread.destroy(rs.watchdog)
	}

	testing.expect_value(t, code, 0)
	testing.expect(t, rs.connected)
	testing.expect(t, rs.inspect_ok)
	testing.expect_value(t, rs.app.drop_calls, 1)
	testing.expect_value(t, len(rs.app.dropped_paths), 2)
	testing.expect_value(t, rs.app.dropped_paths[0], "/tmp/slide-img-1.png")
	testing.expect_value(t, rs.app.dropped_paths[1], "/tmp/slide-img-2.png")
	testing.expect(t, rs.app.last_in_canvas)
	testing.expect(t, rs.app.last_has_tgt)
	testing.expect_value(t, rs.app.last_tgt, DRP_SLIDE_ID)
}
