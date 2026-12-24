#+test
package sdlhost

import "core:bytes"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// Tests for GH #145: measuring and painting transient IME preedit in the
// effective insertion style (bold, italic, underline, font_size, color) while
// keeping IME composition decoration, UTF-8 geometry, deterministic boundary /
// empty-caret typing_style policy, cancellation without commit, and zero
// regression on unstyled fields.

@(private = "file")
PS_FIELD_ID    :: dagda.Object_Id(1)
@(private = "file")
PS_UNSTYLED_ID :: dagda.Object_Id(2)

@(private = "file")
PS_App :: struct {
	text:          string,
	buf:           [128]u8,
	unstyled_text: string,
	unstyled_buf:  [128]u8,
	spans:         [4]dagda.Text_Style_Span,
	n_spans:       int,
	typing_styles: [1]Typing_Style_Entry,
	n_typing:      int,
	styled:        [1]dagda.Styled_Text_Entry,
	editable:      [2]dagda.Object_Id,
	elements:      [2]dagda.Canvas_Element,
	commits:       int,
	extend_span0:  bool,
}

@(private = "file")
ps_set_text :: proc(a: ^PS_App, s: string) {
	copy(a.buf[:], s)
	a.text = string(a.buf[:len(s)])
}

@(private = "file")
ps_canvas :: proc(data: rawptr) -> dagda.Canvas {
	a := (^PS_App)(data)
	// Positional 3-field literal regression check: dagda.Styled_Text_Entry must
	// keep its original 3 fields for backwards compatibility with existing callers.
	a.styled = {dagda.Styled_Text_Entry{PS_FIELD_ID, a.spans[:a.n_spans], nil}}
	a.elements = {
		{info = {id = PS_FIELD_ID, role = "slide.styled"}, kind = .Label, text = a.text, bounds = {20, 20, 320, 72}},
		{info = {id = PS_UNSTYLED_ID, role = "slide.plain"}, kind = .Label, text = a.unstyled_text, bounds = {20, 110, 320, 44}},
	}
	return {size = {360, 180}, elements = a.elements[:]}
}

@(private = "file")
ps_commit :: proc(data: rawptr, id: dagda.Object_Id, new_text: string) -> bool {
	a := (^PS_App)(data)
	a.commits += 1
	if id == PS_FIELD_ID && len(new_text) <= len(a.buf) {
		delta := len(new_text) - len(a.text)
		ps_set_text(a, new_text)
		if a.extend_span0 && a.n_spans > 0 && delta > 0 {
			a.spans[0].end += delta
		}
		return true
	}
	if id == PS_UNSTYLED_ID && len(new_text) <= len(a.unstyled_buf) {
		copy(a.unstyled_buf[:], new_text)
		a.unstyled_text = string(a.unstyled_buf[:len(new_text)])
		return true
	}
	return false
}

@(private = "file")
ps_capture :: proc(t: ^testing.T, h: ^Host, surface: ^sdl.Surface) -> []byte {
	testing.expect(t, host_render(h))
	raw := ([^]byte)(surface.pixels)[:int(surface.pitch) * int(surface.h)]
	return bytes.clone(raw)
}

