package main

import "core:fmt"
import "dagda:dagda"
import "dagda:dagda/controls"
import "dagda:dagda/sdlhost"

px :: controls.px

// The slide's design space: positions and sizes below are in these units and
// scale with the rectangle a slide is drawn into (canvas or thumbnail).
DESIGN_W :: f32(960)
DESIGN_H :: f32(540)

canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	m := (^Model)(user_data)
	ui := &m.ui
	size, ok := sdlhost.current_viewport()
	if !ok {
		size = {1280, 800}
	}
	a := sdlhost.system_appearance()
	if m.follow_system {
		m.scheme = controls.scheme_for(a)
	}
	controls.set_theme(ui, m.scheme, 1, a.contrast == .High)
	controls.ui_begin(ui, size)
	t := ui.tokens
	m.n_gradients = 0
	m.n_members = 0
	m.dropdowns = {}
	m.pickers = {}
	m.tooltips = {}
	refresh_tables(m)

	bar_h := px(t, 48)
	status_h := px(t, 28)
	narrow := size.width < 1100
	strip_w := narrow ? px(t, 176) : px(t, 208)
	insp_w := narrow ? px(t, 292) : px(t, 328)
	body_y := bar_h
	body_h := size.height - bar_h - status_h

	// Toolbar: slide order commands at left, the deck title, the theme at right.
	tb := controls.toolbar_begin(ui, {TOOLBAR, "editor.toolbar"}, {0, 0, size.width, bar_h})
	tb.x += px(t, 4)
	at_top := m.selected == 0
	at_bottom := m.selected == SLIDE_COUNT - 1
	_, _ = controls.toolbar_icon_button(ui, &tb, {MOVE_UP, "slides.move_up"}, .Arrow_Up, "Move up", disabled = at_top)
	_, _ = controls.toolbar_icon_button(ui, &tb, {MOVE_DOWN, "slides.move_down"}, .Arrow_Down, "Move down", disabled = at_bottom)
	controls.toolbar_end(ui, &tb)
	seg_w := px(t, 108)
	ch := px(t, t.control_h)
	title_x := tb.x + px(t, 14)
	controls.text(ui, {DECK_TITLE, "editor.deck"}, {title_x, 0, max(size.width - title_x - seg_w - px(t, 32), 0), bar_h}, "Quarterly update", 14, t.text_heading, bold = true)
	segs := [?]controls.Segment{
		{info = {THEME_LIGHT, "editor.theme.light"}, icon = .Sun, name = "Light"},
		{info = {THEME_DARK, "editor.theme.dark"}, icon = .Moon, name = "Dark"},
		{info = {THEME_SYSTEM, "editor.theme.system"}, icon = .Monitor, name = "System"},
	}
	sel := m.follow_system ? 2 : m.scheme == .Light ? 0 : 1
	controls.segmented(ui, {THEME_SEG, "editor.theme"}, {size.width - seg_w - px(t, 16), (bar_h - ch) / 2, seg_w, ch}, segs[:], sel)

	build_strip(m, {0, body_y, strip_w, body_h})
	build_stage(m, {strip_w, body_y, size.width - strip_w - insp_w, body_h})
	build_inspector(m, {size.width - insp_w, body_y, insp_w, body_h})
	build_status(m, {0, size.height - status_h, size.width, status_h})

	// Unused gradient slots name no element.
	for &g in m.gradients[m.n_gradients:] {
		g = {id = ui.reserved_id}
	}
	c := controls.ui_end(ui)
	// A press gives keyboard focus only to a control inside a focus scope,
	// so a slider pressed or dragged would leave the keyboard elsewhere. The
	// inspector's standalone controls form one Group scope, added after
	// ui_end (which rebuilds the Ui's own scopes from its private log).
	if ui.n_scopes < len(ui.scopes) && m.n_members > 0 {
		ui.scopes[ui.n_scopes] = {id = INSPECTOR_GROUP, role = "inspector.controls", kind = .Group, members = m.group_members[:m.n_members]}
		ui.n_scopes += 1
	}
	return c
}

member :: proc(m: ^Model, id: dagda.Object_Id) {
	if m.n_members < len(m.group_members) {
		m.group_members[m.n_members] = id
		m.n_members += 1
	}
}

