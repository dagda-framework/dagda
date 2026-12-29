package main

// The `app` scenario: the sidebar, the top bar, and one scroll area with the
// page of the active nav item. The whole window is one canvas built with the
// component kit (dagda/controls) from the app state on every rebuild, the
// way examples/kit builds its window: built-in controls for the search field,
// switches, checkboxes, segmented control and buttons; the host's popover for
// the export menu; kit shapes and labels for everything else.

import "core:strings"
import "dagda:dagda"
import "dagda:dagda/controls"
import "dagda:dagda/sdlhost"

// ---- Stable IDs --------------------------------------------------------------
//
// Fixed parts have fixed IDs. Repeated parts derive theirs from the stable
// identity of what they show (the nav item, the order number, the message),
// never from their position on screen, so a sort, a filter or a scroll keeps
// every ID on the same thing.

ID_SIDEBAR        :: dagda.Object_Id(1)
ID_LOGO           :: dagda.Object_Id(2)
ID_BRAND          :: dagda.Object_Id(3)
ID_USER_RULE      :: dagda.Object_Id(4)
ID_USER_AVATAR    :: dagda.Object_Id(5)
ID_USER_INITIALS  :: dagda.Object_Id(6)
ID_USER_NAME      :: dagda.Object_Id(7)
ID_USER_ROLE      :: dagda.Object_Id(8)
ID_TOPBAR         :: dagda.Object_Id(10)
ID_TOPBAR_RULE    :: dagda.Object_Id(11)
ID_TITLE          :: dagda.Object_Id(12)
ID_SEARCH         :: dagda.Object_Id(13)
ID_LIVE           :: dagda.Object_Id(14)
ID_SPINNER        :: dagda.Object_Id(15)
ID_EXPORT         :: dagda.Object_Id(16)
ID_AVATAR         :: dagda.Object_Id(17)
ID_AVATAR_TEXT    :: dagda.Object_Id(18)
ID_CONTENT        :: dagda.Object_Id(20)
ID_EMPTY          :: dagda.Object_Id(21)
ID_MENU           :: dagda.Object_Id(30)
ID_MENU_ITEM      :: dagda.Object_Id(31) // 31..33
ID_CHART          :: dagda.Object_Id(40)
ID_CHART_TITLE    :: dagda.Object_Id(41)
ID_SEGMENTED      :: dagda.Object_Id(42)
ID_SEGMENT        :: dagda.Object_Id(43) // 43..45
ID_GRID           :: dagda.Object_Id(50) // 50..53
ID_BAR            :: dagda.Object_Id(60) // 60..107: current, previous
ID_FILTERS        :: dagda.Object_Id(120)
ID_FILTERS_TITLE  :: dagda.Object_Id(121)
ID_CHECK          :: dagda.Object_Id(122) // 122..125, in the order of STATUS_ALL
ID_COMPARE        :: dagda.Object_Id(126)
ID_RESET          :: dagda.Object_Id(127)
ID_APPLY          :: dagda.Object_Id(128)
ID_ORDERS         :: dagda.Object_Id(130)
ID_HEADER         :: dagda.Object_Id(131)
ID_HEADER_LOW     :: dagda.Object_Id(132)
ID_HEADER_RULE    :: dagda.Object_Id(133)
ID_HEADER_TITLE   :: dagda.Object_Id(134) // 134..137
ID_SORT           :: dagda.Object_Id(138)
ID_LIST           :: dagda.Object_Id(140)
NAV_BASE          :: dagda.Object_Id(200) // + item * 8 + part
KPI_BASE          :: dagda.Object_Id(300) // + card * 32 + part
ORDER_BASE        :: u64(1_000_000)        // + order index * ORDER_STRIDE + part
ORDER_STRIDE      :: u64(16)
MESSAGE_BASE      :: u64(1) << 40          // + message index * 8 + part

order_id :: proc(index: int, part: u64) -> dagda.Object_Id {
	return dagda.Object_Id(ORDER_BASE + u64(index) * ORDER_STRIDE + part)
}

message_id :: proc(index: int, part: u64) -> dagda.Object_Id {
	return dagda.Object_Id(MESSAGE_BASE + u64(index) * 8 + part)
}

nav_id :: proc(item: int, part: u64) -> dagda.Object_Id {
	return NAV_BASE + dagda.Object_Id(u64(item) * 8 + part)
}

// ---- State ------------------------------------------------------------------

Dashboard :: struct {
	ui:       controls.Ui,
	count:    int,
	// The orders of the data, with their texts and lowered customer names.
	orders:   []Order,
	texts:    []Order_Texts,
	lower:    []string,
	store:    []u8,
	// The order indices in the order the table shows them.
	arranged: []u32,
	sorted:   bool,
	messages: []Message,
	nav:      int,
	search:   string,
	search_buf:       [256]u8,
	search_lower:     string,
	search_lower_buf: [256]u8,
	segment:  int,
	compare:  bool,
	shown:    [4]bool,
	menu:     bool,
	live:       bool,
	tick:       u64,
	live_timer: sdlhost.Timer_Id,
	live_start: u64,
	rebuild:     sdlhost.Rebuild_Handle,
	has_rebuild: bool,
	kpi_bufs:  [KPI_COUNT][32]u8,
	segments:  [3]controls.Segment,
	rotations: [1]dagda.Element_Rotation,
	popovers:  [1]dagda.Popover,
	menu_content: [3]dagda.Object_Id,
	wrap_targets: []dagda.Object_Id,
	// The message bodies' lines are MESSAGE_LINE apart: the host's line
	// height for 14 px text is ceil(14 * 1.35) = 19.
	spacings:     []dagda.Paragraph_Spacing,
	// The pill widths of the four statuses, measured in the first build.
	pill_w:   [4]f32,
	measured: bool,
}

