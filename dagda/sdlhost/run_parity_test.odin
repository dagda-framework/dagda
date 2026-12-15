#+test
package sdlhost

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// run_multi registers exactly the ops run does, with the same access
// classes (#296), so no op run answers is Unknown_Operation under run_multi.
@(test)
test_run_multi_registers_every_run_op :: proc(t: ^testing.T) {
	h: Host
	run_srv: driver.Server
	testing.expect_value(t, host_register_run_ops(&run_srv, &h), driver.Host_Op_Error.None)

	sess: Window_Session
	testing.expect_value(t, multi_register_host_ops(&sess), driver.Host_Op_Error.None)

	names :: proc(srv: ^driver.Server) -> []string {
		out := make([]string, srv.host_op_count, context.temp_allocator)
		for op, i in srv.host_ops[:srv.host_op_count] {
			out[i] = fmt.tprintf("%s:%v", op.name, op.access)
		}
		slice.sort(out)
		return out
	}
	defer free_all(context.temp_allocator)
	want, got := names(&run_srv), names(&sess.srv)
	testing.expect_value(t, len(got), len(want))
	for i in 0 ..< min(len(want), len(got)) {
		testing.expect_value(t, got[i], want[i])
	}
	for op in ([?]string{"palette", "palette-set", "text-select", "hint-type", "dialog-answer", "displays", "display-sim", "tray", "open-url"}) {
		_, found := driver.find_host_op(&sess.srv, op)
		testing.expectf(t, found, "%s is registered under run_multi", op)
	}
	// App-scope ops keep their Read / Mutate access classes in both runners.
	for spec in ([?]struct{name: string, access: driver.Op_Access}{{"displays", .Read}, {"display-sim", .Mutate}, {"tray", .Read}, {"open-url", .Mutate}}) {
		r_op, r_ok := driver.find_host_op(&run_srv, spec.name)
		m_op, m_ok := driver.find_host_op(&sess.srv, spec.name)
		testing.expectf(t, r_ok && r_op.access == spec.access && r_op.ctx == &h, "%s is app-scope (%v) under run", spec.name, spec.access)
		testing.expectf(t, m_ok && m_op.access == spec.access && m_op.ctx == &sess, "%s is app-scope (%v) under run_multi", spec.name, spec.access)
	}
	// Every window op is answered by the routed window, never by a stored host;
	// app-scope ops ("windows", "displays", "display-sim", "tray", "open-url") and view ops ("tree", "capture")
	// are answered directly at app/view scope.
	for op in sess.srv.host_ops[:sess.srv.host_op_count] {
		if op.name == "windows" || op.name == "displays" || op.name == "display-sim" || op.name == "tray" || op.name == "open-url" || op.name == "tree" || op.name == "capture" {
			continue
		}
		r := (^Routed_Host_Op)(op.ctx)
		testing.expectf(t, r != nil && r.session == &sess && r.handle != nil, "%s routes through the session", op.name)
	}
	// Without a routed window the op answers Host_Unavailable.
	pal, _ := driver.find_host_op(&sess.srv, "palette")
	reply, applied := pal.handle(pal.ctx, {}, {})
	defer delete(reply)
	testing.expect(t, !applied && strings.contains(reply, "Host_Unavailable"), reply)
}

