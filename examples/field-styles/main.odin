// field-styles demonstrates corner_radius and borderless box mode on editable
// text fields (#397):
//   - A chat composer row: rounded '+' attach button, rounded message input,
//     and rounded 'Send' button sharing the same 12 pt corner radius.
//   - A unified rounded card containing a borderless (box = .None) multiline
//     editable field and an embedded action button — no sharp focus rectangle
//     paints over the card, while the caret and selection show focus.
//   - A full pill field (corner_radius = 18 on a 36 pt box) whose selection,
//     caret, and scrolled text clip to the rounded inner box.
//   - Live toggles for composer corner_radius and card box mode to exercise
//     dynamic rebuilds and dirty-region tile invalidation.
package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"
import sdl "vendor:sdl3"

TITLE_ID         :: dagda.Object_Id(1)
LBL_COMPOSER_ID  :: dagda.Object_Id(2)
ATTACH_BTN_ID    :: dagda.Object_Id(3)
COMPOSER_ID      :: dagda.Object_Id(4)
SEND_BTN_ID      :: dagda.Object_Id(5)
STATUS_ID        :: dagda.Object_Id(6)
LBL_CARD_ID      :: dagda.Object_Id(7)
CARD_BG_ID       :: dagda.Object_Id(8)
CARD_FIELD_ID    :: dagda.Object_Id(9)
CARD_ACTION_ID   :: dagda.Object_Id(10)
LBL_PILL_ID      :: dagda.Object_Id(11)
PILL_FIELD_ID    :: dagda.Object_Id(12)
TOGGLE_RADIUS_ID :: dagda.Object_Id(13)
TOGGLE_BOX_ID    :: dagda.Object_Id(14)

App_State :: struct {
	composer_text:   string,
	composer_buf:    [256]u8,
	card_text:       string,
	card_buf:        [256]u8,
	pill_text:       string,
	pill_buf:        [256]u8,
	status_text:     string,
	status_buf:      [128]u8,
	radius_btn_text: string,
	radius_btn_buf:  [48]u8,
	box_btn_text:    string,
	box_btn_buf:     [48]u8,
	attachments:     int,
	composer_radius: f32,
	card_borderless: bool,

	elements:      [14]dagda.Canvas_Element,
	editable:      [3]dagda.Object_Id,
	multiline:     [1]dagda.Object_Id,
	field_styles:  [3]dagda.Field_Style,
	placeholders:  [2]sdlhost.Text_Placeholder,
	graphics:      [1]sdlhost.Graphic,
	label_styles:  [5]dagda.Label_Style_Entry,
	button_styles: [5]dagda.Button_Style_Entry,
	a11y:          [4]sdlhost.Accessibility_Node,
}

copy_into :: proc(dst: []u8, src: string) -> string {
	n := min(len(src), len(dst))
	copy(dst[:n], src[:n])
	return string(dst[:n])
}

