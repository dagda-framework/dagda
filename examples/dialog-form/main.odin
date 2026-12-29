// A modal dialog made of fields (#518, #519): it opens with the caret in its
// Name field, Return in that field presses the default button, and Escape
// dismisses it, with no keymap of the app's own. A combobox in the dialog
// keeps Escape while its list is open.
//
//   build/dialog-form                        open it; "Rename…" opens the dialog
//   build/dialog-form --demo-dialog --snap out.png
package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/controls"
import "dagda:dagda/sdlhost"

OPEN :: dagda.Object_Id(1)
STATUS :: dagda.Object_Id(2)
TITLE :: dagda.Object_Id(3)
DIALOG :: dagda.Object_Id(10)
NAME :: dagda.Object_Id(11)
FOLDER_LABEL :: dagda.Object_Id(12)
FOLDER :: dagda.Object_Id(13)
RENAME :: dagda.Object_Id(14)
CANCEL :: dagda.Object_Id(15)
FOLDER_OPTION :: dagda.Object_Id(100) // + index

FOLDERS := [?]string{"Documents", "Drafts", "Reports", "Archive", "Shared"}

Text :: struct {
	buf: [128]u8,
	len: int,
}

text_of :: proc(t: ^Text) -> string { return string(t.buf[:t.len]) }
text_set :: proc(t: ^Text, s: string) { t.len = copy(t.buf[:], s) }

Form :: struct {
	ui:           controls.Ui,
	open:         bool,
	name:         Text, // the file's name
	draft:        Text, // the Name field while the dialog is open
	folder:       controls.Combobox_State,
	options:      [len(FOLDERS)]controls.Select_Option,
	key_contexts: [1]sdlhost.Key_Context,
	status:       Text,
}

canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	f := (^Form)(user_data)
	ui := &f.ui
	size, ok := sdlhost.current_viewport()
	if !ok { size = {560, 400} }
	controls.ui_begin(ui, size)
	t := ui.tokens
	px :: controls.px
	pad := px(t, 28)
	h := px(t, t.control_h)
	controls.label(ui, {TITLE, "form.file"}, {pad, pad, size.width - 2 * pad, px(t, 28)}, text_of(&f.name), .Heading)
	controls.button(ui, {OPEN, "form.open"}, {pad, pad + px(t, 44), px(t, 110), h}, "Rename…")
	controls.label(ui, {STATUS, "form.status"}, {pad, pad + px(t, 44) + h + px(t, 16), size.width - 2 * pad, px(t, 22)}, text_of(&f.status), .Muted)
	if f.open {
		d := controls.dialog_begin(ui, {DIALOG, "form.dialog"}, "Rename file", {420, 262})
		fh := px(t, 20 + 4 + t.control_h + 4)
		controls.text_input(ui, {NAME, "form.name"}, {d.body.x, d.body.y, d.body.width, fh}, "Name", text_of(&f.draft))
		// Open with the caret in Name instead of on the default button.
		controls.dialog_member(ui, &d, NAME, initial = true)
		fy := d.body.y + fh + px(t, 10)
		controls.label(ui, {FOLDER_LABEL, "form.folder.label"}, {d.body.x, fy, d.body.width, px(t, 20)}, "Folder", .Caption)
		controls.combobox_trigger(ui, &f.folder, {FOLDER, "form.folder"}, {d.body.x, fy + px(t, 24), d.body.width, h}, f.options[:], "Choose a folder")
		controls.dialog_button(ui, &d, {RENAME, "form.rename"}, "Rename", is_default = true)
		controls.dialog_button(ui, &d, {CANCEL, "form.cancel"}, "Cancel", is_cancel = true)
		controls.dialog_end(ui, &d)
		controls.combobox_popup(ui, &f.folder, {FOLDER, "form.folder"}, f.options[:])
	}
	return controls.ui_end(ui)
}

open_dialog :: proc(f: ^Form) {
	f.open = true
	f.draft = f.name
	f.folder.open = false
}

apply :: proc(f: ^Form, ev: controls.Event) -> bool {
	#partial switch ev.kind {
	case .Pressed:
		switch ev.item {
		case OPEN:
			open_dialog(f)
			text_set(&f.status, "")
		case RENAME:
			f.open = false
			f.name = f.draft
			msg := fmt.bprintf(f.status.buf[:], "Renamed to %s in %s", text_of(&f.name), controls.combobox_query(&f.folder))
			f.status.len = len(msg)
		case:
			return false
		}
	case .Dismissed:
		f.open = false
		text_set(&f.status, "Cancelled")
	case:
		return false
	}
	return true
}

handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	f := (^Form)(user_data)
	if action != .Activate { return false }
	if _, ok := controls.combobox_activate(&f.folder, id, f.options[:]); ok {
		return true
	}
	ev, ok := controls.activate(&f.ui, id)
	return ok && apply(f, ev)
}

// One handler for the keys: Escape and Return from a focused field or button
// in the dialog arrive here and become the Cancel and Rename buttons' events,
// the same ones a click on them gives.
on_key :: proc(user_data: rawptr, key: sdlhost.Key, mods: sdlhost.Key_Mods, repeat: bool) -> bool {
	f := (^Form)(user_data)
	focused := sdlhost.current_focused_button()
	if _, ok := controls.combobox_key(&f.folder, key, mods, focused, f.options[:]); ok {
		return true
	}
	ev, ok := controls.key(&f.ui, key, mods, focused)
	return ok && apply(f, ev)
}

// The combobox's own Escape and Return (COMBOBOX_KEYMAP): with its list open
// they close it or pick; with it closed they fall to the dialog's buttons.
on_action :: proc(user_data: rawptr, inv: sdlhost.Action_Invocation) -> bool {
	f := (^Form)(user_data)
	if _, ok := controls.combobox_action(&f.folder, inv, f.options[:]); ok {
		return true
	}
	ev, ok := controls.dialog_action(&f.ui, inv)
	return ok && apply(f, ev)
}

on_pointer :: proc(user_data: rawptr, ev: sdlhost.Pointer_Event) -> bool {
	f := (^Form)(user_data)
	if _, ok := controls.combobox_pointer(&f.folder, ev); ok {
		return true
	}
	out, ok := controls.pointer(&f.ui, ev)
	return ok && apply(f, out)
}

on_commit :: proc(user_data: rawptr, id: dagda.Object_Id, text: string) -> bool {
	f := (^Form)(user_data)
	switch id {
	case NAME:
		text_set(&f.draft, text)
		return true
	case FOLDER:
		return controls.combobox_set_query(&f.folder, text, f.options[:])
	}
	return false
}

on_text_selection :: proc(user_data: rawptr, sel: sdlhost.Text_Selection) -> bool {
	f := (^Form)(user_data)
	return controls.combobox_text_selection(&f.folder, sel, f.options[:])
}

main :: proc() {
	f := new(Form)
	defer free(f)
	text_set(&f.name, "Quarterly review.txt")
	for name, i in FOLDERS {
		f.options[i] = {id = FOLDER_OPTION + dagda.Object_Id(i), text = name}
	}
	controls.combobox_set_selected(&f.folder, f.options[0])
	defer controls.combobox_destroy(&f.folder)
	f.key_contexts[0] = {id = FOLDER, name = "combobox"}

	scheme := controls.Scheme.Dark
	host_args := make([dynamic]string)
	defer delete(host_args)
	args := os.args[1:]
	for i := 0; i < len(args); i += 1 {
		if args[i] == "--theme" && i + 1 < len(args) {
			i += 1
			scheme = args[i] == "light" ? .Light : .Dark
		} else if args[i] == "--demo-dialog" {
			open_dialog(f)
		} else {
			append(&host_args, args[i])
		}
	}
	opts, ok := sdlhost.parse_cli_args(host_args[:])
	if !ok || !controls.ui_init(&f.ui, scheme) {
		fmt.eprintln("usage: dialog-form [--theme light|dark] [--demo-dialog] [host options]")
		os.exit(2)
	}
	defer controls.ui_destroy(&f.ui)
	actions := controls.combobox_actions()
	app := sdlhost.App{
		title             = "Rename",
		width             = 560,
		height            = 400,
		user_data         = f,
		canvas            = canvas,
		handle            = handle,
		on_key            = on_key,
		on_action         = on_action,
		on_pointer        = on_pointer,
		on_text_selection = on_text_selection,
		text_edit         = {on_commit = on_commit},
		actions           = actions[:],
		key_contexts      = f.key_contexts[:],
		keymap            = controls.COMBOBOX_KEYMAP,
	}
	controls.attach(&f.ui, &app)
	code := sdlhost.run(app, opts)
	if code != 0 {
		os.exit(code)
	}
}
