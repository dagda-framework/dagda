#+test
package sdlhost

import "core:bytes"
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

// Tests for GH #136: placeholder text in empty single-line and multiline
// editable fields, per-field color derivation, hiding on keystroke and live
// IME preedit, semantic/driver isolation, and default compatibility.

@(private = "file")
PH_SINGLE_ID :: dagda.Object_Id(1)
@(private = "file")
PH_MULTI_ID  :: dagda.Object_Id(2)

@(private = "file")
PH_App :: struct {
	single_text:  string,
	single_buf:   [128]u8,
	multi_text:   string,
	multi_buf:    [128]u8,
	editable:     [2]dagda.Object_Id,
	multiline:    [1]dagda.Object_Id,
	placeholders: [2]Text_Placeholder,
	field_colors: [1]Field_Editing_Colors,
	elements:     [2]dagda.Canvas_Element,
	commits:      int,
	last_commit:  string,
}

@(private = "file")
ph_canvas :: proc(data: rawptr) -> dagda.Canvas {
	a := (^PH_App)(data)
	a.elements = {
		{info = {id = PH_SINGLE_ID, role = "slide.title"}, kind = .Label, text = a.single_text, bounds = {20, 20, 320, 44}},
		{info = {id = PH_MULTI_ID, role = "slide.body"}, kind = .Label, text = a.multi_text, bounds = {20, 80, 320, 96}},
	}
	return {size = {360, 200}, elements = a.elements[:]}
}

@(private = "file")
ph_commit :: proc(data: rawptr, id: dagda.Object_Id, new_text: string) -> bool {
	a := (^PH_App)(data)
	a.commits += 1
	if id == PH_SINGLE_ID && len(new_text) <= len(a.single_buf) {
		copy(a.single_buf[:], new_text)
		a.single_text = string(a.single_buf[:len(new_text)])
		a.last_commit = a.single_text
		return true
	}
	if id == PH_MULTI_ID && len(new_text) <= len(a.multi_buf) {
		copy(a.multi_buf[:], new_text)
		a.multi_text = string(a.multi_buf[:len(new_text)])
		a.last_commit = a.multi_text
		return true
	}
	return false
}

@(private = "file")
ph_capture :: proc(t: ^testing.T, h: ^Host, surface: ^sdl.Surface) -> []byte {
	testing.expect(t, host_render(h))
	raw := ([^]byte)(surface.pixels)[:int(surface.pitch) * int(surface.h)]
	return bytes.clone(raw)
}

