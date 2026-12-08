// modifier-select is the acceptance fixture for modifier-clicks on editable
// canvas objects (#259). A slide holds two editable text boxes with edge
// zones and a shape. A plain press inside a text box places its caret and
// edits it (the host keeps it; the app sees no press). Shift+press or Ctrl+press (Cmd+press on macOS too)
// inside a box is claimed through App.claim_modified_press: the box toggles in
// the selection and text editing ends, with no caret placed. Edge bands and
// handles keep their own drag. The "Claim" toolbar button turns the claim off,
// which restores the default text handling (Shift extends the selection).
//
// Pressing the shape selects it alone; Shift/Ctrl toggles it. The app prints
// one line per observable event:
//
//	CLAIM id=10 mods=shift region=Interior answer=true
//	POINTER phase=Press id=10 region=Interior mods=shift
//	SELECTED ids=10,11
//	COMPOSITION id=10 composing=false
//	COMMIT id=10 text=...
package main

import "core:fmt"
import "core:os"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

STATUS_ID :: dagda.Object_Id(2)
CLAIM_ID :: dagda.Object_Id(3)
TITLE_ID :: dagda.Object_Id(10)
BODY_ID :: dagda.Object_Id(11)
SHAPE_ID :: dagda.Object_Id(12)
SEL_TITLE_ID :: dagda.Object_Id(20)
SEL_BODY_ID :: dagda.Object_Id(21)
SEL_SHAPE_ID :: dagda.Object_Id(22)

TITLE_RECT :: dagda.Rect{x = 40, y = 60, width = 360, height = 60}
BODY_RECT :: dagda.Rect{x = 40, y = 150, width = 360, height = 90}
SHAPE_RECT :: dagda.Rect{x = 440, y = 60, width = 160, height = 120}

State :: struct {
	title_buf, body_buf: [256]u8,
	title, body:         string,
	selected:            bit_set[0 ..< 3],
	claim_off:           bool,
	status_buf:          [160]u8,
	elements:            [10]dagda.Canvas_Element,
	editable:            [2]dagda.Object_Id,
	zones:               [3]sdlhost.Edge_Zone,
}

object_ids := [3]dagda.Object_Id{TITLE_ID, BODY_ID, SHAPE_ID}
object_rects := [3]dagda.Rect{TITLE_RECT, BODY_RECT, SHAPE_RECT}
selection_ids := [3]dagda.Object_Id{SEL_TITLE_ID, SEL_BODY_ID, SEL_SHAPE_ID}

object_index :: proc(id: dagda.Object_Id) -> (int, bool) {
	for oid, i in object_ids {
		if oid == id { return i, true }
	}
	return 0, false
}

selection_text :: proc(s: ^State, buf: []u8) -> string {
	b := strings.builder_from_bytes(buf)
	for i in 0 ..< 3 {
		if i not_in s.selected { continue }
		if strings.builder_len(b) > 0 { strings.write_byte(&b, ',') }
		strings.write_u64(&b, u64(object_ids[i]))
	}
	if strings.builder_len(b) == 0 { strings.write_string(&b, "none") }
	return strings.to_string(b)
}

mods_text :: proc(mods: sdlhost.Key_Mods) -> string {
	if mods == {} { return "none" }
	b := strings.builder_make(context.temp_allocator)
	names := [sdlhost.Key_Mod]string{.Shift = "shift", .Ctrl = "ctrl", .Alt = "alt", .GUI = "gui"}
	for m in sdlhost.Key_Mod {
		if m not_in mods { continue }
		if strings.builder_len(b) > 0 { strings.write_byte(&b, '+') }
		strings.write_string(&b, names[m])
	}
	return strings.to_string(b)
}

canvas :: proc(data: rawptr) -> dagda.Canvas {
	s := (^State)(data)
	sel_buf: [64]u8
	status := fmt.bprintf(s.status_buf[:], "selected=%s claim=%s", selection_text(s, sel_buf[:]), s.claim_off ? "off" : "on")
	n := 0
	add :: proc(s: ^State, n: ^int, el: dagda.Canvas_Element) {
		s.elements[n^] = el
		n^ += 1
	}
	add(s, &n, {info = {id = CLAIM_ID, role = "slide.claim"}, kind = .Button, text = s.claim_off ? "Claim: off" : "Claim: on", bounds = {40, 12, 140, 30}})
	add(s, &n, {info = {id = TITLE_ID, role = "slide.title"}, kind = .Label, text = s.title, bounds = TITLE_RECT})
	add(s, &n, {info = {id = BODY_ID, role = "slide.body"}, kind = .Label, text = s.body, bounds = BODY_RECT})
	add(s, &n, {info = {id = SHAPE_ID, role = "slide.shape"}, kind = .Rectangle, bounds = SHAPE_RECT})
	for i in 0 ..< 3 {
		if i not_in s.selected { continue }
		r := object_rects[i]
		add(s, &n, {info = {id = selection_ids[i], role = "slide.selection"}, kind = .Frame, bounds = {r.x - 3, r.y - 3, r.width + 6, r.height + 6}})
	}
	add(s, &n, {info = {id = STATUS_ID, role = "slide.status"}, kind = .Label, text = status, bounds = {40, 270, 560, 30}})
	return {size = {width = 640, height = 320}, elements = s.elements[:n]}
}