dashboard_init :: proc(d: ^Dashboard, count: int) -> bool {
	d.count = count
	d.shown = {true, true, true, true}
	d.orders = make([]Order, count)
	d.texts = make([]Order_Texts, count)
	d.lower = make([]string, count)
	d.store = make([]u8, count * 96)
	d.arranged = make([]u32, count)
	for i in 0 ..< count {
		d.orders[i] = order_of(i)
		d.texts[i] = order_texts(d.store[i * 96:(i + 1) * 96], d.orders[i])
		d.lower[i] = strings.to_lower(d.texts[i].customer)
	}
	list_order(d.arranged, false)
	d.messages = make([]Message, count)
	d.wrap_targets = make([]dagda.Object_Id, max(count, 1))
	d.spacings = make([]dagda.Paragraph_Spacing, max(count, 1))
	for i in 0 ..< count {
		d.messages[i] = message_of(i)
		d.wrap_targets[i] = message_id(i, 5)
		d.spacings[i] = {id = message_id(i, 5), line_spacing = MESSAGE_LINE / HOST_LINE}
	}
	if count == 0 {
		d.wrap_targets[0] = controls.DEFAULT_RESERVED_ID
		d.spacings[0] = {id = controls.DEFAULT_RESERVED_ID, line_spacing = 1}
	}
	labels := SEGMENTS
	for i in 0 ..< 3 {
		d.segments[i] = {info = {ID_SEGMENT + dagda.Object_Id(i), "chart.segment"}, text = labels[i]}
	}
	for i in 0 ..< 3 {
		d.menu_content[i] = ID_MENU_ITEM + dagda.Object_Id(i)
	}
	cap := controls.DEFAULT_CAPACITY
	cap.elements = 12 * count + 1024
	cap.graphics = 7 * count + 512
	cap.styles = 6 * count + 512
	cap.scroll_children = cap.elements
	cap.text_bytes = 16384
	if !controls.ui_init(&d.ui, .Light, capacity = cap) {
		return false
	}
	apply_tokens(&d.ui, PAGE_BG)
	return true
}

// apply_tokens sets the kit's theme tokens to the colors and metrics of the
// spec, and the host palette from them, so the kit's own controls draw in
// the spec's look ("Override individual colours through ui.tokens").
apply_tokens :: proc(ui: ^controls.Ui, sheet: u32) {
	t := &ui.tokens
	t.sheet = rgb(sheet)
	t.text = rgb(TEXT)
	t.text_heading = rgb(TEXT)
	t.text_muted = rgb(MUTED)
	t.text_on_accent = rgb(PRIMARY_TEXT)
	t.accent = rgb(PRIMARY)
	t.accent_hover = {0x4f, 0x46, 0xe5, 230}
	t.accent_pressed = {0x4f, 0x46, 0xe5, 230}
	t.border = rgb(RULE)
	t.border_strong = rgb(INPUT_BORDER)
	t.surface = rgb(SEGMENT_TRACK)
	t.surface_sunken = rgb(INPUT_BG)
	t.surface_raised = rgb(CARD_BG)
	t.control = rgb(SECONDARY_BG)
	t.control_hover = rgb(INPUT_BG)
	t.control_pressed = rgb(INPUT_BG)
	t.control_border = rgb(SECONDARY_BORDER)
	t.hover = rgb(MENU_HOVER)
	t.selection = rgb(SPARK)
	t.selection_text = rgb(TEXT)
	t.radius = 8
	t.font_body = FONT_SIZE
	t.font_control = FONT_SIZE
	t.shadow_control = SHADOW_SMALL
	t.shadow_thumb = SHADOW_SMALL
	ui.palette = controls.palette_of(ui.tokens)
	// The export menu is the host's popover: a white panel with the card
	// shadow and a 1 px rule-coloured border, and the spec's hover colour.
	ui.palette.chrome_surface = rgb(CARD_BG)
	ui.palette.chrome_border = rgb(RULE)
	ui.palette.chrome_highlight = rgb(MENU_HOVER)
	ui.palette.chrome_highlight_text = rgb(TEXT)
	ui.palette.popup_shadow = SHADOW_CARD
	ui.palette.field_selection = rgb(SPARK)
}

dashboard_destroy :: proc(d: ^Dashboard) {
	controls.ui_destroy(&d.ui)
	for m in d.messages {
		delete(m.author)
		delete(m.initials)
		delete(m.time)
		delete(m.body)
	}
	for s in d.lower {
		delete(s)
	}
	delete(d.messages)
	delete(d.wrap_targets)
	delete(d.spacings)
	delete(d.orders)
	delete(d.texts)
	delete(d.lower)
	delete(d.store)
	delete(d.arranged)
}

// ---- Building blocks --------------------------------------------------------

clear_color :: dagda.Color{}

// The host's line height for 14 px text, ceil(14 * 1.35), and the padding it
// keeps above the first line of a top-aligned label.
HOST_LINE   :: f32(19)
LABEL_PAD_Y :: f32(12)

// text adds a label in the spec's type: size, colour and weight, at rect,
// aligned within it.
text :: proc(ui: ^controls.Ui, id: dagda.Object_Id, role: string, rect: dagda.Rect, s: string, size: f32, color: u32, weight := dagda.Font_Weight.Regular, align := dagda.Label_H_Align.Left, valign := dagda.Label_V_Align.Middle) {
	controls.element(ui, {id, role}, .Label, rect, s)
	w: Maybe(dagda.Font_Weight)
	if weight != .Regular {
		w = weight
	}
	controls.style_label(ui, id, {box = .None, color = rgb(color), font_size = size, align = align, valign = valign, inset = 0, weight = w})
}

