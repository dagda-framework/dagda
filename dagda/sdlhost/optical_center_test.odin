#+test
package sdlhost

import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

@(test)
test_single_line_ink_center :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	surface := sdl.CreateSurface(240, 168, .RGBA32)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	renderer := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, renderer != nil) { return }
	defer sdl.DestroyRenderer(renderer)
	paths := [?]string{
		#directory + "/../../tests/fonts/adwaita/AdwaitaSans-Subset.ttf",
		#directory + "/../../tests/fonts/dejavu/DejaVuSans.ttf",
	}
	for path in paths {
		h := Host{renderer = renderer}
		if !testing.expect(t, font_init_with_paths(&h.font, path)) { return }
		defer font_destroy(&h.font)
		for size in ([?]f32{12, 16, 18, 24}) {
			style := dagda.Label_Style{box = .None, font_size = size, valign = .Middle}
			buttons := [?]dagda.Button_Style_Entry{{id = 1, style = {font_size = size}}}
			fields := [?]dagda.Field_Style{{id = 2, font_size = size}}
			spans := [?]dagda.Text_Style_Span{{start = 0, end = 1, style = {font_size = size}}}
			rich := [?]dagda.Styled_Text_Entry{{id = 3, spans = spans[:]}}
			h.frame.button_styles = buttons[:]
			h.frame.field_styles = fields[:]
			h.frame.styled_texts = rich[:]
			for height in ([?]f32{31, 40, 47}) {
				box := dagda.Rect{4, 4, 70, height}
				for scale in ([?]f32{1, 1.25, 1.5, 2, 3}) {
					for text in ([?]string{"H", "8"}) {
						for kind in ([?]string{"label", "rich label", "button", "field", "focused field"}) {
							sdl.SetRenderDrawColor(renderer, 0, 0, 0, 255)
							sdl.RenderClear(renderer)
							switch kind {
							case "label": label_draw(&h, box, text, style, scale, scale)
							case "rich label": label_draw(&h, box, text, style, scale, scale, 3, true)
							case "button":
								rect := sdl.FRect{box.x, box.y, box.width, box.height}
								button_draw(&h, {info = {id = 1}, kind = .Button, text = text}, rect,
									scale_frect(rect, scale, scale), 1, scale, scale)
							case "field", "focused field":
								h.caret_blink.hidden = true
								text_edit_draw(&h, 2, box, text, kind == "focused field", scale, scale)
							}
							sdl.FlushRenderer(renderer)
							center, painted := optical_test_ink_center(surface, box, scale)
							target := (box.y + height * 0.5) * scale
							// Flat capitals must centre exactly. Under smooth text's light
							// hinting a round figure can keep a one-row antialiased
							// overshoot below the baseline, which this faint-ink measure counts.
							tolerance: f32 = text == "H" ? 0.5 : 1
							testing.expectf(t, painted && abs(center - target) <= tolerance,
								"%s %s %s at %g pt, box %g, scale %g: ink centre %g, box centre %g",
								kind, path, text, size, height, scale, center, target)
						}
					}
				}
			}
		}
	}
}

@(private = "file")
optical_test_ink_center :: proc(surface: ^sdl.Surface, box: dagda.Rect, scale: f32) -> (f32, bool) {
	first, last := surface.h, i32(-1)
	// Sample the face away from its border and compare with the flat fill
	// on the same row. This includes even the faintest antialiased ink.
	for y in i32((box.y + 3) * scale)..<i32((box.y + box.height - 3) * scale) {
		left := i32((box.x + 6) * scale)
		fill: sdl.Color
		sdl.ReadSurfacePixel(surface, left, y, &fill.r, &fill.g, &fill.b, &fill.a)
		for x in left + 1..<i32((box.x + box.width - 6) * scale) {
			c: sdl.Color
			if sdl.ReadSurfacePixel(surface, x, y, &c.r, &c.g, &c.b, &c.a) && c != fill {
				first, last = min(first, y), max(last, y)
				break
			}
		}
	}
	// Pixel row y covers [y, y+1).
	return f32(first + last + 1) * 0.5, first <= last
}

@(test)
test_optical_audit_vertical_fit :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	h: Host
	if !testing.expect(t, font_init_with_paths(&h.font, #directory + "/../../tests/fonts/adwaita/AdwaitaSans-Subset.ttf")) { return }
	defer font_destroy(&h.font)
	labels := [?]dagda.Label_Style_Entry{{id = 1, style = {font_size = 24, valign = .Middle}}}
	h.frame.label_styles = labels[:]
	for height in ([?]f32{29, 12}) {
		el := dagda.Resolved_Element{info = {id = 1}, kind = .Label, text = "H", bounds = {0, 0, 100, height}}
		a, ok := host_text_audit(&h, el, {visible = true, clip = el.bounds})
		testing.expect(t, ok && a.intent == .Fit)
		testing.expect_value(t, a.top > AUDIT_EPSILON || a.bottom > AUDIT_EPSILON, height == 12)
	}
}

@(test)
test_optical_hit_at_2x_line_edge :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	h: Host
	if !testing.expect(t, font_init_with_paths(&h.font, #directory + "/../../tests/fonts/adwaita/AdwaitaSans-Subset.ttf")) { return }
	defer font_destroy(&h.font)
	// A half-point translation changes the fitted baseline at 2x.
	for y in ([?]f32{0, 0.5}) {
		el := dagda.Resolved_Element{kind = .Label, text = "H", bounds = {0, y, 100, 40}}
		layout := label_build_styled_layout(&h.font, h.frame, el, {}, LABEL_TEXT_COLOR, scale_y = 2)
		defer styled_text_layout_destroy(&layout)
		for delta in ([?]f32{-0.125, 0.125}) {
			hit, ok := text_hit_test_element(&h.font, h.frame, el, 50, layout.first_line_y + delta, scale_y = 2)
			testing.expect(t, ok)
			testing.expect_value(t, hit.inside_run, delta > 0)
		}
	}
}
