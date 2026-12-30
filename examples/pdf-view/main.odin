// PDF viewer example for Dagda (#521).
//
// Opens a PDF through the opt-in `dagda/pdf` out-of-process client, displays
// its pages in a scrolling column with Zoom In / Zoom Out / Fit Width controls
// and Ctrl/Cmd +, -, 0 shortcuts, publishes rendered RGBA8 pages through
// `sdlhost.Image_Source`, and displays a clear error state for every
// `proto.Error` code without blocking or crashing the window.
package main

import "core:fmt"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/pdf"
import "dagda:dagda/pdf/proto"
import "dagda:dagda/sdlhost"

WINDOW_W      :: i32(900)
WINDOW_H      :: i32(680)
TOOLBAR_H     :: f32(48)
PAGE_PAD      :: f32(20)
PAGE_GAP      :: f32(16)
ZOOM_MIN      :: f32(0.25)
ZOOM_MAX      :: f32(4.0)
ZOOM_STEP     :: f32(1.25)
MAX_IMG_SLOTS      :: 256
NEARBY_CACHE_PAGES :: 2 // keep rendered bitmaps for ±2 pages around the viewport to avoid blank flashes on scroll-back

// Stable element IDs: fixed IDs for chrome controls, base + 1-based page number
// for document pages.
ID_TOOLBAR_BG :: dagda.Object_Id(1)
ID_ZOOM_OUT   :: dagda.Object_Id(2)
ID_ZOOM_IN    :: dagda.Object_Id(3)
ID_ZOOM_FIT   :: dagda.Object_Id(4)
ID_RELOAD     :: dagda.Object_Id(5)
ID_PAGE_COUNT :: dagda.Object_Id(6)
ID_BACKDROP   :: dagda.Object_Id(7)
ID_ERROR_BG   :: dagda.Object_Id(8)
ID_ERROR_TEXT :: dagda.Object_Id(9)
ID_SCROLL       :: dagda.Object_Id(10)
PAGE_ID_BASE    :: dagda.Object_Id(1000)   // page N (1-based) => PAGE_ID_BASE + N
PAGE_ERR_BASE   :: dagda.Object_Id(100000) // page N error label => PAGE_ERR_BASE + N

COL_TOOLBAR_BG :: dagda.Color{246, 247, 249, 255}
COL_TOOLBAR_LN :: dagda.Color{216, 221, 228, 255}
COL_BACKDROP   :: dagda.Color{226, 230, 236, 255}
COL_PAGE_BG    :: dagda.Color{255, 255, 255, 255}
COL_PAGE_EDGE  :: dagda.Color{184, 190, 200, 255}
COL_TEXT       :: dagda.Color{32, 37, 46, 255}
COL_ERROR_BG   :: dagda.Color{254, 242, 242, 255}
COL_ERROR_EDGE :: dagda.Color{220, 38, 38, 255}
COL_ERROR_TEXT :: dagda.Color{153, 27, 27, 255}

PDF_KEYMAP :: `{"bindings": [
	{"keys": "primary-equal",       "action": "pdf.zoom.in"},
	{"keys": "primary-shift-equal", "action": "pdf.zoom.in"},
	{"keys": "primary-minus",       "action": "pdf.zoom.out"},
	{"keys": "primary-0",           "action": "pdf.zoom.fit"},
	{"keys": "primary-r",           "action": "pdf.reload"}
]}`

Page_Slot :: struct {
	image_id:       u64,
	image_slot:     int, // index into State.images, or -1
	rgba:           []u8,
	width:          u32,
	height:         u32,
	rendered_scale: f32,
	image_scale:    f32,
	pending_req:    pdf.Request_Id,
	pending_scale:  f32,
	err:            pdf.Error,
	visible:        bool,
	doc_gen:        u64,
	meta_buf:       [64]u8,
	err_buf:        [256]u8,
}

State :: struct {
	path:          string,
	control_stdin: bool,
	doc:           pdf.Doc,
	doc_gen:       u64,
	open_req:      pdf.Request_Id,
	loading:       bool,
	err:           pdf.Error,
	zoom:          f32,
	window_scale:  f32,
	viewport:      dagda.Size,
	next_image_id: u64,
	pages:         [dynamic]Page_Slot,

	// Borrowed host-thread tables:
	images:          [MAX_IMG_SLOTS]sdlhost.Image_Source,
	image_slot_used: [MAX_IMG_SLOTS]bool,
	elements:        [dynamic]dagda.Canvas_Element,
	graphics:        [dynamic]sdlhost.Graphic,
	label_styles:    [dynamic]dagda.Label_Style_Entry,
	scroll_children: [dynamic]dagda.Object_Id,
	scrolls:         [1]dagda.Scroll_Container,
	actions:         [4]dagda.Named_Action,
	action_controls: [4]sdlhost.Action_Control,

	count_buf: [128]u8,
	error_buf: [256]u8,
}

