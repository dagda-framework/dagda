package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"
import "dagda:dagda"
import "dagda:dagda/sdlhost"
import sdl "vendor:sdl3"

// gui-bench style benchmark for Dagda:
// Mirrors the workloads in zortax/gui-bench / onestack.dev/docs/benchmarks:
//   1. dashboard-30:           30-row dashboard (row hover, chart toggle, menu open, end RSS)
//   2. dashboard-3000:         3,000-row non-virtualized dashboard (chart toggle, end RSS)
//   3. dashboard-3000-virtual: 3,000-row virtualized dashboard (chart toggle, end RSS)
//   4. scroll-1m:              1,000,000-row virtual list scrolled at 60 Hz (frame latency + CPU %)

WIN_W :: f32(1280)
WIN_H :: f32(800)

ID_TITLE        :: dagda.Object_Id(1)
ID_CHART_TOGGLE :: dagda.Object_Id(2)
ID_MENU_BTN     :: dagda.Object_Id(3)
ID_STATUS       :: dagda.Object_Id(4)
ID_KPI_BASE     :: dagda.Object_Id(10)   // 4 cards * 3 elements = 12 IDs (10..29)
ID_CHART_BG     :: dagda.Object_Id(40)
ID_CHART_TITLE  :: dagda.Object_Id(41)
ID_CHART_BAR    :: dagda.Object_Id(50)   // 24 bars (50..73)
ID_TABLE_SCROLL :: dagda.Object_Id(100)
ID_MENU_OPT     :: dagda.Object_Id(200)  // 6 menu options (200..205)

ROW_ID_BASE   :: dagda.Object_Id(10000)
ROW_ID_STRIDE :: u64(8) // 0=row bg, 1..5=5 column labels

CHART_BARS :: 24
MENU_OPTS  :: 6
ROW_HEIGHT :: f32(30)

MENU_LABELS := [MENU_OPTS]string{
	"Refresh Data",
	"Export CSV",
	"Filter Active",
	"Reset Layout",
	"Columns...",
	"Preferences",
}

KPI_TITLES := [4]string{"Active Users", "Requests / s", "Error Rate", "P95 Latency"}
KPI_VALUES := [4]string{"14,280", "3,842", "0.14%", "24.3 ms"}
STATUS_NAMES := [4]string{"Healthy", "Degraded", "Warning", "Idle"}

// --- Dashboard benchmark ---

Dashboard_State :: struct {
	row_count:      int,
	virtualized:    bool,
	show_chart:     bool,
	hovered_row:    int, // -1 if none
	hover_dirty:    bool,
	// hover_style: rows carry a hover_fill that the host applies while drawing
	// (the framework's own hover style, as iced's rows are buttons that follow
	// their hover status), so a hover needs no rebuild. Otherwise the app
	// stores the hovered row and rebuilds the frame. BENCH_HOVER=style|rebuild.
	hover_style:    bool,
	// Set in run_dashboard_app: a hover in rebuild mode asks the host for a
	// rebuild, as an app that stores hover state must.
	rebuild:        sdlhost.Rebuild_Handle,
	has_rebuild:    bool,
	status_buf:     [96]u8,
	menu_opts:      [MENU_OPTS]dagda.Dropdown_Option,
	dropdowns:      [1]dagda.Dropdown,
	scroll:         [1]dagda.Scroll_Container,

	// Pre-allocated dynamic arrays reused across rebuilds (zero steady-state allocs).
	elements:       [dynamic]dagda.Canvas_Element,
	graphics:       [dynamic]sdlhost.Graphic,
	label_styles:   [dynamic]dagda.Label_Style_Entry,
	child_ids:      [dynamic]dagda.Object_Id,
	hover_targets:  [dynamic]dagda.Object_Id,
	row_text_bufs:  [][5][32]u8, // one slot per emitted row
	emitted_cap:    int,
	table_vp:       dagda.Rect,
}

