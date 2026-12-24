#+test
package sdlhost

import "core:math"
import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// Wrapped text measures, breaks and paints at Label_Style.weight: the
// measurement, the layout label_draw paints and the text_fit audit agree at
// Regular, Medium, Semibold and Bold.

@(private = "file")
WW_INK :: dagda.Color{255, 0, 255, 255}

@(private = "file")
WW_WEIGHTS :: [4]dagda.Font_Weight{.Regular, .Medium, .Semibold, .Bold}

@(private = "file")
WW_PARAGRAPH :: "Wrapped labels measure, break and paint their lines at the weight they are drawn with, so a heavier heading never spills past the width it was given."

// ww_line_text is the text of one laid-out line, without the trailing spaces
// a soft break leaves at its end.
@(private = "file")
ww_line_text :: proc(layout: ^Styled_Text_Layout, ln: Styled_Line) -> string {
	return strings.trim_right_space(layout.committed[ln.byte_start:ln.byte_end])
}

@(private = "file")
ww_layout :: proc(font: ^Font, text: string, px, max_w: f32, weight: dagda.Font_Weight, id: dagda.Object_Id = 1) -> Styled_Text_Layout {
	wrap := [1]dagda.Object_Id{id}
	frame := dagda.Frame{wrap_text_targets = wrap[:]}
	el := dagda.Resolved_Element{info = {id = id}, kind = .Label, text = text, bounds = {width = max_w + 2 * LABEL_INSET, height = 1000}}
	style := dagda.Label_Style{font_size = px, align = .Left, valign = .Top, weight = weight}
	return label_build_styled_layout(font, frame, el, style, {})
}

// A paragraph's line breaks depend on the weight: at a fixed width the bold
// layout breaks differently from the regular one, and every line of every
// weight fits that width measured at its own weight.
@(test)
test_wrap_breaks_follow_label_weight :: proc(t: ^testing.T) {
	font: Font
	if !testing.expect(t, font_init(&font)) { return }
	defer font_destroy(&font)
	px: f32 = 16

	differs_at: f32 = -1
	for w: f32 = 140; w <= 320; w += 4 {
		reg := ww_layout(&font, WW_PARAGRAPH, px, w, .Regular)
		bold := ww_layout(&font, WW_PARAGRAPH, px, w, .Bold)
		same := len(reg.lines) == len(bold.lines)
		if same {
			for i in 0 ..< len(reg.lines) {
				if reg.lines[i].byte_start != bold.lines[i].byte_start { same = false; break }
			}
		}
		styled_text_layout_destroy(&reg)
		styled_text_layout_destroy(&bold)
		if !same { differs_at = w; break }
	}
	testing.expectf(t, differs_at > 0, "Regular and Bold break %q identically at every width", WW_PARAGRAPH)

	for weight in WW_WEIGHTS {
		face := font_weight_style(&font, weight)
		for w: f32 = 140; w <= 320; w += 30 {
			layout := ww_layout(&font, WW_PARAGRAPH, px, w, weight)
			defer styled_text_layout_destroy(&layout)
			testing.expectf(t, len(layout.lines) >= 2, "%v at %v: %d lines", weight, w, len(layout.lines))
			for ln in layout.lines {
				for run in layout.runs[ln.run_start:ln.run_end] {
					testing.expectf(t, run.style.style == face, "%v: run face %v, want %v", weight, run.style.style, face)
				}
				line := ww_line_text(&layout, ln)
				lw := font_measure_width(&font, line, px, weight)
				testing.expectf(t, lw <= w + 0.01, "%v at %v: line %q is %v wide at its weight", weight, w, line, lw)
			}
			// measure_text_metrics_with_font wraps the same way.
			m, ok := measure_text_metrics_with_font(&font, WW_PARAGRAPH, px, w, weight = weight)
			testing.expect(t, ok)
			testing.expectf(t, m.line_count == len(layout.lines), "%v at %v: measured %d lines, layout %d", weight, w, m.line_count, len(layout.lines))
			testing.expectf(t, abs(m.size.height - layout.total_height) < 0.01, "%v at %v: measured height %v, layout %v", weight, w, m.size.height, layout.total_height)
		}
	}

	// A line that just fits at Regular wraps at every heavier weight whose
	// face is wider (all of them for Inter; a font without Medium measures
	// Medium as Regular).
	line := "Settings and preferences"
	reg_w := font_measure_width(&font, line, px, .Regular)
	weights := WW_WEIGHTS
	for weight in weights[1:] {
		heavy_w := font_measure_width(&font, line, px, weight)
		if heavy_w <= reg_w + 1 { continue }
		mid := (reg_w + heavy_w) * 0.5
		r, _ := measure_text_metrics_with_font(&font, line, px, mid, weight = .Regular)
		h, _ := measure_text_metrics_with_font(&font, line, px, mid, weight = weight)
		testing.expectf(t, r.line_count == 1, "Regular at %v: %d lines", mid, r.line_count)
		testing.expectf(t, h.line_count == 2, "%v at %v (its line is %v): %d lines", weight, mid, heavy_w, h.line_count)
		// The styled measurement entry point too (spans force its own path).
		spans := [1]dagda.Text_Style_Span{{start = 0, end = 8, style = {underline = true}}}
		sm, _ := measure_styled_text_with_font(&font, line, px, {id = 1, spans = spans[:]}, max_width = mid, weight = weight)
		testing.expectf(t, sm.line_count == 2, "%v styled at %v: %d lines", weight, mid, sm.line_count)
	}
}

