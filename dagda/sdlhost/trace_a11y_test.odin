#+test
package sdlhost

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "dagda:dagda"

// The platform-neutral accessibility helpers (a11y_actions.odin, used by the
// macOS adapter) record each request as local "accessibility" input, give it
// as the cause of the callbacks it makes, and record refusals.

@(private = "file")
TA_App :: struct {
	elements: [2]dagda.Canvas_Element,
	editable: [1]dagda.Object_Id,
	body:     string,
	presses:  int,
}

@(private = "file")
ta_canvas :: proc(d: rawptr) -> dagda.Canvas {
	ap := (^TA_App)(d)
	ap.elements = {
		{info = {id = 2, role = "canvas.body"}, kind = .Label, text = ap.body, bounds = {20, 20, 200, 30}},
		{info = {id = 4, role = "canvas.submit"}, kind = .Button, text = "Submit", bounds = {20, 100, 90, 30}},
	}
	return {size = {300, 160}, elements = ap.elements[:]}
}

@(private = "file")
ta_commit :: proc(d: rawptr, id: dagda.Object_Id, text: string) -> bool {
	ap := (^TA_App)(d)
	if text == "refuse" {
		return false
	}
	delete(ap.body)
	ap.body = strings.clone(text)
	return true
}

@(private = "file")
ta_handle :: proc(d: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	(^TA_App)(d).presses += 1
	return true
}

@(test)
test_trace_shared_a11y_actions :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir, _ := os.make_directory_temp("", "dagda-trace-a11y-*", context.temp_allocator)
	defer _ = os.remove_all(dir)
	path := fmt.tprintf("%s/t.jsonl", dir)

	a: TA_App
	a.body = strings.clone("Hello")
	a.editable = {2}
	h: Host
	h.viewport = {300, 160}
	tr: Tracer
	if !testing.expect(t, tracer_open(&tr, path)) { return }
	tr.h = &h
	h.app = tracer_wrap_app(&tr, {
		user_data             = &a,
		canvas                = ta_canvas,
		handle                = ta_handle,
		text_edit             = {enabled = true, on_commit = ta_commit},
		editable_text_targets = a.editable[:],
	})
	prev := tracer_active
	tracer_active = &tr
	defer {
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.driver_frame)
		delete(h.driver_menu_checks)
		dagda.frame_destroy(&h.frame)
		delete(a.body)
	}
	testing.expect(t, host_rebuild_frame(&h))

	testing.expect(t, a11y_action_replace(&h, 2, 0, 5, "Hi"))       // AXValue: focus nests inside
	testing.expect(t, a11y_action_activate(&h, 4))                 // AXPress
	testing.expect(t, !a11y_action_replace(&h, 2, 0, 2, "refuse")) // the app says no
	testing.expect(t, !a11y_action_activate(&h, 99))               // no such element
	testing.expect(t, !a11y_activate_menu_item(&h, 50))            // no menu open
	testing.expect_value(t, a.body, "Hi")
	testing.expect_value(t, a.presses, 1)
	tracer_active = prev
	tracer_close(&tr)

	data, _ := os.read_entire_file(path, context.temp_allocator)
	got: [dynamic]string
	got.allocator = context.temp_allocator
	for line in strings.split_lines(strings.trim_space(string(data)), context.temp_allocator) {
		v, err := json.parse_string(line, .JSON, true, context.temp_allocator)
		if !testing.expect(t, err == .None) { return }
		r := v.(json.Object)
		event := string(r["event"].(json.String))
		switch event {
		case "input":
			testing.expect_value(t, string(r["source"].(json.String)), "accessibility")
			testing.expect_value(t, string(r["origin"].(json.String)), "local")
			append(&got, fmt.tprintf("input %s", r["kind"].(json.String)))
		case "callback":
			cause, _ := r["cause"].(json.Integer)
			append(&got, fmt.tprintf("%s cause=%d origin=%s", r["callback"].(json.String), cause, r["origin"].(json.String)))
		case "input_refused":
			append(&got, fmt.tprintf("refused %s", r["reason"].(json.String)))
		}
	}
	want := []string{
		"input a11y_text_replace",           // line 1: no separate a11y_focus record
		"commit cause=1 origin=local",
		"input a11y_activate",               // line 3
		"handle cause=3 origin=local",
		"input a11y_text_replace",           // line 5
		"commit cause=5 origin=local",       // the app's on_commit ran and returned false
		"refused rejected_by_app",
		"input a11y_activate",
		"refused not_activatable",
		"input a11y_menu_activate",
		"refused not_activatable",
	}
	testing.expectf(t, len(got) == len(want), "got %v", got)
	for w, i in want {
		if i < len(got) {
			testing.expect_value(t, got[i], w)
		}
	}
}

