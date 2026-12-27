#+test
package sdlhost

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "dagda:dagda"
import "dagda:dagda/driver"

// Regression test for #212: read-only driver inspection (inspect, inspect by
// role, tree, hit-test) over the real socket dispatch path must perform zero
// frame rebuilds and zero software presents/redraws, even on shaped multiline
// canvas content. A known mutating invoke and an app-owned auto-hide rebuild
// both positively increment the same counters, proving instrumentation is live.

@(private = "file")
Readonly_Inspect_Fixture :: struct {
	t:                ^testing.T,
	sock_path:        string,
	handle:           Rebuild_Handle,
	worker:           ^thread.Thread,
	builds:           u64,
	slide:            int,
	controls_visible: bool,
	pos_buf:          [32]u8,
	elements:         [6]dagda.Canvas_Element,
	label_styles:     [2]dagda.Label_Style_Entry,
	// Observations recorded on the client thread.
	connected:        bool,
	mut_builds:       u64,
	mut_presents:     u64,
	ro_ok_count:      int,
	ro_builds:        u64,
	ro_presents:      u64,
	whole_frame_ok:   bool,
	hide_unknown:     bool,
	hide_builds:      u64,
	hide_presents:    u64,
}

@(private = "file")
RO_ID_TITLE    :: dagda.Object_Id(101)
@(private = "file")
RO_ID_BODY     :: dagda.Object_Id(102)
@(private = "file")
RO_ID_NEXT     :: dagda.Object_Id(103)
@(private = "file")
RO_ID_PREV     :: dagda.Object_Id(104)
@(private = "file")
RO_ID_POS      :: dagda.Object_Id(105)
@(private = "file")
RO_ID_EXIT     :: dagda.Object_Id(106)

@(private = "file")
ro_build_canvas :: proc(ctx: rawptr) -> dagda.Canvas {
	f := (^Readonly_Inspect_Fixture)(ctx)
	sync.atomic_add(&f.builds, 1)
	slide := sync.atomic_load(&f.slide)
	visible := sync.atomic_load(&f.controls_visible)

	n := 0
	f.elements[n] = {
		info   = {id = RO_ID_TITLE, role = "present.title"},
		kind   = .Label,
		text   = "Q4 Review — café & سلام",
		bounds = {40, 40, 720, 48},
	}
	n += 1
	f.elements[n] = {
		info   = {id = RO_ID_BODY, role = "present.body"},
		kind   = .Label,
		text   = "Line one with shaped UTF-8 ✓\nLine two: multi-line body for offscreen software checks.",
		bounds = {40, 110, 720, 180},
	}
	n += 1

	if visible {
		pos := fmt.bprintf(f.pos_buf[:], "%d of 6", slide)
		f.elements[n] = {
			info   = {id = RO_ID_PREV, role = "present.previous"},
			kind   = .Button,
			text   = "Previous",
			bounds = {40, 420, 100, 32},
		}
		n += 1
		f.elements[n] = {
			info   = {id = RO_ID_POS, role = "present.position"},
			kind   = .Label,
			text   = pos,
			bounds = {152, 420, 96, 32},
		}
		n += 1
		f.elements[n] = {
			info   = {id = RO_ID_NEXT, role = "present.next"},
			kind   = .Button,
			text   = "Next",
			bounds = {260, 420, 100, 32},
		}
		n += 1
		f.elements[n] = {
			info   = {id = RO_ID_EXIT, role = "present.exit"},
			kind   = .Button,
			text   = "Exit",
			bounds = {372, 420, 100, 32},
		}
		n += 1
	}

	return dagda.Canvas{
		size     = {800, 480},
		elements = f.elements[:n],
	}
}