error_message :: proc(e: pdf.Error, buf: []u8) -> string {
	code := proto.error_name(e)
	#partial switch e {
	case .Not_Found:         return fmt.bprintf(buf, "File not found (%s)", code)
	case .Not_A_Pdf:         return fmt.bprintf(buf, "Not a valid PDF document (%s)", code)
	case .Damaged:           return fmt.bprintf(buf, "PDF document is damaged (%s)", code)
	case .Password_Required: return fmt.bprintf(buf, "PDF requires a password (%s)", code)
	case .Unsupported:       return fmt.bprintf(buf, "Unsupported PDF content (%s)", code)
	case .Too_Large:         return fmt.bprintf(buf, "PDF exceeds safety limits (%s)", code)
	case .Timed_Out:         return fmt.bprintf(buf, "PDF renderer timed out (%s)", code)
	case .Helper_Crashed:    return fmt.bprintf(buf, "PDF renderer crashed (%s)", code)
	case .Helper_Missing:    return fmt.bprintf(buf, "PDF renderer helper not found (%s)", code)
	}
	return fmt.bprintf(buf, "PDF error (%s)", code)
}

clear_page_pixels :: proc(s: ^State, p: ^Page_Slot) {
	if p.image_slot >= 0 && p.image_slot < MAX_IMG_SLOTS {
		s.images[p.image_slot] = {}
		s.image_slot_used[p.image_slot] = false
		p.image_slot = -1
	}
	if p.rgba != nil {
		pdf.free_pixels(p.rgba)
		p.rgba = nil
	}
	p.image_id = 0
	p.width = 0
	p.height = 0
	p.rendered_scale = 0
	p.image_scale = 0
}

alloc_image_slot :: proc(s: ^State) -> int {
	for i in 0 ..< MAX_IMG_SLOTS {
		if !s.image_slot_used[i] {
			s.image_slot_used[i] = true
			return i
		}
	}
	// Evict the first non-visible rendered page if all slots are full.
	for &p in s.pages {
		if !p.visible && p.image_slot >= 0 {
			slot := p.image_slot
			clear_page_pixels(s, &p)
			s.image_slot_used[slot] = true
			return slot
		}
	}
	return -1
}

clear_document :: proc(s: ^State) {
	if s.open_req != 0 {
		pdf.cancel(s.open_req)
		s.open_req = 0
	}
	for &p in s.pages {
		if p.pending_req != 0 {
			pdf.cancel(p.pending_req)
			p.pending_req = 0
		}
		clear_page_pixels(s, &p)
	}
	clear(&s.pages)
	if s.doc != 0 {
		pdf.close(s.doc)
		s.doc = 0
	}
}

cancel_pending_renders :: proc(s: ^State) {
	for &p in s.pages {
		if p.pending_req != 0 {
			pdf.cancel(p.pending_req)
			p.pending_req = 0
			p.pending_scale = 0
		}
		p.err = .None
	}
}

begin_open :: proc(s: ^State) {
	clear_document(s)
	s.doc_gen += 1
	s.err = .None
	s.loading = true
	s.open_req = pdf.open(s.path, on_doc_opened, s)
	if s.open_req == 0 {
		s.loading = false
		s.err = .Helper_Missing
	}
}

on_doc_opened :: proc(doc: pdf.Doc, err: pdf.Error, user: rawptr) {
	s := (^State)(user)
	s.open_req = 0
	s.loading = false
	if err != .None {
		s.err = err
		return
	}
	s.err = .None
	s.doc = doc
	count := pdf.page_count(doc)
	resize(&s.pages, count)
	for i in 0 ..< count {
		s.pages[i] = Page_Slot{
			image_slot = -1,
			doc_gen    = s.doc_gen,
		}
	}
	_ = sdlhost.scroll_set_offset(ID_SCROLL, {0, 0})
}