// A queued request (macOS: AppKit queues, a11y_poll applies) whose node
// changed or went away before it ran is recorded as an input and a refusal,
// and causes no callback.
@(test)
test_trace_a11y_queued_request_dropped :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir, _ := os.make_directory_temp("", "dagda-trace-a11y-q-*", context.temp_allocator)
	defer _ = os.remove_all(dir)
	path := fmt.tprintf("%s/t.jsonl", dir)

	a: TA_App
	a.body = strings.clone("Hello")
	a.editable = {2}
	h: Host
	h.viewport = {300, 160}
	tr: Tracer
	if !testing.expect(t, tracer_open(&tr, path)) { return }
	tr.h = &h
	h.app = tracer_wrap_app(&tr, {
		user_data             = &a,
		canvas                = ta_canvas,
		handle                = ta_handle,
		text_edit             = {enabled = true, on_commit = ta_commit},
		editable_text_targets = a.editable[:],
	})
	prev := tracer_active
	tracer_active = &tr
	defer {
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.driver_frame)
		delete(h.driver_menu_checks)
		dagda.frame_destroy(&h.frame)
		delete(a.body)
	}
	testing.expect(t, host_rebuild_frame(&h))

	body := A11y_Model_Node{key = {id = 2, kind = .Element}}
	body.id = 2
	body.states = {.Editable, .Focusable}
	disabled_body := body
	disabled_body.states = {.Editable, .Focusable, .Disabled}
	button := A11y_Model_Node{key = {id = 4, kind = .Element}}
	button.id = 4
	button.can_activate = true
	disabled_button := button
	disabled_button.states = {.Disabled}

	// Queued while editable/enabled, applied after the node changed.
	a11y_apply_request(&h, {kind = .Replace_Selection, key = body.key, text = "X"}, &disabled_body)
	a11y_apply_request(&h, {kind = .Set_Value, key = body.key, text = "X"}, &disabled_body)
	a11y_apply_request(&h, {kind = .Set_Selection, key = body.key, len16 = 1}, &disabled_body)
	a11y_apply_request(&h, {kind = .Focus, key = body.key}, &disabled_body)
	a11y_apply_request(&h, {kind = .Press, key = button.key}, &disabled_button)
	a11y_apply_request(&h, {kind = .Press, key = button.key}, nil) // node gone
	// The same request on the node as it was applies normally.
	a11y_apply_request(&h, {kind = .Set_Value, key = body.key, text = "Hi"}, &body)
	tracer_active = prev
	tracer_close(&tr)
	testing.expect_value(t, a.body, "Hi")
	testing.expect_value(t, a.presses, 0)

	data, _ := os.read_entire_file(path, context.temp_allocator)
	got: [dynamic]string
	got.allocator = context.temp_allocator
	for line in strings.split_lines(strings.trim_space(string(data)), context.temp_allocator) {
		v, err := json.parse_string(line, .JSON, true, context.temp_allocator)
		if !testing.expect(t, err == .None) { return }
		r := v.(json.Object)
		switch string(r["event"].(json.String)) {
		case "input":
			append(&got, fmt.tprintf("input %s", r["kind"].(json.String)))
		case "callback":
			cause, _ := r["cause"].(json.Integer)
			append(&got, fmt.tprintf("%s cause=%d", r["callback"].(json.String), cause))
		case "input_refused":
			append(&got, fmt.tprintf("refused %s", r["reason"].(json.String)))
		}
	}
	want := []string{
		"input a11y_text_replace", "refused not_editable", // Replace_Selection: one input, its reason
		"input a11y_text_replace", "refused not_editable",
		"input a11y_select", "refused not_editable",
		"input a11y_focus", "refused not_focusable",
		"input a11y_activate", "refused disabled",
		"input a11y_activate", "refused gone",
		"input a11y_text_replace", "commit cause=13",
	}
	testing.expectf(t, len(got) == len(want), "got %v", got)
	for w, i in want {
		if i < len(got) {
			testing.expect_value(t, got[i], w)
		}
	}
}
