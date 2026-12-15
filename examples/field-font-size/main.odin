// field-font-size demonstrates per-field font sizes for plain editable fields (#355):
//   - Single-line plain fields at 14 pt, 24 pt (unset default), and 32 pt
//   - Masked password field at 14 pt with reveal toggle (bullets, caret, selection scaled)
//   - Multiline compact composer at 14 pt
//   - Caret-anchored popover on the 14 pt field
//   - Selectable read-only label alongside sized fields
package main

import "core:fmt"
import "core:os"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

TITLE_ID       :: dagda.Object_Id(1)
LBL_14_ID      :: dagda.Object_Id(2)
FIELD_14_ID    :: dagda.Object_Id(3)
POP_BTN_ID     :: dagda.Object_Id(4)
LBL_24_ID      :: dagda.Object_Id(5)
FIELD_24_ID    :: dagda.Object_Id(6)
LBL_32_ID      :: dagda.Object_Id(7)
FIELD_32_ID    :: dagda.Object_Id(8)
LBL_MASK_ID    :: dagda.Object_Id(9)
FIELD_MASK_ID  :: dagda.Object_Id(10)
REVEAL_BTN_ID  :: dagda.Object_Id(11)
LBL_MULTI_ID   :: dagda.Object_Id(12)
FIELD_MULTI_ID :: dagda.Object_Id(13)
SEL_LABEL_ID   :: dagda.Object_Id(14)
POP_PANEL_ID   :: dagda.Object_Id(90)
POP_ITEM_1     :: dagda.Object_Id(91)
POP_ITEM_2     :: dagda.Object_Id(92)

App_State :: struct {
	text_14:       string,
	buf_14:        [128]u8,
	text_24:       string,
	buf_24:        [128]u8,
	text_32:       string,
	buf_32:        [128]u8,
	text_mask:     string,
	buf_mask:      [128]u8,
	text_multi:    string,
	buf_multi:     [256]u8,
	revealed:      bool,
	popover_open:  bool,
	elements:      [16]dagda.Canvas_Element,
	editable:      [5]dagda.Object_Id,
	multiline:     [1]dagda.Object_Id,
	field_styles:  [4]dagda.Field_Style,
	masked:        [1]dagda.Masked_Field,
	selectable:    [1]dagda.Object_Id,
	toggles:       [1]dagda.Toggle_Button,
	label_styles:  [7]dagda.Label_Style_Entry,
	button_styles: [4]dagda.Button_Style_Entry,
	a11y:          [6]sdlhost.Accessibility_Node,
	popovers:      [1]dagda.Popover,
	pop_items:     [2]dagda.Object_Id,
}

copy_into :: proc(dst: []u8, src: string) -> string {
	n := min(len(src), len(dst))
	copy(dst[:n], src[:n])
	return string(dst[:n])
}

