// Bundled vector icon set drawn from the skin (#442): toolbar, menus, action
// buttons, and icon tone gallery in light and dark schemes.
package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/controls"
import "dagda:dagda/icons"
import "dagda:dagda/sdlhost"

CANVAS :: dagda.Size{860, 520}

ID_TOOLBAR     :: dagda.Object_Id(10)
ID_TB_NEW      :: dagda.Object_Id(11)
ID_TB_OPEN     :: dagda.Object_Id(12)
ID_TB_SAVE     :: dagda.Object_Id(13)
ID_TB_UNDO     :: dagda.Object_Id(14)
ID_TB_REDO     :: dagda.Object_Id(15)
ID_TB_BOLD     :: dagda.Object_Id(16)
ID_TB_ITALIC   :: dagda.Object_Id(17)
ID_TB_SEARCH   :: dagda.Object_Id(18)
ID_TB_THEME    :: dagda.Object_Id(19)
ID_TB_DELETE   :: dagda.Object_Id(20)

ID_STATUS      :: dagda.Object_Id(30)
ID_BTN_SAVE    :: dagda.Object_Id(31)
ID_BTN_SHARE   :: dagda.Object_Id(32)
ID_BTN_DELETE  :: dagda.Object_Id(33)
ID_BTN_LOCKED  :: dagda.Object_Id(34)
ID_CARD_TONES  :: dagda.Object_Id(40)
ID_CARD_GRID   :: dagda.Object_Id(41)

ID_MENU_NEW    :: dagda.Object_Id(101)
ID_MENU_OPEN   :: dagda.Object_Id(102)
ID_MENU_SAVE   :: dagda.Object_Id(103)
ID_MENU_PRINT  :: dagda.Object_Id(104)
ID_MENU_DEL    :: dagda.Object_Id(105)
ID_MENU_UNDO   :: dagda.Object_Id(111)
ID_MENU_REDO   :: dagda.Object_Id(112)
ID_MENU_CUT    :: dagda.Object_Id(113)
ID_MENU_COPY   :: dagda.Object_Id(114)
ID_MENU_PASTE  :: dagda.Object_Id(115)

App_State :: struct {
	ui:          controls.Ui,
	dark:        bool,
	bold:        bool,
	italic:      bool,
	last_action: string,
	file_items:  [5]sdlhost.Menu_Item,
	edit_items:  [5]sdlhost.Menu_Item,
	menu_icons:  [10]sdlhost.Menu_Icon,
	menus:       [2]sdlhost.Menu,
	status_buf:  [96]u8,
}