dash_init :: proc(d: ^Dashboard_State, row_count: int, virtualized: bool) {
	d.row_count = row_count
	d.virtualized = virtualized
	d.show_chart = true
	d.hovered_row = -1

	for i in 0 ..< MENU_OPTS {
		d.menu_opts[i] = {
			info = {id = ID_MENU_OPT + dagda.Object_Id(i), role = "dash.menu.opt"},
			text = MENU_LABELS[i],
		}
	}
	d.dropdowns[0] = {
		id      = ID_MENU_BTN,
		kind    = .List,
		options = d.menu_opts[:],
		selected = ID_MENU_OPT,
	}

	d.emitted_cap = virtualized ? 64 : row_count
	d.row_text_bufs = make([][5][32]u8, d.emitted_cap)
	reserve(&d.elements, 64 + d.emitted_cap * 6)
	reserve(&d.graphics, 40 + d.emitted_cap)
	reserve(&d.label_styles, 20 + d.emitted_cap * 5)
	reserve(&d.child_ids, d.emitted_cap * 6)
	reserve(&d.hover_targets, d.emitted_cap)
}

dash_destroy :: proc(d: ^Dashboard_State) {
	delete(d.elements)
	delete(d.graphics)
	delete(d.label_styles)
	delete(d.child_ids)
	delete(d.hover_targets)
	delete(d.row_text_bufs)
}

dash_row_index_of :: proc(data: rawptr, id: dagda.Object_Id) -> (int, bool) {
	d := (^Dashboard_State)(data)
	if u64(id) < u64(ROW_ID_BASE) {
		return 0, false
	}
	row := int((u64(id) - u64(ROW_ID_BASE)) / ROW_ID_STRIDE)
	if row < 0 || row >= d.row_count {
		return 0, false
	}
	return row, true
}

