// toolbar-dropdowns shows dropdowns (combo boxes) on a toolbar (issue #129).
//
// "Size" is a .List dropdown on a button: the person can only pick one of its
// sizes (96 is listed but disabled). "Zoom" is an .Editable dropdown on a
// single-line field: the person can pick a preset or type a value, which the
// app accepts when it is a whole number from 10 to 400 (with or without %),
// normalising it to "N%". Escape in the field restores the current zoom.
// "Lock" disables or enables the Size dropdown.
//
// Toolbar presses keep text focus, so opening a list never disturbs the
// caret, selection or IME composition in the document field.
//
// stdout: READY, then one line per callback:
//   CHOOSE <size|zoom> <option id> <origin>
//   TEXT zoom <typed text> <accepted|refused>
//   REVERT zoom
//   ACTIVATE <lock|bold> <origin>
//   COMMIT <field> <text>
package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

DOC :: dagda.Object_Id(0)
SIZE :: dagda.Object_Id(10)
ZOOM :: dagda.Object_Id(11)
LOCK :: dagda.Object_Id(12)
BOLD :: dagda.Object_Id(13)
STATUS :: dagda.Object_Id(20)
SIZE_OPT :: dagda.Object_Id(100) // 100.. one per SIZES entry
ZOOM_OPT :: dagda.Object_Id(200) // 200.. one per ZOOMS entry

SIZES := [?]string{"8", "9", "10", "11", "12", "14", "18", "24", "36", "48", "72", "96"}
ZOOMS := [?]string{"50%", "75%", "100%", "150%", "200%"}
TOOLBAR_BOTTOM :: f32(56)

State :: struct {
	text:      string,
	size:      int, // index into SIZES
	zoom:      string, // field text (the draft while typing)
	zoom_pct:  int, // applied zoom
	locked:    bool,
	bold:      int,
	status:    string,
	elements:  [6]dagda.Canvas_Element,
	editable:  [2]dagda.Object_Id,
	size_opts: [len(SIZES)]dagda.Dropdown_Option,
	zoom_opts: [len(ZOOMS)]dagda.Dropdown_Option,
	dropdowns: [2]dagda.Dropdown,
	// Strings replaced since the last rebuild. The frame still borrows them
	// (and Dropdown_Choice.text may be one), so they are freed only when the
	// next canvas is built (#369).
	retired:   [dynamic]string,
}

// replace_string swaps in new text and keeps the old string alive until the
// next rebuild.
replace_string :: proc(s: ^State, target: ^string, text: string) {
	append(&s.retired, target^)
	target^ = text
}

say :: proc(format: string, args: ..any) {
	fmt.printf(format, ..args)
	fmt.println()
	_ = os.flush(os.stdout)
}

zoom_preset :: proc(pct: int) -> Maybe(dagda.Object_Id) {
	for z, i in ZOOMS {
		if v, ok := strconv.parse_int(strings.trim_suffix(z, "%")); ok && v == pct {
			return ZOOM_OPT + dagda.Object_Id(i)
		}
	}
	return nil
}

set_zoom :: proc(s: ^State, pct: int) {
	s.zoom_pct = pct
	replace_string(s, &s.zoom, fmt.aprintf("%d%%", pct))
}

canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	s := (^State)(user_data)
	for r in s.retired {
		delete(r)
	}
	clear(&s.retired)
	delete(s.status)
	s.status = fmt.aprintf("size=%s zoom=%d%% locked=%v bold=%d", SIZES[s.size], s.zoom_pct, s.locked, s.bold)
	for z, i in SIZES {
		s.size_opts[i] = {info = {id = SIZE_OPT + dagda.Object_Id(i), role = "size.option"}, text = z, disabled = z == "96"}
	}
	for z, i in ZOOMS {
		s.zoom_opts[i] = {info = {id = ZOOM_OPT + dagda.Object_Id(i), role = "zoom.option"}, text = z}
	}
	s.dropdowns = {
		{id = SIZE, kind = .List, options = s.size_opts[:], selected = SIZE_OPT + dagda.Object_Id(s.size), disabled = s.locked},
		{id = ZOOM, kind = .Editable, options = s.zoom_opts[:], selected = zoom_preset(s.zoom_pct)},
	}
	s.elements = {
		{info = {id = SIZE, role = "tb.size"}, kind = .Button, text = SIZES[s.size], bounds = {x = 8, y = 8, width = 96, height = 40}},
		{info = {id = ZOOM, role = "tb.zoom"}, kind = .Label, text = s.zoom, bounds = {x = 116, y = 8, width = 120, height = 40}},
		{info = {id = LOCK, role = "tb.lock"}, kind = .Button, text = s.locked ? "Unlock" : "Lock", bounds = {x = 248, y = 8, width = 96, height = 40}},
		{info = {id = BOLD, role = "tb.bold"}, kind = .Button, text = "B", bounds = {x = 356, y = 8, width = 44, height = 40}},
		{info = {id = DOC, role = "doc.body"}, kind = .Label, text = s.text, bounds = {x = 8, y = 80, width = 704, height = 120}},
		{info = {id = STATUS, role = "doc.status"}, kind = .Label, text = s.status, bounds = {x = 8, y = 380, width = 704, height = 40}},
	}
	return {size = {width = 720, height = 452}, elements = s.elements[:]}
}

on_dropdown :: proc(user_data: rawptr, c: sdlhost.Dropdown_Choice) -> sdlhost.Dropdown_Result {
	s := (^State)(user_data)
	origin := sdlhost.current_action_origin()
	switch c.kind {
	case .Option:
		if c.dropdown_id == SIZE {
			s.size = int(c.option_id - SIZE_OPT)
			say("CHOOSE size %d %v", u64(c.option_id), origin)
		} else {
			pct, _ := strconv.parse_int(strings.trim_suffix(ZOOMS[int(c.option_id - ZOOM_OPT)], "%"))
			set_zoom(s, pct)
			say("CHOOSE zoom %d %v", u64(c.option_id), origin)
		}
		return .Accepted
	case .Text:
		pct, ok := strconv.parse_int(strings.trim_suffix(strings.trim_space(c.text), "%"))
		if !ok || pct < 10 || pct > 400 {
			say("TEXT zoom %s refused", c.text)
			return .Refused
		}
		set_zoom(s, pct)
		say("TEXT zoom %s accepted", c.text)
		return .Accepted
	case .Revert:
		set_zoom(s, s.zoom_pct)
		say("REVERT zoom")
		return .Accepted
	}
	return .Refused
}

handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	s := (^State)(user_data)
	switch id {
	case LOCK:
		s.locked = !s.locked
		say("ACTIVATE lock %v", sdlhost.current_action_origin())
	case BOLD:
		s.bold += 1
		say("ACTIVATE bold %v", sdlhost.current_action_origin())
	case:
		return false
	}
	return true
}

commit :: proc(user_data: rawptr, id: dagda.Object_Id, new_text: string) -> bool {
	s := (^State)(user_data)
	target := id == ZOOM ? &s.zoom : &s.text
	replace_string(s, target, strings.clone(new_text))
	say("COMMIT %s %s", id == ZOOM ? "zoom" : "doc", new_text)
	return true
}

keep_focus :: proc(user_data: rawptr, hit: sdlhost.Hover_Event) -> bool {
	return hit.has_target && hit.point.y < TOOLBAR_BOTTOM
}

on_ready :: proc(user_data: rawptr, h: sdlhost.Rebuild_Handle) {
	say("READY")
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: toolbar-dropdowns [--size WxH] [--control-stdin] [--socket PATH]")
		os.exit(2)
	}
	s := State{text = strings.clone("Sales grew 20%"), size = 4}
	set_zoom(&s, 100)
	s.editable = {DOC, ZOOM}
	code := sdlhost.run({
		title                    = "Toolbar Dropdowns",
		width                    = 720,
		height                   = 452,
		user_data                = &s,
		canvas                   = canvas,
		handle                   = handle,
		on_ready                 = on_ready,
		text_edit                = {enabled = true, on_commit = commit},
		editable_text_targets    = s.editable[:],
		dropdowns                = s.dropdowns[:],
		on_dropdown              = on_dropdown,
		keep_text_focus_on_press = keep_focus,
	}, opts)
	delete(s.text)
	delete(s.zoom)
	delete(s.status)
	for r in s.retired {
		delete(r)
	}
	delete(s.retired)
	os.exit(code)
}