// card paints the look of every card: white, radius 12, the card shadow.
card :: proc(ui: ^controls.Ui, id: dagda.Object_Id, role: string, rect: dagda.Rect) {
	controls.shape(ui, id, rect, rgb(CARD_BG), radius = CARD_RADIUS, role = role, shadow = SHADOW_CARD)
}

// follows makes the shape just built take hover_fill while the element
// control is under the pointer (and pressed), as the kit's own checkbox box
// follows its row.
follows :: proc(ui: ^controls.Ui, id, control: dagda.Object_Id, hover_fill: u32) {
	if g := controls.graphic_of(ui, id); g != nil {
		g.state_of = control
		g.hover_fill = rgb(hover_fill)
		g.pressed_fill = rgb(hover_fill)
	}
}

// hit_area adds a transparent button over rect: the element a click, a
// driver invoke and the pointer's hover reach, drawn over the parts of a row
// so the whole row is one target (like the kit's checkbox row).
hit_area :: proc(ui: ^controls.Ui, id: dagda.Object_Id, role: string, rect: dagda.Rect, label := "", label_color: u32 = TEXT, inset: f32 = 0, size: f32 = FONT_SIZE) {
	controls.element(ui, {id, role}, .Button, rect, label)
	st := controls.button_face(ui, .Quiet)
	st.fill, st.hover, st.pressed, st.border = clear_color, clear_color, clear_color, clear_color
	st.text = rgb(label_color)
	st.align, st.inset, st.font_size = .Left, inset, size
	st.weight = nil
	controls.style_button(ui, id, st)
}

// avatar paints a circle with white initials.
avatar :: proc(ui: ^controls.Ui, id, text_id: dagda.Object_Id, role: string, rect: dagda.Rect, initials: string, color: u32, size: f32) {
	controls.shape(ui, id, rect, rgb(color), kind = .Ellipse, role = role)
	text(ui, text_id, "avatar.initials", rect, initials, size, 0xffffff, .Semibold, .Center)
}

pill_width :: proc(s: string, size: f32, pad: f32) -> f32 {
	return sdlhost.measure_text(s, size, weight = .Semibold).width + 2 * pad
}

// ---- The order table, shared with the list scenario -------------------------

// order_header adds the column titles over a row of width w from x, the
// amount title as the sort button. rounded rounds its top corners like the
// card (the app); the list's header is square.
order_header :: proc(ui: ^controls.Ui, x, y, w: f32, sorted, rounded: bool) {
	h := TABLE_HEADER_HEIGHT
	if rounded {
		// A rounded rectangle under a square one rounds only the top corners.
		controls.shape(ui, ID_HEADER, {x, y, w, h}, rgb(TABLE_HEADER_BG), radius = CARD_RADIUS, role = "orders.header")
		controls.shape(ui, ID_HEADER_LOW, {x, y + CARD_RADIUS, w, h - CARD_RADIUS}, rgb(TABLE_HEADER_BG))
	} else {
		controls.shape(ui, ID_HEADER, {x, y, w, h}, rgb(TABLE_HEADER_BG), role = "orders.header")
	}
	controls.shape(ui, ID_HEADER_RULE, {x, y + h - 1, w, 1}, rgb(RULE))
	cols := COLUMNS
	offsets := [4]f32{COL_ORDER, COL_CUSTOMER, COL_STATUS, COL_PROGRESS}
	for i in 0 ..< 4 {
		text(ui, ID_HEADER_TITLE + dagda.Object_Id(i), "orders.column", {x + offsets[i], y, 120, h - 1}, cols[i], 12, MUTED, .Semibold)
	}
	end := x + w - COL_ORDER
	controls.element(ui, {ID_SORT, "orders.sort"}, .Button, {end - SORT_WIDTH, y, SORT_WIDTH, h - 1}, cols[4])
	st := controls.button_face(ui, .Quiet)
	st.fill, st.hover, st.pressed, st.border = clear_color, clear_color, clear_color, clear_color
	st.text = rgb(sorted ? PRIMARY : MUTED)
	st.align, st.inset, st.font_size, st.weight = .Right, 0, 12, dagda.Font_Weight.Semibold
	controls.style_button(ui, ID_SORT, st)
	controls.set_toggle(ui, ID_SORT, sorted ? .On : .Off)
}

