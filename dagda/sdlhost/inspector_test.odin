#+test
package sdlhost

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// The in-window inspector (#184). Without -define:DAGDA_INSPECTOR=true only
// the compiled-out test runs; CI runs this file again with the define (and
// DAGDA_SOURCE_LOCATIONS) on.

@(private = "file")
INS_HEADING :: dagda.Object_Id(1)
@(private = "file")
INS_FIELD :: dagda.Object_Id(2)
@(private = "file")
INS_RING :: dagda.Object_Id(3) // a Frame overlay around the field
@(private = "file")
INS_BUTTON :: dagda.Object_Id(4)

@(private = "file")
Ins_App :: struct {
	field_text:  string,
	elements:    [4]dagda.Canvas_Element,
	sources:     [4]dagda.Source_Location_Entry,
	field_line:  int,
	editable:    [1]dagda.Object_Id,
	activations: int,
	commits:     int,
	committed:   [64]u8, // the last value on_commit received
	committed_n: int,
}

@(private = "file")
ins_canvas :: proc(data: rawptr) -> dagda.Canvas {
	a := (^Ins_App)(data)
	field, field_src := dagda.annotate_canvas_element({info = {id = INS_FIELD, role = "doc.field"}, kind = .Label, text = a.field_text, bounds = {40, 80, 400, 60}}); here := #location()
	a.field_line = int(here.line)
	a.elements[0] = {info = {id = INS_HEADING, role = "doc.heading"}, kind = .Label, text = "Heading", bounds = {40, 10, 400, 50}}
	a.elements[1] = field
	a.elements[2] = {info = {id = INS_RING, role = "doc.ring"}, kind = .Frame, bounds = {30, 70, 420, 80}}
	a.elements[3] = {info = {id = INS_BUTTON, role = "doc.go"}, kind = .Button, text = "Go", bounds = {40, 170, 120, 40}}
	a.sources[1] = field_src
	return {size = {500, 240}, elements = a.elements[:]}
}

@(private = "file")
ins_handle :: proc(data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	(^Ins_App)(data).activations += 1
	return true
}

@(private = "file")
ins_commit :: proc(data: rawptr, id: dagda.Object_Id, value: string) -> bool {
	a := (^Ins_App)(data)
	a.commits += 1
	a.committed_n = copy(a.committed[:], value)
	return true
}

@(private = "file")
ins_host :: proc(t: ^testing.T, a: ^Ins_App, h: ^Host) -> bool {
	a.field_text = "Draft"
	a.editable = {INS_FIELD}
	h^ = Host{
		app = App{
			title = "Inspector", width = 500, height = 240, user_data = a,
			canvas = ins_canvas, handle = ins_handle,
			text_edit = {enabled = true, on_commit = ins_commit},
			editable_text_targets = a.editable[:],
		},
		viewport = {width = 500, height = 240},
	}
	when dagda.SOURCE_LOCATIONS_ENABLED {
		h.app.source_locations = a.sources[:]
	}
	return host_rebuild_frame(h)
}

@(private = "file")
ins_destroy :: proc(h: ^Host) {
	delete(h.toggle_buttons)
	delete(h.label_styles)
	delete(h.button_styles)
	delete(h.tooltips)
	text_edit_destroy(&h.text_edit)
	dagda.frame_destroy(&h.driver_frame)
	dagda.frame_destroy(&h.frame)
	font_destroy(&h.font)
}

@(private = "file")
ins_key :: proc(type: sdl.EventType, key: sdl.Keycode, mod: sdl.Keymod = {}) -> sdl.Event {
	ev: sdl.Event
	ev.type = type
	ev.key.key = key
	ev.key.mod = mod
	return ev
}

@(private = "file")
ins_toggle_mod :: proc() -> sdl.Keymod {
	return primary_modifier() + {.LSHIFT}
}

// ins_send runs ev through the host's window-event entry point, as the event
// loop does, and reports whether the event reached the app's dispatch.
@(private = "file")
ins_send :: proc(h: ^Host, ev: sdl.Event) -> (ok: bool) {
	e := ev
	next: sdl.Event
	ok, _ = host_dispatch_window_event_body(h, &e, "dummy", &next)
	return
}

