package main

import "core:fmt"
import "core:os"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

ID_HEADING :: dagda.Object_Id(1)
ID_BODY    :: dagda.Object_Id(2)
ID_TITLE   :: dagda.Object_Id(3)
ID_SUBMIT  :: dagda.Object_Id(4)
ID_BOLD    :: dagda.Object_Id(5)

ID_MENU_NEW       :: dagda.Object_Id(100)
ID_MENU_SAVE      :: dagda.Object_Id(101)
ID_MENU_WORD_WRAP :: dagda.Object_Id(102)

App_State :: struct {
	// Per-field edit revisions, bumped on every accepted commit and exposed
	// through edits.revision_of so a --trace shows them (#147).
	body_rev, title_rev: dagda.Revision,
	body:         string,
	title:        string,
	submit_count: int,
	bold:         bool,
	word_wrap:    bool,
	menu_new_cnt: int,

	elements:       [5]dagda.Canvas_Element,
	editable_ids:   [2]dagda.Object_Id,
	multiline_ids:  [1]dagda.Object_Id,
	a11y_nodes:     [3]sdlhost.Accessibility_Node,
	toggles:        [1]dagda.Toggle_Button,
	file_items:     [2]sdlhost.Menu_Item,
	view_items:     [1]sdlhost.Menu_Item,
	menus:          [2]sdlhost.Menu,
	menu_checks:    [1]dagda.Menu_Check,
}

build_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	s := (^App_State)(user_data)

	s.elements[0] = dagda.Canvas_Element{
		info   = {id = ID_HEADING, role = "canvas.heading"},
		kind   = .Label,
		bounds = {x = 24, y = 48, width = 460, height = 36},
		text   = "Accessibility Demo",
	}
	s.elements[1] = dagda.Canvas_Element{
		info   = {id = ID_BODY, role = "canvas.body"},
		kind   = .Label,
		bounds = {x = 24, y = 96, width = 460, height = 100},
		text   = s.body,
	}
	s.elements[2] = dagda.Canvas_Element{
		info   = {id = ID_SUBMIT, role = "canvas.submit"},
		kind   = .Button,
		bounds = {x = 24, y = 212, width = 120, height = 38},
		text   = "Submit",
	}
	s.elements[3] = dagda.Canvas_Element{
		info   = {id = ID_TITLE, role = "canvas.title"},
		kind   = .Label,
		bounds = {x = 24, y = 264, width = 300, height = 36},
		text   = s.title,
	}
	s.elements[4] = dagda.Canvas_Element{
		info   = {id = ID_BOLD, role = "toolbar.bold"},
		kind   = .Button,
		bounds = {x = 160, y = 212, width = 100, height = 38},
		text   = "Bold",
	}

	s.a11y_nodes[0] = {id = ID_HEADING, role = .Heading, level = 1}
	s.a11y_nodes[1] = {id = ID_BODY, role = .Paragraph, name = "Document body"}
	s.a11y_nodes[2] = {id = ID_TITLE, role = .Text_Field, name = "Document title"}

	s.toggles[0] = {id = ID_BOLD, state = s.bold ? dagda.Toggle_State.On : dagda.Toggle_State.Off}

	s.file_items[0] = {info = {id = ID_MENU_NEW, role = "menu.file.new"}, text = "New", enabled = true}
	s.file_items[1] = {info = {id = ID_MENU_SAVE, role = "menu.file.save"}, text = "Save", enabled = false}
	s.view_items[0] = {info = {id = ID_MENU_WORD_WRAP, role = "menu.view.wrap"}, text = "Word Wrap", enabled = true}
	s.menus[0] = {text = "File", items = s.file_items[:]}
	s.menus[1] = {text = "View", items = s.view_items[:]}
	s.menu_checks[0] = {id = ID_MENU_WORD_WRAP, checked = s.word_wrap}

	return dagda.Canvas{
		size     = {width = 520, height = 340},
		elements = s.elements[:],
	}
}

on_commit :: proc(user_data: rawptr, id: dagda.Object_Id, text: string) -> bool {
	s := (^App_State)(user_data)
	switch id {
	case ID_BODY:
		delete(s.body)
		s.body = strings.clone(text)
		s.body_rev += 1
	case ID_TITLE:
		delete(s.title)
		s.title = strings.clone(text)
		s.title_rev += 1
	case:
		return false
	}
	fmt.printf("COMMIT id=%d text=%s\n", id, text)
	return true
}

revision_of :: proc(user_data: rawptr, id: dagda.Object_Id) -> (dagda.Revision, bool) {
	s := (^App_State)(user_data)
	switch id {
	case ID_BODY:
		return s.body_rev, true
	case ID_TITLE:
		return s.title_rev, true
	}
	return 0, false
}

on_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	if action != .Activate {
		return false
	}
	s := (^App_State)(user_data)
	origin := sdlhost.current_action_origin()
	switch id {
	case ID_SUBMIT:
		s.submit_count += 1
		fmt.printf("ACTION id=%d origin=%v count=%d\n", id, origin, s.submit_count)
		return true
	case ID_BOLD:
		s.bold = !s.bold
		fmt.printf("ACTION id=%d origin=%v bold=%v\n", id, origin, s.bold)
		return true
	case ID_MENU_NEW:
		s.menu_new_cnt += 1
		fmt.printf("ACTION id=%d origin=%v count=%d\n", id, origin, s.menu_new_cnt)
		return true
	case ID_MENU_SAVE:
		fmt.printf("ACTION id=%d origin=%v disabled_unexpected=true\n", id, origin)
		return true
	case ID_MENU_WORD_WRAP:
		s.word_wrap = !s.word_wrap
		fmt.printf("ACTION id=%d origin=%v word_wrap=%v\n", id, origin, s.word_wrap)
		return true
	}
	return false
}

on_ready :: proc(user_data: rawptr, handle: sdlhost.Rebuild_Handle) {
	_ = user_data
	_ = handle
	fmt.println("READY")
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: accessibility [--socket PATH] [--size WxH] [--control-stdin]")
		os.exit(2)
	}

	s: App_State
	s.body = strings.clone("Hello café")
	s.title = strings.clone("Draft")
	s.word_wrap = true

	s.editable_ids = {ID_BODY, ID_TITLE}
	s.multiline_ids = {ID_BODY}

	// Populate initial borrowed slices before sdlhost.run builds the first frame.
	_ = build_canvas(&s)

	app := sdlhost.App{
		title                  = "Dagda Accessibility",
		width                  = 520,
		height                 = 340,
		user_data              = &s,
		canvas                 = build_canvas,
		handle                 = on_handle,
		on_ready               = on_ready,
		text_edit              = {enabled = true, on_commit = on_commit},
		editable_text_targets  = s.editable_ids[:],
		multiline_text_targets = s.multiline_ids[:],
		accessibility_nodes    = s.a11y_nodes[:],
		toggle_buttons         = s.toggles[:],
		menus                  = s.menus[:],
		menu_checks            = s.menu_checks[:],
		// This fixture checks how the adapters expose the bar the host
		// draws (AXMenuBarItem in the window on macOS), so it keeps that bar
		// on macOS too instead of the system menu bar (#352).
		menu_bar               = .Drawn,
		edits                  = {revision_of = revision_of, user_data = &s},
	}

	code := sdlhost.run(app, opts)
	delete(s.body)
	delete(s.title)
	os.exit(code)
}
