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
import sdl "vendor:sdl3"

// Tests for GH #128: current_focused_button() inside App.on_key.

@(private = "file")
FKB_THUMB_1 :: dagda.Object_Id(0) // Object_Id(0) must be distinguishable from unfocused
@(private = "file")
FKB_THUMB_2 :: dagda.Object_Id(1)
@(private = "file")
FKB_HEADLINE :: dagda.Object_Id(2)
@(private = "file")
FKB_TOOLBAR :: dagda.Object_Id(3)

@(private = "file")
FKB_App :: struct {
	headline:        string,
	active_slide:    int,
	hide_thumb_2:    bool,
	elements:        [4]dagda.Canvas_Element,
	editable:        [1]dagda.Object_Id,
	last_key:        Key,
	last_mods:       Key_Mods,
	last_repeat:     bool,
	last_focused:    Focused_Button,
	key_calls:       int,
	builder_focused: Focused_Button,
	handle_focused:  Focused_Button,
	other_thread:    Focused_Button,
	activations:     int,
}

@(private = "file")
fkb_canvas :: proc(data: rawptr) -> dagda.Canvas {
	a := (^FKB_App)(data)
	a.builder_focused = current_focused_button()
	n := 0
	a.elements[n] = {info = {id = FKB_THUMB_1, role = "slide.thumb"}, kind = .Button, text = "1", bounds = {16, 40, 60, 40}}
	n += 1
	if !a.hide_thumb_2 {
		a.elements[n] = {info = {id = FKB_THUMB_2, role = "slide.thumb"}, kind = .Button, text = "2", bounds = {16, 90, 60, 40}}
		n += 1
	}
	a.elements[n] = {info = {id = FKB_HEADLINE, role = "slide.headline"}, kind = .Label, text = a.headline, bounds = {100, 40, 220, 40}}
	n += 1
	a.elements[n] = {info = {id = FKB_TOOLBAR, role = "toolbar.bold"}, kind = .Button, text = "Bold", bounds = {100, 100, 80, 36}}
	n += 1
	return {size = {360, 180}, elements = a.elements[:n]}
}

@(private = "file")
fkb_handle :: proc(data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	a := (^FKB_App)(data)
	a.handle_focused = current_focused_button()
	if action == .Activate {
		a.activations += 1
		if id == FKB_THUMB_1 {
			a.active_slide = 1
			return true
		}
		if id == FKB_THUMB_2 {
			a.active_slide = 2
			return true
		}
	}
	return false
}

@(private = "file")
fkb_on_key :: proc(data: rawptr, key: Key, mods: Key_Mods, repeat: bool) -> bool {
	a := (^FKB_App)(data)
	a.key_calls += 1
	a.last_key = key
	a.last_mods = mods
	a.last_repeat = repeat
	a.last_focused = current_focused_button()

	// Verify thread-local isolation on another thread while inside on_key.
	if a.key_calls == 1 {
		t_other := thread.create_and_start_with_data(a, proc(p: rawptr) {
			app := (^FKB_App)(p)
			app.other_thread = current_focused_button()
		})
		thread.join(t_other)
		thread.destroy(t_other)
	}

	// Only move slides when a thumbnail button has focus; leave toolbar alone.
	if a.last_focused.focused && (a.last_focused.id == FKB_THUMB_1 || a.last_focused.id == FKB_THUMB_2) {
		if key == .Up && a.active_slide > 1 {
			a.active_slide -= 1
			return true
		}
		if key == .Down && a.active_slide < 2 {
			a.active_slide += 1
			return true
		}
	}
	return false
}