build_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	a := (^App_State)(user_data)
	ui := &a.ui
	controls.set_theme(ui, a.dark ? .Dark : .Light)
	controls.ui_begin(ui, CANVAS)

	// Menu bar takes top 30 pt; start canvas content below it.
	tb := controls.toolbar_begin(ui, {id = ID_TOOLBAR, role = "icons.toolbar"}, {16, 40, CANVAS.width - 32, 42})
	_, _ = controls.toolbar_icon_button(ui, &tb, {id = ID_TB_NEW, role = "tb.new"}, .File_Plus, "New")
	_, _ = controls.toolbar_icon_button(ui, &tb, {id = ID_TB_OPEN, role = "tb.open"}, .Folder_Open, "Open")
	_, _ = controls.toolbar_icon_button(ui, &tb, {id = ID_TB_SAVE, role = "tb.save"}, .Save, "Save", tone = .Accent)
	controls.toolbar_separator(ui, &tb)
	_, _ = controls.toolbar_icon_button(ui, &tb, {id = ID_TB_UNDO, role = "tb.undo"}, .Undo, accessible_name = "Undo")
	_, _ = controls.toolbar_icon_button(ui, &tb, {id = ID_TB_REDO, role = "tb.redo"}, .Redo, accessible_name = "Redo")
	controls.toolbar_separator(ui, &tb)
	_, _ = controls.toolbar_icon_button(ui, &tb, {id = ID_TB_BOLD, role = "tb.bold"}, .Bold, toggled = a.bold, accessible_name = "Bold")
	_, _ = controls.toolbar_icon_button(ui, &tb, {id = ID_TB_ITALIC, role = "tb.italic"}, .Italic, toggled = a.italic, accessible_name = "Italic")
	controls.toolbar_separator(ui, &tb)
	_, _ = controls.toolbar_icon_button(ui, &tb, {id = ID_TB_SEARCH, role = "tb.search"}, .Search, "Find", tone = .Muted)
	_, _ = controls.toolbar_icon_button(ui, &tb, {id = ID_TB_THEME, role = "tb.theme"}, a.dark ? .Sun : .Moon, a.dark ? "Light" : "Dark", tone = .Accent)
	_, _ = controls.toolbar_icon_button(ui, &tb, {id = ID_TB_DELETE, role = "tb.delete"}, .Trash, tone = .Danger, disabled = true, accessible_name = "Delete")
	controls.toolbar_end(ui, &tb)

	status := fmt.bprintf(a.status_buf[:], "Theme: %s | Last action: %s | Bundled icons: %d",
		a.dark ? "Dark" : "Light", a.last_action, icons.count())
	controls.label(ui, {id = ID_STATUS, role = "icons.status"}, {16, 94, CANVAS.width - 32, 24}, status, .Muted)

	// Row of icon buttons across variants and states
	controls.icon_button(ui, {id = ID_BTN_SAVE, role = "btn.save"}, {16, 128, 140, 38}, .Download, "Export", variant = .Primary)
	controls.icon_button(ui, {id = ID_BTN_SHARE, role = "btn.share"}, {170, 128, 130, 38}, .Share, "Share", variant = .Standard, tone = .Accent)
	controls.icon_button(ui, {id = ID_BTN_DELETE, role = "btn.delete"}, {314, 128, 130, 38}, .Trash, "Delete", variant = .Danger)
	controls.icon_button(ui, {id = ID_BTN_LOCKED, role = "btn.locked"}, {458, 128, 140, 38}, .Lock, "Locked", variant = .Standard, disabled = true)

	// Panel 1: Semantic tones (Text, Muted, Accent, Danger, Disabled)
	controls.panel(ui, ID_CARD_TONES, {16, 182, CANVAS.width - 32, 86}, role = "icons.tones")
	controls.label(ui, {id = 50, role = "tones.heading"}, {32, 192, 320, 22}, "Skin tones (text, muted, accent, danger, disabled)", .Small)

	Tone_Item :: struct {
		name:     string,
		label:    string,
		tone:     controls.Icon_Tone,
		disabled: bool,
	}
	tone_items := [?]Tone_Item{
		{"settings", "Text", .Text, false},
		{"search", "Muted", .Muted, false},
		{"bell", "Accent", .Accent, false},
		{"alert-triangle", "Danger", .Danger, false},
		{"lock", "Disabled", .Text, true},
	}
	for item, idx in tone_items {
		x := f32(32 + idx * 160)
		_ = controls.icon_by_name(ui, dagda.Object_Id(60 + idx), {x, 224, 24, 24}, item.name, tone = item.tone, disabled = item.disabled)
		controls.label(ui, {id = dagda.Object_Id(70 + idx), role = "tone.label"}, {x + 32, 226, 110, 22}, item.label, item.disabled ? .Muted : .Body)
	}

	// Panel 2: Category sampler (File, Edit, View, Navigation, Media, Status)
	controls.panel(ui, ID_CARD_GRID, {16, 282, CANVAS.width - 32, 222}, role = "icons.gallery")
	controls.label(ui, {id = 51, role = "gallery.heading"}, {32, 294, 420, 22}, "Bundled vector icons (24x24, stroke 2, looked up by name)", .Small)

	sample_names := [?]string{
		"file", "file-plus", "folder", "folder-open", "save", "download", "upload", "printer", "share", "external-link",
		"undo", "redo", "scissors", "copy", "clipboard", "trash", "pencil", "bold", "italic", "underline",
		"eye", "eye-off", "search", "zoom-in", "zoom-out", "sidebar", "grid", "list", "sun", "moon",
		"arrow-left", "arrow-right", "chevron-down", "home", "menu", "x", "plus", "refresh", "play", "pause",
		"volume-2", "volume-x", "image", "mic", "camera", "check-circle", "alert-circle", "alert-triangle", "info", "star",
	}
	for nm, i in sample_names {
		col := i % 10
		row := i / 10
		x := f32(40 + col * 80)
		y := f32(328 + row * 34)
		tone: controls.Icon_Tone = .Text
		if nm == "alert-triangle" || nm == "trash" {
			tone = .Danger
		} else if nm == "star" || nm == "check-circle" || nm == "save" {
			tone = .Accent
		} else if nm == "eye-off" || nm == "volume-x" {
			tone = .Muted
		}
		_ = controls.icon_by_name(ui, dagda.Object_Id(200 + i), {x, y, 22, 22}, nm, tone = tone, role = "gallery.icon")
	}

	a.file_items = {
		{info = {id = ID_MENU_NEW, role = "menu.new"}, text = "New Document", enabled = true},
		{info = {id = ID_MENU_OPEN, role = "menu.open"}, text = "Open...", enabled = true},
		{info = {id = ID_MENU_SAVE, role = "menu.save"}, text = "Save", enabled = true},
		{info = {id = ID_MENU_PRINT, role = "menu.print"}, text = "Print...", enabled = true},
		{info = {id = ID_MENU_DEL, role = "menu.delete"}, text = "Delete", enabled = false},
	}
	a.edit_items = {
		{info = {id = ID_MENU_UNDO, role = "menu.undo"}, text = "Undo", enabled = true},
		{info = {id = ID_MENU_REDO, role = "menu.redo"}, text = "Redo", enabled = true},
		{info = {id = ID_MENU_CUT, role = "menu.cut"}, text = "Cut", enabled = true},
		{info = {id = ID_MENU_COPY, role = "menu.copy"}, text = "Copy", enabled = true},
		{info = {id = ID_MENU_PASTE, role = "menu.paste"}, text = "Paste", enabled = true},
	}
	a.menu_icons = {
		{id = ID_MENU_NEW, icon = .File_Plus},
		{id = ID_MENU_OPEN, icon = .Folder_Open},
		{id = ID_MENU_SAVE, icon = .Save},
		{id = ID_MENU_PRINT, icon = .Printer},
		{id = ID_MENU_DEL, icon = .Trash},
		{id = ID_MENU_UNDO, icon = .Undo},
		{id = ID_MENU_REDO, icon = .Redo},
		{id = ID_MENU_CUT, icon = .Scissors},
		{id = ID_MENU_COPY, icon = .Copy},
		{id = ID_MENU_PASTE, icon = .Clipboard},
	}
	a.menus = {
		{text = "File", items = a.file_items[:]},
		{text = "Edit", items = a.edit_items[:]},
	}

	return controls.ui_end(ui)
}