canvas :: proc(data: rawptr) -> dagda.Canvas {
	s := (^App_State)(data)
	s.radius_btn_text = fmt.bprintf(s.radius_btn_buf[:], "Radius: %.0f", s.composer_radius)
	s.box_btn_text = fmt.bprintf(s.box_btn_buf[:], "Box: %s", s.card_borderless ? "None" : "Box")

	s.field_styles = {
		{id = COMPOSER_ID, font_size = 14, corner_radius = s.composer_radius},
		{id = CARD_FIELD_ID, font_size = 14, box = s.card_borderless ? dagda.Field_Box.None : dagda.Field_Box.Box},
		{id = PILL_FIELD_ID, font_size = 14, corner_radius = 18},
	}
	s.placeholders = {
		{id = COMPOSER_ID, text = "Type a message..."},
		{id = CARD_FIELD_ID, text = "Write a note inside the card..."},
	}
	s.graphics = {
		{
			id            = CARD_BG_ID,
			fill          = {40, 48, 64, 255},
			stroke        = {92, 108, 136, 255},
			stroke_width  = 1.5,
			corner_radius = 16,
		},
	}
	s.label_styles = {
		{id = TITLE_ID, style = {box = .None, font_size = 20, align = .Left}},
		{id = LBL_COMPOSER_ID, style = {box = .None, font_size = 14, align = .Left}},
		{id = STATUS_ID, style = {box = .None, font_size = 13, align = .Left}},
		{id = LBL_CARD_ID, style = {box = .None, font_size = 14, align = .Left}},
		{id = LBL_PILL_ID, style = {box = .None, font_size = 14, align = .Left}},
	}
	s.button_styles = {
		{id = ATTACH_BTN_ID, style = {
			fill          = {42, 50, 66, 255},
			hover         = {54, 64, 84, 255},
			border        = {76, 88, 112, 255},
			text          = {235, 240, 248, 255},
			corner_radius = 12,
			font_size     = 18,
		}},
		{id = SEND_BTN_ID, style = {
			fill          = {38, 114, 214, 255},
			hover         = {52, 130, 232, 255},
			border        = {76, 152, 248, 255},
			text          = {255, 255, 255, 255},
			corner_radius = 12,
			font_size     = 14,
		}},
		{id = CARD_ACTION_ID, style = {
			fill          = {56, 66, 88, 255},
			hover         = {70, 82, 108, 255},
			border        = {96, 112, 142, 255},
			text          = {238, 242, 249, 255},
			corner_radius = 10,
			font_size     = 14,
		}},
		{id = TOGGLE_RADIUS_ID, style = {corner_radius = 10, font_size = 13}},
		{id = TOGGLE_BOX_ID, style = {corner_radius = 10, font_size = 13}},
	}
	s.a11y = {
		{id = TITLE_ID, role = .Heading, level = 1},
		{id = COMPOSER_ID, role = .Text_Field, name = "Chat message input"},
		{id = CARD_FIELD_ID, role = .Text_Field, name = "Borderless card note"},
		{id = PILL_FIELD_ID, role = .Text_Field, name = "Pill search input"},
	}

	s.elements = {
		{info = {id = TITLE_ID, role = "demo.title"}, kind = .Label, text = "Field styles: rounded composer & borderless card", bounds = {24, 12, 592, 28}},
		{info = {id = LBL_COMPOSER_ID, role = "label.composer"}, kind = .Label, text = "Rounded chat composer", bounds = {24, 50, 592, 22}},
		{info = {id = ATTACH_BTN_ID, role = "composer.attach"}, kind = .Button, text = "+", bounds = {24, 78, 40, 40}},
		{info = {id = COMPOSER_ID, role = "composer.input"}, kind = .Label, text = s.composer_text, bounds = {72, 78, 456, 40}},
		{info = {id = SEND_BTN_ID, role = "composer.send"}, kind = .Button, text = "Send", bounds = {536, 78, 80, 40}},
		{info = {id = STATUS_ID, role = "composer.status"}, kind = .Label, text = s.status_text, bounds = {24, 124, 592, 22}},

		{info = {id = LBL_CARD_ID, role = "label.card"}, kind = .Label, text = "Borderless field inside a rounded card", bounds = {24, 156, 592, 22}},
		{info = {id = CARD_BG_ID, role = "card.container"}, kind = .Rectangle, bounds = {24, 184, 592, 86}},
		{info = {id = CARD_FIELD_ID, role = "card.input"}, kind = .Label, text = s.card_text, bounds = {36, 194, 468, 66}},
		{info = {id = CARD_ACTION_ID, role = "card.clear"}, kind = .Button, text = "Clear", bounds = {516, 209, 88, 36}},

		{info = {id = LBL_PILL_ID, role = "label.pill"}, kind = .Label, text = "Full pill field (18 pt radius) & live toggles", bounds = {24, 282, 592, 22}},
		{info = {id = PILL_FIELD_ID, role = "pill.input"}, kind = .Label, text = s.pill_text, bounds = {24, 310, 316, 36}},
		{info = {id = TOGGLE_RADIUS_ID, role = "toggle.radius"}, kind = .Button, text = s.radius_btn_text, bounds = {352, 310, 130, 36}},
		{info = {id = TOGGLE_BOX_ID, role = "toggle.box"}, kind = .Button, text = s.box_btn_text, bounds = {490, 310, 126, 36}},
	}
	return {size = {640, 370}, elements = s.elements[:]}
}