// order_row adds the row of order index i at rect: number, avatar and
// customer, status pill, progress bar and amount, the 1 px rule under it,
// and the transparent row button over all of it whose hover tints the row.
order_row :: proc(ui: ^controls.Ui, pill_w: [4]f32, i: int, o: Order, t: Order_Texts, r: dagda.Rect) {
	row := order_id(i, 0)
	cy := r.y + (ORDER_ROW_HEIGHT - 1) / 2
	controls.shape(ui, order_id(i, 1), r, clear_color, role = "orders.row.bg")
	follows(ui, order_id(i, 1), row, ROW_HOVER)
	controls.shape(ui, order_id(i, 2), {r.x, r.y + ORDER_ROW_HEIGHT - 1, r.width, 1}, rgb(ROW_RULE))
	text(ui, order_id(i, 3), "orders.number", {r.x + COL_ORDER, r.y, COL_CUSTOMER - COL_ORDER, ORDER_ROW_HEIGHT - 1}, t.number, FONT_SIZE, MUTED)
	avatar(ui, order_id(i, 4), order_id(i, 5), "orders.avatar", {r.x + COL_CUSTOMER, cy - AVATAR / 2, AVATAR, AVATAR}, t.initials, o.avatar, 11)
	text(ui, order_id(i, 6), "orders.customer", {r.x + COL_CUSTOMER + 40, r.y, COL_STATUS - COL_CUSTOMER - 40, ORDER_ROW_HEIGHT - 1}, t.customer, FONT_SIZE, TEXT)
	bg, fg := status_colors(o.status)
	pw := pill_w[int(o.status)]
	pill := dagda.Rect{r.x + COL_STATUS, cy - 11, pw, 22}
	controls.shape(ui, order_id(i, 7), pill, rgb(bg), radius = 11, role = "orders.status")
	text(ui, order_id(i, 8), "orders.status.text", pill, status_label(o.status), 12, fg, .Semibold, .Center)
	track := dagda.Rect{r.x + COL_PROGRESS, cy - PROGRESS_HEIGHT / 2, PROGRESS_WIDTH, PROGRESS_HEIGHT}
	controls.shape(ui, order_id(i, 9), track, rgb(TRACK), radius = PROGRESS_HEIGHT / 2, role = "orders.progress")
	fill := track
	fill.width = PROGRESS_WIDTH * f32(o.progress) / 100
	controls.shape(ui, order_id(i, 10), fill, rgb(PRIMARY), radius = PROGRESS_HEIGHT / 2)
	end := r.x + r.width - COL_ORDER
	text(ui, order_id(i, 11), "orders.amount", {end - 160, r.y, 160, ORDER_ROW_HEIGHT - 1}, t.amount, FONT_SIZE, TEXT, .Semibold, .Right)
	hit_area(ui, row, "orders.row", r)
}

measure_pills :: proc(pill_w: ^[4]f32) {
	for s in Status {
		pill_w[int(s)] = pill_width(status_label(s), 12, 10)
	}
}

// ---- The window --------------------------------------------------------------

dashboard_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	d := (^Dashboard)(user_data)
	ui := &d.ui
	size, ok := sdlhost.current_viewport()
	if !ok {
		size = {WINDOW_W, WINDOW_H}
	}
	if !d.measured {
		measure_pills(&d.pill_w)
		d.measured = true
	}
	controls.ui_begin(ui, size)
	sidebar(d, size)
	topbar(d, size)
	area := controls.scroll_begin(ui, {ID_CONTENT, "content"}, {SIDEBAR_WIDTH, TOPBAR_HEIGHT, max(size.width - SIDEBAR_WIDTH, 0), max(size.height - TOPBAR_HEIGHT, 0)})
	content_h: f32
	switch page_of(d.nav) {
	case .Overview: content_h = overview(d, size)
	case .Messages: content_h = messages(d, size)
	case .Empty:
		text(ui, ID_EMPTY, "content.empty", {SIDEBAR_WIDTH, TOPBAR_HEIGHT + EMPTY_TOP, max(size.width - SIDEBAR_WIDTH, 0), 20}, EMPTY_LABEL, FONT_SIZE, MUTED, align = .Center, valign = .Top)
		content_h = 1
	}
	controls.scroll_end(ui, &area, content_height = content_h)
	export_menu(d, size)
	return controls.ui_end(ui)
}

sidebar :: proc(d: ^Dashboard, size: dagda.Size) {
	ui := &d.ui
	controls.shape(ui, ID_SIDEBAR, {0, 0, SIDEBAR_WIDTH, size.height}, rgb(SIDEBAR_BG), role = "sidebar")
	controls.shape(ui, ID_LOGO, {20, 18, LOGO_SIZE, LOGO_SIZE}, rgb(LOGO), radius = LOGO_RADIUS, role = "sidebar.logo")
	text(ui, ID_BRAND, "sidebar.brand", {60, 16, 170, 32}, APP_NAME, TITLE_FONT, 0xffffff, .Semibold)
	items := NAV_ITEMS
	for label, i in items {
		active := i == d.nav
		r := dagda.Rect{NAV_X, NAV_TOP + f32(i) * NAV_STRIDE, NAV_WIDTH, NAV_HEIGHT}
		controls.shape(ui, nav_id(i, 1), r, active ? rgb(NAV_ACTIVE) : clear_color, radius = NAV_RADIUS, role = "nav.bg")
		if !active {
			follows(ui, nav_id(i, 1), nav_id(i, 0), NAV_HOVER)
		}
		controls.shape(ui, nav_id(i, 2), {r.x + 16, r.y + (NAV_HEIGHT - NAV_ICON) / 2, NAV_ICON, NAV_ICON}, rgb(active ? NAV_ICON_ACTIVE : NAV_ICON_COLOR), radius = 4, role = "nav.icon")
		if i == BADGE_ITEM {
			bw := pill_width(BADGE_COUNT, 12, 7)
			badge := dagda.Rect{r.x + r.width - 12 - bw, r.y + (NAV_HEIGHT - 20) / 2, bw, 20}
			controls.shape(ui, nav_id(i, 3), badge, rgb(BADGE_BG), radius = 10, role = "nav.badge")
			text(ui, nav_id(i, 4), "nav.badge.count", badge, BADGE_COUNT, 12, 0xffffff, .Semibold, .Center)
		}
		hit_area(ui, nav_id(i, 0), "nav.item", r, label, active ? 0xffffff : SIDEBAR_TEXT, inset = 44)
		controls.set_toggle(ui, nav_id(i, 0), active ? .On : .Off)
	}
	// The user block sits at the bottom, or below the last nav item in a
	// window too short for both.
	rule := max(size.height - (WINDOW_H - USER_RULE_Y), NAV_TOP + f32(len(items)) * NAV_STRIDE - (NAV_STRIDE - NAV_HEIGHT))
	controls.shape(ui, ID_USER_RULE, {0, rule, SIDEBAR_WIDTH, 1}, rgb(SIDEBAR_RULE))
	av := dagda.Rect{20, rule + 20, USER_AVATAR, USER_AVATAR}
	avatar(ui, ID_USER_AVATAR, ID_USER_INITIALS, "sidebar.user.avatar", av, USER_INITIALS, USER_COLOR, 13)
	cy := av.y + USER_AVATAR / 2
	text(ui, ID_USER_NAME, "sidebar.user.name", {64, cy - 19, 170, 19}, USER_NAME, FONT_SIZE, 0xffffff)
	text(ui, ID_USER_ROLE, "sidebar.user.role", {64, cy, 170, 17}, USER_ROLE, 12, SIDEBAR_MUTED)
}