// refresh_tables fills the host tables that do not depend on layout: the
// dropdown options and the swatches of every picker.
refresh_tables :: proc(m: ^Model) {
	for l in Layout {
		m.layout_opts[l] = {info = {LAYOUT_OPT0 + dagda.Object_Id(l), "slide.layout.option"}, text = LAYOUT_NAMES[l]}
	}
	for tr in Transition {
		m.trans_opts[tr] = {info = {TRANSITION_OPT0 + dagda.Object_Id(tr), "slide.transition.option"}, text = TRANSITION_NAMES[tr]}
	}
	for f in Font {
		m.font_opts[f] = {info = {FONT_OPT0 + dagda.Object_Id(f), "text.font.option"}, text = FONT_NAMES[f]}
	}
	for spec, p in PICKERS {
		for c, i in PALETTE {
			m.swatches[p][i] = {info = {swatch_id(p, i), spec.swatch}, color = c.color, name = c.name}
		}
	}
}

// --- slide strip ------------------------------------------------------------------

build_strip :: proc(m: ^Model, r: dagda.Rect) {
	ui := &m.ui
	t := ui.tokens
	controls.shape(ui, STRIP, r, t.surface, role = "slides.strip")
	controls.shape(ui, STRIP_EDGE, {r.x + r.width - 1, r.y, 1, r.height}, t.border)
	pad := px(t, 8)
	view := dagda.Rect{r.x, r.y + px(t, 4), r.width - 1, r.height - px(t, 4)}
	sa := controls.scroll_begin(ui, {STRIP_SCROLL, "slides.scroll"}, view)
	leading_w: f32 = 22
	lw := r.width - 2 * pad - 1
	media_w := (lw - px(t, 10) - px(t, leading_w) - px(t, 8)) / t.scale
	row_h := media_w * DESIGN_H / DESIGN_W + 10
	l := controls.list_begin(ui, {THUMBS, "slides.list"}, {r.x + pad, view.y + pad, lw, f32(SLIDE_COUNT) * (px(t, row_h) + px(t, 2))})
	for &s, i in m.slides {
		num := fmt.bprintf(m.num_bufs[i][:], "%d", i + 1)
		id := thumb_id(s.uid)
		selected := i == m.selected
		// Painted shapes take hits, so the artwork goes under the row, not
		// over it: the row's own face is made clear and the selection is a
		// shape drawn first (where list_row would put them).
		h := px(t, row_h)
		row := dagda.Rect{l.rect.x, l.y, l.rect.width, h}
		media := dagda.Rect{row.x + px(t, 10) + px(t, leading_w), row.y + px(t, 5), px(t, media_w), h - px(t, 10)}
		if selected {
			controls.shape(ui, id + 30, row, t.selection, radius = px(t, t.radius))
		}
		render_slide(m, &s, media, id + 1, true, selected)
		if s.transition != .None {
			isz := px(t, 12)
			controls.icon(ui, id + 20, {media.x - isz - px(t, 6), media.y + media.height - isz, isz, isz}, .Play, selected ? .Accent : .Muted, role = "slide.thumbnail.transition")
		}
		controls.list_row(ui, &l, {id, "slide.thumbnail"}, slide_title(&s), selected, leading = num, leading_w = leading_w, media_w = media_w, height = row_h)
		// The row's text is the slide's title for drivers and assistive
		// technology; the thumbnail stands in for it on screen.
		clear_row_face(ui, id)
		mark_selected(ui, id, selected)
	}
	controls.list_end(ui, &l)
	controls.scroll_end(ui, &sa, pad = 8)
}

// mark_selected gives a list row a toggle state, so inspect reports which
// thumbnail is selected ("toggle":"on"); list rows report no selection.
mark_selected :: proc(ui: ^controls.Ui, id: dagda.Object_Id, on: bool) {
	if ui.n_toggles < len(ui.toggles) {
		ui.toggles[ui.n_toggles] = {id = id, state = on ? .On : .Off}
		ui.n_toggles += 1
	}
}

clear_row_face :: proc(ui: ^controls.Ui, id: dagda.Object_Id) {
	t := ui.tokens
	for &bs in ui.button_styles[:ui.n_button_styles] {
		if bs.id == id {
			h := t.hover
			bs.style.text = dagda.Color{}
			bs.style.fill = dagda.Color{}
			bs.style.hover = dagda.Color{h.r, h.g, h.b, 70}
			bs.style.pressed = dagda.Color{h.r, h.g, h.b, 110}
		}
	}
}

