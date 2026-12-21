// mention-chips demonstrates rounded, horizontally padded, vertically centred
// text backgrounds (#460) for @mention / #channel chips and highlight tags in
// both a selectable read-only message label and a rounded editable composer,
// in dark and light themes.
package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:unicode/utf8"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

HEADING_ID         :: dagda.Object_Id(1)
MSG_ID             :: dagda.Object_Id(10)
COMPOSER_ID        :: dagda.Object_Id(20)
STATUS_ID          :: dagda.Object_Id(30)
THEME_BTN_ID       :: dagda.Object_Id(40)

MENTION_ALICE_ID   :: dagda.Object_Id(101)
MENTION_GREGORY_ID :: dagda.Object_Id(102)
CHANNEL_DESIGN_ID  :: dagda.Object_Id(103)
MENTION_BOB_ID     :: dagda.Object_Id(104)
CHANNEL_GENERAL_ID :: dagda.Object_Id(105)

MSG_TEXT         :: "Hey @alice and @gregory, please review the release-v2 notes in #design before Friday."
INITIAL_COMPOSER :: "Reply to @bob in #general: looks good!"

Chip_Colors :: struct {
	mention_fg, mention_bg, mention_hover_bg: dagda.Color,
	channel_fg, channel_bg, channel_hover_bg: dagda.Color,
	tag_fg, tag_bg:                           dagda.Color,
	status_fg:                                dagda.Color,
}

DARK_CHIPS :: Chip_Colors{
	mention_fg       = {138, 226, 178, 255},
	mention_bg       = {32, 68, 54, 255},
	mention_hover_bg = {44, 94, 74, 255},
	channel_fg       = {196, 172, 255, 255},
	channel_bg       = {54, 42, 82, 255},
	channel_hover_bg = {74, 58, 112, 255},
	tag_fg           = {255, 224, 130, 255},
	tag_bg           = {76, 60, 24, 255},
	status_fg        = {192, 206, 224, 255},
}

LIGHT_CHIPS :: Chip_Colors{
	mention_fg       = {18, 96, 62, 255},
	mention_bg       = {212, 244, 226, 255},
	mention_hover_bg = {184, 234, 208, 255},
	channel_fg       = {82, 46, 166, 255},
	channel_bg       = {232, 222, 252, 255},
	channel_hover_bg = {216, 202, 248, 255},
	tag_fg           = {132, 82, 8, 255},
	tag_bg           = {254, 238, 186, 255},
	status_fg        = {72, 82, 98, 255},
}

Demo_App :: struct {
	light:          bool,
	narrow:         bool,
	composer_text:  string,
	status_text:    string,
	status_buf:     [128]u8,
	theme_label:    string,
	hits:           [5]int,
	elements:       [5]dagda.Canvas_Element,
	selectable:     [1]dagda.Object_Id,
	editable:       [1]dagda.Object_Id,
	multiline:      [1]dagda.Object_Id,
	wrap:           [2]dagda.Object_Id,
	label_styles:   [3]dagda.Label_Style_Entry,
	field_styles:   [1]dagda.Field_Style,
	msg_spans:      [1]dagda.Text_Style_Span,
	styled:         [1]dagda.Styled_Text_Entry,
	links:          [5]dagda.Text_Link,
	palette:        dagda.Palette,
}

