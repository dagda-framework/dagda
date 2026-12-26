// A compact shape inspector: dense controls (controls.set_density), controls
// that turn off when they do not apply (disabled), and a stepper the
// controls package has no builder for, built from its public widget procs.
//
//   build/compact-controls                          open it
//   build/compact-controls --density comfortable    the default density
//   build/compact-controls --theme light --snap out.png
package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "dagda:dagda"
import "dagda:dagda/controls"
import "dagda:dagda/sdlhost"

TOOLBAR :: dagda.Object_Id(1)
UNDO :: dagda.Object_Id(2)
ZOOM :: dagda.Object_Id(3)
FIT :: dagda.Object_Id(4)
COMPACT :: dagda.Object_Id(5)
TITLE :: dagda.Object_Id(10)
LOCK :: dagda.Object_Id(11)
WIDTH_CAPTION :: dagda.Object_Id(12)
WIDTH_DOWN :: dagda.Object_Id(13)
WIDTH :: dagda.Object_Id(14)
WIDTH_UP :: dagda.Object_Id(15)
OPACITY_CAPTION :: dagda.Object_Id(16)
OPACITY :: dagda.Object_Id(17)
SHADOW :: dagda.Object_Id(18)
BLUR_CAPTION :: dagda.Object_Id(19)
BLUR :: dagda.Object_Id(20)
ALIGN_CAPTION :: dagda.Object_Id(21)
ALIGN :: dagda.Object_Id(22)
ALIGN_LEFT :: dagda.Object_Id(23)
ALIGN_CENTER :: dagda.Object_Id(24)
ALIGN_RIGHT :: dagda.Object_Id(25)
ALIGN_JUSTIFY :: dagda.Object_Id(26)
RULE :: dagda.Object_Id(27)
PREVIEW :: dagda.Object_Id(28)

WIDTH_MIN :: 20
WIDTH_MAX :: 200
WIDTH_STEP :: 10

Inspector :: struct {
	ui:        controls.Ui,
	compact:   bool,
	locked:    bool,
	width:     int,
	opacity:   f32,
	shadow:    bool,
	blur:      f32,
	align:     int,
	undo:      int, // changes that can be undone (the count only)
	zoom:      int,
	width_buf: [16]u8,
	zoom_buf:  [16]u8,
}

canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	s := (^Inspector)(user_data)
	ui := &s.ui
	size, ok := sdlhost.current_viewport()
	if !ok { size = {320, 420} }
	controls.ui_begin(ui, size)
	t := ui.tokens
	px :: controls.px
	h := px(t, t.control_h)
	pad := px(t, t.pad)
	gap := px(t, t.gap)

	// A toolbar with an app-built item in it: the zoom field sits in a
	// toolbar slot, so Left and Right reach it and the separators after it
	// keep distinct IDs.
	bar_h := h + px(t, 8)
	tb := controls.toolbar_begin(ui, {TOOLBAR, "inspector.toolbar"}, {0, 0, size.width, bar_h})
	controls.toolbar_button(ui, &tb, {UNDO, "inspector.undo"}, "Undo", disabled = s.undo == 0)
	controls.toolbar_separator(ui, &tb)
	if r, fits := controls.toolbar_slot(ui, &tb, ZOOM, 64); fits {
		controls.field(ui, {ZOOM, "inspector.zoom"}, r, fmt.bprintf(s.zoom_buf[:], "%d%%", s.zoom), name = "Zoom")
	}
	controls.toolbar_button(ui, &tb, {FIT, "inspector.fit"}, "Fit")
	controls.toolbar_separator(ui, &tb)
	controls.toolbar_button(ui, &tb, {COMPACT, "inspector.compact"}, "Compact", toggled = s.compact)
	controls.toolbar_end(ui, &tb)

	x := pad
	w := size.width - 2 * pad
	y := bar_h + pad
	controls.label(ui, {TITLE, "inspector.title"}, {x, y, w, h}, "Rectangle", .Heading)
	y += h + gap
	controls.toggle_switch(ui, {LOCK, "inspector.lock"}, {x, y, w, h}, "Lock layer", s.locked)
	y += h + gap * 2
	controls.shape(ui, RULE, {x, y, w, max(px(t, 1), 1)}, t.border)
	y += gap * 2

	// Everything below the lock is turned off while the layer is locked.
	off := s.locked
	cap_w := px(t, 64)
	row :: proc(ui: ^controls.Ui, id: dagda.Object_Id, role, text: string, x, y, w, h: f32) {
		controls.label(ui, {id, role}, {x, y, w, h}, text, .Caption)
	}
	row(ui, WIDTH_CAPTION, "inspector.width.caption", "Width", x, y, cap_w, h)
	stepper(s, {x + cap_w, y, px(t, 120), h}, off)
	y += h + gap
	row(ui, OPACITY_CAPTION, "inspector.opacity.caption", "Opacity", x, y, cap_w, h)
	controls.slider(ui, {OPACITY, "inspector.opacity"}, {x + cap_w, y, w - cap_w, h}, s.opacity, 0, 100, 5, "%.0f%%", disabled = off)
	y += h + gap
	controls.checkbox(ui, {SHADOW, "inspector.shadow"}, {x, y, w, h}, "Drop shadow", s.shadow ? .On : .Off, disabled = off)
	y += h + gap
	// Blur only applies to a shadow.
	row(ui, BLUR_CAPTION, "inspector.blur.caption", "Blur", x, y, cap_w, h)
	controls.slider(ui, {BLUR, "inspector.blur"}, {x + cap_w, y, w - cap_w, h}, s.blur, 0, 40, 1, "%.0f pt", disabled = off || !s.shadow)
	y += h + gap
	row(ui, ALIGN_CAPTION, "inspector.align.caption", "Align", x, y, cap_w, h)
	// Justify is offered but this shape's text cannot use it.
	segs := [?]controls.Segment{
		{info = {ALIGN_LEFT, "inspector.align.left"}, text = "Left"},
		{info = {ALIGN_CENTER, "inspector.align.center"}, text = "Center"},
		{info = {ALIGN_RIGHT, "inspector.align.right"}, text = "Right"},
		{info = {ALIGN_JUSTIFY, "inspector.align.justify"}, text = "Justify", disabled = true},
	}
	controls.segmented(ui, {ALIGN, "inspector.align"}, {x + cap_w, y, w - cap_w, h}, segs[:], s.align, disabled = off)
	y += h + gap * 2

	// A preview of the shape at its width and opacity.
	a := u8(s.opacity / 100 * 255)
	pw := min(f32(s.width), w)
	controls.shape(ui, PREVIEW, {x + (w - pw) / 2, y, pw, max(size.height - y - pad, 0)}, {t.accent.r, t.accent.g, t.accent.b, a}, radius = px(t, t.radius), role = "inspector.preview",
		shadow = s.shadow ? controls.scale_shadow(t, {offset = {0, 2}, blur = s.blur, color = {0, 0, 0, 80}}) : {})
	return controls.ui_end(ui)
}

// stepper is a control the package has no builder for: a field between a
// minus and a plus button, admitted whole (widget_begin/end). The buttons
// are the app's own elements, styled with the package's quiet face, and
// named for assistive technology; each is disabled at its end of the range.
stepper :: proc(s: ^Inspector, r: dagda.Rect, off: bool) {
	ui := &s.ui
	t := ui.tokens
	bw := r.height
	w := controls.widget_begin(ui)
	face := controls.button_face(ui, .Quiet)
	controls.element(ui, {WIDTH_DOWN, "inspector.width.down"}, .Button, {r.x, r.y, bw, r.height}, "−", disabled = off || s.width <= WIDTH_MIN)
	controls.style_button(ui, WIDTH_DOWN, face)
	controls.set_accessible(ui, {id = WIDTH_DOWN, role = .Button, name = "Narrower"})
	controls.field(ui, {WIDTH, "inspector.width"}, {r.x + bw + controls.px(t, 2), r.y, r.width - 2 * bw - controls.px(t, 4), r.height}, fmt.bprintf(s.width_buf[:], "%d", s.width), name = "Width", disabled = off)
	controls.element(ui, {WIDTH_UP, "inspector.width.up"}, .Button, {r.x + r.width - bw, r.y, bw, r.height}, "+", disabled = off || s.width >= WIDTH_MAX)
	controls.style_button(ui, WIDTH_UP, face)
	controls.set_accessible(ui, {id = WIDTH_UP, role = .Button, name = "Wider"})
	controls.widget_end(ui, w)
}