topbar :: proc(d: ^Dashboard, size: dagda.Size) {
	ui := &d.ui
	w := max(size.width - SIDEBAR_WIDTH, 0)
	off := controls_offset(d, size)
	controls.shape(ui, ID_TOPBAR, {SIDEBAR_WIDTH, 0, w, TOPBAR_HEIGHT}, rgb(TOPBAR_BG), role = "topbar")
	controls.shape(ui, ID_TOPBAR_RULE, {SIDEBAR_WIDTH, TOPBAR_HEIGHT - 1, w, 1}, rgb(RULE))
	items := NAV_ITEMS
	text(ui, ID_TITLE, "topbar.title", {TOPBAR_TITLE_X, 16, 380, 32}, items[d.nav], TITLE_FONT + 4, TEXT, .Semibold)
	controls.field(ui, {ID_SEARCH, "topbar.search"}, {SEARCH_X + off, 14, SEARCH_WIDTH, CONTROL_HEIGHT}, d.search, SEARCH_PLACEHOLDER, name = SEARCH_PLACEHOLDER)
	controls.toggle_switch(ui, {ID_LIVE, "topbar.live"}, {LIVE_X + off, LIVE_Y, SWITCH_WIDTH, SWITCH_HEIGHT}, "", d.live)
	controls.set_accessible(ui, {id = ID_LIVE, role = .Button, name = "Live updates"})
	if d.live {
		controls.shape(ui, ID_SPINNER, {SPINNER_X + off, 32 - SPINNER_SIZE / 2, SPINNER_SIZE, SPINNER_SIZE}, rgb(PRIMARY), radius = SPINNER_RADIUS, role = "topbar.spinner")
		elapsed := sdlhost.host_now_ms() - d.live_start
		d.rotations[0] = {id = ID_SPINNER, angle_degrees = f32(elapsed % SPINNER_PERIOD_MS) * 360 / SPINNER_PERIOD_MS}
	} else {
		d.rotations[0] = {id = controls.DEFAULT_RESERVED_ID}
	}
	controls.button(ui, {ID_EXPORT, "topbar.export"}, {EXPORT_X + off, 14, EXPORT_WIDTH, CONTROL_HEIGHT}, EXPORT_LABEL, .Primary)
	semibold(ui, ID_EXPORT)
	avatar(ui, ID_AVATAR, ID_AVATAR_TEXT, "topbar.avatar", {TOPBAR_AVATAR_X + off, 14, 36, 36}, USER_INITIALS, USER_COLOR, 13)
}

// controls_offset is how far the controls of the top bar sit from their spot
// in a 1280 px window: they keep their distance to the right edge, and in a
// window too narrow for that they follow the title and run off the right.
controls_offset :: proc(d: ^Dashboard, size: dagda.Size) -> f32 {
	items := NAV_ITEMS
	tw := sdlhost.measure_text(items[d.nav], TITLE_FONT + 4, weight = .Semibold).width
	return max(size.width - WINDOW_W, TOPBAR_TITLE_X + tw - SEARCH_X)
}

// semibold sets the weight of the button just built to the spec's 600.
semibold :: proc(ui: ^controls.Ui, id: dagda.Object_Id) {
	if st := controls.button_style_of(ui, id); st != nil {
		st.weight = dagda.Font_Weight.Semibold
	}
}

// export_menu lists the host popover under the export button while the menu
// is open: a point popover at the spec's spot, with the three items as plain
// buttons inside it, so an item tints only under the pointer.
export_menu :: proc(d: ^Dashboard, size: dagda.Size) {
	ui := &d.ui
	if !d.menu {
		d.popovers[0] = {info = {ID_MENU, "topbar.menu"}}
		return
	}
	off := controls_offset(d, size)
	h := 2 * MENU_PADDING + 3 * MENU_ITEM_HEIGHT
	d.popovers[0] = {
		info      = {ID_MENU, "topbar.menu"},
		anchor    = .Point,
		point     = {EXPORT_X + off, MENU_Y - 2}, // the host leaves 2 points between the point and the panel
		side      = .Below,
		size      = {MENU_WIDTH, h},
		content   = d.menu_content[:],
	}
	items := MENU_ITEMS
	for label, i in items {
		id := ID_MENU_ITEM + dagda.Object_Id(i)
		r := dagda.Rect{MENU_PADDING, MENU_PADDING + f32(i) * MENU_ITEM_HEIGHT, MENU_WIDTH - 2 * MENU_PADDING, MENU_ITEM_HEIGHT}
		controls.element(ui, {id, "topbar.menu.item"}, .Button, r, label)
		st := controls.button_face(ui, .Quiet)
		st.fill, st.border = clear_color, clear_color
		st.hover, st.pressed = rgb(MENU_HOVER), rgb(MENU_HOVER)
		st.text = rgb(TEXT)
		st.align, st.inset, st.font_size, st.corner_radius = .Left, 12, FONT_SIZE, 6
		st.weight = nil
		controls.style_button(ui, id, st)
	}
}

