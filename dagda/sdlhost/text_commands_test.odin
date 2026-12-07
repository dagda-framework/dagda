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

// Tests for GH #135: current_text_command_state() and invoke_text_command()
// from Edit menu items, toolbar buttons (with keep_text_focus_on_press),
// app-level fallback when no field is focused, and IME composition precedence.

@(private = "file")
TC_FIELD_ID      :: dagda.Object_Id(10)
@(private = "file")
TC_TB_COPY_ID    :: dagda.Object_Id(11)
@(private = "file")
TC_TB_PASTE_ID   :: dagda.Object_Id(12)
@(private = "file")
TC_MENU_CUT_ID   :: dagda.Object_Id(20)
@(private = "file")
TC_MENU_COPY_ID  :: dagda.Object_Id(21)
@(private = "file")
TC_MENU_PASTE_ID :: dagda.Object_Id(22)
@(private = "file")
TC_MENU_ALL_ID   :: dagda.Object_Id(23)

@(private = "file")
TC_App :: struct {
	text:          string,
	buf:           [128]u8,
	editable:      [1]dagda.Object_Id,
	elements:      [3]dagda.Canvas_Element,
	edit_items:    [4]Menu_Item,
	menus:         [1]Menu,
	last_state:    Text_Command_State,
	fallback_cuts: int,
	fallback_cpys: int,
	fallback_psts: int,
	fallback_alls: int,
	commits:         int,
	rebuilds:        int,
	try_cmd_in_view: bool,
	cmd_in_view_ok:  bool,
	other_thread:    Text_Command_State,
}

@(private = "file")
tc_init_app :: proc(a: ^TC_App, initial: string) {
	copy(a.buf[:], initial)
	a.text = string(a.buf[:len(initial)])
	a.editable = {TC_FIELD_ID}
	a.edit_items = {
		{info = {id = TC_MENU_CUT_ID, role = "menu.cut"}, text = "Cut", enabled = true},
		{info = {id = TC_MENU_COPY_ID, role = "menu.copy"}, text = "Copy", enabled = true},
		{info = {id = TC_MENU_PASTE_ID, role = "menu.paste"}, text = "Paste", enabled = true},
		{info = {id = TC_MENU_ALL_ID, role = "menu.select_all"}, text = "Select All", enabled = true},
	}
	a.menus = {{text = "Edit", items = a.edit_items[:]}}
}

@(private = "file")
tc_canvas :: proc(data: rawptr) -> dagda.Canvas {
	a := (^TC_App)(data)
	a.rebuilds += 1
	st := current_text_command_state()
	a.last_state = st
	if a.try_cmd_in_view {
		a.cmd_in_view_ok = invoke_text_command(.Cut)
	}
	// App refreshes menu item enablement from current_text_command_state().
	if st.has_field {
		a.edit_items[0].enabled = st.has_selection && !st.composing
		a.edit_items[1].enabled = st.has_selection && !st.composing
		a.edit_items[2].enabled = st.has_clipboard && !st.composing
		a.edit_items[3].enabled = st.has_text && !st.composing
	} else {
		for &it in a.edit_items {
			it.enabled = true
		}
	}
	a.elements = {
		{info = {id = TC_FIELD_ID, role = "doc.field"}, kind = .Label, text = a.text, bounds = {20, 48, 280, 40}},
		{info = {id = TC_TB_COPY_ID, role = "toolbar.copy"}, kind = .Button, text = "Copy", bounds = {20, 100, 80, 32}},
		{info = {id = TC_TB_PASTE_ID, role = "toolbar.paste"}, kind = .Button, text = "Paste", bounds = {110, 100, 80, 32}},
	}
	return {size = {360, 180}, elements = a.elements[:]}
}

@(private = "file")
tc_commit :: proc(data: rawptr, id: dagda.Object_Id, new_text: string) -> bool {
	a := (^TC_App)(data)
	if id != TC_FIELD_ID || len(new_text) > len(a.buf) {
		return false
	}
	copy(a.buf[:], new_text)
	a.text = string(a.buf[:len(new_text)])
	a.commits += 1
	return true
}

@(private = "file")
tc_keep_focus :: proc(_: rawptr, hit: Hover_Event) -> bool {
	return hit.has_target && (hit.target_id == TC_TB_COPY_ID || hit.target_id == TC_TB_PASTE_ID)
}