// palette and palette-set reach the window a request names, and only it.
@(test)
test_run_multi_palette_ops_route_per_window :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		return
	}
	defer sdl.Quit()

	Pane :: struct {
		elements: [1]dagda.Canvas_Element,
		actions:  [1]dagda.Named_Action,
		modes:    [1]Palette_Mode,
	}
	build :: proc(data: rawptr) -> dagda.Canvas {
		p := (^Pane)(data)
		p.elements[0] = {info = {id = 1, role = "pane.name"}, kind = .Label, text = "pane", bounds = {10, 10, 100, 20}}
		return {size = {200, 120}, elements = p.elements[:]}
	}
	on_action :: proc(data: rawptr, inv: Action_Invocation) -> bool { return true }
	app :: proc(p: ^Pane, title: string) -> App {
		p.actions = {{name = "pane.add", label = "Add One"}}
		p.modes = {{prefix = ">", label = "Commands", commands = true}}
		return {title = title, width = 200, height = 120, user_data = p, canvas = build, actions = p.actions[:], on_action = on_action, command_palette = {enabled = true, modes = p.modes[:]}}
	}

	p1, p2: Pane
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
	_, _, ok1 := open_window(&sess, app(&p1, "One"))
	_, _, ok2 := open_window(&sess, app(&p2, "Two"))
	testing.expect(t, ok1 && ok2)

	dispatch :: proc(sess: ^Window_Session, line: string) -> string {
		prev_host, prev_cb, prev_wid := dispatch_host, callback_host, active_dispatch_window_id
		defer {
			dispatch_host, callback_host, active_dispatch_window_id = prev_host, prev_cb, prev_wid
			sess.routed_slot = nil
		}
		reply, applied, ctx, rebuild := driver.server_dispatch_line_routed(&sess.srv, sess, multi_window_resolve, line)
		if applied && rebuild != nil {
			_ = rebuild(ctx)
		}
		return reply
	}
	r_open := dispatch(&sess, `{"op":"palette-set","surface":"commands","window":2}`)
	defer delete(r_open)
	testing.expect(t, strings.contains(r_open, `"surface":"commands"`), r_open)
	r1 := dispatch(&sess, `{"op":"palette","window":1}`)
	defer delete(r1)
	r2 := dispatch(&sess, `{"op":"palette","window":2}`)
	defer delete(r2)
	testing.expect(t, strings.contains(r1, `"surface":"closed"`), r1)
	testing.expect(t, strings.contains(r2, `"surface":"commands"`), r2)
	testing.expect(t, !palette_is_open(&sess.windows[0].host))
	testing.expect(t, palette_is_open(&sess.windows[1].host))
}

// A script step may name its window; 0 and non-integers are refused, and
// under run only window 1 exists.
@(test)
test_script_step_window :: proc(t: ^testing.T) {
	dir, err := os.make_directory_temp("", "dagda-script-window-*", context.temp_allocator)
	if !testing.expect(t, err == nil) { return }
	defer free_all(context.temp_allocator)
	defer _ = os.remove_all(dir)
	cases := [?]struct{body: string, ok: bool, window: u64}{
		{`[{"expect":{"role":"x"},"window":2}]`, true, 2},
		{`[{"key":"tab"}]`, true, 0},
		{`[{"key":"tab","window":0}]`, false, 0},
		{`[{"key":"tab","window":"two"}]`, false, 0},
		{`[{"key":"tab","window":-1}]`, false, 0},
	}
	for c, i in cases {
		path := fmt.tprintf("%s/w%d.json", dir, i)
		_ = os.write_entire_file(path, transmute([]u8)c.body)
		run: Script_Run
		ok := script_load(&run, path)
		testing.expectf(t, ok == c.ok, "%s: load ok=%v", c.body, ok)
		if ok {
			testing.expect_value(t, run.steps[0].window, c.window)
			testing.expect_value(t, run.steps[0].has_window, c.window != 0)
		}
		script_destroy(&run)
	}
}

@(test)
test_cli_window_flag :: proc(t: ^testing.T) {
	opts, ok := parse_cli_args({"--snap", "a.png", "--window", "2"})
	testing.expect(t, ok && opts.window_id == 2 && opts.snap_path == "a.png")
	opts, ok = parse_cli_args({"--final-frame", "out", "--window", "3"})
	testing.expect(t, ok && opts.window_id == 3)
	_, ok = parse_cli_args({"--snap", "a.png", "--window", "0"})
	testing.expect(t, !ok, "window IDs start at 1")
	_, ok = parse_cli_args({"--snap", "a.png", "--window", "x"})
	testing.expect(t, !ok)
}