canvas :: proc(data: rawptr) -> dagda.Canvas {
	s := (^App_State)(data)
	s.masked[0] = {id = FIELD_MASK_ID, revealed = s.revealed}
	s.toggles[0] = {id = REVEAL_BTN_ID, state = s.revealed ? dagda.Toggle_State.On : dagda.Toggle_State.Off}
	s.a11y = {
		{id = TITLE_ID, role = .Heading, level = 1},
		{id = FIELD_14_ID, role = .Text_Field, name = "Compact 14 pt field"},
		{id = FIELD_24_ID, role = .Text_Field, name = "Default 24 pt field"},
		{id = FIELD_32_ID, role = .Text_Field, name = "Large 32 pt field"},
		{id = FIELD_MASK_ID, role = .Text_Field, name = "Password 14 pt field"},
		{id = FIELD_MULTI_ID, role = .Text_Field, name = "Multiline 14 pt field"},
	}
	s.label_styles = {
		{id = TITLE_ID, style = {box = .None, font_size = 22, align = .Left}},
		{id = LBL_14_ID, style = {box = .None, font_size = 14, align = .Left}},
		{id = LBL_24_ID, style = {box = .None, font_size = 14, align = .Left}},
		{id = LBL_32_ID, style = {box = .None, font_size = 14, align = .Left}},
		{id = LBL_MASK_ID, style = {box = .None, font_size = 14, align = .Left}},
		{id = LBL_MULTI_ID, style = {box = .None, font_size = 14, align = .Left}},
		{id = SEL_LABEL_ID, style = {box = .None, font_size = 16, align = .Left}},
	}
	s.button_styles = {
		{id = POP_BTN_ID, style = {font_size = 14}},
		{id = REVEAL_BTN_ID, style = {font_size = 14}},
		{id = POP_ITEM_1, style = {font_size = 14, align = .Left}},
		{id = POP_ITEM_2, style = {font_size = 14, align = .Left}},
	}

	s.elements[0]  = {info = {id = TITLE_ID, role = "demo.title"}, kind = .Label, text = "Field font sizes", bounds = {24, 10, 592, 30}}
	s.elements[1]  = {info = {id = LBL_14_ID, role = "label.small"}, kind = .Label, text = "14 pt (compact)", bounds = {24, 44, 464, 22}}
	s.elements[2]  = {info = {id = FIELD_14_ID, role = "field.small"}, kind = .Label, text = s.text_14, bounds = {24, 66, 464, 30}}
	s.elements[3]  = {info = {id = POP_BTN_ID, role = "demo.popover_btn"}, kind = .Button, text = "@Menu", bounds = {500, 66, 116, 30}}
	s.elements[4]  = {info = {id = LBL_24_ID, role = "label.default"}, kind = .Label, text = "24 pt (unset default)", bounds = {24, 102, 592, 22}}
	s.elements[5]  = {info = {id = FIELD_24_ID, role = "field.default"}, kind = .Label, text = s.text_24, bounds = {24, 124, 592, 42}}
	s.elements[6]  = {info = {id = LBL_32_ID, role = "label.large"}, kind = .Label, text = "32 pt (large)", bounds = {24, 172, 592, 22}}
	s.elements[7]  = {info = {id = FIELD_32_ID, role = "field.large"}, kind = .Label, text = s.text_32, bounds = {24, 194, 592, 54}}
	s.elements[8]  = {info = {id = LBL_MASK_ID, role = "label.masked"}, kind = .Label, text = "14 pt masked password", bounds = {24, 256, 288, 22}}
	s.elements[9]  = {info = {id = FIELD_MASK_ID, role = "field.masked"}, kind = .Label, text = s.text_mask, bounds = {24, 280, 210, 32}}
	s.elements[10] = {info = {id = REVEAL_BTN_ID, role = "demo.reveal"}, kind = .Button, text = s.revealed ? "Hide" : "Show", bounds = {242, 280, 70, 32}}
	s.elements[11] = {info = {id = LBL_MULTI_ID, role = "label.multi"}, kind = .Label, text = "14 pt multiline", bounds = {328, 256, 288, 22}}
	s.elements[12] = {info = {id = FIELD_MULTI_ID, role = "field.multi"}, kind = .Label, text = s.text_multi, bounds = {328, 280, 288, 66}}
	s.elements[13] = {info = {id = SEL_LABEL_ID, role = "label.selectable"}, kind = .Label, text = "Read-only selectable note (16 pt)", bounds = {24, 358, 592, 28}}

	count := 14
	if s.popover_open {
		s.elements[14] = {info = {id = POP_ITEM_1, role = "pop.alice"}, kind = .Button, text = "@alice", bounds = {4, 4, 152, 28}}
		s.elements[15] = {info = {id = POP_ITEM_2, role = "pop.bob"}, kind = .Button, text = "@bob", bounds = {4, 36, 152, 28}}
		count = 16
		s.pop_items = {POP_ITEM_1, POP_ITEM_2}
		s.popovers[0] = {
			info      = {id = POP_PANEL_ID, role = "pop.mentions"},
			anchor    = .Caret,
			anchor_id = FIELD_14_ID,
			side      = .Below,
			size      = {160, 68},
			content   = s.pop_items[:],
			items     = s.pop_items[:],
		}
	} else {
		s.popovers[0] = {}
	}
	return {size = {640, 400}, elements = s.elements[:count]}
}