on_page_rendered :: proc(req: pdf.Request_Id, width, height: u32, rgba: []u8, err: pdf.Error, user: rawptr) {
	s := (^State)(user)
	target: ^Page_Slot
	for &p in s.pages {
		if p.pending_req == req {
			target = &p
			break
		}
	}
	if target == nil || target.doc_gen != s.doc_gen {
		pdf.free_pixels(rgba)
		return
	}
	target.pending_req = 0
	if err != .None {
		pdf.free_pixels(rgba)
		target.err = err
		return
	}

	target.err = .None
	slot := target.image_slot
	if slot < 0 {
		slot = alloc_image_slot(s)
		if slot < 0 {
			pdf.free_pixels(rgba)
			return
		}
		target.image_slot = slot
	}

	// Replace old page pixels with a brand-new immutable asset ID.
	if target.rgba != nil {
		pdf.free_pixels(target.rgba)
	}
	s.next_image_id += 1
	target.image_id = s.next_image_id
	target.rgba = rgba
	target.width = width
	target.height = height
	target.rendered_scale = target.pending_scale
	target.image_scale = s.window_scale

	s.images[slot] = sdlhost.Image_Source{
		id       = target.image_id,
		format   = .RGBA,
		width    = int(width),
		height   = int(height),
		bytes    = rgba,
		scale    = target.image_scale,
		sampling = .Smooth,
	}
}

set_zoom :: proc(s: ^State, next_zoom: f32) -> bool {
	clamped := clamp(next_zoom, ZOOM_MIN, ZOOM_MAX)
	clamped = math.round(clamped * 100.0) / 100.0
	if abs(clamped - s.zoom) < 0.001 {
		return false
	}
	s.zoom = clamped
	// Cancel renders for the old zoom level while keeping old page pixels
	// scaled until the newly scheduled visible-page renders finish.
	cancel_pending_renders(s)
	return true
}

fit_width :: proc(s: ^State) -> bool {
	if s.doc == 0 || len(s.pages) == 0 {
		return set_zoom(s, 1.0)
	}
	// Fit the first visible page (or page 0) comfortably inside the viewport width.
	ref_idx := 0
	for p, i in s.pages {
		if p.visible {
			ref_idx = i
			break
		}
	}
	pt := pdf.page_size(s.doc, ref_idx)
	if !(pt.width > 0) {
		return set_zoom(s, 1.0)
	}
	avail := max(f32(120), s.viewport.width - PAGE_PAD * 2 - 16)
	return set_zoom(s, avail / pt.width)
}

refresh_window_scale :: proc(s: ^State) -> bool {
	scale := f32(1.0)
	if disp_id, ok := sdlhost.current_window_display(); ok {
		disps := sdlhost.displays(context.temp_allocator)
		for d in disps {
			if d.id == disp_id && d.scale > 0 {
				scale = d.scale
				break
			}
		}
	}
	if abs(scale - s.window_scale) > 0.001 {
		s.window_scale = scale
		cancel_pending_renders(s)
		return true
	}
	return false
}

on_ready :: proc(user: rawptr, _: sdlhost.Rebuild_Handle) {
	s := (^State)(user)
	_ = refresh_window_scale(s)
	begin_open(s)
	if s.control_stdin {
		fmt.println("READY")
	}
}

on_close_request :: proc(user: rawptr) -> bool {
	s := (^State)(user)
	clear_document(s)
	pdf.shutdown()
	return true
}

on_display_changed :: proc(user: rawptr, ev: sdlhost.Display_Event) -> bool {
	s := (^State)(user)
	if ev.has_info && ev.info.scale > 0 {
		if abs(ev.info.scale - s.window_scale) > 0.001 {
			s.window_scale = ev.info.scale
			cancel_pending_renders(s)
			return true
		}
	}
	return false
}

on_action :: proc(user: rawptr, inv: sdlhost.Action_Invocation) -> bool {
	s := (^State)(user)
	switch inv.name {
	case "pdf.zoom.in":
		return set_zoom(s, s.zoom * ZOOM_STEP)
	case "pdf.zoom.out":
		return set_zoom(s, s.zoom / ZOOM_STEP)
	case "pdf.zoom.fit":
		return fit_width(s)
	case "pdf.reload":
		begin_open(s)
		return true
	}
	return false
}

on_zoom :: proc(user: rawptr, ev: sdlhost.Zoom_Event) -> bool {
	s := (^State)(user)
	if !(ev.scale > 0) {
		return false
	}
	return set_zoom(s, s.zoom * ev.scale)
}