@(test)
test_preedit_insertion_style_geometry_pixels_and_cancel :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	testing.expect(t, sdl.Init({.VIDEO}))
	defer sdl.Quit()

	surface := sdl.CreateSurface(360, 180, .RGBA32)
	testing.expect(t, surface != nil)
	defer sdl.DestroySurface(surface)
	renderer := sdl.CreateSoftwareRenderer(surface)
	testing.expect(t, renderer != nil)
	defer sdl.DestroyRenderer(renderer)

	a: PS_App
	ps_set_text(&a, "Red")
	a.editable = {PS_FIELD_ID, PS_UNSTYLED_ID}
	a.spans[0] = {
		start = 0,
		end   = 3,
		style = {
			bold      = true,
			italic    = true,
			underline = true,
			font_size = f32(26),
			color     = dagda.Color{220, 40, 40, 255},
		},
	}
	a.n_spans = 1
	a.extend_span0 = true

	h: Host
	h.viewport = {360, 180}
	h.renderer = renderer
	// Preedit and committed text are shaped as separate and joined runs;
	// the caret matches exactly only for a face without kerning across them
	// (DEFAULT_FONT_PATHS' Liberation Sans).
	testing.expect(t, font_init_ex(&h.font, false, ui_font = .System))
	defer {
		font_destroy_textures(&h.font)
		font_destroy(&h.font)
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
		delete(h.styled_texts)
		delete(h.styled_text_spans)
		delete(h.styled_text_aligns)
	}
	h.app = {
		user_data             = &a,
		canvas                = ps_canvas,
		text_edit             = {enabled = true, on_commit = ps_commit},
		editable_text_targets = a.editable[:],
		styled_texts          = a.styled[:],
	}
	testing.expect(t, host_rebuild_frame(&h))

	// Focus styled field and place caret between 'e' and 'd' (UTF-8 byte offset 2).
	testing.expect(t, text_edit_focus_id(&h.text_edit, h.ime_window, &h.font, h.frame, h.app.text_edit, PS_FIELD_ID, h.app.editable_text_targets, nil))
	dagda.set_caret(&h.text_edit.session, a.text, 2, false)
	el, _ := dagda.find(h.frame, PS_FIELD_ID)

	before_px := ps_capture(t, &h, surface)
	defer delete(before_px)

	// 1. Start preedit "X" at caret 2: verify measured Styled_Run matches insertion style.
	ev_pre: sdl.Event
	ev_pre.type = .TEXT_EDITING
	ev_pre.edit.text = "X"
	ev_pre.edit.start = 1
	ev_pre.edit.length = 0
	testing.expect(t, host_dispatch_text_event(&h, &ev_pre))
	testing.expect(t, dagda.is_composing(&h.text_edit.session))

	rich, has_rich := dagda.styled_text_of(h.frame, PS_FIELD_ID)
	testing.expect(t, has_rich)
	sel_s, sel_e := dagda.selection_bounds(&h.text_edit.session)
	pre_layout := styled_text_layout_build(
		&h.font, h.frame, el.bounds, el.text, rich, LABEL_TEXT_COLOR,
		true, h.text_edit.session.preedit, sel_s, sel_e, text_edit_preedit_caret_bytes(&h.text_edit.session),
	)
	defer styled_text_layout_destroy(&pre_layout)

	found_pre_run := false
	pre_run: Styled_Run
	for run in pre_layout.runs {
		if run.is_preedit {
			found_pre_run = true
			pre_run = run
			break
		}
	}
	testing.expect(t, found_pre_run)
	testing.expect_value(t, pre_run.style, Run_Face{style = .Bold_Italic})
	testing.expect_value(t, pre_run.underline, true)
	testing.expect(t, math.abs(pre_run.px - 26) < 0.01)
	testing.expect_value(t, pre_run.color, sdl.Color{220, 40, 40, 255})
	testing.expect(t, pre_run.preedit_use_color)

	cx_pre, cy_pre, cpx_pre := text_edit_caret_pos(&h.text_edit, &h.font, h.frame, el.bounds, el.text, false)
	preedit_px := ps_capture(t, &h, surface)
	defer delete(preedit_px)
	testing.expect(t, !bytes.equal(before_px, preedit_px))

	// 2. Cancel preedit without commit -> zero document edit, exact pre-composition pixels & caret.
	ev_cancel: sdl.Event
	ev_cancel.type = .TEXT_EDITING
	ev_cancel.edit.text = ""
	testing.expect(t, host_dispatch_text_event(&h, &ev_cancel))
	testing.expect(t, !dagda.is_composing(&h.text_edit.session))
	testing.expect_value(t, a.commits, 0)
	testing.expect_value(t, a.text, "Red")
	testing.expect_value(t, h.text_edit.session.caret, 2)
	after_cancel_px := ps_capture(t, &h, surface)
	defer delete(after_cancel_px)
	testing.expect(t, bytes.equal(before_px, after_cancel_px))

	// 3. Re-enter preedit "X" and accept with TEXT_INPUT "X" (span extends [0,3)->[0,4)).
	//    Caret X, Y, and line px must match identically before and after commit!
	testing.expect(t, host_dispatch_text_event(&h, &ev_pre))
	cx_pre2, cy_pre2, cpx_pre2 := text_edit_caret_pos(&h.text_edit, &h.font, h.frame, el.bounds, el.text, false)
	testing.expect(t, math.abs(cx_pre - cx_pre2) < 0.01)

	ev_accept: sdl.Event
	ev_accept.type = .TEXT_INPUT
	ev_accept.text.text = "X"
	testing.expect(t, host_dispatch_text_event(&h, &ev_accept))
	testing.expect_value(t, a.text, "ReXd")
	testing.expect_value(t, a.spans[0].end, 4)
	testing.expect_value(t, a.commits, 1)

	el_post, _ := dagda.find(h.frame, PS_FIELD_ID)
	cx_post, cy_post, cpx_post := text_edit_caret_pos(&h.text_edit, &h.font, h.frame, el_post.bounds, el_post.text, false)
	testing.expect(t, math.abs(cx_pre2 - cx_post) < 0.01)
	testing.expect(t, math.abs(cy_pre2 - cy_post) < 0.01)
	testing.expect(t, math.abs(cpx_pre2 - cpx_post) < 0.01)

	// Committed pixels differ from preedit pixels because IME decoration (bg+ime_ul) is gone on commit.
	committed_px := ps_capture(t, &h, surface)
	defer delete(committed_px)
	testing.expect(t, !bytes.equal(preedit_px, committed_px))

	// 4. Unstyled field has no regression: preedit, cancel, and commit work normally.
	testing.expect(t, text_edit_focus_id(&h.text_edit, h.ime_window, &h.font, h.frame, h.app.text_edit, PS_UNSTYLED_ID, h.app.editable_text_targets, nil))
	testing.expect(t, host_dispatch_text_event(&h, &ev_pre))
	testing.expect(t, dagda.is_composing(&h.text_edit.session))
	testing.expect(t, host_dispatch_text_event(&h, &ev_accept))
	testing.expect_value(t, a.unstyled_text, "X")
}