@(private = "file")
WW_App :: struct {
	text:         string,
	px:           f32,
	wrap_w:       [4]f32,
	elements:     [8]dagda.Canvas_Element,
	label_styles: [8]dagda.Label_Style_Entry,
	wrap_ids:     [8]dagda.Object_Id,
	measured:     [8]Text_Metrics,
	n:            int,
	n_wraps:      int,
}

// Four wrapped labels (one per weight, ids 1-4) and, for the audit, four
// hard-broken plain labels (ids 11-14), each sized from its own measurement.
@(private = "file")
ww_canvas :: proc(ud: rawptr) -> dagda.Canvas {
	a := (^WW_App)(ud)
	a.n, a.n_wraps = 0, 0
	y: f32 = 10
	for weight, i in WW_WEIGHTS {
		id := dagda.Object_Id(1 + i)
		m, _ := measure_text_metrics(a.text, a.px, a.wrap_w[i], weight = weight)
		a.measured[a.n] = m
		a.wrap_ids[a.n_wraps] = id
		a.n_wraps += 1
		a.label_styles[a.n] = {id = id, style = {box = .None, color = WW_INK, font_size = a.px, align = .Left, valign = .Top, weight = weight}}
		a.elements[a.n] = {info = {id = id, role = "ww.wrapped"}, kind = .Label, text = a.text,
			bounds = {x = 10, y = y, width = a.wrap_w[i] + 2 * LABEL_INSET, height = m.size.height + 24}}
		y += m.size.height + 24 + 16
		a.n += 1
	}
	multi := "Bold heading\nSecond, longer line of the block"
	for weight, i in WW_WEIGHTS {
		id := dagda.Object_Id(11 + i)
		m, _ := measure_text_metrics(multi, a.px, weight = weight)
		a.measured[a.n] = m
		a.label_styles[a.n] = {id = id, style = {box = .None, color = WW_INK, font_size = a.px, align = .Left, valign = .Top, inset = 0, weight = weight}}
		a.elements[a.n] = {info = {id = id, role = "ww.multi"}, kind = .Label, text = multi,
			bounds = {x = 10, y = y, width = math.ceil(m.size.width), height = m.size.height + 24}}
		y += m.size.height + 24 + 16
		a.n += 1
	}
	return {size = {width = 640, height = 900}, elements = a.elements[:a.n]}
}

// ww_ink_lines counts the bands of rows holding ink inside rect, which is
// the number of visual lines painted there.
@(private = "file")
ww_ink_lines :: proc(surface: ^sdl.Surface, rect: dagda.Rect) -> (lines: int, ink: int) {
	in_band := false
	for y in i32(rect.y) ..< min(i32(rect.y + rect.height), surface.h) {
		row := false
		for x in i32(rect.x) ..< min(i32(rect.x + rect.width), surface.w) {
			r, g, b, al: u8
			_ = sdl.ReadSurfacePixel(surface, x, y, &r, &g, &b, &al)
			if r > 100 && b > 100 && g < 80 {
				row = true
				ink += 1
			}
		}
		if row && !in_band { lines += 1 }
		in_band = row
	}
	return
}

