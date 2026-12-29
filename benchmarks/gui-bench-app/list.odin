package main

// The `list` scenario: the header of the orders over Dagda's virtual list
// (a Scroll_Container with a Virtual_List_Spec, as examples/virtual-list
// builds it). Only the rows that sdlhost.scroll_visible_rows names exist; the
// host scrolls the container and asks for a rebuild when other rows come
// into view. Row IDs come from the order, so a sort moves IDs with their rows.

import "dagda:dagda"
import "dagda:dagda/controls"
import "dagda:dagda/sdlhost"

LIST_SLOTS     :: 128 // rows built at most: more than the tallest window shows plus overscan
LIST_OVERSCAN  :: 4
ROW_PARTS      :: 12  // elements of one order row (order_row)

List :: struct {
	ui:        controls.Ui,
	count:     int,
	sorted:    bool,
	// The order index of every row, and the row of every order index.
	rows:      []u32,
	position:  []u32,
	texts:     [LIST_SLOTS][96]u8,
	children:  [LIST_SLOTS * ROW_PARTS]dagda.Object_Id,
	container: [1]dagda.Scroll_Container,
	pill_w:    [4]f32,
	measured:  bool,
}

list_init :: proc(l: ^List, count: int) -> bool {
	l.count = count
	l.rows = make([]u32, max(count, 1))
	l.position = make([]u32, max(count, 1))
	list_sort(l, false)
	cap := controls.DEFAULT_CAPACITY
	cap.elements = LIST_SLOTS * ROW_PARTS + 256
	cap.graphics = LIST_SLOTS * 8 + 128
	cap.styles = LIST_SLOTS * 6 + 128
	if !controls.ui_init(&l.ui, .Light, capacity = cap) {
		return false
	}
	apply_tokens(&l.ui, CARD_BG)
	return true
}

list_destroy :: proc(l: ^List) {
	controls.ui_destroy(&l.ui)
	delete(l.rows)
	delete(l.position)
}

list_sort :: proc(l: ^List, sorted: bool) {
	l.sorted = sorted
	list_order(l.rows[:l.count], sorted)
	for idx, row in l.rows[:l.count] {
		l.position[idx] = u32(row)
	}
}

// list_row_of maps any element ID of a row (the row button and its parts) to
// the row it is in, for the host's virtual list.
list_row_of :: proc(data: rawptr, id: dagda.Object_Id) -> (int, bool) {
	l := (^List)(data)
	raw := u64(id)
	if raw < ORDER_BASE {
		return 0, false
	}
	idx := (raw - ORDER_BASE) / ORDER_STRIDE
	if idx >= u64(l.count) {
		return 0, false
	}
	return int(l.position[idx]), true
}

list_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	l := (^List)(user_data)
	ui := &l.ui
	size, ok := sdlhost.current_viewport()
	if !ok {
		size = {WINDOW_W, WINDOW_H}
	}
	if !l.measured {
		measure_pills(&l.pill_w)
		l.measured = true
	}
	controls.ui_begin(ui, size)
	order_header(ui, 0, 0, size.width, l.sorted, false)
	viewport := dagda.Rect{0, LIST_ROWS_TOP, size.width, max(size.height - LIST_ROWS_TOP, 0)}
	vis := sdlhost.scroll_visible_rows(ID_LIST, viewport.height, l.count, ORDER_ROW_HEIGHT, overscan = LIST_OVERSCAN)
	n := min(vis.count, LIST_SLOTS)
	children := 0
	for slot in 0 ..< n {
		row := vis.first + slot
		idx := int(l.rows[row])
		o := order_of(idx)
		t := order_texts(l.texts[slot][:], o)
		// Rows are in the container's content coordinates.
		order_row(ui, l.pill_w, idx, o, t, {0, f32(row) * ORDER_ROW_HEIGHT, size.width, ORDER_ROW_HEIGHT})
		for part in 0 ..< ROW_PARTS {
			l.children[children] = order_id(idx, u64(part))
			children += 1
		}
	}
	l.container[0] = {
		id           = ID_LIST,
		role         = "list",
		viewport     = viewport,
		content_size = {viewport.width, vis.total_height},
		child_ids    = l.children[:children],
		virtual_list = {
			row_count       = l.count,
			row_height      = ORDER_ROW_HEIGHT,
			row_index_of    = list_row_of,
			row_lookup_data = l,
		},
	}
	return controls.ui_end(ui)
}

list_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	l := (^List)(user_data)
	if action == .Activate && id == ID_SORT {
		list_sort(l, !l.sorted)
		return true
	}
	return false // an order row: it has no action
}

run_list :: proc(count: int, title: string, opts: sdlhost.Run_Options) -> int {
	l := new(List)
	defer {
		list_destroy(l)
		free(l)
	}
	if !list_init(l, count) {
		return 1
	}
	app := sdlhost.App{
		title             = title,
		width             = i32(WINDOW_W),
		height            = i32(WINDOW_H),
		user_data         = l,
		canvas            = list_canvas,
		handle            = list_handle,
		scroll_containers = l.container[:],
	}
	controls.attach(&l.ui, &app)
	return sdlhost.run(app, opts)
}
