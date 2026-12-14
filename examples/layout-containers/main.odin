// layout-containers demonstrates Dagda's canvas layout containers (#338):
//   - Row, Column, Stack (overlay), and Wrap (wrapping chip row)
//   - Resizable split pane driven by pointer drag on the divider handle
//   - Scrolling column of variable-height message bubbles measured through
//     sdlhost.measure_text / measure_styled_text (with wrap_text_targets and
//     styled_texts)
//   - Multiline composer that grows from 1 to 5 lines and then scrolls
//   - Right-to-left (RTL) mirroring (global toggle + per-bubble Auto direction)
//
// stdout: READY on startup, plus event lines on split resize, RTL toggle,
// channel switch, composer commit, and message send.
package main

import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import "core:strings"
import "core:unicode/utf8"
import "dagda:dagda"
import "dagda:dagda/driver"
import "dagda:dagda/sdlhost"

DEFAULT_W :: f32(900)
DEFAULT_H :: f32(620)
OUTER_PAD :: f32(8)
SPLITTER_W :: f32(8)
SCROLLBAR_GUTTER :: f32(14)

ID_ROOT_BG      :: dagda.Object_Id(1)
ID_SIDEBAR_BG   :: dagda.Object_Id(2)
ID_CHAN_CHAT    :: dagda.Object_Id(10)
ID_CHAN_UI      :: dagda.Object_Id(11)
ID_CHAN_RTL     :: dagda.Object_Id(12)
ID_SPLITTER     :: dagda.Object_Id(20)
ID_SPLITTER_BAR :: dagda.Object_Id(21)
ID_MAIN_BG      :: dagda.Object_Id(22)
ID_HEADER_TITLE :: dagda.Object_Id(30)
ID_RTL_TOGGLE   :: dagda.Object_Id(31)
ID_LIST_VP      :: dagda.Object_Id(40)
ID_SCROLL       :: dagda.Object_Id(41)
ID_COMPOSER     :: dagda.Object_Id(50)
ID_SEND         :: dagda.Object_Id(51)

MSG_BASE_ID     :: dagda.Object_Id(1000)
MSG_STRIDE      :: u64(16)
MAX_MESSAGES    :: 16
MAX_CHIPS       :: 5

// Generous fixed capacities for borrowed tables.
MAX_ELEMENTS    :: 256
MAX_GRAPHICS    :: 64
MAX_LBL_STYLES  :: 192
MAX_WRAP_IDS    :: 32
MAX_CHILD_IDS   :: 224
MAX_LAYOUT_NODES :: 512

EDIT_REPLACE_TEXT :: "replace_text"

Message :: struct {
	author:   string,
	time:     string,
	body:     string,
	outgoing: bool,
	pinned:   bool,
	styled:   bool,
	rtl_auto: bool,
	chips:    [MAX_CHIPS]string,
	n_chips:  int,
}

App_State :: struct {
	allocator:      mem.Allocator,
	active_channel: int, // 0=#chat, 1=#ui, 2=#rtl
	rtl:            bool,
	split_width:    f32,
	dragging_split: bool,
	drag_start_x:   f32,
	drag_start_w:   f32,
	last_sidebar_w: f32,
	last_win_w:     f32,

	composer_text:  string,
	composer_rev:   dagda.Revision,
	composer_undo:  [dynamic]string,

	messages:       [MAX_MESSAGES]Message,
	n_messages:     int,
	owned_bodies:   [dynamic]string,

	// Borrowed host tables (fixed backing storage for the run).
	elements:       [MAX_ELEMENTS]dagda.Canvas_Element,
	graphics:       [MAX_GRAPHICS]sdlhost.Graphic,
	label_styles:   [MAX_LBL_STYLES]dagda.Label_Style_Entry,
	styled_spans:   [2]dagda.Text_Style_Span,
	styled_list:    [1]dagda.Styled_Text_Entry,
	wrap_ids:       [MAX_WRAP_IDS]dagda.Object_Id,
	scroll_kids:    [MAX_CHILD_IDS]dagda.Object_Id,
	scroll_list:    [1]dagda.Scroll_Container,
	editable_ids:   [1]dagda.Object_Id,
	multiline_ids:  [1]dagda.Object_Id,
	placeholders:   [1]sdlhost.Text_Placeholder,
	a11y_nodes:     [2]sdlhost.Accessibility_Node,
	edits:          [1]dagda.Advertised_Edit,
	palette:        dagda.Palette,

	// Layout node arena refilled on every build.
	nodes:          [MAX_LAYOUT_NODES]dagda.Layout_Node,
	n_nodes:        int,
}

