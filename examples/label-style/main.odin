// label-style shows App.label_styles on a presented slide: a text-only title
// and a multiline body drawn straight over the slide background, plus a
// footer that sets only its alignment.
//
// Right and Left step through variants that rewrite the style table in place
// and rebuild, so the same IDs repaint with different styles:
//
//   0 presented     title: none, gold, 56 pt, center/middle
//                   body:  none, mint, 30 pt, left/top
//                   footer: align right only (box and color are defaults)
//   1 boxed         as 0, with the title's box set back to Box
//   2 right-middle  title right/top, body right/middle
//   3 unstyled      every entry omitted: host defaults, no "style" in inspect
//   4 overflow      a title wider than its box centered exactly, and a body
//                   taller than its box, both clipped to their boxes
//   5 color-only    the title sets only its color
//   6 center-body   the body centers each line
//
// stdout: READY, then "VARIANT <n> <name>" after each change.
package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

TITLE_ID :: dagda.Object_Id(1)
BODY_ID :: dagda.Object_Id(2)
FOOTER_ID :: dagda.Object_Id(3)

CANVAS :: dagda.Size{width = 960, height = 540}
GOLD :: dagda.Color{255, 206, 84, 255}
MINT :: dagda.Color{120, 230, 190, 255}

TITLE_TEXT :: "Quarterly Review"
LONG_TITLE :: "An overflowing headline far wider than the box it lives in"
BODY_TEXT :: "Revenue up 12%\nTwo new markets\nHiring plan"
LONG_BODY :: "One\nTwo\nThree\nFour\nFive\nSix\nSeven"

VARIANT_NAMES := [?]string{"presented", "boxed", "right-middle", "unstyled", "overflow", "color-only", "center-body"}

Slide :: struct {
	variant:  int,
	styles:   [3]dagda.Label_Style_Entry,
	elements: [3]dagda.Canvas_Element,
}

apply_variant :: proc(s: ^Slide) {
	title := dagda.Label_Style{box = .None, color = GOLD, font_size = 56, align = .Center, valign = .Middle}
	body := dagda.Label_Style{box = .None, color = MINT, font_size = 30, align = .Left, valign = .Top}
	footer := dagda.Label_Style{align = .Right}
	switch s.variant {
	case 1:
		title.box = .Box
	case 2:
		title.align, title.valign = .Right, .Top
		body.align, body.valign = .Right, .Middle
	case 3:
		title, body, footer = {}, {}, {}
	case 4:
		body.font_size = 40
	case 5:
		title = {color = GOLD}
	case 6:
		body.align = .Center
	}
	s.styles = {{id = TITLE_ID, style = title}, {id = BODY_ID, style = body}, {id = FOOTER_ID, style = footer}}
}

canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	s := (^Slide)(user_data)
	overflow := s.variant == 4
	s.elements = {
		{info = {id = TITLE_ID, role = "slide.title"}, kind = .Label, text = overflow ? LONG_TITLE : TITLE_TEXT, bounds = {x = 180, y = 40, width = 600, height = 110}},
		{info = {id = BODY_ID, role = "slide.body"}, kind = .Label, text = overflow ? LONG_BODY : BODY_TEXT, bounds = {x = 180, y = 180, width = 600, height = 240}},
		{info = {id = FOOTER_ID, role = "slide.footer"}, kind = .Label, text = "Page 3", bounds = {x = 180, y = 450, width = 600, height = 60}},
	}
	return {size = CANVAS, elements = s.elements[:]}
}

on_key :: proc(user_data: rawptr, key: sdlhost.Key, mods: sdlhost.Key_Mods, repeat: bool) -> bool {
	s := (^Slide)(user_data)
	#partial switch key {
	case .Right:
		s.variant = (s.variant + 1) % len(VARIANT_NAMES)
	case .Left:
		s.variant = (s.variant + len(VARIANT_NAMES) - 1) % len(VARIANT_NAMES)
	case:
		return false
	}
	apply_variant(s) // refresh the borrowed table in place, then rebuild
	fmt.printf("VARIANT %d %s\n", s.variant, VARIANT_NAMES[s.variant])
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
		fmt.eprintln("usage: label-style [--size WxH] [--control-stdin] [--socket PATH]")
		os.exit(2)
	}
	s: Slide
	apply_variant(&s)
	os.exit(sdlhost.run({
		title        = "Label Style",
		width        = i32(CANVAS.width),
		height       = i32(CANVAS.height),
		user_data    = &s,
		canvas       = canvas,
		on_key       = on_key,
		on_ready     = on_ready,
		label_styles = s.styles[:],
	}, opts))
}