// The measured line count and height of a wrapped label equal what
// label_draw paints at every weight, and the text_fit audit of wrapped and
// hard-broken weighted labels sized from that measurement reports the text
// at its weight, fitting.
@(test)
test_wrapped_label_measure_paint_and_audit_agree_at_every_weight :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO}), "SDL_Init(VIDEO)") { return }
	defer sdl.Quit()

	vp := dagda.Size{width = 640, height = 900}
	surf := sdl.CreateSurface(i32(vp.width), i32(vp.height), .RGBA32)
	if !testing.expect(t, surf != nil) { return }
	defer sdl.DestroySurface(surf)
	renderer := sdl.CreateSoftwareRenderer(surf)
	if !testing.expect(t, renderer != nil) { return }
	defer sdl.DestroyRenderer(renderer)

	app_state := WW_App{text = "Settings and preferences", px = 16}
	h: Host
	h.viewport = vp
	h.renderer = renderer
	h.menu.highlighted = -1
	h.appearance.initialized = true
	h.appearance.current = dagda.appearance_default()
	if !testing.expect(t, font_init(&h.font)) { return }
	defer {
		font_destroy_textures(&h.font)
		font_destroy(&h.font)
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
		delete(h.label_styles)
		delete(h.styled_texts)
		delete(h.styled_text_spans)
		delete(h.styled_text_aligns)
		delete(h.paragraph_indents)
		delete(h.paragraph_tabs)
		delete(h.tab_stops)
		delete(h.text_families)
	}
	// Each wrapped label gets the width halfway between its line at Regular
	// and at its own weight: one line at Regular, two at a wider weight.
	px := app_state.px * system_appearance().text_scale
	reg_w := font_measure_width(&h.font, app_state.text, px, .Regular)
	want_lines: [4]int
	for weight, i in WW_WEIGHTS {
		heavy_w := font_measure_width(&h.font, app_state.text, px, weight)
		if heavy_w > reg_w + 1 {
			app_state.wrap_w[i] = math.floor((reg_w + heavy_w) * 0.5)
			want_lines[i] = 2
		} else {
			app_state.wrap_w[i] = math.ceil(reg_w) + 2
			want_lines[i] = 1
		}
	}
	h.app = App{
		title = "Weighted wrap", width = i32(vp.width), height = i32(vp.height),
		user_data = &app_state, canvas = ww_canvas,
		label_styles = app_state.label_styles[:], wrap_text_targets = app_state.wrap_ids[:],
	}
	if !testing.expect(t, host_rebuild_frame(&h)) { return }
	h.app.label_styles = app_state.label_styles[:app_state.n]
	h.app.wrap_text_targets = app_state.wrap_ids[:app_state.n_wraps]
	if !testing.expect(t, host_rebuild_frame(&h)) { return }
	host_draw(&h)
	testing.expect(t, sdl.FlushRenderer(renderer))

	info, info_ok := host_view_info(&h)
	if !testing.expect(t, info_ok) { return }
	reg_ink := 0
	for weight, i in WW_WEIGHTS {
		id := dagda.Object_Id(1 + i)
		m := app_state.measured[i]
		el, found := dagda.find(h.frame, id)
		if !testing.expectf(t, found, "%v: label", weight) { continue }
		testing.expectf(t, m.line_count == want_lines[i], "%v: measured %d lines at %v, want %d", weight, m.line_count, app_state.wrap_w[i], want_lines[i])
		painted, ink := ww_ink_lines(surf, el.bounds)
		testing.expectf(t, painted == m.line_count, "%v: painted %d lines, measured %d", weight, painted, m.line_count)
		if weight == .Regular {
			reg_ink = ink
		} else if font_weight_style(&h.font, weight) != .Regular {
			testing.expectf(t, ink > reg_ink, "%v: %d ink pixels, Regular %d", weight, ink, reg_ink)
		}

		view := driver.element_view(h.frame, info, el)
		audit, a_ok := host_text_audit(&h, el, view)
		if !testing.expectf(t, a_ok, "%v: audit", weight) { continue }
		testing.expectf(t, audit.lines == m.line_count, "%v: audit %d lines, measured %d", weight, audit.lines, m.line_count)
		testing.expectf(t, abs(audit.text.height - m.size.height) < 0.01, "%v: audit height %v, measured %v", weight, audit.text.height, m.size.height)
		testing.expectf(t, abs(audit.text.width - m.size.width) < 0.01, "%v: audit width %v, measured %v", weight, audit.text.width, m.size.width)
		testing.expectf(t, audit.intent == .Fit, "%v: intent %v", weight, audit.intent)
		overflow := max(audit.left, audit.right, audit.top, audit.bottom)
		testing.expectf(t, overflow <= AUDIT_EPSILON, "%v: wrapped text that fits overflows by %v (text %v box %v)", weight, overflow, audit.text, audit.box)
	}
	for weight, i in WW_WEIGHTS {
		id := dagda.Object_Id(11 + i)
		m := app_state.measured[4 + i]
		el, found := dagda.find(h.frame, id)
		if !testing.expectf(t, found, "%v: multi label", weight) { continue }
		audit, a_ok := host_text_audit(&h, el, driver.element_view(h.frame, info, el))
		if !testing.expect(t, a_ok) { continue }
		testing.expectf(t, abs(audit.text.width - m.size.width) < 0.01, "%v multi: audit width %v, measured %v", weight, audit.text.width, m.size.width)
		overflow := max(audit.left, audit.right, audit.top, audit.bottom)
		testing.expectf(t, overflow <= AUDIT_EPSILON, "%v multi: overflow %v", weight, overflow)
	}
}
