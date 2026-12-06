// toggle-buttons demonstrates opt-in tri-state toggle buttons (Off, On, Mixed)
// via App.toggle_buttons alongside an ordinary button and an editable field
// using App.keep_text_focus_on_press.
package main

import "core:fmt"
import "core:os"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/driver"
import "dagda:dagda/sdlhost"

BOLD_ID  :: dagda.Object_Id(1)
PLAIN_ID :: dagda.Object_Id(2)
FIELD_ID :: dagda.Object_Id(3)

TOOLBAR_BOTTOM_Y :: f32(80)
EDIT_SET_BOLD    :: "set_selection_bold"

Toggle_App :: struct {
	text:         string,
	rev:          dagda.Revision,
	bold:         dagda.Toggle_State,
	editable_ids: [1]dagda.Object_Id,
	toggles:      [1]dagda.Toggle_Button,
	edits:        [1]dagda.Advertised_Edit,
	elements:     [3]dagda.Canvas_Element,
}

app_init :: proc(a: ^Toggle_App, initial_bold: dagda.Toggle_State) {
	a^ = {
		text         = strings.clone("abcd"),
		bold         = initial_bold,
		editable_ids = {FIELD_ID},
		edits        = {{object_id = FIELD_ID, edit = EDIT_SET_BOLD, argument = .Text}},
	}
}

app_destroy :: proc(a: ^Toggle_App) {
	delete(a.text)
	a^ = {}
}

app_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	a := (^Toggle_App)(user_data)
	a.toggles = {
		{id = BOLD_ID, state = a.bold},
	}
	a.elements = {
		{info = {id = BOLD_ID, role = "fmt.bold"}, kind = .Button, text = "Bold", bounds = {x = 20, y = 20, width = 120, height = 44}},
		{info = {id = PLAIN_ID, role = "btn.plain"}, kind = .Button, text = "Plain", bounds = {x = 160, y = 20, width = 120, height = 44}},
		{info = {id = FIELD_ID, role = "doc.body"}, kind = .Label, text = a.text, bounds = {x = 20, y = 96, width = 420, height = 56}},
	}
	return {size = {width = 480, height = 200}, elements = a.elements[:]}
}

app_action :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	a := (^Toggle_App)(user_data)
	if action != .Activate { return false }
	fmt.printf("ACTIVATE id=%d origin=%v\n", u64(id), sdlhost.current_action_origin())
	_ = os.flush(os.stdout)
	if id == BOLD_ID {
		// Formatting convention: Off or Mixed activates Bold to On; On turns Bold Off.
		a.bold = a.bold == .On ? .Off : .On
		return true
	}
	return id == PLAIN_ID
}

app_commit :: proc(user_data: rawptr, id: dagda.Object_Id, new_text: string) -> bool {
	a := (^Toggle_App)(user_data)
	if id != FIELD_ID || !dagda.valid_single_line(new_text) || new_text == a.text {
		return false
	}
	delete(a.text)
	a.text = strings.clone(new_text)
	a.rev += 1
	fmt.printf("COMMIT id=%d rev=%d text=%s\n", u64(id), u64(a.rev), a.text)
	_ = os.flush(os.stdout)
	return true
}

app_revision :: proc(user_data: rawptr, id: dagda.Object_Id) -> (dagda.Revision, bool) {
	a := (^Toggle_App)(user_data)
	if id != FIELD_ID { return 0, false }
	return a.rev, true
}

// State-only rebuild path (simulates selection changing to unbolded, bolded, or
// mixed text): updates the derived Bold state without firing any button action.
app_edit :: proc(user_data: rawptr, target: dagda.Action_Target, edit: string, arg: dagda.Edit_Argument) -> dagda.Edit_Result {
	a := (^Toggle_App)(user_data)
	if target.id != FIELD_ID { return .Unknown_Object }
	if edit != EDIT_SET_BOLD || arg.kind != .Text { return .Not_Handled }
	if target.base_revision != a.rev { return .Stale_Revision }
	switch arg.text {
	case "off":   a.bold = .Off
	case "on":    a.bold = .On
	case "mixed": a.bold = .Mixed
	case:         return .Not_Handled
	}
	a.rev += 1
	fmt.printf("STATE_REBUILD bold=%v\n", a.bold)
	_ = os.flush(os.stdout)
	return .Applied
}

app_keep_focus :: proc(user_data: rawptr, hit: sdlhost.Hover_Event) -> bool {
	_ = user_data
	return hit.point.y < TOOLBAR_BOTTOM_Y
}

main :: proc() {
	initial := dagda.Toggle_State.Mixed
	host_args: [dynamic]string
	for i := 1; i < len(os.args); i += 1 {
		if os.args[i] == "--state" && i + 1 < len(os.args) {
			i += 1
			switch os.args[i] {
			case "off":   initial = .Off
			case "on":    initial = .On
			case "mixed": initial = .Mixed
			case:         os.exit(2)
			}
		} else {
			append(&host_args, os.args[i])
		}
	}
	opts, ok := sdlhost.parse_cli_args(host_args[:])
	if !ok {
		fmt.eprintln("usage: toggle-buttons [--state off|on|mixed] [--size WxH] [--socket <path>] [--control-stdin]")
		os.exit(2)
	}

	state: Toggle_App
	app_init(&state, initial)
	defer app_destroy(&state)

	app := sdlhost.App{
		title                    = "Dagda — Toggle Buttons",
		width                    = 480,
		height                   = 200,
		user_data                = &state,
		canvas                   = app_canvas,
		handle                   = app_action,
		edits                    = driver.Edit_Source{
			edits       = state.edits[:],
			handler     = app_edit,
			user_data   = &state,
			revision_of = app_revision,
		},
		text_edit                = {enabled = true, on_commit = app_commit},
		editable_text_targets    = state.editable_ids[:],
		toggle_buttons           = state.toggles[:],
		keep_text_focus_on_press = app_keep_focus,
	}
	fmt.println("READY")
	_ = os.flush(os.stdout)
	if code := sdlhost.run(app, opts); code != 0 {
		os.exit(code)
	}
}
