#+test
package sdlhost

import "core:encoding/json"
import "core:math"
import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

// #241: Label_Style.inset controls a plain label's horizontal padding, and
// label_draw, the text audit (what verify checks) and measure_canvas_element
// apply the same rule. A boxless status label with inset 0, sized from
// measure_canvas_element, starts (or ends) exactly at its box edge and fits;
// a label that leaves inset omitted keeps the legacy padding.

@(private = "file")
LI_CANVAS :: dagda.Size{width = 640, height = 160}
@(private = "file")
LI_INK :: dagda.Color{255, 0, 255, 255}
@(private = "file")
LI_MULTI :: "Line one\nA longer second line"

@(private = "file")
LI_App :: struct {
	elements: [7]dagda.Canvas_Element,
	measured: [7]bool,
}

@(private = "file")
li_styles := [?]dagda.Label_Style_Entry{
	{id = 1, style = {box = .None, inset = 0, align = .Left, font_size = 16, color = LI_INK}},
	{id = 2, style = {box = .None, inset = 0, align = .Right, font_size = 16, color = LI_INK}},
	// Boxed, inset omitted: the legacy padding.
	{id = 3, style = {align = .Left, font_size = 16, color = LI_INK}},
	{id = 4, style = {box = .None, inset = 0, align = .Left, font_size = 16, color = LI_INK}},
	{id = 5, style = {box = .None, inset = 0, align = .Right, font_size = 16, color = LI_INK}},
	// Boxless, inset omitted, sized to its bare text width as in the issue:
	// the legacy padding still applies, so it overflows.
	{id = 6, style = {box = .None, align = .Left, font_size = 16, color = LI_INK}},
	// 14 points: at some scales the size in pixels is not whole (below).
	{id = 7, style = {box = .None, inset = 0, align = .Left, font_size = 14, color = LI_INK}},
}

// li_place measures el inside the builder and gives it that size at (x, y),
// or with its right edge at x when right is set.
@(private = "file")
li_place :: proc(a: ^LI_App, i: int, el: dagda.Canvas_Element, x, y: f32, right := false) {
	e := el
	size, ok := measure_canvas_element(e)
	a.measured[i] = ok
	e.bounds = {x = right ? x - size.width : x, y = y, width = size.width, height = size.height}
	a.elements[i] = e
}

@(private = "file")
li_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	a := (^LI_App)(user_data)
	li_place(a, 0, {info = {id = 1, role = "status.position"}, kind = .Label, text = "Slide 1 of 2"}, 10, 112)
	li_place(a, 1, {info = {id = 2, role = "status.saved"}, kind = .Label, text = "Saved"}, 630, 112, right = true)
	li_place(a, 2, {info = {id = 3, role = "boxed"}, kind = .Label, text = "Boxed text"}, 10, 10)
	li_place(a, 3, {info = {id = 4, role = "multi.left"}, kind = .Label, text = LI_MULTI}, 200, 10)
	li_place(a, 4, {info = {id = 5, role = "multi.right"}, kind = .Label, text = LI_MULTI}, 630, 10, right = true)
	bare := font_measure_width(&dispatch_host.font, "Slide 1 of 2", 16)
	a.elements[5] = {info = {id = 6, role = "legacy"}, kind = .Label, text = "Slide 1 of 2", bounds = {200, 112, math.ceil(bare), 40}}
	a.measured[5] = true
	li_place(a, 6, {info = {id = 7, role = "small"}, kind = .Label, text = LI_MULTI}, 400, 112)
	return {size = LI_CANVAS, elements = a.elements[:]}
}

@(private = "file")
li_fit :: proc(els: json.Array, id: i64) -> (fit: json.Object, ok: bool) {
	for v in els {
		o := v.(json.Object)
		if o["id"].(json.Integer) == id {
			fit, ok = o["text_fit"].(json.Object)
			return
		}
	}
	return nil, false
}

@(private = "file")
li_num :: proc(v: json.Value) -> f32 {
	#partial switch x in v {
	case json.Integer: return f32(x)
	case json.Float:   return f32(x)
	}
	return 0
}