hide_row_text :: proc(ui: ^controls.Ui, id: dagda.Object_Id) {
	for &bs in ui.button_styles[:ui.n_button_styles] {
		if bs.id == id {
			bs.style.text = dagda.Color{}
		}
	}
}

// --- stage ---------------------------------------------------------------------

build_stage :: proc(m: ^Model, r: dagda.Rect) {
	ui := &m.ui
	t := ui.tokens
	controls.shape(ui, STAGE, r, t.sheet, role = "slide.stage")
	margin := px(t, 36)
	w := r.width - 2 * margin
	h := w * DESIGN_H / DESIGN_W
	if h > r.height - 2 * margin {
		h = r.height - 2 * margin
		w = h * DESIGN_W / DESIGN_H
	}
	slide := dagda.Rect{r.x + (r.width - w) / 2, r.y + (r.height - h) / 2, w, h}
	// A frame under the slide carries its drop shadow.
	controls.shape(ui, STAGE_FRAME, slide, t.border, radius = px(t, 2))
	set_last_shadow(ui, {offset = {0, px(t, 6)}, blur = px(t, 24), color = {0, 0, 0, t.scheme == .Dark ? 120 : 46}})
	render_slide(m, current(m), slide, CANVAS0, false, true)
}

set_last_shadow :: proc(ui: ^controls.Ui, sh: dagda.Shadow) {
	if ui.n_graphics > 0 {
		ui.graphics[ui.n_graphics - 1].shadow = sh
	}
}

// effective is a slide colour as shown: the open picker's preview, if any.
effective :: proc(m: ^Model, s: ^Slide, id: dagda.Object_Id, live: bool) -> dagda.Color {
	if live {
		if c, ok := m.preview[picker_index(id)].?; ok {
			return c
		}
	}
	return picker_value(s, id)^
}