// overview builds the metric cards, the chart and filter cards and the
// orders card, in window coordinates (the scroll area moves them into its
// content). It returns the content height.
overview :: proc(d: ^Dashboard, size: dagda.Size) -> f32 {
	ui := &d.ui
	x0 := SIDEBAR_WIDTH + CONTENT_PADDING
	cw := max(size.width - SIDEBAR_WIDTH - 2 * CONTENT_PADDING, 0)
	top := TOPBAR_HEIGHT + CONTENT_PADDING

	// 1. The metric cards share the width.
	kw := max((cw - 3 * GAP) / KPI_COUNT, 0)
	kpis := KPIS
	for k in 0 ..< KPI_COUNT {
		kpi := kpis[k]
		base := KPI_BASE + dagda.Object_Id(k * 32)
		r := dagda.Rect{x0 + f32(k) * (kw + GAP), top, kw, KPI_HEIGHT}
		card(ui, base, "kpi.card", r)
		text(ui, base + 1, "kpi.label", {r.x + CARD_PADDING, r.y + 18, max(r.width - 2 * CARD_PADDING, 0), 18}, kpi.label, 13, MUTED, valign = .Top)
		value := kpi_value(d.kpi_bufs[k][:], k, d.tick)
		text(ui, base + 2, "kpi.value", {r.x + CARD_PADDING, r.y + 40, max(r.width - 2 * CARD_PADDING, 0), 33}, value, 24, TEXT, .Bold, valign = .Top)
		bg, fg := u32(UP_BG), u32(UP_TEXT)
		if !kpi.up {
			bg, fg = DOWN_BG, DOWN_TEXT
		}
		pw := pill_width(kpi.delta, 12, 8)
		pill := dagda.Rect{r.x + CARD_PADDING, r.y + 78, pw, 22}
		controls.shape(ui, base + 3, pill, rgb(bg), radius = 11, role = "kpi.delta")
		text(ui, base + 4, "kpi.delta.text", pill, kpi.delta, 12, fg, .Semibold, .Center)
		span := f32(SPARK_BARS - 1) * SPARK_STEP + SPARK_BAR_WIDTH
		sx := r.x + r.width - CARD_PADDING - span
		for j in 0 ..< SPARK_BARS {
			h := kpi.spark[j]
			controls.shape(ui, base + 5 + dagda.Object_Id(j), {sx + f32(j) * SPARK_STEP, r.y + 92 - h, SPARK_BAR_WIDTH, h}, rgb(SPARK), radius = 2, role = "kpi.spark")
		}
	}

	// 2. The chart card takes the width the fixed filter card leaves.
	y2 := top + KPI_HEIGHT + GAP
	chart_w := max(cw - GAP - FILTERS_WIDTH, 0)
	chart(d, {x0, y2, chart_w, ROW2_HEIGHT})
	filters(d, {x0 + chart_w + GAP, y2, FILTERS_WIDTH, ROW2_HEIGHT})

	// 3. The orders card: every shown order is a real row.
	y3 := y2 + ROW2_HEIGHT + GAP
	shown := 0
	for idx in d.arranged {
		if visible(d.orders[idx], d.lower[idx], d.shown, d.search_lower) {
			shown += 1
		}
	}
	card_h := TABLE_HEADER_HEIGHT + f32(shown) * ORDER_ROW_HEIGHT
	card(ui, ID_ORDERS, "orders", {x0, y3, cw, card_h})
	order_header(ui, x0, y3, cw, d.sorted, true)
	y := y3 + TABLE_HEADER_HEIGHT
	for idx in d.arranged {
		i := int(idx)
		if !visible(d.orders[i], d.lower[i], d.shown, d.search_lower) {
			continue
		}
		order_row(ui, d.pill_w, i, d.orders[i], d.texts[i], {x0, y, cw, ORDER_ROW_HEIGHT})
		y += ORDER_ROW_HEIGHT
	}
	return y + CONTENT_PADDING - TOPBAR_HEIGHT
}