@(private = "file")
ro_handle :: proc(ctx: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	f := (^Readonly_Inspect_Fixture)(ctx)
	if action != .Activate {
		return false
	}
	switch id {
	case RO_ID_NEXT:
		cur := sync.atomic_load(&f.slide)
		if cur < 6 {
			sync.atomic_store(&f.slide, cur + 1)
		}
		return true
	case RO_ID_PREV:
		cur := sync.atomic_load(&f.slide)
		if cur > 1 {
			sync.atomic_store(&f.slide, cur - 1)
		}
		return true
	case RO_ID_EXIT:
		_ = request_close(f.handle)
		return true
	}
	return false
}

@(private = "file")
ro_send :: proc(fd: driver.Socket_Handle, r: ^driver.Line_Reader, req: string) -> (reply: string, ok: bool) {
	if !driver.write_all(fd, req) {
		return "", false
	}
	return driver.read_line(r)
}

@(private = "file")
ro_present_count :: proc() -> u64 {
	when ODIN_TEST {
		return sync.atomic_load(&test_present_count)
	} else {
		return 0
	}
}

// ro_await_present waits (bounded) until a present after `since` lands. With
// vsync on, the host holds back a present inside one refresh interval and
// answers driver reads meanwhile, so a read alone does not fence a present.
@(private = "file")
ro_await_present :: proc(since: u64) {
	for _ in 0 ..< 200 {
		if ro_present_count() > since {
			return
		}
		time.sleep(5 * time.Millisecond)
	}
}

@(private = "file")
ro_client_thread :: proc(data: rawptr) {
	f := (^Readonly_Inspect_Fixture)(data)
	defer _ = request_close(f.handle)

	fd, ok := driver.connect_unix(f.sock_path)
	if !ok {
		return
	}
	defer driver.close_socket(fd)
	f.connected = true
	reader := driver.Line_Reader{fd = fd}

	// 1. Positive proof that instrumentation is active: a known mutating invoke
	//    advances the slide and must increment both builds and presents.
	b0 := sync.atomic_load(&f.builds)
	p0 := ro_present_count()

	inv_reply, inv_ok := ro_send(fd, &reader, `{"op":"invoke","id":103,"action":"activate"}` + "\n")
	if inv_ok {
		delete(inv_reply)
	}
	// Wait for the invoke's present, then one inspect round-trip so the
	// counts are read after that loop pass has finished.
	ro_await_present(p0)
	sync_reply, sync_ok := ro_send(fd, &reader, `{"op":"inspect","role":"present.position"}` + "\n")
	if sync_ok {
		delete(sync_reply)
	}
	b1 := sync.atomic_load(&f.builds)
	p1 := ro_present_count()
	f.mut_builds = b1 - b0
	f.mut_presents = p1 - p0

	// 2. Burst of 21 mixed read-only requests over the exact same dispatch path.
	//    Must trigger 0 rebuilds and 0 presents (including no spurious redraws).
	ro_ops := [7]string{
		`{"op":"inspect"}` + "\n",
		`{"op":"inspect","role":"present.previous"}` + "\n",
		`{"op":"inspect","role":"present.position"}` + "\n",
		`{"op":"inspect","role":"present.next"}` + "\n",
		`{"op":"inspect","role":"present.exit"}` + "\n",
		`{"op":"tree"}` + "\n",
		`{"op":"hit-test","x":300,"y":436}` + "\n",
	}

	b_ro0 := sync.atomic_load(&f.builds)
	p_ro0 := ro_present_count()
	for round in 0 ..< 3 {
		for op, idx in ro_ops {
			rep, rok := ro_send(fd, &reader, op)
			if !rok {
				continue
			}
			if strings.contains(rep, `"ok":true`) {
				f.ro_ok_count += 1
			}
			if round == 0 && idx == 0 {
				// Whole-frame inspect sees all four controls and slide 2 atomically.
				f.whole_frame_ok =
					strings.contains(rep, `"role":"present.previous"`) &&
					strings.contains(rep, `"role":"present.position"`) &&
					strings.contains(rep, `"text":"2 of 6"`) &&
					strings.contains(rep, `"role":"present.next"`) &&
					strings.contains(rep, `"role":"present.exit"`)
			}
			delete(rep)
		}
	}
	b_ro1 := sync.atomic_load(&f.builds)
	p_ro1 := ro_present_count()
	f.ro_builds = b_ro1 - b_ro0
	f.ro_presents = p_ro1 - p_ro0

	// 3. App-owned auto-hide rebuild removes the controls: a subsequent separate
	//    inspect by role returns Unknown_Role, and the hide rebuild/present IS counted.
	sync.atomic_store(&f.controls_visible, false)
	_ = request_rebuild(f.handle)

	// Poll until the app-owned hide rebuild is applied (bounded).
	for _ in 0 ..< 50 {
		rep, rok := ro_send(fd, &reader, `{"op":"inspect","role":"present.previous"}` + "\n")
		if !rok {
			break
		}
		gone := strings.contains(rep, `"Unknown_Role"`)
		delete(rep)
		if gone {
			f.hide_unknown = true
			break
		}
	}
	// Wait for the hide's present, then one more serialized read on a later
	// loop pass, after that RenderPresent has completed.
	ro_await_present(p_ro1)
	if fence_reply, fence_ok := ro_send(fd, &reader, `{"op":"inspect","role":"present.title"}` + "\n"); fence_ok {
		delete(fence_reply)
	}
	b_hide := sync.atomic_load(&f.builds)
	p_hide := ro_present_count()
	f.hide_builds = b_hide - b_ro1
	f.hide_presents = p_hide - p_ro1
}

