// Smooth momentum scrolling, macOS overscroll, and overlay scroll bars (#440).
//
// Shows a virtualized list on the left and a scrollable multi-section document
// on the right, using Dagda's Scroll_Container physics and platform-aware
// overlay scroll bars in light and dark schemes.
package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/controls"
import "dagda:dagda/sdlhost"

CANVAS :: dagda.Size{840, 520}

ID_HEADER      :: dagda.Object_Id(10)
ID_SUBTITLE    :: dagda.Object_Id(11)
ID_STATUS      :: dagda.Object_Id(12)
ID_BTN_THEME   :: dagda.Object_Id(13)
ID_LIST_PANEL  :: dagda.Object_Id(20)
ID_LIST_SCROLL :: dagda.Object_Id(21)
ID_DOC_PANEL   :: dagda.Object_Id(30)
ID_DOC_SCROLL  :: dagda.Object_Id(31)

LIST_ROW_BASE  :: dagda.Object_Id(1000)
LIST_ROW_COUNT :: 200
LIST_ROW_H     :: f32(36)

DOC_ROW_BASE   :: dagda.Object_Id(5000)
DOC_ROW_COUNT  :: 32
DOC_ROW_H      :: f32(34)

LIST_VP :: dagda.Rect{24, 96, 360, 396}
DOC_VP  :: dagda.Rect{412, 96, 404, 396}

App_State :: struct {
	ui:             controls.Ui,
	dark:           bool,
	selected_row:   int,
	list_child_ids: [dynamic]dagda.Object_Id,
	doc_child_ids:  [dynamic]dagda.Object_Id,
	containers:     [2]dagda.Scroll_Container,
	row_text_bufs:  [48][64]u8,
	doc_text_bufs:  [DOC_ROW_COUNT][96]u8,
	status_buf:     [128]u8,
}

build_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	a := (^App_State)(user_data)
	ui := &a.ui
	controls.set_theme(ui, a.dark ? .Dark : .Light)
	controls.ui_begin(ui, CANVAS)

	ap := sdlhost.system_appearance()
	controls.label(ui, {id = ID_HEADER, role = "scroll.heading"}, {24, 18, 420, 28}, "Momentum Scrolling & Overlay Scroll Bars", .Title)
	status := fmt.bprintf(a.status_buf[:], "Scrollbars: %s | Reduced motion: %v | Selected row: %d",
		dagda.scrollbar_style_name(ap.scrollbar_style), ap.reduced_motion, a.selected_row + 1)
	controls.label(ui, {id = ID_STATUS, role = "scroll.status"}, {24, 50, 560, 22}, status, .Muted)
	controls.button(ui, {id = ID_BTN_THEME, role = "btn.theme"}, {CANVAS.width - 136, 20, 112, 34}, a.dark ? "Light Mode" : "Dark Mode", .Standard)

	// Left pane: virtualized list
	controls.panel(ui, ID_LIST_PANEL, {LIST_VP.x - 4, LIST_VP.y - 4, LIST_VP.width + 8, LIST_VP.height + 8}, role = "list.panel")
	clear(&a.list_child_ids)
	vis := sdlhost.scroll_visible_rows(ID_LIST_SCROLL, LIST_VP.height, LIST_ROW_COUNT, LIST_ROW_H, overscan = 1)
	t := controls.tokens(a.dark ? .Dark : .Light)
	for idx in 0 ..< vis.count {
		row := vis.first + idx
		if idx >= len(a.row_text_bufs) {
			break
		}
		row_id := LIST_ROW_BASE + dagda.Object_Id(row)
		y := f32(row) * LIST_ROW_H + 4
		txt := fmt.bprintf(a.row_text_bufs[idx][:], "Row %03d  —  Virtual list item", row + 1)
		is_sel := row == a.selected_row
		controls.button(ui, {id = row_id, role = "list.row"}, {6, y, LIST_VP.width - 20, LIST_ROW_H - 6}, txt, is_sel ? .Primary : .Standard)
		append(&a.list_child_ids, row_id)
	}

	// Right pane: scrollable document rows
	controls.panel(ui, ID_DOC_PANEL, {DOC_VP.x - 4, DOC_VP.y - 4, DOC_VP.width + 8, DOC_VP.height + 8}, role = "doc.panel")
	clear(&a.doc_child_ids)
	for i in 0 ..< DOC_ROW_COUNT {
		doc_id := DOC_ROW_BASE + dagda.Object_Id(i)
		y := f32(i) * DOC_ROW_H + 6
		txt := fmt.bprintf(a.doc_text_bufs[i][:], "Section %02d — Smooth glide & overlay scroll bars", i + 1)
		_ = t
		controls.label(ui, {id = doc_id, role = "doc.line"}, {12, y, DOC_VP.width - 28, DOC_ROW_H - 4}, txt, i % 4 == 0 ? .Body : .Muted)
		append(&a.doc_child_ids, doc_id)
	}

	a.containers = {
		{
			id           = ID_LIST_SCROLL,
			role         = "scroll.list",
			viewport     = LIST_VP,
			content_size = {LIST_VP.width, f32(LIST_ROW_COUNT) * LIST_ROW_H + 8},
			child_ids    = a.list_child_ids[:],
			virtual_list = {
				row_count    = LIST_ROW_COUNT,
				row_height   = LIST_ROW_H,
				first_row_id = LIST_ROW_BASE,
				has_row_ids  = true,
			},
		},
		{
			id           = ID_DOC_SCROLL,
			role         = "scroll.doc",
			viewport     = DOC_VP,
			content_size = {DOC_VP.width, f32(DOC_ROW_COUNT) * DOC_ROW_H + 12},
			child_ids    = a.doc_child_ids[:],
		},
	}

	return controls.ui_end(ui)
}

on_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	if action != .Activate {
		return false
	}
	a := (^App_State)(user_data)
	if id == ID_BTN_THEME {
		a.dark = !a.dark
		return true
	}
	if id >= LIST_ROW_BASE && id < LIST_ROW_BASE + LIST_ROW_COUNT {
		a.selected_row = int(id - LIST_ROW_BASE)
		return true
	}
	return false
}

main :: proc() {
	state := new(App_State)
	defer {
		delete(state.list_child_ids)
		delete(state.doc_child_ids)
		free(state)
	}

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
		fmt.eprintln("usage: smooth-scroll [--light|--dark] [--snap PNG] [--socket PATH] [--driven-clock]")
		os.exit(2)
	}
	if !controls.ui_init(&state.ui, state.dark ? .Dark : .Light) {
		fmt.eprintln("ui_init failed")
		os.exit(1)
	}
	defer controls.ui_destroy(&state.ui)

	_ = build_canvas(state)
	app := sdlhost.App{
		title             = "Dagda — Smooth Scroll",
		width             = i32(CANVAS.width),
		height            = i32(CANVAS.height),
		user_data         = state,
		canvas            = build_canvas,
		handle            = on_handle,
		scroll_containers = state.containers[:],
	}
	controls.attach(&state.ui, &app)
	code := sdlhost.run(app, opts)
	if code != 0 {
		os.exit(code)
	}
}