on_commit :: proc(data: rawptr, id: dagda.Object_Id, new_text: string) -> bool {
	s := (^App_State)(data)
	switch id {
	case FIELD_14_ID:
		if len(new_text) > len(s.buf_14) { return false }
		s.text_14 = copy_into(s.buf_14[:], new_text)
		s.popover_open = strings.has_suffix(s.text_14, "@")
		return true
	case FIELD_24_ID:
		if len(new_text) > len(s.buf_24) { return false }
		s.text_24 = copy_into(s.buf_24[:], new_text)
		return true
	case FIELD_32_ID:
		if len(new_text) > len(s.buf_32) { return false }
		s.text_32 = copy_into(s.buf_32[:], new_text)
		return true
	case FIELD_MASK_ID:
		if len(new_text) > len(s.buf_mask) { return false }
		s.text_mask = copy_into(s.buf_mask[:], new_text)
		return true
	case FIELD_MULTI_ID:
		if len(new_text) > len(s.buf_multi) { return false }
		s.text_multi = copy_into(s.buf_multi[:], new_text)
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
	case REVEAL_BTN_ID:
		s.revealed = !s.revealed
		return true
	case POP_BTN_ID:
		s.popover_open = !s.popover_open
		return true
	}
	return false
}

on_popover :: proc(data: rawptr, ev: sdlhost.Popover_Event) -> bool {
	s := (^App_State)(data)
	#partial switch ev.kind {
	case .Dismiss:
		if s.popover_open {
			s.popover_open = false
			return true
		}
	case .Accept:
		s.popover_open = false
		return true
	}
	return false
}

keep_focus :: proc(_: rawptr, hit: sdlhost.Hover_Event) -> bool {
	return hit.has_target && (hit.target_id == REVEAL_BTN_ID || hit.target_id == POP_BTN_ID)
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
	state.text_14    = copy_into(state.buf_14[:], "Hello Hgp")
	state.text_24    = copy_into(state.buf_24[:], "Hello Hgp")
	state.text_32    = copy_into(state.buf_32[:], "Hello Hgp")
	state.text_mask  = copy_into(state.buf_mask[:], "S3cr3t!")
	state.text_multi = copy_into(state.buf_multi[:], "First line\nSecond line")
	state.editable   = {FIELD_14_ID, FIELD_24_ID, FIELD_32_ID, FIELD_MASK_ID, FIELD_MULTI_ID}
	state.multiline  = {FIELD_MULTI_ID}
	state.field_styles = {
		{id = FIELD_14_ID, font_size = 14},
		{id = FIELD_32_ID, font_size = 32},
		{id = FIELD_MASK_ID, font_size = 14},
		{id = FIELD_MULTI_ID, font_size = 14},
	}
	state.masked     = {{id = FIELD_MASK_ID, revealed = false}}
	state.selectable = {SEL_LABEL_ID}

	app := sdlhost.App{
		title                    = "Field Font Sizes",
		width                    = 640,
		height                   = 400,
		user_data                = &state,
		canvas                   = canvas,
		handle                   = handle,
		text_edit                = {enabled = true, on_commit = on_commit},
		editable_text_targets    = state.editable[:],
		multiline_text_targets   = state.multiline[:],
		field_styles             = state.field_styles[:],
		masked_fields            = state.masked[:],
		selectable_text_targets  = state.selectable[:],
		toggle_buttons           = state.toggles[:],
		label_styles             = state.label_styles[:],
		button_styles            = state.button_styles[:],
		accessibility_nodes      = state.a11y[:],
		popovers                 = state.popovers[:],
		on_popover               = on_popover,
		keep_text_focus_on_press = keep_focus,
		on_ready                 = on_ready,
	}
	os.exit(sdlhost.run(app, opts))
}