// render_slide draws a slide into r: on the canvas at full detail, as a
// thumbnail with the body as text bars. IDs are base + part.
render_slide :: proc(m: ^Model, s: ^Slide, r: dagda.Rect, base: dagda.Object_Id, thumb, live: bool) {
	ui := &m.ui
	if r.width <= 0 || r.height <= 0 {
		return
	}
	k := r.width / DESIGN_W
	at :: proc(r: dagda.Rect, k, x, y, w, h: f32) -> dagda.Rect {
		return {r.x + x * k, r.y + y * k, w * k, h * k}
	}
	// Roles are borrowed until the next build: constants, never formatted.
	pre := thumb
	role :: proc(thumb: bool, part: string) -> string {
		switch part {
		case "background": return thumb ? "slide.thumbnail.background" : "slide.canvas.background"
		case "shape":      return thumb ? "slide.thumbnail.shape" : "slide.canvas.shape"
		case "title":      return thumb ? "slide.thumbnail.title" : "slide.canvas.title"
		}
		return thumb ? "slide.thumbnail.body" : "slide.canvas.body"
	}

	bg := effective(m, s, BG_COLOR, live)
	controls.shape(ui, base, r, bg, radius = thumb ? 3 : 0, role = role(pre, "background"))
	if s.background == .Gradient && m.n_gradients < len(m.gradients) {
		i := m.n_gradients
		m.stops[i] = {{0, bg}, {1, effective(m, s, BG_END, live)}}
		m.gradients[i] = {id = base, gradient = {kind = .Linear, angle_degrees = s.angle, stops = m.stops[i][:]}}
		m.n_gradients += 1
	}

	// Layout: where the title, body and shape go, in design units.
	title_r, shape_r: dagda.Rect
	body_x, body_y, body_w: f32
	lines := 3
	switch s.layout {
	case .Title_Slide:
		title_r = {80, 170, 800, 110}
		body_x, body_y, body_w, lines = 80, 290, 800, 1
		shape_r = {80, 150, 140, 10}
		if s.align == .Center { shape_r.x = 410 } else if s.align == .Right { shape_r.x = 740 }
	case .Title_Content:
		title_r = {64, 48, 832, 80}
		body_x, body_y, body_w = 64, 160, 500
		shape_r = {612, 160, 284, 300}
	case .Two_Content:
		title_r = {64, 48, 832, 80}
		body_x, body_y, body_w = 64, 160, 380
		shape_r = {480, 150, 416, 320}
	case .Section:
		shape_r = {0, 0, 300, 540}
		title_r = {360, 190, 560, 100}
		body_x, body_y, body_w, lines = 360, 300, 560, 1
	}

	// Shape: fill at its opacity, an optional border, corners, shadow.
	fill := effective(m, s, FILL, live)
	fill.a = u8(clamp(s.opacity, 0, 100) * 2.55 + 0.5)
	kind: dagda.Element_Kind = s.shape_kind == .Ellipse ? .Ellipse : .Rectangle
	sr := at(r, k, shape_r.x, shape_r.y, shape_r.width, shape_r.height)
	if s.layout == .Section && s.shape_kind == .Ellipse {
		// An ellipse as a band would be a sliver: make it a disc.
		d := 220 * k
		sr = {r.x + 40 * k, r.y + (r.height - d) / 2, d, d}
	}
	bw := s.border_width * k
	controls.shape(ui, base + 1, sr, fill, kind = kind, radius = s.shape_kind == .Rectangle ? s.radius * k : 0, stroke = bw > 0 ? effective(m, s, BORDER_COLOR, live) : {}, stroke_width = bw, role = role(pre, "shape"))
	if s.shadow {
		set_last_shadow(ui, {offset = {0, max(8 * k, 1)}, blur = s.shadow_blur * k, color = {0, 0, 0, 80}})
	}

	// Title and body, in the slide's font, size, colour and alignment.
	align: dagda.Label_H_Align = s.align == .Left ? .Left : s.align == .Center ? .Center : .Right
	family := FONT_FAMILIES[s.font]
	tc := effective(m, s, TITLE_COLOR, live)
	bc := effective(m, s, BODY_COLOR, live)
	tr := at(r, k, title_r.x, title_r.y, title_r.width, title_r.height)
	tsize := s.title_size * k
	if !thumb || tsize >= 4 {
		controls.text(ui, {base + 2, role(pre, "title")}, tr, slide_title(s), tsize, tc, bold = s.bold, align = align)
		set_family(ui, base + 2, family)
	}
	line_h := s.body_size * 1.7
	for i in 0 ..< lines {
		line := s.body[i]
		if len(line) == 0 {
			continue
		}
		y := body_y + f32(i) * line_h
		id := base + 3 + dagda.Object_Id(i)
		if thumb {
			// Text this small cannot be read: a bar as long as the line.
			lw := min(f32(len(line)) * s.body_size * 0.5, body_w)
			bh := max(s.body_size * 0.55 * k, 1)
			x := body_x
			if s.align == .Center { x = body_x + (body_w - lw) / 2 } else if s.align == .Right { x = body_x + body_w - lw }
			controls.shape(ui, id, {r.x + x * k, r.y + (y + line_h / 2) * k - bh / 2, lw * k, bh}, bc, radius = bh / 2, role = role(pre, "body"))
		} else {
			x, w := body_x, body_w
			if lines > 1 {
				// A bullet: a dot ahead of the line (text is borrowed, so the
				// line itself stays the model's string).
				d := s.body_size * 0.32
				controls.shape(ui, id + 3, at(r, k, body_x + 2, y + (line_h - d) / 2, d, d), bc, kind = .Ellipse)
				x, w = body_x + s.body_size * 1.2, body_w - s.body_size * 1.2
			}
			controls.text(ui, {id, role(pre, "body")}, at(r, k, x, y, w, line_h), line, s.body_size * k, bc, align = align)
			set_family(ui, id, family)
		}
	}
}

set_family :: proc(ui: ^controls.Ui, id: dagda.Object_Id, family: string) {
	if len(family) == 0 || ui.n_text_families >= len(ui.text_families) {
		return
	}
	ui.text_families[ui.n_text_families] = {id = id, family = family}
	ui.n_text_families += 1
}

// --- inspector -------------------------------------------------------------------

Insp :: struct {
	sb:    controls.Sidebar, // the group headers' container
	x, w:  f32,
	y:     f32,
	cap_w: f32,
}