dash_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	d := (^Dashboard_State)(user_data)
	clear(&d.elements)
	clear(&d.graphics)
	clear(&d.label_styles)
	clear(&d.child_ids)
	clear(&d.hover_targets)

	// Header bar (y = 0..48)
	append(&d.elements, dagda.Canvas_Element{
		info   = {id = ID_TITLE, role = "dash.title"},
		kind   = .Label,
		text   = "System Telemetry Dashboard",
		bounds = {16, 10, 320, 28},
	})
	append(&d.label_styles, dagda.Label_Style_Entry{
		id    = ID_TITLE,
		style = {font_size = 18, align = .Left, box = .None},
	})
	append(&d.elements, dagda.Canvas_Element{
		info   = {id = ID_CHART_TOGGLE, role = "dash.toggle_chart"},
		kind   = .Button,
		text   = d.show_chart ? "Hide Chart" : "Show Chart",
		bounds = {960, 8, 140, 32},
	})
	append(&d.elements, dagda.Canvas_Element{
		info   = {id = ID_MENU_BTN, role = "dash.menu"},
		kind   = .Button,
		text   = "Actions",
		bounds = {1112, 8, 148, 32},
	})
	status_txt := fmt.bprintf(d.status_buf[:], "Rows: %d | Chart: %s | Hover: %d", d.row_count, d.show_chart ? "on" : "off", d.hovered_row)
	append(&d.elements, dagda.Canvas_Element{
		info   = {id = ID_STATUS, role = "dash.status"},
		kind   = .Label,
		text   = status_txt,
		bounds = {360, 12, 400, 24},
	})
	append(&d.label_styles, dagda.Label_Style_Entry{
		id    = ID_STATUS,
		style = {font_size = 13, align = .Left, box = .None},
	})

	// 4 KPI cards (y = 56..126)
	card_w := (WIN_W - 32 - 36) / 4
	for i in 0 ..< 4 {
		cx := f32(16) + f32(i) * (card_w + 12)
		bg_id := ID_KPI_BASE + dagda.Object_Id(i * 3)
		t_id := ID_KPI_BASE + dagda.Object_Id(i * 3 + 1)
		v_id := ID_KPI_BASE + dagda.Object_Id(i * 3 + 2)
		append(&d.elements, dagda.Canvas_Element{
			info   = {id = bg_id, role = "kpi.card"},
			kind   = .Rectangle,
			bounds = {cx, 56, card_w, 68},
		})
		append(&d.graphics, sdlhost.Graphic{
			id            = bg_id,
			fill          = {34, 38, 46, 255},
			stroke        = {56, 62, 74, 255},
			stroke_width  = 1,
			corner_radius = 6,
		})
		append(&d.elements, dagda.Canvas_Element{
			info   = {id = t_id, role = "kpi.title"},
			kind   = .Label,
			text   = KPI_TITLES[i],
			bounds = {cx + 12, 64, card_w - 24, 20},
		})
		append(&d.label_styles, dagda.Label_Style_Entry{
			id    = t_id,
			style = {font_size = 12, align = .Left, box = .None},
		})
		append(&d.elements, dagda.Canvas_Element{
			info   = {id = v_id, role = "kpi.value"},
			kind   = .Label,
			text   = KPI_VALUES[i],
			bounds = {cx + 12, 86, card_w - 24, 28},
		})
		append(&d.label_styles, dagda.Label_Style_Entry{
			id    = v_id,
			style = {font_size = 20, align = .Left, box = .None},
		})
	}

	y_cursor := f32(136)

	// Collapsible chart panel (height 180)
	if d.show_chart {
		chart_h := f32(172)
		append(&d.elements, dagda.Canvas_Element{
			info   = {id = ID_CHART_BG, role = "chart.panel"},
			kind   = .Rectangle,
			bounds = {16, y_cursor, WIN_W - 32, chart_h},
		})
		append(&d.graphics, sdlhost.Graphic{
			id            = ID_CHART_BG,
			fill          = {28, 32, 40, 255},
			stroke        = {52, 58, 70, 255},
			stroke_width  = 1,
			corner_radius = 6,
		})
		append(&d.elements, dagda.Canvas_Element{
			info   = {id = ID_CHART_TITLE, role = "chart.title"},
			kind   = .Label,
			text   = "Throughput (24h)",
			bounds = {28, y_cursor + 8, 220, 22},
		})
		append(&d.label_styles, dagda.Label_Style_Entry{
			id    = ID_CHART_TITLE,
			style = {font_size = 13, align = .Left, box = .None},
		})

		bar_area_w := WIN_W - 64
		bar_step := bar_area_w / f32(CHART_BARS)
		bar_w := bar_step - 6
		for b in 0 ..< CHART_BARS {
			bar_id := ID_CHART_BAR + dagda.Object_Id(b)
			frac := f32(((b * 37 + 13) % 85) + 15) / 100.0
			bh := frac * 116
			bx := f32(32) + f32(b) * bar_step
			by := y_cursor + chart_h - 16 - bh
			append(&d.elements, dagda.Canvas_Element{
				info   = {id = bar_id, role = "chart.bar"},
				kind   = .Rectangle,
				bounds = {bx, by, bar_w, bh},
			})
			append(&d.graphics, sdlhost.Graphic{
				id            = bar_id,
				fill          = {74, 158, 255, 255},
				corner_radius = 3,
			})
		}
		y_cursor += chart_h + 12
	}

	// Scrollable table
	d.table_vp = {16, y_cursor, WIN_W - 32, WIN_H - y_cursor - 16}
	first_row := 0
	emit_count := d.row_count
	total_h := f32(d.row_count) * ROW_HEIGHT
	if d.virtualized {
		vis := sdlhost.scroll_visible_rows(ID_TABLE_SCROLL, d.table_vp.height, d.row_count, ROW_HEIGHT, overscan = 2)
		first_row = vis.first
		emit_count = min(vis.count, d.emitted_cap)
		total_h = vis.total_height
	}

	row_w := d.table_vp.width - 16
	for slot in 0 ..< emit_count {
		r := first_row + slot
		ry := f32(r) * ROW_HEIGHT
		base_id := dagda.Object_Id(u64(ROW_ID_BASE) + u64(r) * ROW_ID_STRIDE)

		is_hov := !d.hover_style && r == d.hovered_row
		append(&d.elements, dagda.Canvas_Element{
			info   = {id = base_id, role = "table.row"},
			kind   = .Rectangle,
			bounds = {0, ry, row_w, ROW_HEIGHT - 2},
		})
		HOVER_FILL :: dagda.Color{58, 72, 98, 255}
		bg_color: dagda.Color
		if is_hov {
			bg_color = HOVER_FILL
		} else if r % 2 == 0 {
			bg_color = {30, 34, 42, 255}
		} else {
			bg_color = {25, 28, 35, 255}
		}
		g := sdlhost.Graphic{
			id   = base_id,
			fill = bg_color,
		}
		if d.hover_style {
			g.state_of = base_id
			g.hover_fill = HOVER_FILL
		}
		append(&d.graphics, g)
		append(&d.child_ids, base_id)
		append(&d.hover_targets, base_id)

		c0 := fmt.bprintf(d.row_text_bufs[slot][0][:], "ROW-%05d", r + 1)
		c1 := fmt.bprintf(d.row_text_bufs[slot][1][:], "service-node-%04d", (r * 13) % 9973)
		c2 := fmt.bprintf(d.row_text_bufs[slot][2][:], "%s", STATUS_NAMES[r % 4])
		c3 := fmt.bprintf(d.row_text_bufs[slot][3][:], "%d.%d ms", 10 + (r * 7) % 90, r % 10)
		c4 := fmt.bprintf(d.row_text_bufs[slot][4][:], "%02d:%02d:%02d", (r / 3600) % 24, (r / 60) % 60, r % 60)

		cols := [5]struct {
			x, w: f32,
			txt:  string,
		}{
			{12, 120, c0},
			{148, 340, c1},
			{510, 140, c2},
			{680, 160, c3},
			{880, 180, c4},
		}
		for col, ci in cols {
			cid := dagda.Object_Id(u64(base_id) + u64(ci + 1))
			append(&d.elements, dagda.Canvas_Element{
				info   = {id = cid, role = "table.cell"},
				kind   = .Label,
				text   = col.txt,
				bounds = {col.x, ry + 3, col.w, ROW_HEIGHT - 8},
			})
			append(&d.label_styles, dagda.Label_Style_Entry{
				id    = cid,
				style = {font_size = 13, align = .Left, box = .None},
			})
			append(&d.child_ids, cid)
		}
	}

	if d.virtualized {
		d.scroll[0] = {
			id           = ID_TABLE_SCROLL,
			role         = "table.scroll",
			viewport     = d.table_vp,
			content_size = {d.table_vp.width, total_h},
			child_ids    = d.child_ids[:],
			virtual_list = {
				row_count       = d.row_count,
				row_height      = ROW_HEIGHT,
				row_index_of    = dash_row_index_of,
				row_lookup_data = d,
			},
		}
	} else {
		d.scroll[0] = {
			id           = ID_TABLE_SCROLL,
			role         = "table.scroll",
			viewport     = d.table_vp,
			content_size = {d.table_vp.width, total_h},
			child_ids    = d.child_ids[:],
		}
	}

	sdlhost.set_frame_tables({
		graphics          = d.graphics[:],
		label_styles      = d.label_styles[:],
		scroll_containers = d.scroll[:],
	})
	sdlhost.set_hover_targets(d.hover_targets[:])

	return dagda.Canvas{
		size     = {WIN_W, WIN_H},
		elements = d.elements[:],
	}
}