set_width :: proc(s: ^Inspector, v: int) -> bool {
	v := clamp(v, WIDTH_MIN, WIDTH_MAX)
	if v == s.width { return false }
	s.width = v
	s.undo += 1
	return true
}

apply :: proc(s: ^Inspector, ev: controls.Event) -> bool {
	#partial switch ev.kind {
	case .Toggled:
		switch ev.item {
		case LOCK:    s.locked = ev.checked
		case SHADOW:  s.shadow = ev.checked; s.undo += 1
		case COMPACT:
			s.compact = ev.checked
			controls.set_density(&s.ui, s.compact ? .Compact : .Comfortable)
		}
	case .Value_Changed:
		if ev.item == OPACITY { s.opacity = ev.value } else { s.blur = ev.value }
		s.undo += 1
	case .Tab_Selected:
		s.align = ev.index
		s.undo += 1
	case .Pressed:
		switch ev.item {
		case UNDO: s.undo = max(s.undo - 1, 0)
		case FIT:  s.zoom = 100
		}
	case:
		return false
	}
	return true
}

handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	s := (^Inspector)(user_data)
	// The stepper's buttons are the app's own: activate does not know them.
	switch id {
	case WIDTH_DOWN: return set_width(s, s.width - WIDTH_STEP)
	case WIDTH_UP:   return set_width(s, s.width + WIDTH_STEP)
	}
	ev, ok := controls.activate(&s.ui, id)
	return ok && apply(s, ev)
}

on_key :: proc(user_data: rawptr, key: sdlhost.Key, mods: sdlhost.Key_Mods, repeat: bool) -> bool {
	s := (^Inspector)(user_data)
	ev, ok := controls.key(&s.ui, key, mods, sdlhost.current_focused_button())
	return ok && apply(s, ev)
}

on_pointer :: proc(user_data: rawptr, ev: sdlhost.Pointer_Event) -> bool {
	s := (^Inspector)(user_data)
	out, ok := controls.pointer(&s.ui, ev)
	return ok && apply(s, out)
}

on_commit :: proc(user_data: rawptr, id: dagda.Object_Id, text: string) -> bool {
	s := (^Inspector)(user_data)
	digits := text
	for len(digits) > 0 && digits[len(digits) - 1] == '%' { digits = digits[:len(digits) - 1] }
	v, ok := strconv.parse_int(digits)
	switch id {
	case WIDTH:
		// A width that is not a number leaves the width as it was.
		if ok { set_width(s, v) }
		return true
	case ZOOM:
		if ok { s.zoom = clamp(v, 10, 800) }
		return true
	}
	return false
}

main :: proc() {
	s := new(Inspector)
	s.compact, s.width, s.opacity, s.shadow, s.blur, s.zoom = true, 120, 80, false, 12, 100
	scheme := controls.Scheme.Dark
	host_args := make([dynamic]string)
	args := os.args[1:]
	for i := 0; i < len(args); i += 1 {
		if args[i] == "--theme" && i + 1 < len(args) {
			i += 1
			scheme = args[i] == "light" ? .Light : .Dark
		} else if args[i] == "--density" && i + 1 < len(args) {
			i += 1
			s.compact = args[i] != "comfortable"
		} else {
			append(&host_args, args[i])
		}
	}
	opts, ok := sdlhost.parse_cli_args(host_args[:])
	if !ok || !controls.ui_init(&s.ui, scheme) {
		fmt.eprintln("usage: compact-controls [--theme light|dark] [--density compact|comfortable] [host options]")
		os.exit(2)
	}
	controls.set_density(&s.ui, s.compact ? .Compact : .Comfortable)
	app := sdlhost.App{
		title      = "Inspector",
		width      = 320,
		height     = 420,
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