Theme :: struct {
	bg:           dagda.Color,
	sidebar_bg:   dagda.Color,
	main_bg:      dagda.Color,
	list_bg:      dagda.Color,
	splitter:     dagda.Color,
	splitter_bar: dagda.Color,
	bubble_in:    dagda.Color,
	bubble_out:   dagda.Color,
	bubble_edge:  dagda.Color,
	text:         dagda.Color,
	muted:        dagda.Color,
	accent:       dagda.Color,
	badge_text:   dagda.Color,
}

theme_for :: proc(scheme: dagda.Color_Scheme) -> Theme {
	if scheme == .Light {
		return {
			bg           = {232, 236, 243, 255},
			sidebar_bg   = {241, 244, 249, 255},
			main_bg      = {248, 250, 253, 255},
			list_bg      = {238, 242, 248, 255},
			splitter     = {224, 230, 239, 255},
			splitter_bar = {148, 160, 178, 255},
			bubble_in    = {255, 255, 255, 255},
			bubble_out   = {221, 236, 255, 255},
			bubble_edge  = {195, 206, 222, 255},
			text         = {24, 30, 42, 255},
			muted        = {88, 98, 118, 255},
			accent       = {26, 95, 204, 255},
			badge_text   = {18, 72, 164, 255},
		}
	}
	return {
		bg           = {18, 21, 28, 255},
		sidebar_bg   = {24, 29, 39, 255},
		main_bg      = {28, 33, 44, 255},
		list_bg      = {21, 25, 34, 255},
		splitter     = {34, 41, 55, 255},
		splitter_bar = {92, 106, 130, 255},
		bubble_in    = {37, 44, 58, 255},
		bubble_out   = {33, 56, 86, 255},
		bubble_edge  = {62, 74, 96, 255},
		text         = {236, 241, 249, 255},
		muted        = {160, 173, 194, 255},
		accent       = {122, 184, 255, 255},
		badge_text   = {255, 216, 120, 255},
	}
}

state_init :: proc(st: ^App_State, allocator := context.allocator) {
	st^ = {
		allocator     = allocator,
		split_width   = 180,
		editable_ids  = {ID_COMPOSER},
		multiline_ids = {ID_COMPOSER},
		placeholders  = {{id = ID_COMPOSER, text = "Write a message..."}},
		a11y_nodes    = {
			{id = ID_COMPOSER, role = .Text_Field, name = "Message composer"},
			{id = ID_SPLITTER, role = .Label, name = "Resize sidebar"},
		},
		edits = {
			{object_id = ID_COMPOSER, edit = EDIT_REPLACE_TEXT, argument = .Text},
		},
	}
	st.composer_undo.allocator = allocator
	st.owned_bodies.allocator = allocator
	st.composer_text = strings.clone("", allocator)

	st.messages[0] = {
		author   = "Ada",
		time     = "09:10",
		body     = "Morning team! Ready to test the new layout containers?",
		outgoing = false,
	}
	st.messages[1] = {
		author   = "Sam",
		time     = "09:12",
		body     = "Yes. Rows, columns, stacks, and wrap rows now compute plain Canvas_Element bounds from measured text, so every bubble grows cleanly when the split pane moves.",
		outgoing = true,
		chips    = {"+1 3", "Ship 2", "Nice 1", "LGTM 4", "QA 2"},
		n_chips  = 5,
	}
	st.messages[2] = {
		author   = "Ada",
		time     = "09:14",
		body     = "Pinned note: Styled text spans and overlay badges sit inside a Stack container while wrapped lines measure through the shared text engine.",
		outgoing = false,
		pinned   = true,
		styled   = true,
		chips    = {0 = "Docs 2", 1 = "Pin 1"},
		n_chips  = 2,
	}
	st.messages[3] = {
		author   = "نادية",
		time     = "09:16",
		body     = "مرحبا بالفريق! هذا نص عربي يلتف داخل الفقاعة ويعكس الصفوف تلقائيا.",
		outgoing = false,
		rtl_auto = true,
		chips    = {0 = "+1 2", 1 = "RTL 3", 2 = "OK 1"},
		n_chips  = 3,
	}
	st.messages[4] = {
		author   = "Sam",
		time     = "09:18",
		body     = "Try dragging the split divider or typing five lines in the composer below: the composer grows up to five lines and then scrolls inside its box.",
		outgoing = true,
	}
	st.messages[5] = {
		author   = "Ada",
		time     = "09:20",
		body     = "Short reply.",
		outgoing = false,
		chips    = {0 = "OK 1"},
		n_chips  = 1,
	}
	st.n_messages = 6
}