apply_theme :: proc(a: ^Demo_App) {
	c := a.light ? LIGHT_CHIPS : DARK_CHIPS
	if a.light {
		a.theme_label = "Dark"
		a.palette = {
			sheet              = dagda.Color{246, 248, 252, 255},
			letterbox          = dagda.Color{234, 238, 244, 255},
			background         = dagda.Color{246, 248, 252, 255},
			label_text         = dagda.Color{28, 34, 44, 255},
			label_fill         = dagda.Color{255, 255, 255, 255},
			label_border       = dagda.Color{206, 214, 226, 255},
			button_fill        = dagda.Color{230, 236, 245, 255},
			button_hover       = dagda.Color{216, 224, 238, 255},
			button_pressed     = dagda.Color{198, 210, 228, 255},
			button_border      = dagda.Color{176, 188, 206, 255},
			button_text        = dagda.Color{24, 30, 40, 255},
			field_text         = dagda.Color{24, 30, 40, 255},
			field_background   = dagda.Color{255, 255, 255, 255},
			field_caret        = dagda.Color{32, 96, 212, 255},
			field_selection    = dagda.Color{184, 214, 252, 255},
			field_focus_border = dagda.Color{52, 118, 232, 255},
		}
	} else {
		a.theme_label = "Light"
		a.palette = {
			sheet              = dagda.Color{22, 26, 34, 255},
			letterbox          = dagda.Color{16, 19, 25, 255},
			background         = dagda.Color{22, 26, 34, 255},
			label_text         = dagda.Color{232, 238, 246, 255},
			label_fill         = dagda.Color{30, 35, 46, 255},
			label_border       = dagda.Color{56, 65, 84, 255},
			field_selection    = dagda.Color{58, 122, 214, 255},
		}
	}

	a.label_styles = {
		{id = HEADING_ID, style = {box = .None, align = .Left, valign = .Middle, font_size = 20}},
		{id = MSG_ID, style = {align = .Left, valign = .Top, font_size = 18}},
		{id = STATUS_ID, style = {align = .Left, valign = .Middle, font_size = 14, color = c.status_fg}},
	}

	tag_idx := strings.index(MSG_TEXT, "release-v2")
	a.msg_spans[0] = {
		start = tag_idx,
		end   = tag_idx + len("release-v2"),
		style = {
			color              = c.tag_fg,
			background         = c.tag_bg,
			background_radius  = 4,
			background_padding = 3,
		},
	}
	a.styled[0] = {id = MSG_ID, spans = a.msg_spans[:]}

	alice_idx := strings.index(MSG_TEXT, "@alice")
	greg_idx := strings.index(MSG_TEXT, "@gregory")
	design_idx := strings.index(MSG_TEXT, "#design")

	a.links[0] = {
		id          = MSG_ID,
		start       = alice_idx,
		end         = alice_idx + len("@alice"),
		action_id   = MENTION_ALICE_ID,
		role        = "msg.mention.alice",
		kind        = .Entity,
		style       = {color = c.mention_fg, bold = true, background = c.mention_bg, background_radius = 4, background_padding = 3},
		hover_style = {background = c.mention_hover_bg},
	}
	a.links[1] = {
		id          = MSG_ID,
		start       = greg_idx,
		end         = greg_idx + len("@gregory"),
		action_id   = MENTION_GREGORY_ID,
		role        = "msg.mention.gregory",
		kind        = .Entity,
		style       = {color = c.mention_fg, bold = true, background = c.mention_bg, background_radius = 4, background_padding = 3},
		hover_style = {background = c.mention_hover_bg},
	}
	a.links[2] = {
		id          = MSG_ID,
		start       = design_idx,
		end         = design_idx + len("#design"),
		action_id   = CHANNEL_DESIGN_ID,
		role        = "msg.channel.design",
		kind        = .Entity,
		style       = {color = c.channel_fg, bold = true, background = c.channel_bg, background_radius = 4, background_padding = 3},
		hover_style = {background = c.channel_hover_bg},
	}

	sync_composer_links(a)
}

sync_composer_links :: proc(a: ^Demo_App) {
	c := a.light ? LIGHT_CHIPS : DARK_CHIPS
	if idx := strings.index(a.composer_text, "@bob"); idx >= 0 {
		a.links[3] = {
			id          = COMPOSER_ID,
			start       = idx,
			end         = idx + len("@bob"),
			action_id   = MENTION_BOB_ID,
			role        = "composer.mention.bob",
			kind        = .Entity,
			style       = {color = c.mention_fg, bold = true, background = c.mention_bg, background_radius = 4, background_padding = 3},
			hover_style = {background = c.mention_hover_bg},
		}
	} else {
		a.links[3] = {}
	}
	if idx := strings.index(a.composer_text, "#general"); idx >= 0 {
		a.links[4] = {
			id          = COMPOSER_ID,
			start       = idx,
			end         = idx + len("#general"),
			action_id   = CHANNEL_GENERAL_ID,
			role        = "composer.channel.general",
			kind        = .Entity,
			style       = {color = c.channel_fg, bold = true, background = c.channel_bg, background_radius = 4, background_padding = 3},
			hover_style = {background = c.channel_hover_bg},
		}
	} else {
		a.links[4] = {}
	}
}

demo_init :: proc(a: ^Demo_App, light, narrow: bool) {
	a.light = light
	a.narrow = narrow
	a.composer_text = strings.clone(INITIAL_COMPOSER)
	a.status_text = fmt.bprintf(a.status_buf[:], "Ready")
	a.selectable = {MSG_ID}
	a.editable = {COMPOSER_ID}
	a.multiline = {COMPOSER_ID}
	a.wrap = {MSG_ID, COMPOSER_ID}
	a.field_styles = {
		{id = COMPOSER_ID, font_size = 18, corner_radius = 8},
	}
	apply_theme(a)
}