build_inspector :: proc(m: ^Model, r: dagda.Rect) {
	ui := &m.ui
	t := ui.tokens
	s := current(m)
	controls.shape(ui, INSPECTOR, r, t.surface, role = "inspector")
	controls.shape(ui, INSPECTOR_EDGE, {r.x, r.y, 1, r.height}, t.border)
	pad := px(t, 16)
	x := r.x + pad
	w := r.width - 2 * pad
	y := r.y + px(t, 14)
	head := fmt.bprintf(m.sub_buf[:], "Slide %d", m.selected + 1)
	controls.label(ui, {INSPECTOR_HEAD, "inspector.title"}, {x, y, w, px(t, 22)}, head, .Heading)
	controls.label(ui, {INSPECTOR_SUB, "inspector.subtitle"}, {x, y + px(t, 22), w, px(t, 18)}, slide_title(s), .Caption)
	y += px(t, 50)
	items := [?]controls.Tab{{{TAB_SLIDE, "inspector.tab.slide"}, "Slide"}, {{TAB_TEXT, "inspector.tab.text"}, "Text"}, {{TAB_SHAPE, "inspector.tab.shape"}, "Shape"}}
	content := controls.tabs(ui, {TABS, "inspector.tabs"}, {x, y, w, r.y + r.height - y}, items[:], m.tab)

	ring := px(t, 4)
	view := dagda.Rect{r.x + 1, content.y - ring, r.width - 1, r.y + r.height - content.y + ring}
	sa := controls.scroll_begin(ui, {INSPECTOR_SCROLL, "inspector.scroll"}, view)
	ins := Insp{x = x, w = w, y = content.y - px(t, 6), cap_w = px(t, 84)}
	ins.sb = {info = {SECTIONS, "inspector.groups"}, rect = {x - px(t, 6), 0, w + px(t, 12), 0}}
	switch m.tab {
	case 0:
		if group(m, &ins, .Layout) {
			dropdown_row(m, &ins, LAYOUT, "slide.layout", "Layout", LAYOUT_NAMES[s.layout], m.layout_opts[:], LAYOUT_OPT0 + dagda.Object_Id(s.layout), 0)
		}
		if group(m, &ins, .Background) {
			kinds := [?]controls.Segment{{info = {BG_SOLID, "slide.background.kind.solid"}, text = "Solid"}, {info = {BG_GRADIENT, "slide.background.kind.gradient"}, text = "Gradient"}}
			segment_row(m, &ins, BG_KIND, "slide.background.kind", "Fill", kinds[:], int(s.background))
			color_row(m, &ins, BG_COLOR, s.background == .Gradient ? "Start" : "Colour")
			color_row(m, &ins, BG_END)
			slider_row(m, &ins, BG_ANGLE)
		}
		if group(m, &ins, .Transition) {
			dropdown_row(m, &ins, TRANSITION, "slide.transition", "Effect", TRANSITION_NAMES[s.transition], m.trans_opts[:], TRANSITION_OPT0 + dagda.Object_Id(s.transition), 1)
			slider_row(m, &ins, DURATION)
		}
	case 1:
		fh := px(t, 20) + px(t, 4) + px(t, t.control_h + 4)
		controls.text_input(ui, {TITLE_TEXT, "text.title.text"}, {ins.x, ins.y + px(t, 10), ins.w, fh}, "Title text", slide_title(s), "Slide title")
		ins.y += fh + px(t, 18)
		if group(m, &ins, .Title) {
			dropdown_row(m, &ins, FONT, "text.font", "Font", FONT_NAMES[s.font], m.font_opts[:], FONT_OPT0 + dagda.Object_Id(s.font), 2)
			slider_row(m, &ins, TITLE_SIZE)
			color_row(m, &ins, TITLE_COLOR)
			aligns := [?]controls.Segment{{info = {ALIGN_LEFT, "text.align.left"}, text = "Left"}, {info = {ALIGN_CENTER, "text.align.center"}, text = "Center"}, {info = {ALIGN_RIGHT, "text.align.right"}, text = "Right"}}
			segment_row(m, &ins, ALIGN, "text.align", "Align", aligns[:], int(s.align))
			r := caption_row(m, &ins, BOLD, "")
			controls.checkbox(ui, {BOLD, "text.title.bold"}, r, "Bold", s.bold ? .On : .Off)
			member(m, BOLD)
		}
		if group(m, &ins, .Body) {
			slider_row(m, &ins, BODY_SIZE)
			color_row(m, &ins, BODY_COLOR)
		}
	case 2:
		if group(m, &ins, .Fill) {
			kinds := [?]controls.Segment{{info = {SHAPE_RECT, "shape.kind.rectangle"}, text = "Rectangle"}, {info = {SHAPE_ELLIPSE, "shape.kind.ellipse"}, text = "Ellipse"}}
			segment_row(m, &ins, SHAPE_KIND, "shape.kind", "Shape", kinds[:], int(s.shape_kind))
			color_row(m, &ins, FILL)
			slider_row(m, &ins, OPACITY)
		}
		if group(m, &ins, .Border) {
			slider_row(m, &ins, BORDER_WIDTH)
			color_row(m, &ins, BORDER_COLOR)
		}
		if group(m, &ins, .Corners) {
			slider_row(m, &ins, RADIUS)
		}
		if group(m, &ins, .Effects) {
			r := caption_row(m, &ins, SHADOW, "")
			controls.toggle_switch(ui, {SHADOW, "shape.shadow"}, r, "Drop shadow", s.shadow)
			member(m, SHADOW)
			slider_row(m, &ins, SHADOW_BLUR)
		}
	}
	controls.scroll_end(ui, &sa, pad = 12)
}