@(test)
test_preedit_insertion_style_boundaries_utf8_empty_typing_and_mixed_selection :: proc(t: ^testing.T) {
	base_px: f32 = 16
	base_col := sdl.Color{230, 235, 245, 255}
	red := dagda.Color{200, 30, 30, 255}

	// 1. Span boundary left-affinity vs start-of-line inheritance.
	//    "Hi Red": plain [0,3), bold [3,6).
	spans := [1]dagda.Text_Style_Span{{start = 3, end = 6, style = {bold = true}}}
	entry := dagda.Styled_Text_Entry{id = 1, spans = spans[:]}

	// Caret at 3 (boundary between plain ' ' and bold 'R'): left-affinity -> Regular.
	s_boundary := styled_resolve_insertion_style("Hi Red", entry, 3, 3, base_px, 1.0, base_col)
	testing.expect_value(t, s_boundary.style, Run_Face{style = .Regular})

	// Caret at 6 (end of bold "Red"): inherits Bold from preceding 'd'.
	s_end := styled_resolve_insertion_style("Hi Red", entry, 6, 6, base_px, 1.0, base_col)
	testing.expect_value(t, s_end.style, Run_Face{style = .Bold})

	// Caret at 0 of bold "Red": start-of-paragraph inherits Bold from 'R'.
	spans_all := [1]dagda.Text_Style_Span{{start = 0, end = 3, style = {bold = true}}}
	entry_all := dagda.Styled_Text_Entry{id = 1, spans = spans_all[:]}
	s_zero := styled_resolve_insertion_style("Red", entry_all, 0, 0, base_px, 1.0, base_col)
	testing.expect_value(t, s_zero.style, Run_Face{style = .Bold})

	// 2. Multibyte UTF-8: "café" (5 bytes, 'é' at bytes [3,5)) styled bold+italic.
	//    Caret at byte 5 inherits from preceding grapheme 'é' (byte 3).
	spans_utf8 := [1]dagda.Text_Style_Span{{start = 3, end = 5, style = {bold = true, italic = true, font_size = f32(11)}}}
	entry_utf8 := dagda.Styled_Text_Entry{id = 1, spans = spans_utf8[:]}
	s_utf8 := styled_resolve_insertion_style("café", entry_utf8, 5, 5, base_px, 1.0, base_col)
	testing.expect_value(t, s_utf8.style, Run_Face{style = .Bold_Italic})
	testing.expect(t, math.abs(s_utf8.px - 11) < 0.01)

	// 3. Empty field with app-supplied typing_style (toggling Bold at empty caret).
	entry_empty := dagda.Styled_Text_Entry{1, nil, nil} // 3-field positional literal
	ts_empty := dagda.Text_Style{bold = true, underline = true, font_size = f32(22), color = red}
	s_empty := styled_resolve_insertion_style("", entry_empty, 0, 0, base_px, 1.0, base_col, ts_empty)
	testing.expect_value(t, s_empty.style, Run_Face{style = .Bold})
	testing.expect(t, s_empty.underline)
	testing.expect(t, math.abs(s_empty.px - 22) < 0.01)
	testing.expect(t, s_empty.has_color)
	testing.expect_value(t, s_empty.color, sdl.Color{200, 30, 30, 255})

	// 4. Mixed-style non-empty selection [1, 5) over "Hi Red" with typing_style set:
	//    uses sel_start (1 -> Regular) and ignores typing_style to avoid mixed-selection confusion.
	entry_mixed := dagda.Styled_Text_Entry{1, spans[:], nil}
	s_mixed := styled_resolve_insertion_style("Hi Red", entry_mixed, 1, 5, base_px, 1.0, base_col, dagda.Text_Style{italic = true})
	testing.expect_value(t, s_mixed.style, Run_Face{style = .Regular})
}