@(test)
test_editable_placeholder_pixels_preedit_commit_and_palette :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	testing.expect(t, sdl.Init({.VIDEO}))
	defer sdl.Quit()

	surface := sdl.CreateSurface(360, 200, .RGBA32)
	testing.expect(t, surface != nil)
	defer sdl.DestroySurface(surface)

	renderer := sdl.CreateSoftwareRenderer(surface)
	testing.expect(t, renderer != nil)
	defer sdl.DestroyRenderer(renderer)

	a: PH_App
	a.editable = {PH_SINGLE_ID, PH_MULTI_ID}
	a.multiline = {PH_MULTI_ID}
	a.placeholders = {
		{id = PH_SINGLE_ID, text = "Click to add title"},
		{id = PH_MULTI_ID, text = "Click to add body\nSecond line"},
	}
	a.field_colors = {
		{id = PH_SINGLE_ID, text = sdl.Color{20, 20, 20, 255}, background = sdl.Color{240, 240, 240, 255}},
	}

	h: Host
	h.viewport = {360, 200}
	h.renderer = renderer
	testing.expect(t, font_init(&h.font))
	defer {
		font_destroy_textures(&h.font)
		font_destroy(&h.font)
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}
	h.app = {
		user_data              = &a,
		canvas                 = ph_canvas,
		text_edit              = {enabled = true, on_commit = ph_commit},
		editable_text_targets  = a.editable[:],
		multiline_text_targets = a.multiline[:],
		field_editing_colors   = a.field_colors[:],
	}
	testing.expect(t, host_rebuild_frame(&h))

	// 1. Default compatibility: without text_placeholders, empty fields draw blank.
	blank_px := ph_capture(t, &h, surface)
	defer delete(blank_px)

	// 2. Check each empty field individually (single-line only, multiline only, and both)
	//    so a broken single-only or multiline-only renderer cannot pass.
	h.app.text_placeholders = a.placeholders[:1] // single-line only
	single_only_ph_px := ph_capture(t, &h, surface)
	defer delete(single_only_ph_px)
	testing.expect(t, !bytes.equal(blank_px, single_only_ph_px))

	h.app.text_placeholders = a.placeholders[1:] // multiline only
	multi_only_ph_px := ph_capture(t, &h, surface)
	defer delete(multi_only_ph_px)
	testing.expect(t, !bytes.equal(blank_px, multi_only_ph_px))

	h.app.text_placeholders = a.placeholders[:] // both
	ph_px := ph_capture(t, &h, surface)
	defer delete(ph_px)
	testing.expect(t, !bytes.equal(blank_px, ph_px))
	testing.expect(t, !bytes.equal(single_only_ph_px, ph_px))
	testing.expect(t, !bytes.equal(multi_only_ph_px, ph_px))

	// Per-field color derivation blends light bg (240) and dark fg (20) -> grey (130).
	pal := editing_field_palette(h.app.editing_colors, LABEL_TEXT_COLOR, {31, 36, 47, 255}, a.field_colors[0])
	derived := text_placeholder_color(a.placeholders[0], pal)
	testing.expect_value(t, derived, sdl.Color{130, 130, 130, 255})

	// Semantic frame text remains strictly empty while placeholder is drawn.
	el_s, _ := dagda.find(h.frame, PH_SINGLE_ID)
	el_m, _ := dagda.find(h.frame, PH_MULTI_ID)
	testing.expect_value(t, el_s.text, "")
	testing.expect_value(t, el_m.text, "")

	// 3. Focus single-line field & start IME preedit -> placeholder hides during live preedit.
	testing.expect(t, text_edit_focus_id(&h.text_edit, h.ime_window, &h.font, h.frame, h.app.text_edit, PH_SINGLE_ID, h.app.editable_text_targets, h.app.multiline_text_targets))
	focused_ph_px := ph_capture(t, &h, surface)
	defer delete(focused_ph_px)

	testing.expect_value(t, dagda.begin_composition(&h.text_edit.session, "a", 0, 1), dagda.Edit_Error.None)
	preedit_with_ph_px := ph_capture(t, &h, surface)
	defer delete(preedit_with_ph_px)

	// With active preedit on PH_SINGLE_ID, pixels must be identical whether
	// PH_SINGLE_ID has a placeholder entry or not (keep PH_MULTI_ID's entry constant).
	h.app.text_placeholders = a.placeholders[1:]
	preedit_no_ph_px := ph_capture(t, &h, surface)
	defer delete(preedit_no_ph_px)
	testing.expect(t, bytes.equal(preedit_with_ph_px, preedit_no_ph_px))

	// Cancel preedit -> placeholder returns!
	h.app.text_placeholders = a.placeholders[:]
	testing.expect(t, dagda.cancel_composition(&h.text_edit.session))
	restored_ph_px := ph_capture(t, &h, surface)
	defer delete(restored_ph_px)
	testing.expect(t, bytes.equal(focused_ph_px, restored_ph_px))

	// 4. First keystroke / commit hides placeholder and never commits placeholder text.
	ev: sdl.Event
	ev.type = .TEXT_INPUT
	ev.text.text = "H"
	testing.expect(t, host_dispatch_text_event(&h, &ev))
	testing.expect_value(t, a.single_text, "H")
	testing.expect_value(t, a.commits, 1)

	typed_with_ph_px := ph_capture(t, &h, surface)
	defer delete(typed_with_ph_px)
	// Hold multiline placeholder constant and verify typed single-line field renders
	// identically with or without its placeholder entry.
	h.app.text_placeholders = a.placeholders[1:]
	typed_no_ph_px := ph_capture(t, &h, surface)
	defer delete(typed_no_ph_px)
	testing.expect(t, bytes.equal(typed_with_ph_px, typed_no_ph_px))
	testing.expect(t, !strings.contains(a.single_text, "Click to add"))
}