on_commit :: proc(data: rawptr, id: dagda.Object_Id, new_text: string) -> bool {
	s := (^App_State)(data)
	switch id {
	case COMPOSER_ID:
		if len(new_text) > len(s.composer_buf) { return false }
		s.composer_text = copy_into(s.composer_buf[:], new_text)
		return true
	case CARD_FIELD_ID:
		if len(new_text) > len(s.card_buf) { return false }
		s.card_text = copy_into(s.card_buf[:], new_text)
		return true
	case PILL_FIELD_ID:
		if len(new_text) > len(s.pill_buf) { return false }
		s.pill_text = copy_into(s.pill_buf[:], new_text)
		return true
	}
	return false
}

handle :: proc(data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	if action != .Activate {
		return false
	}
	s := (^App_State)(data)
	switch id {
	case ATTACH_BTN_ID:
		s.attachments += 1
		s.status_text = fmt.bprintf(s.status_buf[:], "Attachments: %d", s.attachments)
		return true
	case SEND_BTN_ID:
		s.status_text = fmt.bprintf(s.status_buf[:], "Sent: %s", s.composer_text)
		s.composer_text = ""
		return true
	case CARD_ACTION_ID:
		s.card_text = ""
		return true
	case TOGGLE_RADIUS_ID:
		if s.composer_radius == 12 {
			s.composer_radius = 20
		} else if s.composer_radius == 20 {
			s.composer_radius = 0
		} else {
			s.composer_radius = 12
		}
		return true
	case TOGGLE_BOX_ID:
		s.card_borderless = !s.card_borderless
		return true
	}
	return false
}

on_ready :: proc(_: rawptr, _: sdlhost.Rebuild_Handle) {
	fmt.println("READY")
	_ = os.flush(os.stdout)
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		os.exit(2)
	}
	state: App_State
	state.composer_text   = copy_into(state.composer_buf[:], "Hello rounded composer")
	state.card_text       = copy_into(state.card_buf[:], "Inside a rounded card\nNo sharp focus rect")
	state.pill_text       = copy_into(state.pill_buf[:], "Pill input with long scrollable text that overflows and clips cleanly inside rounded corners")
	state.status_text     = copy_into(state.status_buf[:], "Ready")
	state.composer_radius = 12
	state.card_borderless = true
	state.editable        = {COMPOSER_ID, CARD_FIELD_ID, PILL_FIELD_ID}
	state.multiline       = {CARD_FIELD_ID}

	app := sdlhost.App{
		title                  = "Field Styles",
		width                  = 640,
		height                 = 370,
		user_data              = &state,
		canvas                 = canvas,
		handle                 = handle,
		text_edit              = {enabled = true, on_commit = on_commit},
		editable_text_targets  = state.editable[:],
		multiline_text_targets = state.multiline[:],
		field_styles           = state.field_styles[:],
		text_placeholders      = state.placeholders[:],
		editing_colors         = {
			focus_border = sdl.Color{64, 168, 255, 255},
			selection    = sdl.Color{48, 108, 196, 255},
			caret        = sdl.Color{240, 246, 255, 255},
		},
		graphics            = state.graphics[:],
		label_styles        = state.label_styles[:],
		button_styles       = state.button_styles[:],
		accessibility_nodes = state.a11y[:],
		on_ready            = on_ready,
	}
	os.exit(sdlhost.run(app, opts))
}