@(private = "file")
tc_handle :: proc(data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	a := (^TC_App)(data)
	if action != .Activate {
		return false
	}
	switch id {
	case TC_MENU_CUT_ID:
		if !invoke_text_command(.Cut) {
			a.fallback_cuts += 1
		}
		return true
	case TC_MENU_COPY_ID, TC_TB_COPY_ID:
		if !invoke_text_command(.Copy) {
			a.fallback_cpys += 1
		}
		return true
	case TC_MENU_PASTE_ID, TC_TB_PASTE_ID:
		if !invoke_text_command(.Paste) {
			a.fallback_psts += 1
		}
		return true
	case TC_MENU_ALL_ID:
		if !invoke_text_command(.Select_All) {
			a.fallback_alls += 1
		}
		return true
	}
	return false
}

@(test)
test_text_commands_menu_toolbar_fallback_and_ime :: proc(t: ^testing.T) {
	a: TC_App
	tc_init_app(&a, "Hello world")

	h: Host
	h.viewport = {360, 180}
	h.clipboard = memory_clipboard_interface(&h.mem_clipboard)
	h.menu.highlighted = -1
	h.app = {
		user_data                = &a,
		canvas                   = tc_canvas,
		handle                   = tc_handle,
		text_edit                = {enabled = true, on_commit = tc_commit},
		editable_text_targets    = a.editable[:],
		menus                    = a.menus[:],
		keep_text_focus_on_press = tc_keep_focus,
	}
	defer {
		memory_clipboard_destroy(&h.mem_clipboard)
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}
	testing.expect(t, host_rebuild_frame(&h))

	// Outside callbacks, query returns zero and invoke returns false.
	testing.expect_value(t, current_text_command_state(), Text_Command_State{})
	testing.expect(t, !invoke_text_command(.Copy))

	// 1. No field focused: menu Copy/Cut/Paste/Select_All fall back to app command.
	{
		prev := dispatch_host
		dispatch_host = &h
		defer dispatch_host = prev
		testing.expect(t, menu_activate_local(&h, TC_MENU_COPY_ID))
		testing.expect(t, menu_activate_local(&h, TC_MENU_CUT_ID))
		testing.expect(t, menu_activate_local(&h, TC_MENU_PASTE_ID))
		testing.expect(t, menu_activate_local(&h, TC_MENU_ALL_ID))
	}
	testing.expect_value(t, a.fallback_cpys, 1)
	testing.expect_value(t, a.fallback_cuts, 1)
	testing.expect_value(t, a.fallback_psts, 1)
	testing.expect_value(t, a.fallback_alls, 1)

	// 2. Focus editable field; verify query state before/after selection & clipboard.
	testing.expect(t, text_edit_focus_id(&h.text_edit, h.ime_window, &h.font, h.frame, h.app.text_edit, TC_FIELD_ID, h.app.editable_text_targets, nil))
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, a.last_state, Text_Command_State{
		has_field     = true,
		field_id      = TC_FIELD_ID,
		has_selection = false,
		has_text      = true,
		has_clipboard = false,
		composing     = false,
	})
	testing.expect(t, !a.edit_items[0].enabled) // Cut disabled without selection
	testing.expect(t, !a.edit_items[1].enabled) // Copy disabled without selection
	testing.expect(t, !a.edit_items[2].enabled) // Paste disabled with empty clipboard
	testing.expect(t, a.edit_items[3].enabled)  // Select All enabled

	// Open Edit menu -> field stays focused; invoke Select All via menu.
	menu_open_bar(&h, 0, true)
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == TC_FIELD_ID)
	{
		prev := dispatch_host
		dispatch_host = &h
		defer dispatch_host = prev
		testing.expect(t, menu_activate_local(&h, TC_MENU_ALL_ID))
	}
	s0, e0 := dagda.selection_bounds(&h.text_edit.session)
	testing.expect_value(t, s0, 0)
	testing.expect_value(t, e0, len("Hello world"))

	// Rebuild refreshes menu item enablement: Cut and Copy are now enabled.
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, a.edit_items[0].enabled)
	testing.expect(t, a.edit_items[1].enabled)

	// 3. Toolbar Copy click (with keep_text_focus_on_press) preserves focus & selection
	//    and copies "Hello world" to clipboard.
	press_tb :: proc(h: ^Host, x, y: f32) -> bool {
		ev: sdl.Event
		ev.type = .MOUSE_BUTTON_DOWN
		ev.button.button = sdl.BUTTON_LEFT
		ev.button.x = x
		ev.button.y = y
		if !host_dispatch_mouse_event(h, &ev) { return false }
		ev.type = .MOUSE_BUTTON_UP
		return host_dispatch_mouse_event(h, &ev)
	}
	menu_close(&h)
	testing.expect(t, press_tb(&h, 50, 116)) // TC_TB_COPY_ID
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == TC_FIELD_ID)
	testing.expect(t, dagda.has_selection(&h.text_edit.session))
	clip, clip_ok := clipboard_get(h.clipboard)
	defer delete(clip)
	testing.expect(t, clip_ok)
	testing.expect_value(t, clip, "Hello world")

	// Select "world" (bytes 6..11) and Cut via menu -> field becomes "Hello ", clipboard becomes "world".
	h.text_edit.session.anchor = 6
	h.text_edit.session.caret = 11
	rebuilds_before_cut := a.rebuilds
	{
		prev := dispatch_host
		dispatch_host = &h
		defer dispatch_host = prev
		testing.expect(t, menu_activate_local(&h, TC_MENU_CUT_ID))
		testing.expect(t, host_rebuild_frame(&h))
	}
	testing.expect_value(t, a.rebuilds, rebuilds_before_cut + 1) // exactly one rebuild, not two
	testing.expect_value(t, a.text, "Hello ")
	testing.expect_value(t, h.text_edit.session.caret, 6)
	clip2, clip2_ok := clipboard_get(h.clipboard)
	defer delete(clip2)
	testing.expect(t, clip2_ok)
	testing.expect_value(t, clip2, "world")

	// Paste via toolbar button (handle returns true) -> exactly ONE rebuild and caret lands at end.
	rebuilds_before_paste := a.rebuilds
	testing.expect(t, press_tb(&h, 140, 116)) // TC_TB_PASTE_ID
	testing.expect_value(t, a.rebuilds, rebuilds_before_paste + 1) // single normal rebuild
	testing.expect_value(t, a.text, "Hello world")
	testing.expect_value(t, h.text_edit.session.caret, len("Hello world"))
	testing.expect(t, h.text_edit.focused)

	// invoke_text_command inside App.canvas/view is disallowed (returns false, no recursion/mutation).
	a.try_cmd_in_view = true
	a.cmd_in_view_ok = true
	h.text_edit.session.anchor = 0
	h.text_edit.session.caret = 5
	testing.expect(t, host_rebuild_frame(&h))
	a.try_cmd_in_view = false
	testing.expect(t, !a.cmd_in_view_ok)
	testing.expect_value(t, a.text, "Hello world")

	// 4. Active IME composition: query reports composing=true and invoke_text_command
	//    suppresses Cut/Paste without mutating preedit or committed text.
	testing.expect_value(t, dagda.begin_composition(&h.text_edit.session, "nihon", 0, 5), dagda.Edit_Error.None)
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, a.last_state.composing)
	testing.expect(t, !a.edit_items[0].enabled)
	testing.expect(t, !a.edit_items[2].enabled)
	{
		prev := dispatch_host
		dispatch_host = &h
		defer dispatch_host = prev
		testing.expect(t, invoke_text_command(.Cut))
		testing.expect(t, invoke_text_command(.Paste))
	}
	testing.expect_value(t, a.text, "Hello world")
	testing.expect(t, dagda.is_composing(&h.text_edit.session))
	testing.expect_value(t, a.fallback_cuts, 1) // did not fall back while field is composing
}