dash_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	if action != .Activate {
		return false
	}
	d := (^Dashboard_State)(user_data)
	if id == ID_CHART_TOGGLE {
		d.show_chart = !d.show_chart
		return true
	}
	return false
}

dash_hover :: proc(user_data: rawptr, ev: sdlhost.Hover_Event) {
	d := (^Dashboard_State)(user_data)
	next := -1
	if ev.has_target {
		if row, ok := dash_row_index_of(d, ev.target_id); ok {
			next = row
		}
	}
	if next == d.hovered_row {
		return
	}
	d.hovered_row = next
	if !d.hover_style {
		d.hover_dirty = true
		if d.has_rebuild {
			_ = sdlhost.request_rebuild(d.rebuild)
		}
	}
}

dash_dropdown :: proc(user_data: rawptr, c: sdlhost.Dropdown_Choice) -> sdlhost.Dropdown_Result {
	_ = user_data
	_ = c
	return .Accepted
}

// --- 1M-row virtual list benchmark ---

MILLION_ROWS :: 1_000_000
VLIST_CAP    :: 64
VLIST_VP     :: dagda.Rect{16, 16, WIN_W - 32, WIN_H - 32}

VList_State :: struct {
	elements:     [VLIST_CAP * 6]dagda.Canvas_Element,
	graphics:     [VLIST_CAP]sdlhost.Graphic,
	label_styles: [VLIST_CAP * 5]dagda.Label_Style_Entry,
	child_ids:    [VLIST_CAP * 6]dagda.Object_Id,
	text_bufs:    [VLIST_CAP][5][32]u8,
	scroll:       [1]dagda.Scroll_Container,
	target_y:     f32,
	last_visible: int,
}