state_destroy :: proc(st: ^App_State) {
	a := st.allocator
	delete(st.composer_text, a)
	for prev in st.composer_undo {
		delete(prev, a)
	}
	delete(st.composer_undo)
	for body in st.owned_bodies {
		delete(body, a)
	}
	delete(st.owned_bodies)
	st^ = {}
}

alloc_nodes :: proc(st: ^App_State, items: []dagda.Layout_Node) -> []dagda.Layout_Node {
	n := len(items)
	if n == 0 || st.n_nodes + n > len(st.nodes) {
		return nil
	}
	dst := st.nodes[st.n_nodes : st.n_nodes + n]
	copy(dst, items)
	st.n_nodes += n
	return dst
}

channel_name :: proc(ch: int) -> string {
	switch ch {
	case 0: return "#chat"
	case 1: return "#ui"
	case 2: return "#rtl"
	}
	return "#chat"
}

sidebar_bounds_for_window :: proc(win_w: f32) -> (lo, hi: f32) {
	lo = 104
	hi = max(lo, math.floor(win_w * 0.40))
	if win_w < 460 {
		hi = min(hi, 120)
	}
	return lo, hi
}

build_canvas :: proc(ud: rawptr) -> dagda.Canvas {
	st := (^App_State)(ud)
	vp, has_vp := sdlhost.current_viewport()
	win := has_vp ? vp : dagda.Size{DEFAULT_W, DEFAULT_H}
	st.last_win_w = win.width

	ap := sdlhost.system_appearance()
	th := theme_for(ap.color_scheme)
	ts := ap.text_scale
	st.palette = {
		background       = th.bg,
		sheet            = th.bg,
		label_fill       = th.bubble_in,
		label_border     = th.bubble_edge,
		label_text       = th.text,
		field_background = th.bubble_in,
		field_text       = th.text,
		field_caret      = th.accent,
	}

	title_px := 14 * ts
	body_px := 13 * ts
	meta_px := 11 * ts
	chip_px := 11 * ts
	badge_px := 10 * ts

	// Reset table cursors.
	st.n_nodes = 0
	ne := 0
	ng := 0
	nls := 0
	nw := 0
	nk := 0
	has_styled := false

	add_el :: proc(st: ^App_State, ne: ^int, el: dagda.Canvas_Element) -> int {
		idx := ne^
		if idx >= len(st.elements) {
			return -1
		}
		st.elements[idx] = el
		ne^ = idx + 1
		return idx
	}
	add_gfx :: proc(st: ^App_State, ng: ^int, g: sdlhost.Graphic) {
		if ng^ < len(st.graphics) {
			st.graphics[ng^] = g
			ng^ += 1
		}
	}
	add_ls :: proc(st: ^App_State, nls: ^int, e: dagda.Label_Style_Entry) {
		if nls^ < len(st.label_styles) {
			st.label_styles[nls^] = e
			nls^ += 1
		}
	}
	add_wrap :: proc(st: ^App_State, nw: ^int, id: dagda.Object_Id) {
		if nw^ < len(st.wrap_ids) {
			st.wrap_ids[nw^] = id
			nw^ += 1
		}
	}

	// 1. Background canvas element (fills window via Stack).
	idx_root_bg := add_el(st, &ne, {info = {id = ID_ROOT_BG, role = "workspace.bg"}, kind = .Rectangle})
	add_gfx(st, &ng, {id = ID_ROOT_BG, fill = th.bg})

	// 2. Sidebar elements.
	idx_sb_bg := add_el(st, &ne, {info = {id = ID_SIDEBAR_BG, role = "sidebar.bg"}, kind = .Rectangle})
	add_gfx(st, &ng, {id = ID_SIDEBAR_BG, fill = th.sidebar_bg, stroke = th.bubble_edge, stroke_width = 1, corner_radius = 8})

	idx_ch0 := add_el(st, &ne, {info = {id = ID_CHAN_CHAT, role = "channel.chat"}, kind = .Button, text = "#chat"})
	idx_ch1 := add_el(st, &ne, {info = {id = ID_CHAN_UI, role = "channel.ui"}, kind = .Button, text = "#ui"})
	idx_ch2 := add_el(st, &ne, {info = {id = ID_CHAN_RTL, role = "channel.rtl"}, kind = .Button, text = "#rtl"})

	// 3. Splitter handle (Stack of interactive hit rect + visual grip bar).
	idx_split := add_el(st, &ne, {info = {id = ID_SPLITTER, role = "split.handle"}, kind = .Rectangle})
	add_gfx(st, &ng, {id = ID_SPLITTER, fill = th.splitter, corner_radius = 4})
	idx_split_bar := add_el(st, &ne, {info = {id = ID_SPLITTER_BAR, role = "split.grip"}, kind = .Rectangle})
	add_gfx(st, &ng, {id = ID_SPLITTER_BAR, fill = th.splitter_bar, corner_radius = 2})

	// 4. Main pane background, header, list viewport, composer, and Send button.
	idx_main_bg := add_el(st, &ne, {info = {id = ID_MAIN_BG, role = "main.bg"}, kind = .Rectangle})
	add_gfx(st, &ng, {id = ID_MAIN_BG, fill = th.main_bg, stroke = th.bubble_edge, stroke_width = 1, corner_radius = 8})

	idx_title := add_el(st, &ne, {info = {id = ID_HEADER_TITLE, role = "header.title"}, kind = .Label, text = channel_name(st.active_channel)})
	add_ls(st, &nls, {id = ID_HEADER_TITLE, style = {box = .None, inset = f32(2), font_size = title_px, color = th.text, align = .Left, valign = .Middle}})

	idx_rtl_btn := add_el(st, &ne, {info = {id = ID_RTL_TOGGLE, role = "controls.rtl"}, kind = .Button, text = st.rtl ? "LTR" : "RTL"})

	idx_list_vp := add_el(st, &ne, {info = {id = ID_LIST_VP, role = "timeline.viewport"}, kind = .Rectangle})
	add_gfx(st, &ng, {id = ID_LIST_VP, fill = th.list_bg, stroke = th.bubble_edge, stroke_width = 1, corner_radius = 8})

	idx_composer := add_el(st, &ne, {info = {id = ID_COMPOSER, role = "composer.input"}, kind = .Label, text = st.composer_text})
	add_wrap(st, &nw, ID_COMPOSER)

	idx_send := add_el(st, &ne, {info = {id = ID_SEND, role = "composer.send"}, kind = .Button, text = "Send"})

	// 5. Declare outer layout tree (Split Pane Row -> Sidebar Stack + Splitter Stack + Main Stack).
	lo_w, hi_w := sidebar_bounds_for_window(win.width)
	sidebar_w := clamp(st.split_width, lo_w, hi_w)
	st.last_sidebar_w = sidebar_w

	root_dir := st.rtl ? dagda.Layout_Direction.RTL : dagda.Layout_Direction.LTR

	sb_btns := alloc_nodes(st, {
		dagda.layout_element(idx_ch0, height = dagda.layout_fixed(36)),
		dagda.layout_element(idx_ch1, height = dagda.layout_fixed(36)),
		dagda.layout_element(idx_ch2, height = dagda.layout_fixed(36)),
	})
	sb_stack_kids := alloc_nodes(st, {
		dagda.layout_element(idx_sb_bg, width = dagda.layout_percent(100), height = dagda.layout_percent(100)),
		dagda.layout_column(sb_btns, gap = 8, padding = dagda.layout_padding_all(8), align = .Stretch),
	})
	sidebar_node := dagda.layout_stack(
		sb_stack_kids,
		align = .Stretch,
		width = dagda.layout_fixed(sidebar_w),
		height = dagda.layout_percent(100),
	)

	splitter_kids := alloc_nodes(st, {
		dagda.layout_element(idx_split, width = dagda.layout_percent(100), height = dagda.layout_percent(100)),
		dagda.layout_element(idx_split_bar, width = dagda.layout_fixed(2), height = dagda.layout_fixed(44), align_self = .Center, valign = .Center),
	})
	splitter_node := dagda.layout_stack(
		splitter_kids,
		align = .Center,
		width = dagda.layout_fixed(SPLITTER_W),
		height = dagda.layout_percent(100),
	)

	// Header is a Wrap row so title + RTL toggle sit on one line when wide and
	// wrap cleanly at 360px / text_scale=4 without clipping or overflow.
	header_kids := alloc_nodes(st, {
		dagda.layout_element(idx_title, height = dagda.layout_fixed(math.ceil(title_px * 1.35))),
		dagda.layout_element(idx_rtl_btn, width = dagda.layout_fixed(66), height = dagda.layout_fixed(34)),
	})
	header_node := dagda.layout_wrap(
		header_kids,
		gap = 8,
		cross_gap = f32(6),
		align = .Center,
		justify = .Space_Between,
	)

	// Composer grows smoothly from 1 line to 5 lines and then scrolls inside.
	composer_line_h := math.ceil(f32(24) * 1.35)
	composer_min_h := composer_line_h + 24
	composer_max_h := 5 * composer_line_h + 24
	composer_kids := alloc_nodes(st, {
		dagda.layout_element(
			idx_composer,
			grow = 1,
			shrink = 1,
			min_width = 100,
			min_height = composer_min_h,
			max_height = composer_max_h,
		),
		dagda.layout_element(idx_send, width = dagda.layout_fixed(76), height = dagda.layout_fixed(38)),
	})
	composer_row := dagda.layout_row(composer_kids, gap = 8, align = .End)

	main_col_kids := alloc_nodes(st, {
		header_node,
		dagda.layout_element(idx_list_vp, grow = 1, shrink = 1, min_height = 120),
		composer_row,
	})
	main_stack_kids := alloc_nodes(st, {
		dagda.layout_element(idx_main_bg, width = dagda.layout_percent(100), height = dagda.layout_percent(100)),
		dagda.layout_column(main_col_kids, gap = 8, padding = dagda.layout_padding_all(10), align = .Stretch),
	})
	main_node := dagda.layout_stack(
		main_stack_kids,
		align = .Stretch,
		grow = 1,
		shrink = 1,
		min_width = 180,
		height = dagda.layout_percent(100),
	)

	split_kids := alloc_nodes(st, {sidebar_node, splitter_node, main_node})
	split_row := dagda.layout_row(
		split_kids,
		gap = 6,
		padding = dagda.layout_padding_all(OUTER_PAD),
		align = .Stretch,
		width = dagda.layout_percent(100),
		height = dagda.layout_percent(100),
		direction = root_dir,
	)
	root_kids := alloc_nodes(st, {
		dagda.layout_element(idx_root_bg, width = dagda.layout_percent(100), height = dagda.layout_percent(100)),
		split_row,
	})
	outer_root := dagda.layout_stack(root_kids, align = .Stretch)

	// 6. Build variable-height message bubbles inside the scrolling column.
	// First compute the outer layout so we know the exact scroll viewport width.
	// Note: wrap_ids / label_styles must be populated before layout_canvas runs.
	outer_count := ne
	bubble_nodes_buf: [MAX_MESSAGES]dagda.Layout_Node
	n_bubbles := 0

	// Resolve outer layout first (only references elements[0:outer_count]).
	for i in nw ..< len(st.wrap_ids) { st.wrap_ids[i] = 0 }
	for i in nls ..< len(st.label_styles) { st.label_styles[i] = {} }
	outer_canvas := dagda.Canvas{size = win, elements = st.elements[:outer_count]}
	_ = sdlhost.layout_canvas(&outer_canvas, outer_root)
	list_vp := st.elements[idx_list_vp].bounds

	content_w := max(list_vp.width - SCROLLBAR_GUTTER, 80)
	bubble_max_w := content_w < 360 ? content_w - 16 : math.floor((content_w - 16) * 0.78)
	bubble_max_w = max(bubble_max_w, 80)

	meta_h := math.ceil(meta_px * 1.35)
	chip_h := math.ceil(chip_px * 1.35) + 8
	badge_h := math.ceil(badge_px * 1.35) + 6

	for mi in 0 ..< st.n_messages {
		msg := st.messages[mi]
		base_id := dagda.Object_Id(u64(MSG_BASE_ID) + u64(mi) * MSG_STRIDE)
		id_bg := base_id
		id_author := base_id + 1
		id_time := base_id + 2
		id_body := base_id + 3
		id_badge := base_id + 9

		bg_fill := msg.outgoing ? th.bubble_out : th.bubble_in
		idx_bg := add_el(st, &ne, {info = {id = id_bg, role = "bubble.bg"}, kind = .Rectangle})
		add_gfx(st, &ng, {id = id_bg, fill = bg_fill, stroke = th.bubble_edge, stroke_width = 1, corner_radius = 12})
		st.scroll_kids[nk] = id_bg; nk += 1

		idx_author := add_el(st, &ne, {info = {id = id_author, role = "bubble.author"}, kind = .Label, text = msg.author})
		add_ls(st, &nls, {id = id_author, style = {box = .None, inset = f32(2), font_size = meta_px, color = th.accent, align = .Left, valign = .Middle}})
		st.scroll_kids[nk] = id_author; nk += 1

		idx_time := add_el(st, &ne, {info = {id = id_time, role = "bubble.time"}, kind = .Label, text = msg.time})
		add_ls(st, &nls, {id = id_time, style = {box = .None, inset = f32(2), font_size = meta_px, color = th.muted, align = .Right, valign = .Middle}})
		st.scroll_kids[nk] = id_time; nk += 1

		bubble_rtl := st.rtl || (msg.rtl_auto && dagda.layout_direction_for_text(msg.body) == .RTL)
		body_align := bubble_rtl ? dagda.Label_H_Align.Right : dagda.Label_H_Align.Left
		idx_body := add_el(st, &ne, {info = {id = id_body, role = "bubble.body"}, kind = .Label, text = msg.body})
		add_ls(st, &nls, {id = id_body, style = {box = .None, font_size = body_px, color = th.text, align = body_align, valign = .Top}})
		add_wrap(st, &nw, id_body)
		st.scroll_kids[nk] = id_body; nk += 1

		if msg.styled && !has_styled {
			st.styled_spans = {
				{start = 0, end = 12, style = {bold = true, color = th.accent}},
				{start = 13, end = 31, style = {italic = true}},
			}
			st.styled_list[0] = {id = id_body, spans = st.styled_spans[:]}
			has_styled = true
		}

		// Bubble inner column: meta row + wrapped body + optional wrap row of reaction chips.
		inner_items_buf: [3]dagda.Layout_Node
		n_inner := 0

		meta_kids := alloc_nodes(st, {
			dagda.layout_element(idx_author, height = dagda.layout_fixed(meta_h)),
			dagda.layout_element(idx_time, height = dagda.layout_fixed(meta_h)),
		})
		inner_items_buf[n_inner] = dagda.layout_row(meta_kids, gap = 8, justify = .Space_Between, align = .Center)
		n_inner += 1

		inner_items_buf[n_inner] = dagda.layout_element(idx_body)
		n_inner += 1

		if msg.n_chips > 0 {
			chip_nodes_buf: [MAX_CHIPS]dagda.Layout_Node
			for ci in 0 ..< msg.n_chips {
				id_chip := base_id + dagda.Object_Id(4 + ci)
				idx_chip := add_el(st, &ne, {info = {id = id_chip, role = "bubble.chip"}, kind = .Label, text = msg.chips[ci]})
				add_ls(st, &nls, {id = id_chip, style = {box = .Box, inset = f32(6), font_size = chip_px, color = th.text, align = .Center, valign = .Middle}})
				st.scroll_kids[nk] = id_chip; nk += 1
				chip_nodes_buf[ci] = dagda.layout_element(idx_chip, height = dagda.layout_fixed(chip_h))
			}
			chip_slice := alloc_nodes(st, chip_nodes_buf[:msg.n_chips])
			inner_items_buf[n_inner] = dagda.layout_wrap(chip_slice, gap = 6, cross_gap = f32(6), align = .Center)
			n_inner += 1
		}

		inner_slice := alloc_nodes(st, inner_items_buf[:n_inner])
		inner_col := dagda.layout_column(inner_slice, gap = 4, padding = dagda.layout_padding_xy(10, 8), align = .Stretch)

		stack_buf: [3]dagda.Layout_Node
		n_stack := 0
		stack_buf[n_stack] = dagda.layout_element(idx_bg, width = dagda.layout_percent(100), height = dagda.layout_percent(100))
		n_stack += 1
		stack_buf[n_stack] = inner_col
		n_stack += 1

		if msg.pinned {
			idx_badge := add_el(st, &ne, {info = {id = id_badge, role = "bubble.badge"}, kind = .Label, text = "PIN"})
			add_ls(st, &nls, {id = id_badge, style = {box = .Box, inset = f32(6), font_size = badge_px, color = th.badge_text, align = .Center, valign = .Middle}})
			st.scroll_kids[nk] = id_badge; nk += 1
			stack_buf[n_stack] = dagda.layout_element(idx_badge, height = dagda.layout_fixed(badge_h), align_self = .End, valign = .End)
			n_stack += 1
		}

		stack_slice := alloc_nodes(st, stack_buf[:n_stack])
		b_dir := msg.rtl_auto ? dagda.layout_direction_for_text(msg.body) : dagda.Layout_Direction.Inherit
		b_align := msg.outgoing ? dagda.Layout_Align.End : dagda.Layout_Align.Start
		bubble_nodes_buf[n_bubbles] = dagda.layout_stack(
			stack_slice,
			align = .Stretch,
			max_width = bubble_max_w,
			align_self = b_align,
			direction = b_dir,
		)
		n_bubbles += 1
	}

	// Pad remaining unused borrowed table slots.
	for i in ng ..< len(st.graphics) { st.graphics[i] = {} }
	for i in nls ..< len(st.label_styles) { st.label_styles[i] = {} }
	for i in nw ..< len(st.wrap_ids) { st.wrap_ids[i] = 0 }
	if !has_styled {
		st.styled_list[0] = {}
	}

	// Measure and place the scrolling column of variable-height bubbles in
	// content coordinates ({0, 0, content_w, content_h}).
	bubbles_slice := alloc_nodes(st, bubble_nodes_buf[:n_bubbles])
	timeline_col := dagda.layout_column(
		bubbles_slice,
		gap = 10,
		padding = dagda.layout_padding_all(8),
		align = .Start,
		direction = root_dir,
	)

	full_canvas := dagda.Canvas{size = win, elements = st.elements[:ne]}
	content_sz, _ := sdlhost.layout_measure_canvas(full_canvas, timeline_col, avail_width = content_w)
	content_h := max(content_sz.height, list_vp.height)
	_ = sdlhost.layout_canvas_in_rect(&full_canvas, timeline_col, {0, 0, content_w, content_h})

	st.scroll_list[0] = {
		id           = ID_SCROLL,
		role         = "timeline.scroll",
		viewport     = list_vp,
		content_size = {content_w, content_sz.height},
		child_ids    = st.scroll_kids[:nk],
	}

	return full_canvas
}