chart :: proc(d: ^Dashboard, r: dagda.Rect) {
	ui := &d.ui
	card(ui, ID_CHART, "chart", r)
	text(ui, ID_CHART_TITLE, "chart.title", {r.x + CARD_PADDING, r.y + 20, 200, 22}, CHART_TITLE, TITLE_FONT, TEXT, .Semibold, valign = .Top)
	seg_w := 3 * SEGMENT_WIDTH + 4
	controls.segmented(ui, {ID_SEGMENTED, "chart.segments"}, {r.x + r.width - CARD_PADDING - seg_w, r.y + 16, seg_w, SEGMENT_HEIGHT + 4}, d.segments[:], d.segment)
	// The spec's track has no border, and its segment text is 13 px semibold.
	if g := controls.graphic_of(ui, ID_SEGMENTED); g != nil {
		g.stroke_width = 0
		g.fill = rgb(SEGMENT_TRACK)
	}
	for i in 0 ..< 3 {
		if st := controls.button_style_of(ui, ID_SEGMENT + dagda.Object_Id(i)); st != nil {
			st.font_size = 13
			st.weight = dagda.Font_Weight.Semibold
			st.corner_radius = 6
			st.border = clear_color
		}
	}
	px := r.x + CARD_PADDING
	pw := max(r.width - 2 * CARD_PADDING, 0)
	plot_top := r.y + (PLOT_TOP - (TOPBAR_HEIGHT + CONTENT_PADDING + KPI_HEIGHT + GAP))
	bottom := plot_top + (PLOT_BOTTOM - PLOT_TOP)
	lines := GRID_LINES
	for line, i in lines {
		controls.shape(ui, ID_GRID + dagda.Object_Id(i), {px, plot_top + (line - PLOT_TOP), pw, 1}, rgb(GRID), role = "chart.grid")
	}
	for i in 0 ..< CHART_BARS {
		slot := px + f32(i) * CHART_SLOT
		h := bar_height(d.segment, i)
		if d.compare {
			ph := previous_height(d.segment, i)
			controls.shape(ui, ID_BAR + dagda.Object_Id(2 * i + 1), {slot + 3, bottom - ph, 8, ph}, rgb(BAR_PREVIOUS), radius = 4, role = "chart.bar.previous")
			controls.shape(ui, ID_BAR + dagda.Object_Id(2 * i), {slot + 13, bottom - h, 8, h}, rgb(BAR), radius = 4, role = "chart.bar")
		} else {
			controls.shape(ui, ID_BAR + dagda.Object_Id(2 * i), {slot + 4, bottom - h, 17, h}, rgb(BAR), radius = 4, role = "chart.bar")
		}
	}
}

filters :: proc(d: ^Dashboard, r: dagda.Rect) {
	ui := &d.ui
	card(ui, ID_FILTERS, "filters", r)
	text(ui, ID_FILTERS_TITLE, "filters.title", {r.x + CARD_PADDING, r.y + 20, 200, 22}, FILTERS_TITLE, TITLE_FONT, TEXT, .Semibold, valign = .Top)
	inner := r.width - 2 * CARD_PADDING
	all := STATUS_ALL
	row2 := TOPBAR_HEIGHT + CONTENT_PADDING + KPI_HEIGHT + GAP
	for s, k in all {
		y := r.y + (CHECK_TOP - row2) + f32(k) * CHECK_STRIDE
		controls.checkbox(ui, {ID_CHECK + dagda.Object_Id(k), "filters.status"}, {r.x + CARD_PADDING, y, 160, CHECK_STRIDE}, status_label(s), d.shown[k] ? .On : .Off)
	}
	controls.toggle_switch(ui, {ID_COMPARE, "filters.compare"}, {r.x + CARD_PADDING, r.y + (COMPARE_Y - row2), inner, 28}, COMPARE_LABEL, d.compare)
	by := r.y + (BUTTONS_Y - row2)
	apply_x := r.x + r.width - CARD_PADDING - BUTTON_WIDTH
	controls.button(ui, {ID_RESET, "filters.reset"}, {apply_x - 12 - BUTTON_WIDTH, by, BUTTON_WIDTH, CONTROL_HEIGHT}, RESET_LABEL, .Standard)
	semibold(ui, ID_RESET)
	controls.button(ui, {ID_APPLY, "filters.apply"}, {apply_x, by, BUTTON_WIDTH, CONTROL_HEIGHT}, APPLY_LABEL, .Primary)
	semibold(ui, ID_APPLY)
}

// messages builds the feed: one card per message whose body wraps at the
// card's right padding, so the card is as tall as its text.
messages :: proc(d: ^Dashboard, size: dagda.Size) -> f32 {
	ui := &d.ui
	x0 := SIDEBAR_WIDTH + CONTENT_PADDING
	cw := max(size.width - SIDEBAR_WIDTH - 2 * CONTENT_PADDING, 0)
	text_x := x0 + MESSAGE_TEXT_X
	body_w := max(cw - MESSAGE_TEXT_X - MESSAGE_PAD_SIDE, 1)
	y := TOPBAR_HEIGHT + CONTENT_PADDING
	for m, i in d.messages {
		metrics, _ := sdlhost.measure_text_metrics(m.body, FONT_SIZE, body_w)
		lines := max(metrics.line_count, 1)
		body_h := f32(lines) * MESSAGE_LINE
		h := max(2 * MESSAGE_PAD_DOWN + MESSAGE_LINE + body_h, 2 * MESSAGE_PAD_DOWN + MESSAGE_AVATAR)
		card(ui, message_id(i, 0), "messages.card", {x0, y, cw, h})
		avatar(ui, message_id(i, 1), message_id(i, 2), "messages.avatar", {x0 + MESSAGE_PAD_SIDE, y + MESSAGE_PAD_DOWN, MESSAGE_AVATAR, MESSAGE_AVATAR}, m.initials, m.avatar, 13)
		aw := sdlhost.measure_text(m.author, FONT_SIZE, weight = .Semibold).width
		text(ui, message_id(i, 3), "messages.author", {text_x, y + MESSAGE_PAD_DOWN, aw + 1, MESSAGE_LINE}, m.author, FONT_SIZE, TEXT, .Semibold)
		text(ui, message_id(i, 4), "messages.time", {text_x + aw + 8, y + MESSAGE_PAD_DOWN, 60, MESSAGE_LINE}, m.time, 13, MUTED)
		// A top-aligned label keeps LABEL_PAD_Y above its first line.
		text(ui, message_id(i, 5), "messages.body", {text_x, y + MESSAGE_PAD_DOWN + MESSAGE_LINE - LABEL_PAD_Y, body_w, body_h + 2 * LABEL_PAD_Y}, m.body, FONT_SIZE, TEXT, valign = .Top)
		y += h + MESSAGE_GAP
	}
	if len(d.messages) > 0 {
		y -= MESSAGE_GAP
	}
	return y + CONTENT_PADDING - TOPBAR_HEIGHT
}