vlist_row_index_of :: proc(data: rawptr, id: dagda.Object_Id) -> (int, bool) {
	_ = data
	if u64(id) < u64(ROW_ID_BASE) {
		return 0, false
	}
	row := int((u64(id) - u64(ROW_ID_BASE)) / ROW_ID_STRIDE)
	if row < 0 || row >= MILLION_ROWS {
		return 0, false
	}
	return row, true
}

vlist_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	v := (^VList_State)(user_data)
	vis := sdlhost.scroll_visible_rows(ID_TABLE_SCROLL, VLIST_VP.height, MILLION_ROWS, ROW_HEIGHT, overscan = 2)
	count := min(vis.count, VLIST_CAP)
	v.last_visible = count

	row_w := VLIST_VP.width - 16
	en := 0
	gn := 0
	ln := 0
	cn := 0

	for slot in 0 ..< count {
		r := vis.first + slot
		ry := f32(r) * ROW_HEIGHT
		base_id := dagda.Object_Id(u64(ROW_ID_BASE) + u64(r) * ROW_ID_STRIDE)

		v.elements[en] = {
			info   = {id = base_id, role = "vlist.row"},
			kind   = .Rectangle,
			bounds = {0, ry, row_w, ROW_HEIGHT - 2},
		}
		en += 1
		v.graphics[gn] = {
			id   = base_id,
			fill = (r % 2 == 0) ? dagda.Color{30, 34, 42, 255} : dagda.Color{25, 28, 35, 255},
		}
		gn += 1
		v.child_ids[cn] = base_id
		cn += 1

		c0 := fmt.bprintf(v.text_bufs[slot][0][:], "ITEM-%07d", r + 1)
		c1 := fmt.bprintf(v.text_bufs[slot][1][:], "worker-shard-%05d", r % 65536)
		c2 := fmt.bprintf(v.text_bufs[slot][2][:], "%s", STATUS_NAMES[r % 4])
		c3 := fmt.bprintf(v.text_bufs[slot][3][:], "%d.%d ms", 5 + (r * 11) % 95, r % 10)
		c4 := fmt.bprintf(v.text_bufs[slot][4][:], "%02d:%02d:%02d", (r / 3600) % 24, (r / 60) % 60, r % 60)

		cols := [5]struct {
			x, w: f32,
			txt:  string,
		}{
			{12, 130, c0},
			{158, 340, c1},
			{520, 140, c2},
			{690, 160, c3},
			{890, 180, c4},
		}
		for col, ci in cols {
			cid := dagda.Object_Id(u64(base_id) + u64(ci + 1))
			v.elements[en] = {
				info   = {id = cid, role = "vlist.cell"},
				kind   = .Label,
				text   = col.txt,
				bounds = {col.x, ry + 3, col.w, ROW_HEIGHT - 8},
			}
			en += 1
			v.label_styles[ln] = {
				id    = cid,
				style = {font_size = 13, align = .Left, box = .None},
			}
			ln += 1
			v.child_ids[cn] = cid
			cn += 1
		}
	}

	v.scroll[0] = {
		id           = ID_TABLE_SCROLL,
		role         = "vlist.scroll",
		viewport     = VLIST_VP,
		content_size = {VLIST_VP.width, vis.total_height},
		child_ids    = v.child_ids[:cn],
		virtual_list = {
			row_count       = MILLION_ROWS,
			row_height      = ROW_HEIGHT,
			row_index_of    = vlist_row_index_of,
			row_lookup_data = v,
		},
	}

	sdlhost.set_frame_tables({
		graphics          = v.graphics[:gn],
		label_styles      = v.label_styles[:ln],
		scroll_containers = v.scroll[:],
	})

	return dagda.Canvas{
		size     = {WIN_W, WIN_H},
		elements = v.elements[:en],
	}
}