// group adds a collapsible group header and reports whether it is open.
group :: proc(m: ^Model, ins: ^Insp, g: Group) -> bool {
	ui := &m.ui
	t := ui.tokens
	ins.y += px(t, 8)
	ins.sb.y = ins.y
	open := controls.sidebar_section(ui, &ins.sb, {GROUP0 + dagda.Object_Id(g), GROUP_ROLES[g]}, GROUP_NAMES[g], m.open[g])
	ins.y = ins.sb.y + px(t, 4)
	return open
}

// caption_row lays out one row: the caption at left, the control's rect at right.
caption_row :: proc(m: ^Model, ins: ^Insp, id: dagda.Object_Id, caption: string) -> dagda.Rect {
	ui := &m.ui
	t := ui.tokens
	h := px(t, t.control_h)
	if len(caption) > 0 {
		controls.label(ui, {CAPTION0 + id, "inspector.caption"}, {ins.x, ins.y, ins.cap_w - px(t, 8), h}, caption, .Muted)
	}
	r := dagda.Rect{ins.x + ins.cap_w, ins.y, ins.w - ins.cap_w, h}
	ins.y += h + px(t, 10)
	return r
}

Mark :: struct {
	e, g, ls: int,
}

mark :: proc(ui: ^controls.Ui) -> Mark {
	return {ui.n_elements, ui.n_graphics, ui.n_label_styles}
}

// fade_since disables and fades everything built since mk: the controls
// package has no disabled state for sliders, segments or toggles, so the
// inspector marks the elements disabled (no actions, not a Tab stop) and
// fades their paint itself.
fade_since :: proc(ui: ^controls.Ui, mk: Mark) {
	fade :: proc(c: dagda.Color) -> dagda.Color {
		return {c.r, c.g, c.b, u8(int(c.a) * 40 / 100)}
	}
	for &e in ui.elements[mk.e:ui.n_elements] {
		e.disabled = true
	}
	for &g in ui.graphics[mk.g:ui.n_graphics] {
		g.fill, g.stroke = fade(g.fill), fade(g.stroke)
		g.shadow = {}
		g.surface = nil
		g.hover_fill, g.hover_stroke, g.pressed_fill, g.pressed_stroke = nil, nil, nil, nil
	}
	for &ls in ui.label_styles[mk.ls:ui.n_label_styles] {
		if c, ok := ls.style.color.?; ok {
			ls.style.color = fade(c)
		}
	}
}

slider_row :: proc(m: ^Model, ins: ^Insp, id: dagda.Object_Id) {
	ui := &m.ui
	s := current(m)
	if !control_shown(s, id) {
		return
	}
	spec, _ := slider_spec(id)
	mk := mark(ui)
	r := caption_row(m, ins, id, spec.caption)
	controls.slider(ui, {id, spec.role}, r, slider_value(s, id)^, spec.lo, spec.hi, spec.step, spec.format)
	expose_slider_value(ui, mk, id)
	member(m, id)
	if !control_enabled(s, id) {
		fade_since(ui, mk)
	}
	add_tooltip(m, id, spec.tooltip)
}