print_selection :: proc(s: ^State) {
	buf: [64]u8
	fmt.printf("SELECTED ids=%s\n", selection_text(s, buf[:]))
	_ = os.flush(os.stdout)
}

// claim_modified_press takes Shift, Ctrl and GUI (Cmd) presses inside a text
// box while the claim is on; Alt keeps the default text handling.
claim_modified_press :: proc(data: rawptr, hit: sdlhost.Hover_Event, mods: sdlhost.Key_Mods) -> bool {
	s := (^State)(data)
	answer := !s.claim_off && mods & {.Shift, .Ctrl, .GUI} != {}
	fmt.printf("CLAIM id=%d mods=%s region=%v answer=%v\n", u64(hit.target_id), mods_text(mods), hit.region, answer)
	_ = os.flush(os.stdout)
	return answer
}

pointer :: proc(data: rawptr, ev: sdlhost.Pointer_Event) -> bool {
	s := (^State)(data)
	fmt.printf("POINTER phase=%v id=%d region=%v mods=%s\n", ev.phase, ev.has_target ? i64(ev.target_id) : -1, ev.region, mods_text(ev.modifiers))
	_ = os.flush(os.stdout)
	if ev.phase != .Press {
		return false
	}
	i, is_object := object_index(ev.target_id)
	if !ev.has_target || !is_object {
		if !ev.has_target && s.selected != {} {
			s.selected = {}
			print_selection(s)
			return true
		}
		return false
	}
	if ev.modifiers & {.Shift, .Ctrl, .GUI} != {} && ev.region == .Interior {
		s.selected ~= {i}
	} else {
		s.selected = {i}
	}
	print_selection(s)
	return true
}

handle :: proc(data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	s := (^State)(data)
	if id == CLAIM_ID && action == .Activate {
		s.claim_off = !s.claim_off
		fmt.printf("CLAIM_SET %s\n", s.claim_off ? "off" : "on")
		_ = os.flush(os.stdout)
		return true
	}
	return false
}

commit :: proc(data: rawptr, id: dagda.Object_Id, proposed: string) -> bool {
	s := (^State)(data)
	switch id {
	case TITLE_ID:
		if len(proposed) > len(s.title_buf) { return false }
		s.title = string(s.title_buf[:copy(s.title_buf[:], proposed)])
	case BODY_ID:
		if len(proposed) > len(s.body_buf) { return false }
		s.body = string(s.body_buf[:copy(s.body_buf[:], proposed)])
	case:
		return false
	}
	fmt.printf("COMMIT id=%d text=%s\n", u64(id), proposed)
	_ = os.flush(os.stdout)
	return true
}

composition :: proc(data: rawptr, field_id: dagda.Object_Id, composing: bool) {
	fmt.printf("COMPOSITION id=%d composing=%v\n", u64(field_id), composing)
	_ = os.flush(os.stdout)
}

main :: proc() {
	state: State
	state.title = string(state.title_buf[:copy(state.title_buf[:], "Quarterly review")])
	state.body = string(state.body_buf[:copy(state.body_buf[:], "Revenue grew in every region")])
	state.editable = {TITLE_ID, BODY_ID}
	state.zones = {
		{id = TITLE_ID, band = 6, handle_size = 8},
		{id = BODY_ID, band = 6, handle_size = 8},
		{id = SHAPE_ID, band = 6, handle_size = 8},
	}
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: modifier-select [--size WxH] [--control-stdin] [--socket PATH]")
		os.exit(2)
	}
	sdlhost.run(sdlhost.App{
		title                 = "Dagda — Modifier-click selection",
		width                 = 640,
		height                = 320,
		user_data             = &state,
		canvas                = canvas,
		handle                = handle,
		on_pointer            = pointer,
		on_composition        = composition,
		text_edit             = {enabled = true, on_commit = commit},
		editable_text_targets = state.editable[:],
		edge_zones            = state.zones[:],
		claim_modified_press  = claim_modified_press,
	}, opts)
}