vlist_key :: proc(user_data: rawptr, key: sdlhost.Key, mods: sdlhost.Key_Mods, repeat: bool) -> bool {
	_ = mods
	_ = repeat
	if key != .PageDown {
		return false
	}
	v := (^VList_State)(user_data)
	return sdlhost.scroll_set_offset(ID_TABLE_SCROLL, {0, v.target_y})
}

// --- Helpers ---

read_rss_bytes :: proc() -> i64 {
	// Linux procfs RSS (VmRSS in /proc/self/status is in KiB).
	data, err := os.read_entire_file("/proc/self/status", context.allocator)
	if err != nil {
		return 0
	}
	defer delete(data)
	text := string(data)
	for line in strings.split_lines_iterator(&text) {
		if strings.has_prefix(line, "VmRSS:") {
			rest := strings.trim_space(line[len("VmRSS:"):])
			fields := strings.fields(rest)
			defer delete(fields)
			if len(fields) >= 1 {
				if kib, pok := strconv.parse_i64(fields[0]); pok {
					return kib * 1024
				}
			}
		}
	}
	return 0
}

send_mouse_move :: proc(h: ^sdlhost.Host, x, y: f32) {
	ev: sdl.Event
	ev.type = .MOUSE_MOTION
	ev.motion.x = x
	ev.motion.y = y
	_ = sdlhost.host_dispatch_mouse_event(h, &ev)
}

send_mouse_click :: proc(h: ^sdlhost.Host, x, y: f32) {
	down: sdl.Event
	down.type = .MOUSE_BUTTON_DOWN
	down.button.button = sdl.BUTTON_LEFT
	down.button.x = x
	down.button.y = y
	down.button.clicks = 1
	_ = sdlhost.host_dispatch_mouse_event(h, &down)

	up: sdl.Event
	up.type = .MOUSE_BUTTON_UP
	up.button.button = sdl.BUTTON_LEFT
	up.button.x = x
	up.button.y = y
	up.button.clicks = 1
	_ = sdlhost.host_dispatch_mouse_event(h, &up)
}

send_escape :: proc(h: ^sdlhost.Host) {
	ev: sdl.Event
	ev.type = .KEY_DOWN
	ev.key.key = sdl.K_ESCAPE
	_, _, _ = sdlhost.host_dispatch_key_event(h, &ev)
}