composer_replace :: proc(st: ^App_State, new_text: string) -> bool {
	if !utf8.valid_string(new_text) || strings.contains_rune(new_text, '\r') {
		return false
	}
	if new_text == st.composer_text {
		return false
	}
	cloned, err := strings.clone(new_text, st.allocator)
	if err != nil {
		return false
	}
	_, push_err := append(&st.composer_undo, st.composer_text)
	if push_err != nil {
		delete(cloned, st.allocator)
		return false
	}
	st.composer_text = cloned
	st.composer_rev += 1
	return true
}

composer_commit :: proc(ud: rawptr, id: dagda.Object_Id, new_text: string) -> bool {
	if id != ID_COMPOSER {
		return false
	}
	st := (^App_State)(ud)
	if !composer_replace(st, new_text) {
		return false
	}
	fmt.printf("COMPOSER rev=%d lines=%d\n", u64(st.composer_rev), strings.count(st.composer_text, "\n") + 1)
	_ = os.flush(os.stdout)
	return true
}

composer_undo :: proc(ud: rawptr, id: dagda.Object_Id) -> bool {
	if id != ID_COMPOSER {
		return false
	}
	st := (^App_State)(ud)
	if len(st.composer_undo) == 0 {
		return false
	}
	delete(st.composer_text, st.allocator)
	st.composer_text = pop(&st.composer_undo)
	st.composer_rev += 1
	return true
}

