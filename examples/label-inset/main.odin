// label-inset shows Label_Style.inset (#241): a document window's boxless
// status bar, whose items are sized with sdlhost.measure_canvas_element and
// sit flush against their own edges, next to a boxed label that keeps the
// host's padding.
//
//   status.position  "Slide 1 of 3", box none, inset 0, left aligned
//   status.saved     "Saved", box none, inset 0, right aligned at the edge
//   notes            two lines, box none, inset 0, left aligned
//   note             a boxed label with inset omitted: 16 points of padding
//   next             a button: the next slide, and the save state changes
//
// Every label is measured in the builder on each rebuild, so its box follows
// its text. Build with -define:LABEL_INSET_LEGACY=true for the status items
// as the issue found them: inset omitted, sized to the bare text width. The
// host's padding then pushes the text past the box and `dagda verify`
// reports text_overflow.
//
// stdout: READY, then "SLIDE <n>" after each change.
package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

LEGACY :: #config(LABEL_INSET_LEGACY, false)

POSITION_ID :: dagda.Object_Id(1)
SAVED_ID :: dagda.Object_Id(2)
NOTES_ID :: dagda.Object_Id(3)
NOTE_ID :: dagda.Object_Id(4)
NEXT_ID :: dagda.Object_Id(5)
BAR_ID :: dagda.Object_Id(6)

CANVAS :: dagda.Size{width = 640, height = 360}
BAR_H :: f32(40)
MARGIN :: f32(12)
STATUS_SIZE :: f32(16)
SLIDES :: 3

Doc :: struct {
	slide:     int,
	position:  [32]u8,
	styles:    [4]dagda.Label_Style_Entry,
	elements:  [6]dagda.Canvas_Element,
}

status_style :: proc(align: dagda.Label_H_Align) -> dagda.Label_Style {
	when LEGACY {
		return {box = .None, font_size = STATUS_SIZE, align = align, valign = .Middle}
	} else {
		return {box = .None, inset = 0, font_size = STATUS_SIZE, align = align, valign = .Middle}
	}
}

init_styles :: proc(d: ^Doc) {
	d.styles = {
		{id = POSITION_ID, style = status_style(.Left)},
		{id = SAVED_ID, style = status_style(.Right)},
		{id = NOTES_ID, style = {box = .None, inset = 0, font_size = STATUS_SIZE, align = .Left, valign = .Top}},
		{id = NOTE_ID, style = {font_size = STATUS_SIZE, align = .Left}}, // inset omitted: host padding
	}
}

// sized returns el with its measured size at (x, y); with right set, x is
// its right edge. Outside a builder it keeps el's bounds.
sized :: proc(el: dagda.Canvas_Element, x, y: f32, right := false) -> dagda.Canvas_Element {
	out := el
	size, ok := sdlhost.measure_canvas_element(el)
	if !ok {
		return out
	}
	out.bounds = {x = right ? x - size.width : x, y = y, width = size.width, height = size.height}
	return out
}

// status_item sizes a status bar item: measured, or (legacy) the bare text
// width, vertically centered in the bar.
status_item :: proc(el: dagda.Canvas_Element, x: f32, right := false) -> dagda.Canvas_Element {
	bar_y := CANVAS.height - BAR_H
	when LEGACY {
		// The bare text width: the measured width less the 16-point
		// padding the omitted inset adds on each side.
		out := sized(el, x, bar_y, right)
		w := max(out.bounds.width - 32, 0)
		out.bounds = {x = right ? x - w : x, y = bar_y, width = w, height = BAR_H}
		return out
	} else {
		out := sized(el, x, bar_y, right)
		out.bounds.y = bar_y + (BAR_H - out.bounds.height) * 0.5
		return out
	}
}

canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	d := (^Doc)(user_data)
	position := fmt.bprintf(d.position[:], "Slide %d of %d", d.slide + 1, SLIDES)
	saved := d.slide == 0 ? "Saved" : "Unsaved changes"
	bar_y := CANVAS.height - BAR_H
	d.elements = {
		{info = {id = BAR_ID, role = "status.bar"}, kind = .Rectangle, bounds = {0, bar_y, CANVAS.width, BAR_H}},
		status_item({info = {id = POSITION_ID, role = "status.position"}, kind = .Label, text = position}, MARGIN),
		status_item({info = {id = SAVED_ID, role = "status.saved"}, kind = .Label, text = saved}, CANVAS.width - MARGIN, right = true),
		sized({info = {id = NOTES_ID, role = "notes"}, kind = .Label, text = "Speaker notes\nRead the second line aloud"}, MARGIN, 140),
		sized({info = {id = NOTE_ID, role = "note"}, kind = .Label, text = "Boxed label keeps its padding"}, MARGIN, 24),
		{info = {id = NEXT_ID, role = "next"}, kind = .Button, text = "Next slide", bounds = {CANVAS.width - MARGIN - 160, 24, 160, 44}},
	}
	return {size = CANVAS, elements = d.elements[:]}
}

handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	d := (^Doc)(user_data)
	if id != NEXT_ID || action != .Activate {
		return false
	}
	d.slide = (d.slide + 1) % SLIDES
	fmt.printf("SLIDE %d\n", d.slide + 1)
	_ = os.flush(os.stdout)
	return true
}

on_ready :: proc(user_data: rawptr, h: sdlhost.Rebuild_Handle) {
	fmt.println("READY")
	_ = os.flush(os.stdout)
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: label-inset [--size WxH] [--control-stdin] [--socket PATH]")
		os.exit(2)
	}
	d: Doc
	init_styles(&d)
	os.exit(sdlhost.run({
		title        = "Label Inset",
		width        = i32(CANVAS.width),
		height       = i32(CANVAS.height),
		user_data    = &d,
		canvas       = canvas,
		handle       = handle,
		on_ready     = on_ready,
		label_styles = d.styles[:],
	}, opts))
}