demo_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	a := (^Demo_App)(user_data)
	msg_w: f32 = a.narrow ? 220 : 560
	a.elements = {
		{info = {id = HEADING_ID, role = "doc.heading"}, kind = .Label, text = "Mention Chips", bounds = {20, 14, 440, 32}},
		{info = {id = MSG_ID, role = "msg.body"}, kind = .Label, text = MSG_TEXT, bounds = {20, 56, msg_w, 112}},
		{info = {id = COMPOSER_ID, role = "msg.composer"}, kind = .Label, text = a.composer_text, bounds = {20, 182, 560, 82}},
		{info = {id = STATUS_ID, role = "app.status"}, kind = .Label, text = a.status_text, bounds = {20, 278, 446, 36}},
		{info = {id = THEME_BTN_ID, role = "app.theme"}, kind = .Button, text = a.theme_label, bounds = {480, 278, 100, 36}},
	}
	return {size = {600, 330}, elements = a.elements[:]}
}

demo_commit :: proc(user_data: rawptr, id: dagda.Object_Id, text: string) -> bool {
	a := (^Demo_App)(user_data)
	if id != COMPOSER_ID || !utf8.valid_string(text) || strings.contains_rune(text, '\r') {
		return false
	}
	delete(a.composer_text)
	a.composer_text = strings.clone(text)
	sync_composer_links(a)
	return true
}

demo_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	a := (^Demo_App)(user_data)
	if action != .Activate {
		return false
	}
	switch id {
	case MENTION_ALICE_ID:
		a.hits[0] += 1
		a.status_text = fmt.bprintf(a.status_buf[:], "Activated @alice (%d)", a.hits[0])
		fmt.printf("ACTIVATE target=alice count=%d\n", a.hits[0])
		_ = os.flush(os.stdout)
		return true
	case MENTION_GREGORY_ID:
		a.hits[1] += 1
		a.status_text = fmt.bprintf(a.status_buf[:], "Activated @gregory (%d)", a.hits[1])
		fmt.printf("ACTIVATE target=gregory count=%d\n", a.hits[1])
		_ = os.flush(os.stdout)
		return true
	case CHANNEL_DESIGN_ID:
		a.hits[2] += 1
		a.status_text = fmt.bprintf(a.status_buf[:], "Activated #design (%d)", a.hits[2])
		fmt.printf("ACTIVATE target=design count=%d\n", a.hits[2])
		_ = os.flush(os.stdout)
		return true
	case MENTION_BOB_ID:
		a.hits[3] += 1
		a.status_text = fmt.bprintf(a.status_buf[:], "Activated @bob (%d)", a.hits[3])
		fmt.printf("ACTIVATE target=bob count=%d\n", a.hits[3])
		_ = os.flush(os.stdout)
		return true
	case CHANNEL_GENERAL_ID:
		a.hits[4] += 1
		a.status_text = fmt.bprintf(a.status_buf[:], "Activated #general (%d)", a.hits[4])
		fmt.printf("ACTIVATE target=general count=%d\n", a.hits[4])
		_ = os.flush(os.stdout)
		return true
	case THEME_BTN_ID:
		a.light = !a.light
		apply_theme(a)
		a.status_text = fmt.bprintf(a.status_buf[:], "Theme: %s", a.light ? "light" : "dark")
		return true
	}
	return false
}

main :: proc() {
	light := false
	narrow := false
	host_args: [dynamic]string
	defer delete(host_args)
	for i := 1; i < len(os.args); i += 1 {
		switch os.args[i] {
		case "--light":
			light = true
		case "--narrow":
			narrow = true
		case:
			append(&host_args, os.args[i])
		}
	}
	opts, ok := sdlhost.parse_cli_args(host_args[:])
	if !ok {
		fmt.eprintln("usage: mention-chips [--light] [--narrow] [--size WxH] [--socket <path>] [--control-stdin] [--snap <png>] [--tree <json>]")
		os.exit(2)
	}

	state: Demo_App
	demo_init(&state, light, narrow)
	defer delete(state.composer_text)

	app := sdlhost.App{
		title                   = "Dagda — Mention Chips",
		width                   = 600,
		height                  = 330,
		user_data               = &state,
		canvas                  = demo_canvas,
		handle                  = demo_handle,
		text_edit               = {enabled = true, on_commit = demo_commit},
		editable_text_targets   = state.editable[:],
		multiline_text_targets  = state.multiline[:],
		wrap_text_targets       = state.wrap[:],
		selectable_text_targets = state.selectable[:],
		label_styles            = state.label_styles[:],
		field_styles            = state.field_styles[:],
		styled_texts            = state.styled[:],
		text_links              = state.links[:],
		palette                 = &state.palette,
	}

	fmt.println("READY")
	_ = os.flush(os.stdout)
	if code := sdlhost.run(app, opts); code != 0 {
		os.exit(code)
	}
}