@(private = "file")
li_rect :: proc(o: json.Object, key: string) -> dagda.Rect {
	r := o[key].(json.Object)
	return {li_num(r["x"]), li_num(r["y"]), li_num(r["width"]), li_num(r["height"])}
}

@(private = "file")
li_overflow :: proc(fit: json.Object) -> f32 {
	o := fit["overflow"].(json.Object)
	return max(li_num(o["left"]), li_num(o["right"]), li_num(o["top"]), li_num(o["bottom"]))
}

// li_ink returns the leftmost and rightmost columns of magenta text ink in
// the window rect r, and the count of ink pixels outside it (within a
// margin around it).
@(private = "file")
li_ink :: proc(surface: ^sdl.Surface, r: dagda.Rect) -> (left, right: i32, found: bool, outside: int) {
	margin: i32 = 12
	x0, y0 := i32(math.floor(r.x)), i32(math.floor(r.y))
	x1, y1 := i32(math.ceil(r.x + r.width)), i32(math.ceil(r.y + r.height))
	left, right = max(i32), min(i32)
	for y in max(y0 - margin, 0) ..< min(y1 + margin, surface.h) {
		for x in max(x0 - margin, 0) ..< min(x1 + margin, surface.w) {
			c: sdl.Color
			_ = sdl.ReadSurfacePixel(surface, x, y, &c.r, &c.g, &c.b, &c.a)
			if !(c.r > 100 && c.b > 100 && c.g < 80) {
				continue
			}
			if x < x0 || x >= x1 || y < y0 || y >= y1 {
				outside += 1
				continue
			}
			left, right, found = min(left, x), max(right, x), true
		}
	}
	return
}

