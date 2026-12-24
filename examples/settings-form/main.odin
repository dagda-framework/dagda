// An ordinary settings window built from the stock controls with the default
// theme and no styling of its own: what an app gets from controls.ui_init.
//
//   build/settings-form                         open it
//   build/settings-form --theme light --snap out.png
package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/controls"
import "dagda:dagda/sdlhost"

TITLE :: dagda.Object_Id(1)
NAME :: dagda.Object_Id(2)
AUTHOR :: dagda.Object_Id(3)
SPEED :: dagda.Object_Id(4)
NUMBERS :: dagda.Object_Id(5)
AUTOSAVE :: dagda.Object_Id(6)
DELETE :: dagda.Object_Id(7)
CANCEL :: dagda.Object_Id(8)
SAVE :: dagda.Object_Id(9)
GENERAL :: dagda.Object_Id(10)
PLAYBACK :: dagda.Object_Id(11)
RULE :: dagda.Object_Id(12)
SPEED_LABEL :: dagda.Object_Id(13)
STATUS :: dagda.Object_Id(14)

Text :: struct {
	buf: [128]u8,
	len: int,
}

Settings :: struct {
	ui:       controls.Ui,
	name:     Text,
	author:   Text,
	speed:    f32,
	numbers:  dagda.Toggle_State,
	autosave: bool,
	status:   string,
}

text_of :: proc(t: ^Text) -> string { return string(t.buf[:t.len]) }
text_set :: proc(t: ^Text, s: string) { t.len = copy(t.buf[:], s) }

canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	s := (^Settings)(user_data)
	ui := &s.ui
	size, ok := sdlhost.current_viewport()
	if !ok { size = {560, 560} }
	controls.ui_begin(ui, size)
	t := ui.tokens
	px :: controls.px
	pad := px(t, 28)
	w := size.width - 2 * pad
	h := px(t, t.control_h)
	fh := px(t, 20 + 4 + t.control_h + 4)
	y := px(t, 24)
	controls.label(ui, {TITLE, "settings.title"}, {pad, y, w, px(t, 32)}, "Presentation settings", .Title)
	y += px(t, 48)
	controls.label(ui, {GENERAL, "settings.general"}, {pad, y, w, px(t, 22)}, "General", .Heading)
	y += px(t, 32)
	controls.text_input(ui, {NAME, "settings.name"}, {pad, y, w, fh}, "Name", text_of(&s.name), "Untitled presentation")
	y += fh + px(t, 12)
	controls.text_input(ui, {AUTHOR, "settings.author"}, {pad, y, w, fh}, "Author", text_of(&s.author), "Your name")
	y += fh + px(t, 20)
	controls.shape(ui, RULE, {pad, y, w, max(px(t, 1), 1)}, t.border)
	y += px(t, 20)
	controls.label(ui, {PLAYBACK, "settings.playback"}, {pad, y, w, px(t, 22)}, "Playback", .Heading)
	y += px(t, 32)
	controls.label(ui, {SPEED_LABEL, "settings.speed.label"}, {pad, y, w, px(t, 18)}, "Transition speed", .Caption)
	y += px(t, 24)
	controls.slider(ui, {SPEED, "settings.speed"}, {pad, y, w, h}, s.speed, 0, 100, format = "%.0f%%")
	y += h + px(t, 14)
	controls.checkbox(ui, {NUMBERS, "settings.numbers"}, {pad, y, w, h}, "Show slide numbers", s.numbers)
	y += h + px(t, 8)
	// A switch is a settings row: its label at the start, the switch at the
	// row's trailing edge, in line with the fields and slider above.
	controls.toggle_switch(ui, {AUTOSAVE, "settings.autosave"}, {pad, y, w, h}, "Autosave", s.autosave)
	by := size.height - pad - h
	controls.icon_button(ui, {DELETE, "settings.delete"}, {pad, by, px(t, 92), h}, .Trash, "Delete", .Danger_Subtle)
	controls.button(ui, {SAVE, "settings.save"}, {size.width - pad - px(t, 76), by, px(t, 76), h}, "Save", .Primary)
	// What the last footer button did, beside the buttons.
	controls.label(ui, {STATUS, "settings.status"}, {pad + px(t, 104), by, size.width - 2 * pad - px(t, 104) - px(t, 172), h}, s.status, .Caption, .Right)
	controls.button(ui, {CANCEL, "settings.cancel"}, {size.width - pad - px(t, 76) - px(t, 8) - px(t, 80), by, px(t, 80), h}, "Cancel")
	return controls.ui_end(ui)
}

apply :: proc(s: ^Settings, ev: controls.Event) -> bool {
	#partial switch ev.kind {
	case .Toggled:
		if ev.item == NUMBERS { s.numbers = ev.checked ? .On : .Off } else { s.autosave = ev.checked }
	case .Value_Changed:
		s.speed = ev.value
	case .Pressed:
		s.status = ev.item == SAVE ? "Saved" : ev.item == DELETE ? "Deleted" : "Cancelled"
	case:
		return false
	}
	return true
}

handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	s := (^Settings)(user_data)
	ev, ok := controls.activate(&s.ui, id)
	return ok && apply(s, ev)
}

on_key :: proc(user_data: rawptr, key: sdlhost.Key, mods: sdlhost.Key_Mods, repeat: bool) -> bool {
	s := (^Settings)(user_data)
	ev, ok := controls.key(&s.ui, key, mods, sdlhost.current_focused_button())
	return ok && apply(s, ev)
}

on_pointer :: proc(user_data: rawptr, ev: sdlhost.Pointer_Event) -> bool {
	s := (^Settings)(user_data)
	out, ok := controls.pointer(&s.ui, ev)
	return ok && apply(s, out)
}

on_commit :: proc(user_data: rawptr, id: dagda.Object_Id, text: string) -> bool {
	s := (^Settings)(user_data)
	switch id {
	case NAME:   text_set(&s.name, text)
	case AUTHOR: text_set(&s.author, text)
	case:        return false
	}
	return true
}

main :: proc() {
	s := new(Settings)
	text_set(&s.name, "Quarterly review")
	s.speed, s.numbers, s.autosave = 40, .On, true
	scheme := controls.Scheme.Dark
	host_args := make([dynamic]string)
	args := os.args[1:]
	for i := 0; i < len(args); i += 1 {
		if args[i] == "--theme" && i + 1 < len(args) {
			i += 1
			scheme = args[i] == "light" ? .Light : .Dark
		} else {
			append(&host_args, args[i])
		}
	}
	opts, ok := sdlhost.parse_cli_args(host_args[:])
	if !ok || !controls.ui_init(&s.ui, scheme) {
		fmt.eprintln("usage: settings-form [--theme light|dark] [host options]")
		os.exit(2)
	}
	app := sdlhost.App{
		title      = "Presentation settings",
		width      = 560,
		height     = 560,
		user_data  = s,
		canvas     = canvas,
		handle     = handle,
		on_key     = on_key,
		on_pointer = on_pointer,
		text_edit  = {on_commit = on_commit},
	}
	controls.attach(&s.ui, &app)
	os.exit(sdlhost.run(app, opts))
}