// ---- Input --------------------------------------------------------------------

LIVE_TICK :: proc(user_data: rawptr, id: sdlhost.Timer_Id) -> bool {
	d := (^Dashboard)(user_data)
	if !d.live {
		return false
	}
	d.tick += 1
	return true
}

set_live :: proc(d: ^Dashboard, on: bool) {
	d.live = on
	d.tick = 0
	if d.live_timer != 0 {
		sdlhost.cancel_timer(d.live_timer)
		d.live_timer = 0
	}
	if on {
		d.live_start = sdlhost.host_now_ms()
		d.live_timer = sdlhost.set_interval(LIVE_INTERVAL_MS, LIVE_TICK, d)
	}
}

set_sorted :: proc(d: ^Dashboard, sorted: bool) {
	if sorted != d.sorted {
		d.sorted = sorted
		list_order(d.arranged, sorted)
	}
}

set_search :: proc(d: ^Dashboard, s: string) {
	n := copy(d.search_buf[:], s)
	d.search = string(d.search_buf[:n])
	for i in 0 ..< n {
		c := d.search_buf[i]
		d.search_lower_buf[i] = c >= 'A' && c <= 'Z' ? c + 32 : c
	}
	d.search_lower = string(d.search_lower_buf[:n])
}

dashboard_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	if action != .Activate {
		return false
	}
	d := (^Dashboard)(user_data)
	if id >= NAV_BASE && id < NAV_BASE + 9 * 8 && (id - NAV_BASE) % 8 == 0 {
		d.nav = int((id - NAV_BASE) / 8)
		return true
	}
	if id == ID_SORT {
		set_sorted(d, !d.sorted)
		return true
	}
	if id >= ID_MENU_ITEM && id < ID_MENU_ITEM + 3 {
		d.menu = false
		return true
	}
	ev, ok := controls.activate(&d.ui, id)
	if !ok {
		return false // an order row: it has no action
	}
	return apply_event(d, ev)
}

apply_event :: proc(d: ^Dashboard, ev: controls.Event) -> bool {
	switch ev.item {
	case ID_EXPORT:
		d.menu = !d.menu
	case ID_RESET:
		d.shown = {true, true, true, true}
		d.compare = false
		d.segment = 0
		set_search(d, "")
		set_sorted(d, false)
	case ID_APPLY:
	case ID_COMPARE:
		d.compare = ev.checked
	case ID_LIVE:
		set_live(d, ev.checked)
	case ID_CHECK ..= ID_CHECK + 3:
		d.shown[int(ev.item - ID_CHECK)] = ev.checked
	case ID_SEGMENT ..= ID_SEGMENT + 2:
		d.segment = ev.index
	case:
		return false
	}
	return true
}

dashboard_key :: proc(user_data: rawptr, k: sdlhost.Key, mods: sdlhost.Key_Mods, repeat: bool) -> bool {
	d := (^Dashboard)(user_data)
	if ev, ok := controls.key(&d.ui, k, mods, sdlhost.current_focused_button()); ok {
		return apply_event(d, ev)
	}
	return false
}

dashboard_focus :: proc(user_data: rawptr, change: sdlhost.Focus_Change) -> bool {
	d := (^Dashboard)(user_data)
	if ev, ok := controls.focus_changed(&d.ui, change); ok {
		return apply_event(d, ev)
	}
	return false
}

dashboard_commit :: proc(user_data: rawptr, id: dagda.Object_Id, new_text: string) -> bool {
	d := (^Dashboard)(user_data)
	if id != ID_SEARCH {
		return false
	}
	set_search(d, new_text)
	return true
}

dashboard_popover :: proc(user_data: rawptr, ev: sdlhost.Popover_Event) -> bool {
	d := (^Dashboard)(user_data)
	if ev.kind == .Dismiss || ev.kind == .Accept {
		d.menu = false
		return true
	}
	return false
}

dashboard_ready :: proc(user_data: rawptr, handle: sdlhost.Rebuild_Handle) {
	d := (^Dashboard)(user_data)
	d.rebuild, d.has_rebuild = handle, true
}

// dashboard_present keeps the spinner turning: while live is on, every
// presented frame asks for the next one, and the rebuild turns the square by
// the host clock (Dagda has no repeating or rotation animation).
dashboard_present :: proc(user_data: rawptr) {
	d := (^Dashboard)(user_data)
	if d.live && d.has_rebuild {
		_ = sdlhost.request_rebuild(d.rebuild)
	}
}

run_dashboard :: proc(count: int, title: string, opts: sdlhost.Run_Options) -> int {
	d := new(Dashboard)
	defer {
		dashboard_destroy(d)
		free(d)
	}
	if !dashboard_init(d, count) {
		return 1
	}
	app := sdlhost.App{
		title             = title,
		width             = i32(WINDOW_W),
		height            = i32(WINDOW_H),
		user_data         = d,
		canvas            = dashboard_canvas,
		handle            = dashboard_handle,
		on_key            = dashboard_key,
		on_focus_change   = dashboard_focus,
		on_ready          = dashboard_ready,
		on_present        = dashboard_present,
		on_popover        = dashboard_popover,
		popovers          = d.popovers[:],
		rotations         = d.rotations[:],
		wrap_text_targets = d.wrap_targets,
		paragraph_spacings = d.spacings,
		text_edit         = {on_commit = dashboard_commit},
	}
	controls.attach(&d.ui, &app)
	return sdlhost.run(app, opts)
}