@(test)
test_label_inset_measure_audit_and_draw_agree :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	// Fitted canvas scales 1, 2, 0.5625 (verify's 360-wide run of a 640-wide
	// app) and 1.5625. 16 points is a whole number of pixels at each.
	for win in ([?][2]i32{{640, 160}, {1280, 320}, {360, 90}, {1000, 250}}) {
		s := f32(win.x) / LI_CANVAS.width
		surface := sdl.CreateSurface(win.x, win.y, .RGBA32)
		if !testing.expect(t, surface != nil) { return }
		defer sdl.DestroySurface(surface)
		renderer := sdl.CreateSoftwareRenderer(surface)
		if !testing.expect(t, renderer != nil) { return }
		defer sdl.DestroyRenderer(renderer)

		a: LI_App
		h: Host
		h.app = App{title = "Inset", width = win.x, height = win.y, user_data = &a, canvas = li_canvas, label_styles = li_styles[:]}
		h.viewport = {width = f32(win.x), height = f32(win.y)}
		h.renderer = renderer
		h.menu.highlighted = -1
		if !testing.expect(t, font_init(&h.font)) { return }
		defer {
			font_destroy_textures(&h.font)
			font_destroy(&h.font)
			text_edit_destroy(&h.text_edit)
			dagda.frame_destroy(&h.driver_frame)
			dagda.frame_destroy(&h.frame)
			delete(h.label_styles)
		}
		if !testing.expect(t, host_rebuild_frame(&h)) { return }
		for m, i in a.measured {
			testing.expectf(t, m, "element %d was not measured in the builder", i + 1)
		}
		testing.expect_value(t, h.frame.transform.scale, s)

		// Measured logical sizes: inset 0 adds no horizontal padding, the
		// omitted inset adds 16 points a side.
		bare := math.ceil(font_measure_width(&h.font, "Slide 1 of 2", 16))
		testing.expect_value(t, a.elements[0].bounds.width, bare)
		testing.expect_value(t, a.elements[2].bounds.width, math.ceil(font_measure_width(&h.font, "Boxed text", 16)) + 32)

		b: strings.Builder
		strings.builder_init(&b)
		defer strings.builder_destroy(&b)
		if !testing.expect(t, write_audit(&h, &b)) { return }
		v, err := json.parse(b.buf[:], parse_integers = true)
		if !testing.expectf(t, err == nil, "audit is not JSON: %v", err) { return }
		defer json.destroy_value(v)
		els := v.(json.Object)["elements"].(json.Array)

		host_draw(&h)
		testing.expect(t, sdl.FlushRenderer(renderer))

		for id in ([]i64{1, 2, 3, 4, 5}) {
			fit, ok := li_fit(els, id)
			if !testing.expectf(t, ok, "scale %v: no text_fit for %d", s, id) { continue }
			text, box := li_rect(fit, "text"), li_rect(fit, "box")
			// What verify checks: the text fits its measured box.
			testing.expectf(t, li_overflow(fit) <= AUDIT_EPSILON, "scale %v: label %d overflows by %v (text %v box %v)", s, id, li_overflow(fit), text, box)
			left, right, found, outside := li_ink(surface, box)
			testing.expectf(t, found, "scale %v: label %d painted no text", s, id)
			testing.expectf(t, outside == 0, "scale %v: label %d painted %d text pixels outside its box", s, id, outside)
			switch id {
			case 1, 4:
				// Flush left: laid out at the box edge, and painted there.
				testing.expectf(t, abs(text.x - box.x) < 0.01, "scale %v: label %d text.x %v box.x %v", s, id, text.x, box.x)
				testing.expectf(t, f32(left) - box.x < 3 * s + 2, "scale %v: label %d ink starts %v from its box", s, id, f32(left) - box.x)
			case 2, 5:
				// Flush right.
				testing.expectf(t, abs(text.x + text.width - (box.x + box.width)) < 0.01, "scale %v: label %d text ends at %v, box at %v", s, id, text.x + text.width, box.x + box.width)
				testing.expectf(t, box.x + box.width - f32(right) < 3 * s + 3, "scale %v: label %d ink ends %v from its box", s, id, box.x + box.width - f32(right))
			case 3:
				// Boxed with inset omitted: the legacy padding, laid out and painted.
				pad := max(16 * clamp(s, 0.4, 2), 10)
				testing.expectf(t, abs(text.x - (box.x + pad)) < 0.01, "scale %v: boxed text.x %v, want %v", s, text.x, box.x + pad)
				testing.expectf(t, f32(left) >= box.x + pad - 1, "scale %v: boxed ink starts at %v, inside padding %v", s, left, box.x + pad)
			}
		}
		// Text is shaped at the nearest whole pixel size, so where 14 points
		// times the scale is not whole (7.875 and 21.875 here) it is drawn
		// slightly wider than measured in logical points: never by more than
		// that rounding.
		if small, small_ok := li_fit(els, 7); testing.expect(t, small_ok) {
			p := 14 * s
			text := li_rect(small, "text")
			bound := max(text.width * (1 - p / max(math.round(p), 1)), 0) + AUDIT_EPSILON
			testing.expectf(t, li_overflow(small) <= bound, "scale %v: 14-point label overflows %v, rounding bound %v", s, li_overflow(small), bound)
			if p == math.round(p) {
				testing.expect(t, li_overflow(small) <= AUDIT_EPSILON)
			}
		}
		// Legacy boxless label with inset omitted keeps its padding, so a box
		// the width of the bare text overflows, as the issue reported.
		legacy, ok := li_fit(els, 6)
		if testing.expect(t, ok) {
			o := legacy["overflow"].(json.Object)
			testing.expectf(t, li_num(o["right"]) > 5, "scale %v: legacy label should overflow right, got %v", s, li_num(o["right"]))
			testing.expect_value(t, li_num(o["left"]), 0)
		}
	}
}

// The resolved table the driver frame shares keeps an explicit zero inset
// and leaves an omitted one omitted.
@(test)
test_label_inset_inspect :: proc(t: ^testing.T) {
	a: LI_App
	h: Host
	h.app = App{user_data = &a, canvas = li_canvas, label_styles = li_styles[:]}
	h.viewport = {width = 640, height = 160}
	h.menu.highlighted = -1
	if !testing.expect(t, font_init(&h.font)) { return }
	defer {
		font_destroy(&h.font)
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
		delete(h.label_styles)
	}
	if !testing.expect(t, host_rebuild_frame(&h)) { return }
	inset, ok := dagda.label_style_inset(dagda.label_style_of(h.frame, 1))
	testing.expect(t, ok && inset == 0)
	_, ok = dagda.label_style_inset(dagda.label_style_of(h.frame, 3))
	testing.expect(t, !ok)
}