@(test)
test_editable_placeholder_host_run_and_driver :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	Run_State :: struct {
		app:               PH_App,
		handle:            Rebuild_Handle,
		done:              bool,
		sock_path:         string,
		connected:         bool,
		empty_inspect_ok:  bool,
		typed_inspect_ok:  bool,
		worker:            ^thread.Thread,
		watchdog:          ^thread.Thread,
	}
	rs: Run_State
	rs.app.editable = {PH_SINGLE_ID, PH_MULTI_ID}
	rs.app.multiline = {PH_MULTI_ID}
	rs.app.placeholders = {
		{id = PH_SINGLE_ID, text = "Click to add title"},
		{id = PH_MULTI_ID, text = "Click to add body"},
	}

	tmp_dir, _ := os.temp_dir(context.temp_allocator)
	sock_dir := fmt.tprintf("%s/dagda-ph-%d", tmp_dir, os.get_pid())
	_ = os.make_directory(sock_dir)
	defer _ = os.remove(sock_dir)
	rs.sock_path = fmt.tprintf("%s/x.sock", sock_dir)
	defer _ = os.remove(rs.sock_path)

	app := App{
		title                  = "Placeholder Driver Test",
		width                  = 360,
		height                 = 200,
		user_data              = &rs,
		canvas                 = proc(d: rawptr) -> dagda.Canvas { return ph_canvas(&(^Run_State)(d).app) },
		text_edit              = {enabled = true, on_commit = proc(d: rawptr, id: dagda.Object_Id, s: string) -> bool { return ph_commit(&(^Run_State)(d).app, id, s) }},
		editable_text_targets  = rs.app.editable[:],
		multiline_text_targets = rs.app.multiline[:],
		text_placeholders      = rs.app.placeholders[:],
		on_ready               = proc(d: rawptr, handle: Rebuild_Handle) {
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
				fd, ok := driver.connect_unix(st.sock_path)
				if !ok {
					return
				}
				st.connected = true
				defer driver.close_socket(fd)
				reader := driver.Line_Reader{fd = fd}

				// Inspect empty title: driver value must be "" (never placeholder text).
				if driver.write_all(fd, "{\"op\":\"inspect\",\"role\":\"slide.title\"}\n") {
					if line, rok := driver.read_line(&reader); rok {
						st.empty_inspect_ok = strings.contains(line, `"text":""`) && !strings.contains(line, "Click to add title")
						delete(line)
					}
				}
				// Focus title via Tab and type "Q1".
				tab_ev: sdl.Event
				tab_ev.type = .KEY_DOWN
				tab_ev.key.key = sdl.K_TAB
				_ = sdl.PushEvent(&tab_ev)
				tab_ev.type = .KEY_UP
				_ = sdl.PushEvent(&tab_ev)

				txt_ev: sdl.Event
				txt_ev.type = .TEXT_INPUT
				txt_ev.text.text = "Q1"
				_ = sdl.PushEvent(&txt_ev)

				// Poll inspect until "Q1" commits (bounded).
				for _ in 0 ..< 50 {
					if !driver.write_all(fd, "{\"op\":\"inspect\",\"role\":\"slide.title\"}\n") {
						break
					}
					if line, rok := driver.read_line(&reader); rok {
						if strings.contains(line, `"text":"Q1"`) {
							st.typed_inspect_ok = true
							delete(line)
							break
						}
						delete(line)
					}
					time.sleep(10 * time.Millisecond)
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
	testing.expect(t, rs.empty_inspect_ok)
	testing.expect(t, rs.typed_inspect_ok)
	testing.expect_value(t, rs.app.single_text, "Q1")
}