composer_revision :: proc(ud: rawptr, id: dagda.Object_Id) -> (dagda.Revision, bool) {
	if id != ID_COMPOSER {
		return 0, false
	}
	return (^App_State)(ud).composer_rev, true
}

composer_edit :: proc(ud: rawptr, target: dagda.Action_Target, edit: string, arg: dagda.Edit_Argument) -> dagda.Edit_Result {
	st := (^App_State)(ud)
	if target.id != ID_COMPOSER {
		return .Unknown_Object
	}
	if edit != EDIT_REPLACE_TEXT || arg.kind != .Text {
		return .Not_Handled
	}
	if target.base_revision != st.composer_rev {
		return .Stale_Revision
	}
	if !composer_replace(st, arg.text) {
		return .Not_Handled
	}
	fmt.printf("EDIT rev=%d lines=%d\n", u64(st.composer_rev), strings.count(st.composer_text, "\n") + 1)
	_ = os.flush(os.stdout)
	return .Applied
}

handle_action :: proc(ud: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	if action != .Activate {
		return false
	}
	st := (^App_State)(ud)
	switch id {
	case ID_CHAN_CHAT:
		st.active_channel = 0
		fmt.println("CHANNEL #chat")
		_ = os.flush(os.stdout)
		return true
	case ID_CHAN_UI:
		st.active_channel = 1
		fmt.println("CHANNEL #ui")
		_ = os.flush(os.stdout)
		return true
	case ID_CHAN_RTL:
		st.active_channel = 2
		st.rtl = true
		fmt.println("CHANNEL #rtl")
		_ = os.flush(os.stdout)
		return true
	case ID_RTL_TOGGLE:
		st.rtl = !st.rtl
		fmt.printf("DIR %s\n", st.rtl ? "rtl" : "ltr")
		_ = os.flush(os.stdout)
		return true
	case ID_SEND:
		trimmed := strings.trim_space(st.composer_text)
		if len(trimmed) == 0 {
			return false
		}
		if st.n_messages < MAX_MESSAGES {
			body, err := strings.clone(trimmed, st.allocator)
			if err == nil {
				_, _ = append(&st.owned_bodies, body)
				st.messages[st.n_messages] = {
					author   = "You",
					time     = "09:22",
					body     = body,
					outgoing = true,
					rtl_auto = true,
				}
				st.n_messages += 1
			}
		}
		_ = composer_replace(st, "")
		fmt.printf("SENT count=%d\n", st.n_messages)
		_ = os.flush(os.stdout)
		return true
	}
	return false
}