color_row :: proc(m: ^Model, ins: ^Insp, id: dagda.Object_Id, caption := "") {
	ui := &m.ui
	s := current(m)
	p := picker_index(id)
	if !control_shown(s, id) {
		return
	}
	spec := PICKERS[p]
	cap := len(caption) > 0 ? caption : spec.caption
	r := caption_row(m, ins, id, cap)
	c := picker_value(s, id)^
	hex := hex_of(m.hex_bufs[p][:], c)
	enabled := control_enabled(s, id)
	controls.icon_button(ui, {id, spec.role}, r, .Chevron_Down, hex, disabled = !enabled, trailing = true)
	left_align(ui, id)
	member(m, id)
	m.pickers[p] = {id = id, kind = .Full, swatches = m.swatches[p][:], value = c, disabled = !enabled}
	add_tooltip(m, id, spec.tooltip)
}

dropdown_row :: proc(m: ^Model, ins: ^Insp, id: dagda.Object_Id, role, caption, value: string, options: []dagda.Dropdown_Option, selected: dagda.Object_Id, slot: int) {
	ui := &m.ui
	r := caption_row(m, ins, id, caption)
	controls.icon_button(ui, {id, role}, r, .Chevron_Down, value, trailing = true)
	left_align(ui, id)
	member(m, id)
	m.dropdowns[slot] = {id = id, kind = .List, options = options, selected = selected}
}

segment_row :: proc(m: ^Model, ins: ^Insp, id: dagda.Object_Id, role, caption: string, items: []controls.Segment, selected: int) {
	r := caption_row(m, ins, id, caption)
	controls.segmented(&m.ui, {id, role}, r, items, selected)
}

// expose_slider_value copies a slider's shown value ("0.6 s") onto the slider
// element's own text, drawn transparent, so `inspect <role>` reports the
// value on the control an agent acts on. The controls package puts it only
// on a separate "slider.value" label and in the accessible name, which a
// tooltip replaces.
expose_slider_value :: proc(ui: ^controls.Ui, mk: Mark, id: dagda.Object_Id) {
	value := ""
	for e in ui.elements[mk.e:ui.n_elements] {
		if e.info.role == "slider.value" {
			value = e.text
		}
	}
	for &e in ui.elements[mk.e:ui.n_elements] {
		if e.info.id == id {
			e.text = value
		}
	}
	hide_row_text(ui, id)
}

// left_align puts a trigger's value at its leading edge, the chevron trailing.
left_align :: proc(ui: ^controls.Ui, id: dagda.Object_Id) {
	t := ui.tokens
	for &bs in ui.button_styles[:ui.n_button_styles] {
		if bs.id == id {
			bs.style.align = .Left
			bs.style.inset = px(t, 10)
		}
	}
}

add_tooltip :: proc(m: ^Model, id: dagda.Object_Id, text: string) {
	for &tt in m.tooltips {
		if tt.text == "" {
			tt = {id = id, text = text}
			return
		}
	}
}

// --- status bar -------------------------------------------------------------------

build_status :: proc(m: ^Model, r: dagda.Rect) {
	ui := &m.ui
	t := ui.tokens
	s := current(m)
	controls.shape(ui, STATUS_BAR, r, t.surface, role = "editor.status_bar")
	controls.shape(ui, STATUS_EDGE, {r.x, r.y, r.width, 1}, t.border)
	pad := px(t, 14)
	left := fmt.bprintf(m.status_buf[:], "Slide %d of %d  ·  %s", m.selected + 1, SLIDE_COUNT, LAYOUT_NAMES[s.layout])
	controls.label(ui, {STATUS, "editor.status"}, {r.x + pad, r.y, r.width * 0.6, r.height}, left, .Caption)
	right: string
	if s.transition == .None {
		right = "No transition"
	} else {
		right = fmt.bprintf(m.right_buf[:], "%s transition, %.1f s", TRANSITION_NAMES[s.transition], s.duration)
	}
	controls.label(ui, {STATUS_RIGHT, "editor.status.transition"}, {r.x + r.width * 0.6, r.y, r.width * 0.4 - pad, r.height}, right, .Caption, .Right)
}