when INSPECTOR_ENABLED {
	@(test)
	test_inspector_picks_without_touching_the_app :: proc(t: ^testing.T) {
		a: Ins_App
		h: Host
		if !testing.expect(t, ins_host(t, &a, &h)) { return }
		defer ins_destroy(&h)
		// The field is being edited, caret after "Dr".
		testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, INS_FIELD, h.app.editable_text_targets))
		h.text_edit.session.anchor, h.text_edit.session.caret = 2, 2

		// The shortcut opens it; its release stays out of the app.
		nothing: sdl.Event
		testing.expect(t, !inspector_handle_event(&h, &nothing))
		toggle := ins_key(.KEY_DOWN, sdl.K_I, ins_toggle_mod())
		consumed := inspector_handle_event(&h, &toggle)
		testing.expect(t, consumed && inspector_is_open(&h))
		up := ins_key(.KEY_UP, sdl.K_I, ins_toggle_mod())
		consumed = inspector_handle_event(&h, &up)
		testing.expect(t, consumed)

		// Hover and click the button: it is selected, not activated.
		motion: sdl.Event
		motion.type = .MOUSE_MOTION
		motion.motion.x, motion.motion.y = 80, 190
		testing.expect(t, ins_send(&h, motion))
		testing.expect(t, h.inspector.has_hover && h.inspector.hover_id == INS_BUTTON)
		down: sdl.Event
		down.type = .MOUSE_BUTTON_DOWN
		down.button.button = sdl.BUTTON_LEFT
		down.button.x, down.button.y = 80, 190
		release := down
		release.type = .MOUSE_BUTTON_UP
		testing.expect(t, ins_send(&h, down) && ins_send(&h, release))
		testing.expect(t, h.inspector.has_selected && h.inspector.selected_id == INS_BUTTON)
		testing.expect_value(t, a.activations, 0)
		testing.expect(t, !h.has_pressed)

		// The Frame overlay around the field passes the pick through to the
		// field; only its own margin picks it.
		motion.motion.x, motion.motion.y = 100, 100
		testing.expect(t, ins_send(&h, motion))
		testing.expect_value(t, h.inspector.hover_id, INS_FIELD)
		motion.motion.x, motion.motion.y = 34, 74
		testing.expect(t, ins_send(&h, motion))
		testing.expect_value(t, h.inspector.hover_id, INS_RING)

		// Clicking the heading selects it without moving editing focus;
		// typing, Backspace and select-all go nowhere.
		down.button.x, down.button.y = 100, 30
		testing.expect(t, ins_send(&h, down))
		testing.expect_value(t, h.inspector.selected_id, INS_HEADING)
		text: sdl.Event
		text.type = .TEXT_INPUT
		text.text.text = "zz"
		testing.expect(t, ins_send(&h, text))
		testing.expect(t, ins_send(&h, ins_key(.KEY_DOWN, sdl.K_BACKSPACE)))
		testing.expect(t, ins_send(&h, ins_key(.KEY_DOWN, sdl.K_A, primary_modifier())))
		testing.expect(t, !dagda.is_composing(&h.text_edit.session))
		testing.expect(t, h.text_edit.focused && h.text_edit.active_id == INS_FIELD)
		testing.expect(t, h.text_edit.session.anchor == 2 && h.text_edit.session.caret == 2)
		testing.expect_value(t, a.commits, 0)

		// The panel describes the field, including where it is declared.
		rows := map[string]string{}
		defer delete(rows)
		for l in inspector_lines(&h, INS_FIELD) { rows[l.key] = l.value }
		testing.expect_value(t, rows["id"], "#2")
		testing.expect_value(t, rows["role"], "doc.field")
		testing.expect_value(t, rows["kind"], "label, editable")
		testing.expect_value(t, rows["text"], `"Draft"`)
		testing.expect_value(t, rows["declared"], "x 40  y 80  w 400  h 60")
		testing.expect_value(t, rows["focus"], "editing, caret 2")
		when dagda.SOURCE_LOCATIONS_ENABLED {
			want := fmt.tprintf("inspector_test.odin:%d:", a.field_line)
			testing.expectf(t, strings.contains(rows["source"], want), "source %q, want %q", rows["source"], want)
		} else {
			testing.expect_value(t, rows["source"], "build with -define:DAGDA_SOURCE_LOCATIONS=true")
		}

		// Escape closes it; its release is swallowed, and input then reaches
		// the app again, with focus and caret where they were.
		esc := ins_key(.KEY_DOWN, sdl.K_ESCAPE)
		consumed = inspector_handle_event(&h, &esc)
		testing.expect(t, consumed && !inspector_is_open(&h))
		esc_up := ins_key(.KEY_UP, sdl.K_ESCAPE)
		consumed = inspector_handle_event(&h, &esc_up)
		testing.expect(t, consumed)
		consumed = inspector_handle_event(&h, &text)
		testing.expect(t, !consumed)
		testing.expect(t, h.text_edit.focused && h.text_edit.active_id == INS_FIELD && h.text_edit.session.caret == 2)
		testing.expect(t, !h.lshift_held && !h.rshift_held)
	}

	// ins_compose starts an IME composition in the field.
	@(private = "file")
	ins_compose :: proc(t: ^testing.T, h: ^Host) {
		testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, INS_FIELD, h.app.editable_text_targets))
		pre: sdl.Event
		pre.type = .TEXT_EDITING
		pre.edit.text = "か"
		pre.edit.start = 1
		testing.expect(t, host_dispatch_text_event(h, &pre))
		testing.expect(t, dagda.is_composing(&h.text_edit.session))
	}

	// ins_finish commits the composition as the IME does, through the
	// host's entry point, and checks the final text arrived exactly once.
	@(private = "file")
	ins_finish :: proc(t: ^testing.T, h: ^Host, a: ^Ins_App) {
		final: sdl.Event
		final.type = .TEXT_INPUT
		final.text.text = "か"
		testing.expect(t, ins_send(h, final))
		testing.expect(t, !dagda.is_composing(&h.text_edit.session))
		text := string(a.committed[:a.committed_n])
		testing.expectf(t, strings.count(text, "か") == 1 && len(text) == len("Draftか"), "field text %q", text)
		testing.expect_value(t, a.commits, 1)
	}

	// The shortcut does not open the inspector over a live composition: the
	// key reaches the app unchanged, the preedit survives, and the IME's
	// final text lands once.
	@(test)
	test_inspector_shortcut_leaves_a_composition_alone :: proc(t: ^testing.T) {
		a: Ins_App
		h: Host
		if !testing.expect(t, ins_host(t, &a, &h)) { return }
		defer ins_destroy(&h)
		ins_compose(t, &h)
		toggle := ins_key(.KEY_DOWN, sdl.K_I, ins_toggle_mod())
		testing.expect(t, !inspector_handle_event(&h, &toggle))
		testing.expect(t, ins_send(&h, toggle))
		up := ins_key(.KEY_UP, sdl.K_I, ins_toggle_mod())
		testing.expect(t, !inspector_handle_event(&h, &up))
		testing.expect(t, !inspector_is_open(&h))
		testing.expect(t, dagda.is_composing(&h.text_edit.session))
		testing.expect_value(t, a.commits, 0)
		ins_finish(t, &h, &a)
		// Once the composition is over, the shortcut opens it.
		testing.expect(t, inspector_handle_event(&h, &toggle) && inspector_is_open(&h))
	}

	// inspector-set over a live composition is refused, Busy_Composing, and
	// changes nothing; the IME's final text then lands once.
	@(test)
	test_inspector_set_refuses_during_a_composition :: proc(t: ^testing.T) {
		a: Ins_App
		h: Host
		if !testing.expect(t, ins_host(t, &a, &h)) { return }
		defer ins_destroy(&h)
		ins_compose(t, &h)
		for line in ([?]string{`{"op":"inspector-set","open":true}`, `{"op":"inspector-set","select":2}`}) {
			r := ins_ask(&h, line)
			testing.expect_value(t, r, `{"ok":false,"error":"Busy_Composing"}`)
			delete(r)
		}
		testing.expect(t, !inspector_is_open(&h) && !h.inspector.has_selected)
		testing.expect(t, dagda.is_composing(&h.text_edit.session))
		testing.expect_value(t, a.commits, 0)
		ins_finish(t, &h, &a)
	}

	// Text input restarts on close only for a field that is still there and
	// still focused.
	@(test)
	test_inspector_restarts_text_input_only_for_a_live_field :: proc(t: ^testing.T) {
		a: Ins_App
		h: Host
		if !testing.expect(t, ins_host(t, &a, &h)) { return }
		defer ins_destroy(&h)
		testing.expect(t, !inspector_text_input_owner(&h))
		testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, INS_FIELD, h.app.editable_text_targets))
		testing.expect(t, inspector_text_input_owner(&h))
		// A rebuild while picking that no longer lists the field as editable.
		h.app.editable_text_targets = nil
		testing.expect(t, !inspector_text_input_owner(&h))
		h.app.editable_text_targets = a.editable[:]
		_ = text_edit_blur(&h.text_edit, nil)
		testing.expect(t, !inspector_text_input_owner(&h))
	}

	@(private = "file")
	ins_ask :: proc(h: ^Host, line: string) -> string {
		req, ok := driver.parse_request(line)
		assert(ok)
		defer driver.request_destroy(&req)
		reply, _ := inspector_op(h, h.frame, req)
		return reply
	}

	@(test)
	test_inspector_driver_ops :: proc(t: ^testing.T) {
		a: Ins_App
		h: Host
		if !testing.expect(t, ins_host(t, &a, &h)) { return }
		defer ins_destroy(&h)
		srv: driver.Server
		testing.expect_value(t, inspector_register_ops(&srv, &h), driver.Host_Op_Error.None)
		r := ins_ask(&h, `{"op":"inspector"}`)
		testing.expect_value(t, r, `{"ok":true,"open":false,"hover":null,"selected":null}`)
		delete(r)
		r = ins_ask(&h, `{"op":"inspector-set","select":99}`)
		testing.expect_value(t, r, `{"ok":false,"error":"Unknown_Object"}`)
		delete(r)
		testing.expect(t, !inspector_is_open(&h))
		r = ins_ask(&h, `{"op":"inspector-set","select":2}`)
		testing.expect(t, strings.has_prefix(r, `{"ok":true,"open":true,"hover":null,"selected":{"id":2,"role":"doc.field"`))
		testing.expect(t, strings.contains(r, `"panel":{"id":"#2","role":"doc.field","kind":"label, editable"`))
		delete(r)
		testing.expect(t, inspector_handle_event(&h, &{type = .KEY_DOWN}))
		// A malformed request changes nothing, even where part of it is good.
		inspector_close(&h)
		for line in ([?]string{
			`{"op":"inspector-set","open":"yes"}`,
			`{"op":"inspector-set","open":true,"select":"2"}`,
			`{"op":"inspector-set","open":true,"select":-1}`,
			`{"op":"inspector-set","open":false,"select":2}`,
			`{"op":"inspector-set"}`,
		}) {
			r = ins_ask(&h, line)
			testing.expectf(t, r == `{"ok":false,"error":"Malformed_Request"}`, "%s -> %s", line, r)
			delete(r)
			testing.expect(t, !inspector_is_open(&h) && !h.inspector.has_selected)
		}
		r = ins_ask(&h, `{"op":"inspector-set","open":true,"select":99}`)
		testing.expect_value(t, r, `{"ok":false,"error":"Unknown_Object"}`)
		delete(r)
		testing.expect(t, !inspector_is_open(&h))
		r = ins_ask(&h, `{"op":"inspector-set","open":true}`)
		testing.expect_value(t, r, `{"ok":true,"open":true,"hover":null,"selected":null}`)
		delete(r)
		r = ins_ask(&h, `{"op":"inspector-set","open":false}`)
		testing.expect_value(t, r, `{"ok":true,"open":false,"hover":null,"selected":null}`)
		delete(r)
	}

	@(private = "file")
	Rot_App :: struct {
		elements:  [3]dagda.Canvas_Element,
		rotations: [2]dagda.Element_Rotation,
	}

	@(private = "file")
	rot_canvas :: proc(data: rawptr) -> dagda.Canvas {
		a := (^Rot_App)(data)
		a.elements = {
			{info = {id = 10, role = "below"}, kind = .Label, text = "Below", bounds = {100, 100, 200, 200}},
			// A thin bar rotated 45° about (200, 200): its axis-aligned box
			// spans x and y 122..278, mostly transparent corners over "below".
			{info = {id = 11, role = "bar"}, kind = .Label, text = "", bounds = {100, 190, 200, 20}},
			// The same shape as a decoration, over nothing, about (500, 200).
			{info = {id = 12, role = "ring"}, kind = .Frame, bounds = {400, 190, 200, 20}},
		}
		return {size = {700, 400}, elements = a.elements[:]}
	}

	// A pick agrees with pointer hit-testing on rotated geometry: a point in
	// the transparent corner of a rotated bar's bounding box picks what is
	// below it, as a click there would; a rotated decoration is picked on
	// its shape only.
	@(test)
	test_inspector_pick_follows_rotated_hit_testing :: proc(t: ^testing.T) {
		a: Rot_App
		a.rotations = {{id = 11, angle_degrees = 45}, {id = 12, angle_degrees = 45}}
		h := Host{
			app = App{title = "Rotated", width = 700, height = 400, user_data = &a, canvas = rot_canvas, rotations = a.rotations[:]},
			viewport = {width = 700, height = 400},
		}
		if !testing.expect(t, host_rebuild_frame(&h)) { return }
		defer ins_destroy(&h)
		defer delete(h.rotations)
		corner := [2]f32{130, 270} // inside the bar's bounding box, off the bar
		on_bar := [2]f32{200, 200}
		testing.expect(t, dagda.contains({122, 122, 156, 156}, {corner.x, corner.y}))
		for c in ([?]struct{p: [2]f32, want: dagda.Object_Id}{{corner, 10}, {on_bar, 11}}) {
			hit, hit_ok := dagda.hit_test(host_driver_frame(&h)^, {c.p.x, c.p.y})
			id, ok := inspector_pick(&h, c.p)
			testing.expectf(t, ok && hit_ok && id == c.want && hit == c.want, "at %v picked %d (hit-test %d), want %d", c.p, id, hit, c.want)
		}
		// The decoration: nothing in its transparent corner, itself on its bar.
		_, corner_hit := inspector_pick(&h, {430, 270})
		testing.expect(t, !corner_hit)
		ring, ring_ok := inspector_pick(&h, {500, 200})
		testing.expect(t, ring_ok && ring == 12)
	}

	@(test)
	test_inspector_short_path :: proc(t: ^testing.T) {
		testing.expect_value(t, inspector_short_path("/home/me/app/examples/demo/main.odin"), "examples/demo/main.odin")
		testing.expect_value(t, inspector_short_path(`C:\src\app\examples\demo\main.odin`), "examples/demo/main.odin")
		testing.expect_value(t, inspector_short_path("main.odin"), "main.odin")
	}
} else {
	// A release build has no inspector: the shortcut reaches the app, the
	// host carries no state for it and no driver op is registered.
	@(test)
	test_inspector_is_compiled_out :: proc(t: ^testing.T) {
		testing.expect_value(t, size_of(Inspector_State), 0)
		a: Ins_App
		h: Host
		if !testing.expect(t, ins_host(t, &a, &h)) { return }
		defer ins_destroy(&h)
		toggle := ins_key(.KEY_DOWN, sdl.K_I, ins_toggle_mod())
		testing.expect(t, !inspector_handle_event(&h, &toggle) && !inspector_is_open(&h))
		srv: driver.Server
		testing.expect_value(t, inspector_register_ops(&srv, &h), driver.Host_Op_Error.None)
		testing.expect_value(t, srv.host_op_count, 0)
	}
}

@(private = "file")
_ :: runtime.Source_Code_Location