@(test)
test_text_commands_host_run_and_driver :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	Run_State :: struct {
		app:                 TC_App,
		handle:              Rebuild_Handle,
		done:                bool,
		field_focused:       bool,
		selection_collapsed: bool,
		sock_path:           string,
		connected:           bool,
		invokes_ok:          bool,
		pasted_ok:           bool,
		worker:              ^thread.Thread,
		watchdog:            ^thread.Thread,
	}
	rs: Run_State
	tc_init_app(&rs.app, "Alpha")

	tmp_dir, _ := os.temp_dir(context.temp_allocator)
	sock_dir := fmt.tprintf("%s/dagda-tc-%d", tmp_dir, os.get_pid())
	_ = os.make_directory(sock_dir)
	defer _ = os.remove(sock_dir)
	rs.sock_path = fmt.tprintf("%s/x.sock", sock_dir)
	defer _ = os.remove(rs.sock_path)

	app := App{
		title                    = "Text Commands Driver Test",
		width                    = 360,
		height                   = 180,
		user_data                = &rs,
		canvas                   = proc(d: rawptr) -> dagda.Canvas { return tc_canvas(&(^Run_State)(d).app) },
		handle                   = proc(d: rawptr, id: dagda.Object_Id, act: dagda.Action) -> bool { return tc_handle(&(^Run_State)(d).app, id, act) },
		text_edit                = {enabled = true, on_commit = proc(d: rawptr, id: dagda.Object_Id, s: string) -> bool { return tc_commit(&(^Run_State)(d).app, id, s) }},
		editable_text_targets    = rs.app.editable[:],
		menus                    = rs.app.menus[:],
		keep_text_focus_on_press = tc_keep_focus,
		on_text_selection        = proc(d: rawptr, sel: Text_Selection) -> bool {
			s := (^Run_State)(d)
			if sel.active && sel.id == TC_FIELD_ID {
				sync.atomic_store_explicit(&s.field_focused, true, .Release)
				if sel.anchor == sel.caret && sel.caret == len("Alpha") {
					sync.atomic_store_explicit(&s.selection_collapsed, true, .Release)
				}
			}
			return false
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
				defer {
					sync.atomic_store_explicit(&st.done, true, .Release)
					request_close(st.handle)
				}
				wait_flag :: proc(flag: ^bool) -> bool {
					for _ in 0 ..< 150 {
						if sync.atomic_load_explicit(flag, .Acquire) {
							return true
						}
						time.sleep(5 * time.Millisecond)
					}
					return false
				}
				push_key :: proc(k: sdl.Keycode) {
					ev: sdl.Event
					ev.type = .KEY_DOWN
					ev.key.key = k
					_ = sdl.PushEvent(&ev)
					ev.type = .KEY_UP
					_ = sdl.PushEvent(&ev)
				}
				// Focus field via Tab and wait deterministically on on_text_selection.
				push_key(sdl.K_TAB)
				if !wait_flag(&st.field_focused) {
					return
				}

				fd, ok := driver.connect_unix(st.sock_path)
				if !ok {
					return
				}
				st.connected = true
				defer driver.close_socket(fd)
				reader := driver.Line_Reader{fd = fd}

				roundtrip :: proc(fd: driver.Socket_Handle, r: ^driver.Line_Reader, req: string) -> (string, bool) {
					if !driver.write_all(fd, req) { return "", false }
					return driver.read_line(r)
				}

				// Invoke Select All and Copy via Edit menu items, asserting each reply.
				for cmd in ([?]string{
					"{\"op\":\"invoke\",\"id\":23,\"action\":\"activate\"}\n", // Select All
					"{\"op\":\"invoke\",\"id\":21,\"action\":\"activate\"}\n", // Copy
				}) {
					line, rok := roundtrip(fd, &reader, cmd)
					if !rok {
						return
					}
					ok_reply := strings.contains(line, `"ok":true`)
					delete(line)
					if !ok_reply {
						return
					}
				}

				// Collapse selection to end with Right and wait deterministically on on_text_selection.
				sync.atomic_store_explicit(&st.selection_collapsed, false, .Release)
				push_key(sdl.K_RIGHT)
				if !wait_flag(&st.selection_collapsed) {
					return
				}

				// Paste via Edit menu item -> "AlphaAlpha", asserting ok reply.
				paste_line, prok := roundtrip(fd, &reader, "{\"op\":\"invoke\",\"id\":22,\"action\":\"activate\"}\n")
				if !prok {
					return
				}
				paste_ok_reply := strings.contains(paste_line, `"ok":true`)
				delete(paste_line)
				if !paste_ok_reply {
					return
				}
				st.invokes_ok = true

				if line, rok := roundtrip(fd, &reader, "{\"op\":\"inspect\",\"role\":\"doc.field\"}\n"); rok {
					st.pasted_ok = strings.contains(line, `"text":"AlphaAlpha"`)
					delete(line)
				}
			})
		},
	}

	code := run(app, {socket_path = rs.sock_path, control_stdin = true})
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
	testing.expect(t, rs.invokes_ok)
	testing.expect(t, rs.pasted_ok)
	testing.expect_value(t, rs.app.text, "AlphaAlpha")
}