run_dashboard :: proc(row_count: int, virtualized: bool, samples: int, full_suite: bool, hover_only := false) {
	d: Dashboard_State
	dash_init(&d, row_count, virtualized)
	defer dash_destroy(&d)
	d.hover_style = os.get_env("BENCH_HOVER", context.temp_allocator) == "style"

	app := sdlhost.App{
		title       = "Dagda gui-bench Dashboard",
		width       = i32(WIN_W),
		height      = i32(WIN_H),
		user_data   = &d,
		canvas      = dash_canvas,
		handle      = dash_handle,
		on_hover    = dash_hover,
		on_dropdown = dash_dropdown,
		dropdowns   = d.dropdowns[:],
	}

	h := sdlhost.Host{app = app}
	if !sdl.CreateWindowAndRenderer("Dagda gui-bench", i32(WIN_W), i32(WIN_H), {.HIDDEN}, &h.window, &h.renderer) {
		panic(string(sdl.GetError()))
	}
	defer sdl.DestroyWindow(h.window)
	defer sdl.DestroyRenderer(h.renderer)
	if !sdlhost.font_init(&h.font) {
		panic("font unavailable")
	}
	defer sdlhost.font_destroy(&h.font)
	defer dagda.frame_destroy(&h.frame)
	defer dagda.frame_destroy(&h.driver_frame)

	h.viewport = {width = WIN_W, height = WIN_H}
	if !sdlhost.host_rebuild_frame(&h) || !sdlhost.host_render(&h) {
		panic("initial dashboard frame failed")
	}

	renderer_name := string(sdl.GetRendererName(h.renderer))
	fmt.printf("meta,renderer=%s,rows=%d,virtual=%v,elements=%d\n", renderer_name, row_count, virtualized, len(h.frame.elements))

	if full_suite || hover_only {
		// 1. Row hover latency
		for i in -5 ..< samples {
			row_idx := (i + 5) % min(row_count, 12)
			target_y := d.table_vp.y + f32(row_idx) * ROW_HEIGHT + ROW_HEIGHT * 0.5
			d.hover_dirty = false
			start := time.tick_now()
			send_mouse_move(&h, d.table_vp.x + 120, target_y)
			moved := time.tick_since(start)
			if d.hover_dirty {
				if !sdlhost.host_rebuild_frame(&h) {
					panic("hover rebuild failed")
				}
			}
			rebuilt := time.tick_since(start)
			if !sdlhost.host_render(&h) {
				panic("hover render failed")
			}
			elapsed := time.tick_since(start)
			if i >= 0 {
				fmt.printf("sample,row_hover_%d,%d,%d\n", row_count, i, i64(elapsed))
				fmt.printf("split,row_hover_%d,%d,move=%d,rebuild=%d,render=%d\n", row_count, i, i64(moved), i64(rebuilt - moved), i64(elapsed - rebuilt))
			}
		}

	}
	if full_suite {
		// 2. Menu open latency
		for i in -5 ..< samples {
			start := time.tick_now()
			send_mouse_click(&h, 1112 + 40, 8 + 16)
			if !sdlhost.host_render(&h) {
				panic("menu open render failed")
			}
			elapsed := time.tick_since(start)
			if i >= 0 {
				fmt.printf("sample,menu_open_%d,%d,%d\n", row_count, i, i64(elapsed))
			}
			// Close dropdown before next sample
			send_escape(&h)
			_ = sdlhost.host_render(&h)
		}
	}

	// 3. Chart toggle latency
	op_name := virtualized ? fmt.tprintf("chart_toggle_%d_virtual", row_count) : fmt.tprintf("chart_toggle_%d", row_count)
	rebuild_total_ns: i64 = 0
	render_total_ns: i64 = 0
	for i in -5 ..< samples {
		start := time.tick_now()
		send_mouse_click(&h, 960 + 50, 8 + 16)
		after_rebuild := time.tick_now()
		if !sdlhost.host_render(&h) {
			panic("chart toggle render failed")
		}
		after_render := time.tick_now()
		elapsed := time.tick_diff(start, after_render)
		if i >= 0 {
			rebuild_total_ns += i64(time.tick_diff(start, after_rebuild))
			render_total_ns += i64(time.tick_diff(after_rebuild, after_render))
			fmt.printf("sample,%s,%d,%d\n", op_name, i, i64(elapsed))
		}
	}
	if samples > 0 {
		fmt.printf("breakdown,%s,rebuild_ms=%.2f,render_ms=%.2f\n",
			op_name,
			f64(rebuild_total_ns) / f64(samples) / 1e6,
			f64(render_total_ns) / f64(samples) / 1e6,
		)
	}

	rss := read_rss_bytes()
	fmt.printf("rss,%d\n", rss)
}