@(private = "file")
ro_ready :: proc(ctx: rawptr, handle: Rebuild_Handle) {
	f := (^Readonly_Inspect_Fixture)(ctx)
	f.handle = handle
	f.worker = thread.create_and_start_with_data(f, ro_client_thread)
}

@(test)
test_readonly_driver_inspect_does_not_rebuild_or_redraw :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, 15 * time.Second)
	sync.mutex_guard(&sdl_test_mu)

	dir, dir_err := os.make_directory_temp("", "dagda-ro-*", context.allocator)
	if !testing.expect(t, dir_err == nil, "make_directory_temp failed") {
		return
	}
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	sock_path, join_err := os.join_path({dir, "ro.sock"}, context.allocator)
	if !testing.expect(t, join_err == nil, "join_path failed") {
		return
	}
	defer delete(sock_path)

	f := Readonly_Inspect_Fixture{
		t                = t,
		sock_path        = sock_path,
		slide            = 1,
		controls_visible = true,
	}
	f.label_styles = {
		{id = RO_ID_TITLE, style = {font_size = 28}},
		{id = RO_ID_BODY, style = {font_size = 18}},
	}

	app := App{
		title        = "readonly inspect #212",
		user_data    = &f,
		canvas       = ro_build_canvas,
		handle       = ro_handle,
		label_styles = f.label_styles[:],
		on_ready     = ro_ready,
	}

	code := run(app, Run_Options{socket_path = sock_path})
	if f.worker != nil {
		thread.join(f.worker)
		thread.destroy(f.worker)
	}

	testing.expect_value(t, code, 0)
	testing.expect(t, f.connected, "client thread must connect to the driver socket")
	testing.expect(t, f.mut_builds >= 1, "known mutating invoke must increment build count")
	testing.expect(t, f.mut_presents >= 1, "known mutating invoke must increment present count")
	testing.expect_value(t, f.ro_ok_count, 21)
	testing.expect(t, f.whole_frame_ok, "single whole-frame inspect must observe all controls atomically")
	testing.expect_value(t, f.ro_builds, u64(0))
	testing.expect_value(t, f.ro_presents, u64(0))
	testing.expect(t, f.hide_unknown, "app-owned hide rebuild must make subsequent role inspect return Unknown_Role")
	testing.expect(t, f.hide_builds >= 1, "app-owned hide must increment build count")
	testing.expect(t, f.hide_presents >= 1, "app-owned hide must increment present count")
}