handle_pointer :: proc(ud: rawptr, ev: sdlhost.Pointer_Event) -> bool {
	st := (^App_State)(ud)
	switch ev.phase {
	case .Press:
		if ev.has_target && (ev.target_id == ID_SPLITTER || ev.target_id == ID_SPLITTER_BAR) {
			st.dragging_split = true
			st.drag_start_x = ev.point.x
			st.drag_start_w = st.last_sidebar_w
			return false
		}
	case .Move:
		if st.dragging_split {
			dx := st.rtl ? (st.drag_start_x - ev.point.x) : (ev.point.x - st.drag_start_x)
			lo, hi := sidebar_bounds_for_window(st.last_win_w > 0 ? st.last_win_w : DEFAULT_W)
			next := clamp(math.round(st.drag_start_w + dx), lo, hi)
			if next != st.split_width {
				st.split_width = next
				return true
			}
		}
	case .Release, .Cancel:
		if st.dragging_split {
			st.dragging_split = false
			fmt.printf("SPLIT %.0f\n", st.split_width)
			_ = os.flush(os.stdout)
			return true
		}
	}
	return false
}

on_ready :: proc(ud: rawptr, h: sdlhost.Rebuild_Handle) {
	_ = ud
	_ = h
	fmt.println("READY")
	_ = os.flush(os.stdout)
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: layout-containers [--size WxH] [--socket PATH] [--control-stdin] [--snap PNG] [--tree JSON] [--final-frame DIR]")
		os.exit(2)
	}

	st := new(App_State)
	state_init(st)
	_ = build_canvas(st)

	app := sdlhost.App{
		title                  = "Dagda — Layout Containers",
		width                  = i32(DEFAULT_W),
		height                 = i32(DEFAULT_H),
		user_data              = st,
		canvas                 = build_canvas,
		handle                 = handle_action,
		on_pointer             = handle_pointer,
		on_ready               = on_ready,
		graphics               = st.graphics[:],
		label_styles           = st.label_styles[:],
		styled_texts           = st.styled_list[:],
		wrap_text_targets      = st.wrap_ids[:],
		scroll_containers      = st.scroll_list[:],
		editable_text_targets  = st.editable_ids[:],
		multiline_text_targets = st.multiline_ids[:],
		text_placeholders      = st.placeholders[:],
		accessibility_nodes    = st.a11y_nodes[:],
		palette                = &st.palette,
		text_edit              = {enabled = true, on_commit = composer_commit, on_undo = composer_undo},
		edits                  = driver.Edit_Source{
			edits       = st.edits[:],
			handler     = composer_edit,
			user_data   = st,
			revision_of = composer_revision,
		},
	}

	code := sdlhost.run(app, opts)
	state_destroy(st)
	free(st)
	os.exit(code)
}