@(test)
test_current_focused_button_tab_shift_tab_rebuild_and_scope :: proc(t: ^testing.T) {
	a: FKB_App
	a.headline = "Title"
	a.active_slide = 2
	a.editable = {FKB_HEADLINE}

	h: Host
	h.viewport = {360, 180}
	h.app = {
		user_data             = &a,
		canvas                = fkb_canvas,
		handle                = fkb_handle,
		on_key                = fkb_on_key,
		text_edit             = {enabled = true},
		editable_text_targets = a.editable[:],
	}
	defer {
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}
	testing.expect(t, host_rebuild_frame(&h))

	// Outside on_key, current_focused_button() is unfocused.
	testing.expect_value(t, current_focused_button(), Focused_Button{})

	send_key :: proc(h: ^Host, key: sdl.Keycode, mod: sdl.Keymod = {}) -> bool {
		ev: sdl.Event
		ev.type = .KEY_DOWN
		ev.key.key = key
		ev.key.mod = mod
		needs_rebuild, _, _ := host_dispatch_key_event(h, &ev)
		if needs_rebuild {
			_ = host_rebuild_frame(h)
		}
		return needs_rebuild
	}

	// Focus the editable headline first (Tab: thumb1 -> thumb2 -> headline).
	_ = send_key(&h, sdl.K_TAB)
	_ = send_key(&h, sdl.K_TAB)
	_ = send_key(&h, sdl.K_TAB)
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == FKB_HEADLINE)

	// Shift+Tab from headline lands on thumbnail 2 (without pressing Enter).
	_ = send_key(&h, sdl.K_TAB, sdl.KMOD_LSHIFT)
	testing.expect(t, !h.text_edit.focused)
	testing.expect(t, h.focus.has_focus && h.focus.focused_id == FKB_THUMB_2)

	// Press Up on thumbnail 2 -> on_key sees FKB_THUMB_2 and moves to slide 1.
	rebuilt := send_key(&h, sdl.K_UP)
	testing.expect(t, rebuilt)
	testing.expect_value(t, a.last_key, Key.Up)
	testing.expect_value(t, a.last_focused, Focused_Button{focused = true, id = FKB_THUMB_2})
	testing.expect_value(t, a.active_slide, 1)
	testing.expect_value(t, a.activations, 0) // did not need Enter
	// Other thread and subsequent frame builder saw unfocused.
	testing.expect_value(t, a.other_thread, Focused_Button{})
	testing.expect_value(t, a.builder_focused, Focused_Button{})
	testing.expect_value(t, current_focused_button(), Focused_Button{})

	// Shift+Tab to thumbnail 1 (Object_Id(0)) -> Down sees focused=true, id=0.
	_ = send_key(&h, sdl.K_TAB, sdl.KMOD_LSHIFT)
	testing.expect(t, h.focus.has_focus && h.focus.focused_id == FKB_THUMB_1)
	rebuilt = send_key(&h, sdl.K_DOWN)
	testing.expect(t, rebuilt)
	testing.expect_value(t, a.last_focused, Focused_Button{focused = true, id = FKB_THUMB_1})
	testing.expect_value(t, a.active_slide, 2)

	// Tab to thumb2 -> headline -> toolbar button.
	_ = send_key(&h, sdl.K_TAB)
	_ = send_key(&h, sdl.K_TAB)
	_ = send_key(&h, sdl.K_TAB)
	testing.expect(t, h.focus.has_focus && h.focus.focused_id == FKB_TOOLBAR)

	// Up on toolbar button identifies toolbar and leaves active_slide untouched.
	rebuilt = send_key(&h, sdl.K_UP)
	testing.expect(t, !rebuilt)
	testing.expect_value(t, a.last_focused, Focused_Button{focused = true, id = FKB_TOOLBAR})
	testing.expect_value(t, a.active_slide, 2)

	// Pressing Enter invokes handle; current_focused_button() is unfocused inside handle.
	_ = send_key(&h, sdl.K_RETURN)
	testing.expect_value(t, a.handle_focused, Focused_Button{})
	testing.expect_value(t, a.activations, 1)

	// Shift+Tab back to headline: unconsumed PageDown reports unfocused.
	_ = send_key(&h, sdl.K_TAB, sdl.KMOD_LSHIFT)
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == FKB_HEADLINE)
	_ = send_key(&h, sdl.K_PAGEDOWN)
	testing.expect_value(t, a.last_key, Key.PageDown)
	testing.expect_value(t, a.last_focused, Focused_Button{})

	// Focus thumbnail 2, then remove it in a rebuild -> focus reconciles to unfocused.
	_ = send_key(&h, sdl.K_TAB, sdl.KMOD_LSHIFT)
	testing.expect(t, h.focus.has_focus && h.focus.focused_id == FKB_THUMB_2)
	a.hide_thumb_2 = true
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, !h.focus.has_focus)
	_ = send_key(&h, sdl.K_UP)
	testing.expect_value(t, a.last_focused, Focused_Button{})
}