on_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	if action != .Activate {
		return false
	}
	a := (^App_State)(user_data)
	switch id {
	case ID_TB_THEME:
		a.dark = !a.dark
		a.last_action = a.dark ? "Switched to Dark" : "Switched to Light"
		return true
	case ID_TB_BOLD:
		a.bold = !a.bold
		a.last_action = a.bold ? "Bold On" : "Bold Off"
		return true
	case ID_TB_ITALIC:
		a.italic = !a.italic
		a.last_action = a.italic ? "Italic On" : "Italic Off"
		return true
	case ID_TB_SAVE, ID_BTN_SAVE, ID_MENU_SAVE:
		a.last_action = "Saved"
		return true
	case ID_TB_NEW, ID_MENU_NEW:
		a.last_action = "New Document"
		return true
	case ID_BTN_SHARE:
		a.last_action = "Shared"
		return true
	case ID_BTN_DELETE:
		a.last_action = "Deleted"
		return true
	}
	return false
}

main :: proc() {
	state := new(App_State)
	defer free(state)
	state.last_action = "Ready"

	filtered := make([dynamic]string)
	defer delete(filtered)
	for arg in os.args[1:] {
		switch arg {
		case "--dark":
			state.dark = true
		case "--light":
			state.dark = false
		case:
			append(&filtered, arg)
		}
	}
	opts, ok := sdlhost.parse_cli_args(filtered[:])
	if !ok {
		fmt.eprintln("usage: icons [--light|--dark] [--snap PNG] [--socket PATH] [--script JSON]")
		os.exit(2)
	}
	if !controls.ui_init(&state.ui, state.dark ? .Dark : .Light) {
		fmt.eprintln("ui_init failed")
		os.exit(1)
	}
	defer controls.ui_destroy(&state.ui)

	_ = build_canvas(state)
	app := sdlhost.App{
		title     = "Dagda — Bundled Icons",
		width     = i32(CANVAS.width),
		height    = i32(CANVAS.height),
		user_data = state,
		canvas    = build_canvas,
		handle    = on_handle,
		menus      = state.menus[:],
		menu_icons = state.menu_icons[:],
	}
	controls.attach(&state.ui, &app)
	code := sdlhost.run(app, opts)
	if code != 0 {
		os.exit(code)
	}
}