@(test)
test_preedit_insertion_style_host_run_and_driver :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	Run_State :: struct {
		app:           PS_App,
		handle:        Rebuild_Handle,
		done:          bool,
		focused:       bool,
		sock_path:     string,
		connected:     bool,
		committed_ok:  bool,
		worker:        ^thread.Thread,
		watchdog:      ^thread.Thread,
	}
	rs: Run_State
	ps_set_text(&rs.app, "Red")
	rs.app.editable = {PS_FIELD_ID, PS_UNSTYLED_ID}
	rs.app.spans[0] = {start = 0, end = 3, style = {bold = true, italic = true}}
	rs.app.n_spans = 1
	rs.app.extend_span0 = true

	tmp_dir, _ := os.temp_dir(context.temp_allocator)
	sock_dir := fmt.tprintf("%s/dagda-ps-%d", tmp_dir, os.get_pid())
	_ = os.make_directory(sock_dir)
	defer _ = os.remove(sock_dir)
	rs.sock_path = fmt.tprintf("%s/x.sock", sock_dir)
	defer _ = os.remove(rs.sock_path)

	app := App{
		title                 = "Preedit Style Driver Test",
		width                 = 360,
		height                = 180,
		user_data             = &rs,
		canvas                = proc(d: rawptr) -> dagda.Canvas { return ps_canvas(&(^Run_State)(d).app) },
		text_edit             = {enabled = true, on_commit = proc(d: rawptr, id: dagda.Object_Id, s: string) -> bool { return ps_commit(&(^Run_State)(d).app, id, s) }},
		editable_text_targets = rs.app.editable[:],
		styled_texts          = rs.app.styled[:],
		on_text_selection     = proc(d: rawptr, sel: Text_Selection) -> bool {
			s := (^Run_State)(d)
			if sel.active && sel.id == PS_FIELD_ID {
				sync.atomic_store_explicit(&s.focused, true, .Release)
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
				// Focus styled field via Tab, move Left between 'e' and 'd', send preedit "X", accept "X".
				push_key :: proc(k: sdl.Keycode) {
					ev: sdl.Event
					ev.type = .KEY_DOWN
					ev.key.key = k
					_ = sdl.PushEvent(&ev)
					ev.type = .KEY_UP
					_ = sdl.PushEvent(&ev)
				}
				push_key(sdl.K_TAB)
				for _ in 0 ..< 150 {
					if sync.atomic_load_explicit(&st.focused, .Acquire) {
						break
					}
					time.sleep(5 * time.Millisecond)
				}
				push_key(sdl.K_LEFT)

				pre: sdl.Event
				pre.type = .TEXT_EDITING
				pre.edit.text = "X"
				pre.edit.start = 1
				pre.edit.length = 0
				_ = sdl.PushEvent(&pre)

				acc: sdl.Event
				acc.type = .TEXT_INPUT
				acc.text.text = "X"
				_ = sdl.PushEvent(&acc)

				fd, ok := driver.connect_unix(st.sock_path)
				if !ok {
					return
				}
				st.connected = true
				defer driver.close_socket(fd)
				reader := driver.Line_Reader{fd = fd}

				for _ in 0 ..< 50 {
					if !driver.write_all(fd, "{\"op\":\"inspect\",\"role\":\"slide.styled\"}\n") {
						break
					}
					if line, rok := driver.read_line(&reader); rok {
						if strings.contains(line, `"text":"ReXd"`) {
							st.committed_ok = true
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
	testing.expect(t, rs.committed_ok)
	testing.expect_value(t, rs.app.text, "ReXd")
	testing.expect_value(t, rs.app.spans[0].end, 4)
}

@(test)
test_preedit_insertion_style_under_canvas_zoom_and_placeholder :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	testing.expect(t, sdl.Init({.VIDEO}))
	defer sdl.Quit()

	surface := sdl.CreateSurface(360, 180, .RGBA32)
	testing.expect(t, surface != nil)
	defer sdl.DestroySurface(surface)
	renderer := sdl.CreateSoftwareRenderer(surface)
	testing.expect(t, renderer != nil)
	defer sdl.DestroyRenderer(renderer)

	a: PS_App
	ps_set_text(&a, "Red")
	a.editable = {PS_FIELD_ID, PS_UNSTYLED_ID}
	a.spans[0] = {start = 0, end = 3, style = {bold = true, italic = true, font_size = f32(18)}}
	a.n_spans = 1
	a.extend_span0 = true

	zoom := dagda.Canvas_Zoom{scale = 2.0, pan = {0, 0}, region = {0, 0, 360, 180}}
	placeholders := [1]Text_Placeholder{{id = PS_FIELD_ID, text = "Add title"}}

	h: Host
	h.viewport = {360, 180}
	h.renderer = renderer
	// Preedit and committed text are shaped as separate and joined runs;
	// the caret matches exactly only for a face without kerning across them
	// (DEFAULT_FONT_PATHS' Liberation Sans).
	testing.expect(t, font_init_ex(&h.font, false, ui_font = .System))
	defer {
		font_destroy_textures(&h.font)
		font_destroy(&h.font)
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
		delete(h.styled_texts)
		delete(h.styled_text_spans)
		delete(h.styled_text_aligns)
	}
	h.app = {
		user_data             = &a,
		canvas                = ps_canvas,
		canvas_zoom           = &zoom,
		text_edit             = {enabled = true, on_commit = ps_commit},
		editable_text_targets = a.editable[:],
		styled_texts          = a.styled[:],
		text_placeholders     = placeholders[:],
	}
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, text_edit_focus_id(&h.text_edit, h.ime_window, &h.font, h.frame, h.app.text_edit, PS_FIELD_ID, h.app.editable_text_targets, nil))
	dagda.set_caret(&h.text_edit.session, a.text, 2, false)

	// Under 2.0x zoom, preedit "X" scales font_size 18 -> 36px and keeps caret exact across accept.
	ev_pre: sdl.Event
	ev_pre.type = .TEXT_EDITING
	ev_pre.edit.text = "X"
	ev_pre.edit.start = 1
	ev_pre.edit.length = 0
	testing.expect(t, host_dispatch_text_event(&h, &ev_pre))

	el, _ := dagda.find(h.frame, PS_FIELD_ID)
	rich, _ := dagda.styled_text_of(h.frame, PS_FIELD_ID)
	sel_s, sel_e := dagda.selection_bounds(&h.text_edit.session)
	pre_layout := styled_text_layout_build(&h.font, h.frame, el.bounds, el.text, rich, LABEL_TEXT_COLOR, true, "X", sel_s, sel_e, 1)
	defer styled_text_layout_destroy(&pre_layout)
	pre_px: f32 = 0
	for run in pre_layout.runs {
		if run.is_preedit {
			pre_px = run.px
			testing.expect_value(t, run.style, Run_Face{style = .Bold_Italic})
		}
	}
	testing.expect(t, math.abs(pre_px - 36) < 0.01)

	cx_pre, cy_pre, cpx_pre := text_edit_caret_pos(&h.text_edit, &h.font, h.frame, el.bounds, el.text, false)
	ev_acc: sdl.Event
	ev_acc.type = .TEXT_INPUT
	ev_acc.text.text = "X"
	testing.expect(t, host_dispatch_text_event(&h, &ev_acc))
	el_post, _ := dagda.find(h.frame, PS_FIELD_ID)
	cx_post, cy_post, cpx_post := text_edit_caret_pos(&h.text_edit, &h.font, h.frame, el_post.bounds, el_post.text, false)
	testing.expect(t, math.abs(cx_pre - cx_post) < 0.01)
	testing.expect(t, math.abs(cy_pre - cy_post) < 0.01)
	testing.expect(t, math.abs(cpx_pre - cpx_post) < 0.01)

	// Empty zoomed field with typing_style + placeholder: placeholder shows when empty and hides on preedit.
	ps_set_text(&a, "")
	a.n_spans = 0
	a.typing_styles[0] = {id = PS_FIELD_ID, style = {bold = true, font_size = f32(18)}}
	h.app.typing_styles = a.typing_styles[:1]
	testing.expect(t, host_rebuild_frame(&h))

	ph_empty_px := ps_capture(t, &h, surface)
	defer delete(ph_empty_px)
	h.app.text_placeholders = nil
	blank_empty_px := ps_capture(t, &h, surface)
	defer delete(blank_empty_px)
	testing.expect(t, !bytes.equal(ph_empty_px, blank_empty_px))

	h.app.text_placeholders = placeholders[:]
	testing.expect(t, host_dispatch_text_event(&h, &ev_pre))
	pre_with_ph := ps_capture(t, &h, surface)
	defer delete(pre_with_ph)
	h.app.text_placeholders = nil
	pre_no_ph := ps_capture(t, &h, surface)
	defer delete(pre_no_ph)
	testing.expect(t, bytes.equal(pre_with_ph, pre_no_ph))
}