@(test)
test_current_focused_button_host_run_and_driver :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	Run_State :: struct {
		app:        FKB_App,
		handle:     Rebuild_Handle,
		done:       bool,
		sock_path:  string,
		connected:  bool,
		wrote:      bool,
		read_ok:    bool,
		inspect_ok: bool,
		saw_up_id:  Focused_Button,
		worker:     ^thread.Thread,
		watchdog:   ^thread.Thread,
	}
	rs: Run_State
	rs.app.headline = "Deck"
	rs.app.active_slide = 2
	rs.app.editable = {FKB_HEADLINE}

	tmp_dir, _ := os.temp_dir(context.temp_allocator)
	sock_dir := fmt.tprintf("%s/dagda-fkb-%d", tmp_dir, os.get_pid())
	_ = os.make_directory(sock_dir)
	defer _ = os.remove(sock_dir)
	rs.sock_path = fmt.tprintf("%s/x.sock", sock_dir)
	defer _ = os.remove(rs.sock_path)

	app := App{
		title                 = "Focus Query Test",
		width                 = 360,
		height                = 180,
		user_data             = &rs,
		canvas                = proc(d: rawptr) -> dagda.Canvas { return fkb_canvas(&(^Run_State)(d).app) },
		handle                = proc(d: rawptr, id: dagda.Object_Id, act: dagda.Action) -> bool { return fkb_handle(&(^Run_State)(d).app, id, act) },
		on_key                = proc(d: rawptr, key: Key, mods: Key_Mods, repeat: bool) -> bool {
			s := (^Run_State)(d)
			res := fkb_on_key(&s.app, key, mods, repeat)
			if key == .Up {
				s.saw_up_id = s.app.last_focused
				sync.atomic_store_explicit(&s.done, true, .Release)
				request_close(s.handle)
			}
			return res
		},
		text_edit             = {enabled = true},
		editable_text_targets = rs.app.editable[:],
		on_ready              = proc(d: rawptr, handle: Rebuild_Handle) {
			s := (^Run_State)(d)
			s.handle = handle
			// Independent watchdog guarantees host closes even if driver I/O stalls.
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

				if !driver.write_all(fd, "{\"op\":\"inspect\",\"role\":\"slide.thumb\"}\n") {
					sync.atomic_store_explicit(&st.done, true, .Release)
					request_close(st.handle)
					return
				}
				st.wrote = true
				reader := driver.Line_Reader{fd = fd}
				line, rok := driver.read_line(&reader)
				if !rok {
					sync.atomic_store_explicit(&st.done, true, .Release)
					request_close(st.handle)
					return
				}
				defer delete(line)
				st.read_ok = true
				st.inspect_ok = strings.contains(line, `"ok":true`) &&
					strings.contains(line, `"id":0`) &&
					strings.contains(line, `"id":1`)

				push_key :: proc(k: sdl.Keycode) {
					ev: sdl.Event
					ev.type = .KEY_DOWN
					ev.key.key = k
					_ = sdl.PushEvent(&ev)
					ev.type = .KEY_UP
					_ = sdl.PushEvent(&ev)
				}
				push_key(sdl.K_TAB)
				push_key(sdl.K_TAB)
				push_key(sdl.K_UP)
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
	testing.expect(t, rs.wrote)
	testing.expect(t, rs.read_ok)
	testing.expect(t, rs.inspect_ok)
	testing.expect_value(t, rs.saw_up_id, Focused_Button{focused = true, id = FKB_THUMB_2})
	testing.expect_value(t, rs.app.active_slide, 1)
}