run_scroll_1m :: proc(frames: int) {
	v: VList_State
	app := sdlhost.App{
		title     = "Dagda gui-bench 1M Scroll",
		width     = i32(WIN_W),
		height    = i32(WIN_H),
		user_data = &v,
		canvas    = vlist_canvas,
		on_key    = vlist_key,
	}

	h := sdlhost.Host{app = app}
	if !sdl.CreateWindowAndRenderer("Dagda 1M Scroll", i32(WIN_W), i32(WIN_H), {.HIDDEN}, &h.window, &h.renderer) {
		panic(string(sdl.GetError()))
	}
	defer sdl.DestroyWindow(h.window)
	defer sdl.DestroyRenderer(h.renderer)
	if !sdlhost.font_init(&h.font) {
		panic("font unavailable")
	}
	defer sdlhost.font_destroy(&h.font)
	defer dagda.frame_destroy(&h.frame)
	defer dagda.frame_destroy(&h.driver_frame)

	h.viewport = {width = WIN_W, height = WIN_H}
	if !sdlhost.host_rebuild_frame(&h) || !sdlhost.host_render(&h) {
		panic("initial vlist frame failed")
	}

	renderer_name := string(sdl.GetRendererName(h.renderer))
	fmt.printf("meta,renderer=%s,rows=%d,virtual=true,elements=%d\n", renderer_name, MILLION_ROWS, len(h.frame.elements))

	max_y := f32(MILLION_ROWS) * ROW_HEIGHT - VLIST_VP.height

	// Warmup
	for i in 0 ..< 5 {
		v.target_y = f32(i * 120)
		ev: sdl.Event
		ev.type = .KEY_DOWN
		ev.key.key = sdl.K_PAGEDOWN
		_, _, _ = sdlhost.host_dispatch_key_event(&h, &ev)
		_ = sdlhost.host_rebuild_frame(&h)
		_ = sdlhost.host_render(&h)
	}

	// Measured frames: simulate continuous scrolling across 1,000,000 rows
	for i in 0 ..< frames {
		// Smooth scroll step + occasional large jumps across the 1M range
		row_pos := (i * 4127) % (MILLION_ROWS - 40)
		v.target_y = min(f32(row_pos) * ROW_HEIGHT + 7.5, max_y)

		start := time.tick_now()
		ev: sdl.Event
		ev.type = .KEY_DOWN
		ev.key.key = sdl.K_PAGEDOWN
		_, _, _ = sdlhost.host_dispatch_key_event(&h, &ev)
		if !sdlhost.host_rebuild_frame(&h) || !sdlhost.host_render(&h) {
			panic("scroll frame failed")
		}
		elapsed := time.tick_since(start)
		fmt.printf("sample,scroll_1m,%d,%d\n", i, i64(elapsed))
	}

	rss := read_rss_bytes()
	fmt.printf("rss,%d\n", rss)
}

// run_dashboard_app runs the 3,000-row dashboard through sdlhost.run, the
// path a real app takes (dirty-region repaint, vsync pacing, driver), so a
// harness can drive it over the socket (--socket PATH) and read each frame's
// timings from the perf op. BENCH_HOVER=style|rebuild as above.
run_dashboard_app :: proc(row_count: int, args: []string) -> int {
	d: Dashboard_State
	dash_init(&d, row_count, false)
	defer dash_destroy(&d)
	d.hover_style = os.get_env("BENCH_HOVER", context.temp_allocator) == "style"
	opts, ok := sdlhost.parse_cli_args(args)
	if !ok {
		fmt.eprintln("usage: gui-bench dashboard-3000-app [--socket <path>]")
		return 2
	}
	app := sdlhost.App{
		title       = "Dagda gui-bench Dashboard",
		width       = i32(WIN_W),
		height      = i32(WIN_H),
		user_data   = &d,
		canvas      = dash_canvas,
		handle      = dash_handle,
		on_hover    = dash_hover,
		on_dropdown = dash_dropdown,
		dropdowns   = d.dropdowns[:],
		on_ready    = proc(user_data: rawptr, handle: sdlhost.Rebuild_Handle) {
			d := (^Dashboard_State)(user_data)
			d.rebuild, d.has_rebuild = handle, true
		},
	}
	return sdlhost.run(app, opts)
}

main :: proc() {
	if len(os.args) < 2 {
		fmt.eprintln("usage: gui-bench <dashboard-30|dashboard-3000|dashboard-3000-hover|dashboard-3000-virtual|scroll-1m> [samples]")
		os.exit(2)
	}
	mode := os.args[1]
	samples := 60
	if len(os.args) >= 3 {
		if v, ok := strconv.parse_int(os.args[2]); ok && v > 0 {
			samples = v
		}
	}

	if !sdl.Init({.VIDEO}) {
		panic(string(sdl.GetError()))
	}
	defer sdl.Quit()

	switch mode {
	case "dashboard-30":
		run_dashboard(30, false, samples, true)
	case "dashboard-3000":
		run_dashboard(3000, false, samples, false)
	case "dashboard-3000-virtual":
		run_dashboard(3000, true, samples, false)
	case "dashboard-3000-hover":
		run_dashboard(3000, false, samples, false, hover_only = true)
	case "dashboard-300-app":
		os.exit(run_dashboard_app(300, os.args[2:]))
	case "dashboard-3000-app":
		os.exit(run_dashboard_app(3000, os.args[2:]))
	case "scroll-1m":
		run_scroll_1m(samples)
	case:
		fmt.eprintf("unknown mode: %s\n", mode)
		os.exit(2)
	}
}