build_canvas :: proc(user: rawptr) -> dagda.Canvas {
	s := (^State)(user)
	vp, ok := sdlhost.current_viewport()
	if !ok || vp.width <= 0 || vp.height <= 0 {
		vp = {f32(WINDOW_W), f32(WINDOW_H)}
	}
	s.viewport = vp

	clear(&s.elements)
	clear(&s.graphics)
	clear(&s.label_styles)
	clear(&s.scroll_children)

	// Backdrop behind the scrolling document area.
	append(&s.elements, dagda.Canvas_Element{
		info   = {id = ID_BACKDROP, role = "pdf.backdrop"},
		kind   = .Rectangle,
		bounds = {0, TOOLBAR_H, vp.width, max(1, vp.height - TOOLBAR_H)},
	})
	append(&s.graphics, sdlhost.Graphic{id = ID_BACKDROP, fill = COL_BACKDROP})

	// Scrolling page column.
	scroll_vp := dagda.Rect{0, TOOLBAR_H, vp.width, max(1, vp.height - TOOLBAR_H)}
	scroll_off, _ := sdlhost.scroll_offset_of(ID_SCROLL)
	vis_top := scroll_off.y
	vis_bot := scroll_off.y + scroll_vp.height

	target_scale := s.zoom * s.window_scale
	cur_y := PAGE_PAD
	max_content_w := scroll_vp.width

	if s.doc != 0 && len(s.pages) > 0 {
		// Pass 1: find the visible page range so we can retain a small cache
		// of nearby pages on either side of the viewport without flashing blank
		// when scrolling back, while still evicting distant pages promptly.
		first_vis := len(s.pages)
		last_vis := -1
		scan_y := PAGE_PAD
		for i in 0 ..< len(s.pages) {
			pt := pdf.page_size(s.doc, i)
			ph := max(f32(1), math.round(pt.height * s.zoom))
			if (scan_y + ph) > vis_top && scan_y < vis_bot {
				if i < first_vis { first_vis = i }
				if i > last_vis  { last_vis = i }
			}
			scan_y += ph + PAGE_GAP
		}
		keep_lo := last_vis >= 0 ? max(0, first_vis - NEARBY_CACHE_PAGES) : 0
		keep_hi := last_vis >= 0 ? min(len(s.pages) - 1, last_vis + NEARBY_CACHE_PAGES) : -1

		for &p, i in s.pages {
			pt := pdf.page_size(s.doc, i)
			pw := max(f32(1), math.round(pt.width * s.zoom))
			ph := max(f32(1), math.round(pt.height * s.zoom))
			px := max(PAGE_PAD, math.floor((scroll_vp.width - pw) * 0.5))
			py := cur_y

			if px + pw + PAGE_PAD > max_content_w {
				max_content_w = px + pw + PAGE_PAD
			}

			visible := (py + ph) > vis_top && py < vis_bot
			p.visible = visible
			keep_cached := visible || (i >= keep_lo && i <= keep_hi)

			// Cancel pending renders for pages that scrolled out of view, and
			// evict rendered pixels once a page leaves the nearby cache window.
			if !visible && p.pending_req != 0 {
				pdf.cancel(p.pending_req)
				p.pending_req = 0
				p.pending_scale = 0
			}
			if !keep_cached && p.image_id != 0 {
				clear_page_pixels(s, &p)
			}

			// Schedule render ONLY for currently visible pages without an active
			// per-page error when zoom or display scale changed.
			if visible && s.err == .None && p.err == .None {
				need_render := p.image_id == 0 || abs(p.rendered_scale - target_scale) > 0.001
				already_pending := p.pending_req != 0 && abs(p.pending_scale - target_scale) <= 0.001
				if need_render && !already_pending {
					if p.pending_req != 0 {
						pdf.cancel(p.pending_req)
						p.pending_req = 0
					}
					p.pending_scale = target_scale
					p.pending_req = pdf.render(s.doc, i, target_scale, on_page_rendered, s)
					if p.pending_req == 0 {
						p.pending_scale = 0
					}
				}
			}

			page_id := PAGE_ID_BASE + dagda.Object_Id(i + 1)
			page_meta: string
			if p.image_id != 0 {
				page_meta = fmt.bprintf(p.meta_buf[:], "page %d %dx%d @%.2fx", i + 1, p.width, p.height, p.rendered_scale)
			} else if p.err != .None {
				page_meta = fmt.bprintf(p.meta_buf[:], "page %d error:%s", i + 1, proto.error_name(p.err))
			} else {
				page_meta = fmt.bprintf(p.meta_buf[:], "page %d pending", i + 1)
			}

			append(&s.scroll_children, page_id)
			append(&s.elements, dagda.Canvas_Element{
				info   = {id = page_id, role = "pdf.page"},
				kind   = p.image_id != 0 ? .Image : .Rectangle,
				text   = page_meta,
				bounds = {px, py, pw, ph},
			})
			append(&s.graphics, sdlhost.Graphic{
				id           = page_id,
				fill         = p.err != .None ? COL_ERROR_BG : COL_PAGE_BG,
				stroke       = p.err != .None ? COL_ERROR_EDGE : COL_PAGE_EDGE,
				stroke_width = 1,
				image_id     = p.image_id,
				image_fit    = .Stretch,
			})

			if p.err != .None {
				perr_id := PAGE_ERR_BASE + dagda.Object_Id(i + 1)
				perr_text := error_message(p.err, p.err_buf[:])
				append(&s.scroll_children, perr_id)
				append(&s.elements, dagda.Canvas_Element{
					info   = {id = perr_id, role = "pdf.error"},
					kind   = .Label,
					text   = perr_text,
					bounds = {px + 12, py + 12, max(f32(60), pw - 24), min(f32(48), max(f32(28), ph - 24))},
				})
				append(&s.label_styles, dagda.Label_Style_Entry{
					id    = perr_id,
					style = {box = .None, color = COL_ERROR_TEXT, font_size = 13, align = .Center, valign = .Middle},
				})
			}

			cur_y += ph + PAGE_GAP
		}
	}

	content_h := max(scroll_vp.height, cur_y + PAGE_PAD - PAGE_GAP)
	s.scrolls[0] = dagda.Scroll_Container{
		id           = ID_SCROLL,
		viewport     = scroll_vp,
		content_size = {max_content_w, content_h},
		child_ids    = s.scroll_children[:],
	}

	// Error banner / card when an error is active.
	if s.err != .None {
		err_text := error_message(s.err, s.error_buf[:])
		card_w := min(f32(560), max(f32(240), vp.width - 48))
		card_h := f32(56)
		card_x := math.floor((vp.width - card_w) * 0.5)
		card_y := TOOLBAR_H + 24
		append(&s.elements, dagda.Canvas_Element{
			info   = {id = ID_ERROR_BG, role = "pdf.error.card"},
			kind   = .Rectangle,
			bounds = {card_x, card_y, card_w, card_h},
		})
		append(&s.graphics, sdlhost.Graphic{
			id            = ID_ERROR_BG,
			fill          = COL_ERROR_BG,
			stroke        = COL_ERROR_EDGE,
			stroke_width  = 1,
			corner_radius = 8,
		})
		append(&s.elements, dagda.Canvas_Element{
			info   = {id = ID_ERROR_TEXT, role = "pdf.error"},
			kind   = .Label,
			text   = err_text,
			bounds = {card_x + 16, card_y + 10, card_w - 32, 36},
		})
		append(&s.label_styles, dagda.Label_Style_Entry{
			id    = ID_ERROR_TEXT,
			style = {box = .None, color = COL_ERROR_TEXT, font_size = 14, align = .Center, valign = .Middle},
		})
	}

	// Top toolbar drawn last so scrolled pages never paint over chrome.
	append(&s.elements, dagda.Canvas_Element{
		info   = {id = ID_TOOLBAR_BG, role = "pdf.toolbar"},
		kind   = .Rectangle,
		bounds = {0, 0, vp.width, TOOLBAR_H},
	})
	append(&s.graphics, sdlhost.Graphic{
		id           = ID_TOOLBAR_BG,
		fill         = COL_TOOLBAR_BG,
		stroke       = COL_TOOLBAR_LN,
		stroke_width = 1,
	})

	append(&s.elements, dagda.Canvas_Element{
		info   = {id = ID_ZOOM_OUT, role = "pdf.zoom.out"},
		kind   = .Button,
		text   = "-",
		bounds = {12, 8, 36, 32},
	})
	append(&s.elements, dagda.Canvas_Element{
		info   = {id = ID_ZOOM_IN, role = "pdf.zoom.in"},
		kind   = .Button,
		text   = "+",
		bounds = {56, 8, 36, 32},
	})
	append(&s.elements, dagda.Canvas_Element{
		info   = {id = ID_ZOOM_FIT, role = "pdf.zoom.fit"},
		kind   = .Button,
		text   = "Fit Width",
		bounds = {100, 8, 92, 32},
	})
	append(&s.elements, dagda.Canvas_Element{
		info   = {id = ID_RELOAD, role = "pdf.reload"},
		kind   = .Button,
		text   = "Reload",
		bounds = {200, 8, 76, 32},
	})

	zoom_pct := int(math.round(s.zoom * 100.0))
	count_text: string
	if s.loading {
		count_text = fmt.bprintf(s.count_buf[:], "Loading... (%d%%)", zoom_pct)
	} else if s.doc != 0 {
		n := len(s.pages)
		unit := n == 1 ? "page" : "pages"
		count_text = fmt.bprintf(s.count_buf[:], "%d %s  |  %d%%", n, unit, zoom_pct)
	} else {
		count_text = fmt.bprintf(s.count_buf[:], "0 pages  |  %d%%", zoom_pct)
	}
	append(&s.elements, dagda.Canvas_Element{
		info   = {id = ID_PAGE_COUNT, role = "pdf.page_count"},
		kind   = .Label,
		text   = count_text,
		bounds = {292, 8, max(f32(140), vp.width - 308), 32},
	})
	append(&s.label_styles, dagda.Label_Style_Entry{
		id    = ID_PAGE_COUNT,
		style = {box = .None, color = COL_TEXT, font_size = 14, align = .Right, valign = .Middle},
	})

	sdlhost.set_frame_tables({
		graphics          = s.graphics[:],
		label_styles      = s.label_styles[:],
		scroll_containers = s.scrolls[:],
	})
	return dagda.Canvas{
		size     = vp,
		elements = s.elements[:],
	}
}

default_fixture_path :: proc(allocator := context.allocator) -> string {
	rel := "examples/pdf-view/tests/fixtures/sample.pdf"
	if os.is_file(rel) {
		return strings.clone(rel, allocator)
	}
	if self_exe, err := os.get_executable_path(context.temp_allocator); err == nil && len(self_exe) > 0 {
		dir := filepath.dir(self_exe)
		if cand, jerr := filepath.join({dir, "sample.pdf"}, context.temp_allocator); jerr == nil && os.is_file(cand) {
			return strings.clone(cand, allocator)
		}
	}
	return strings.clone(rel, allocator)
}

destroy_state :: proc(s: ^State) {
	clear_document(s)
	delete(s.path)
	delete(s.pages)
	delete(s.elements)
	delete(s.graphics)
	delete(s.label_styles)
	delete(s.scroll_children)
}

main :: proc() {
	opts, app_args, ok := sdlhost.parse_cli_args_split(os.args[1:])
	if !ok {
		fmt.eprintln("usage: pdf-view [path/to/file.pdf] [--socket PATH] [--control-stdin] [--snap PNG] [--tree JSON]")
		os.exit(2)
	}

	s := new(State)
	defer free(s)
	defer pdf.shutdown()
	defer destroy_state(s)

	s.zoom = 1.0
	s.window_scale = 1.0
	s.viewport = {f32(WINDOW_W), f32(WINDOW_H)}
	s.control_stdin = opts.control_stdin
	if len(app_args) > 0 {
		s.path = strings.clone(app_args[0])
	} else {
		s.path = default_fixture_path()
	}

	s.actions = {
		{name = "pdf.zoom.in",  label = "Zoom In"},
		{name = "pdf.zoom.out", label = "Zoom Out"},
		{name = "pdf.zoom.fit", label = "Fit Width"},
		{name = "pdf.reload",   label = "Reload"},
	}
	s.action_controls = {
		{id = ID_ZOOM_IN,  action = "pdf.zoom.in"},
		{id = ID_ZOOM_OUT, action = "pdf.zoom.out"},
		{id = ID_ZOOM_FIT, action = "pdf.zoom.fit"},
		{id = ID_RELOAD,   action = "pdf.reload"},
	}

	code := sdlhost.run({
		title              = "Dagda PDF Viewer",
		width              = WINDOW_W,
		height             = WINDOW_H,
		user_data          = s,
		canvas             = build_canvas,
		on_ready           = on_ready,
		on_close_request   = on_close_request,
		on_display_changed = on_display_changed,
		on_action          = on_action,
		on_zoom            = on_zoom,
		images             = s.images[:],
		actions            = s.actions[:],
		action_controls    = s.action_controls[:],
		keymap             = PDF_KEYMAP,
	}, opts)
	if code != 0 {
		os.exit(code)
	}
}
