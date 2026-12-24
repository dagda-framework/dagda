#+test
package sdlhost

import "core:math"
import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

@(test)
test_field_editing_colors_rebuild_and_paint :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO})) { return }
	defer sdl.Quit()

	State :: struct {
		next:     Field_Editing_Colors,
		colors:   [3]Field_Editing_Colors,
		elements: [2]dagda.Canvas_Element,
		text:     string,
		commits:  int,
	}
	canvas :: proc(data: rawptr) -> dagda.Canvas {
		s := (^State)(data)
		s.colors[1] = s.next
		s.elements = {
			{info = {id = 0}, kind = .Label, text = s.text, bounds = {10, 10, 220, 70}},
			{info = {id = 7}, kind = .Label, text = "other", bounds = {10, 90, 220, 60}},
		}
		return {size = {240, 160}, elements = s.elements[:]}
	}
	commit :: proc(data: rawptr, id: dagda.Object_Id, text: string) -> bool {
		s := (^State)(data)
		if id != 0 { return false }
		replacement := strings.clone(text)
		delete(s.text)
		s.text = replacement
		s.commits += 1
		return true
	}
	pixel :: proc(s: ^sdl.Surface, x, y: i32) -> (c: sdl.Color) {
		assert(sdl.ReadSurfacePixel(s, x, y, &c.r, &c.g, &c.b, &c.a))
		return
	}
	has_glyph :: proc(s: ^sdl.Surface, x0, y0, x1, y1: i32, ink: sdl.Color) -> bool {
		for y in y0..<y1 {
			for x in x0..<x1 {
				if pixel(s, x, y) == ink { return true }
			}
		}
		return false
	}
	draw :: proc(h: ^Host) {
		host_draw(h)
		assert(sdl.FlushRenderer(h.renderer))
	}

	black := sdl.Color{0, 0, 0, 255}
	white := sdl.Color{255, 255, 255, 255}
	gray := sdl.Color{128, 128, 128, 255}
	light := Field_Editing_Colors{id = 0, text = black, background = white}
	dark := Field_Editing_Colors{id = 0, text = gray, background = black}
	global_fg := sdl.Color{246, 204, 221, 255}
	global_bg := sdl.Color{54, 18, 42, 255}
	other_bg := sdl.Color{14, 68, 26, 255}
	span_ink := dagda.Color{242, 64, 103, 255}
	targets := [?]dagda.Object_Id{0, 7}
	spans := [?]dagda.Text_Style_Span{{start = 3, end = 4, style = {color = span_ink}}}
	styled := [?]dagda.Styled_Text_Entry{{id = 0, spans = spans[:]}}

	Path :: enum {Single, Multi, Styled}
	for path in Path {
		s := State{text = strings.clone("abcd"), next = light}
		defer delete(s.text)
		// Empty entries (including the zero ID) do not mask later ones.
		s.colors[2] = {id = 7, background = other_bg}
		surface := sdl.CreateSurface(240, 160, .RGBA32)
		if !testing.expect(t, surface != nil) { return }
		defer sdl.DestroySurface(surface)
		renderer := sdl.CreateSoftwareRenderer(surface)
		if !testing.expect(t, renderer != nil) { return }
		defer sdl.DestroyRenderer(renderer)
		h := Host{
			renderer = renderer, viewport = {240, 160},
			app = {
				user_data = &s, canvas = canvas, text_edit = {enabled = true, on_commit = commit},
				editable_text_targets = targets[:], field_editing_colors = s.colors[:],
				editing_colors = {text = global_fg, background = global_bg},
			},
		}
		if path != .Single { h.app.multiline_text_targets = targets[:1] }
		if path == .Styled { h.app.styled_texts = styled[:] }
		defer {
			font_destroy(&h.font)
			text_edit_destroy(&h.text_edit)
			delete(h.styled_texts)
			delete(h.styled_text_spans)
			delete(h.styled_text_aligns)
			dagda.frame_destroy(&h.frame)
			dagda.frame_destroy(&h.driver_frame)
		}
		if !testing.expect(t, font_init(&h.font) && host_rebuild_frame(&h)) { return }
		draw(&h)
		testing.expect_value(t, pixel(surface, 225, 70), white)
		testing.expect(t, has_glyph(surface, 15, 15, 200, 75, black))
		testing.expect_value(t, pixel(surface, 225, 135), other_bg)
		testing.expect(t, has_glyph(surface, 15, 95, 200, 145, global_fg))
		if path == .Styled {
			testing.expect(t, has_glyph(surface, 15, 15, 200, 75, {span_ink.r, span_ink.g, span_ink.b, 255}))
		}
		testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, 0, targets[:], h.app.multiline_text_targets))
		el, found := dagda.find(h.frame, 0)
		if !testing.expect(t, found) { return }
		bounds := el.bounds
		dagda.set_caret(&h.text_edit.session, s.text, 2, false)
		x, y, px := text_edit_caret_pos(&h.text_edit, &h.font, h.frame, bounds, s.text, path != .Single)
		cx := i32(math.ceil(x - 0.5))
		for theme in ([?]Field_Editing_Colors{light, dark}) {
			s.next = theme
			testing.expect(t, host_rebuild_frame(&h))
			el, found = dagda.find(h.frame, 0)
			testing.expect(t, found && el.bounds == bounds)
			draw(&h)
			testing.expect_value(t, pixel(surface, cx, i32(y)-2), theme.text.?)
			testing.expect_value(t, pixel(surface, cx+1, i32(y)-2), theme.background.?)
			testing.expect(t, has_glyph(surface, 15, i32(y), cx-1, i32(y+px), theme.text.?))
			testing.expect_value(t, pixel(surface, 225, 70), theme.background.?)
		}
		fin: sdl.Event
		fin.type, fin.text.text = .TEXT_INPUT, "X"
		testing.expect(t, host_dispatch_text_event(&h, &fin))
		testing.expect_value(t, s.text, "abXcd")
		testing.expect_value(t, s.commits, 1)

		// Backward selection bX. The caret is at its left edge, with both
		// selected glyphs to the right and the prefix outside the highlight.
		dagda.set_caret(&h.text_edit.session, s.text, 3, false)
		dagda.set_caret(&h.text_edit.session, s.text, 1, true)
		x, y, px = text_edit_caret_pos(&h.text_edit, &h.font, h.frame, bounds, s.text, path != .Single)
		cx = i32(math.ceil(x - 0.5))
		for theme in ([?]Field_Editing_Colors{light, dark}) {
			s.next = theme
			testing.expect(t, host_rebuild_frame(&h))
			testing.expect_value(t, h.text_edit.session.anchor, 3)
			testing.expect_value(t, h.text_edit.session.caret, 1)
			draw(&h)
			highlight := theme == light ? sdl.Color{153, 153, 153, 255} : sdl.Color{51, 51, 51, 255}
			testing.expect_value(t, pixel(surface, cx+4, i32(y)-2), highlight)
			testing.expect_value(t, pixel(surface, cx, i32(y)-2), theme == light ? black : white)
			testing.expect(t, has_glyph(surface, cx+2, i32(y), cx+16, i32(y+px), theme == light ? black : white))
		}
		pre: sdl.Event
		pre.type, pre.edit.text = .TEXT_EDITING, "WW"
		testing.expect(t, host_dispatch_text_event(&h, &pre))
		// The preedit caret sits where the shaped line "aWWXcd" puts it,
		// which kerning (a, W) can move off the committed caret before it.
		x, y, px = text_edit_caret_pos(&h.text_edit, &h.font, h.frame, bounds, s.text, path != .Single)
		cx = i32(math.ceil(x - 0.5))
		for theme in ([?]Field_Editing_Colors{dark, light}) {
			s.next = theme
			testing.expect(t, host_rebuild_frame(&h))
			testing.expect_value(t, s.commits, 1)
			testing.expect_value(t, h.text_edit.session.anchor, 3)
			testing.expect_value(t, h.text_edit.session.caret, 1)
			testing.expect_value(t, h.text_edit.session.preedit, "WW")
			draw(&h)
			marked_bg := theme == light ? sdl.Color{204, 204, 204, 255} : sdl.Color{26, 26, 26, 255}
			marked_ink := theme == light ? black : white
			testing.expect_value(t, pixel(surface, cx+5, i32(y)-2), marked_bg)
			testing.expect_value(t, pixel(surface, cx, i32(y)-2), marked_ink)
			testing.expect_value(t, pixel(surface, cx+5, i32(y+px)+2), marked_ink)
			testing.expect(t, has_glyph(surface, cx+2, i32(y), cx+22, i32(y+px), marked_ink))
		}
		// Removing the override in the builder restores the window palette
		// even during composition, including the original marked-text colors.
		s.next = {}
		testing.expect(t, host_rebuild_frame(&h))
		draw(&h)
		testing.expect_value(t, pixel(surface, 225, 70), global_bg)
		testing.expect_value(t, pixel(surface, i32(x)+5, i32(y+px)+2), sdl.Color{255, 206, 84, 255})
		testing.expect(t, has_glyph(surface, i32(x)+2, i32(y), i32(x)+22, i32(y+px), {255, 244, 196, 255}))
		fin.text.text = "Z"
		testing.expect(t, host_dispatch_text_event(&h, &fin))
		testing.expect_value(t, s.text, "aZcd")
		testing.expect_value(t, s.commits, 2)
		testing.expect(t, !dagda.is_composing(&h.text_edit.session))
	}
}

@(test)
test_field_editing_color_precedence :: proc(t: ^testing.T) {
	fg := sdl.Color{210, 202, 240, 255}
	bg := sdl.Color{34, 42, 68, 255}
	colors := Editing_Colors{
		text = fg, background = bg,
		caret = sdl.Color{204, 82, 65, 255}, selection = sdl.Color{31, 54, 127, 255},
		preedit_background = sdl.Color{47, 109, 118, 255}, focus_border = sdl.Color{221, 173, 65, 255},
	}
	white := sdl.Color{255, 255, 255, 255}
	p := editing_field_palette(colors, {}, {}, {background = white})
	testing.expect_value(t, p.text, fg)
	testing.expect_value(t, p.background, white)
	testing.expect_value(t, p.caret, colors.caret.?)
	testing.expect_value(t, p.selection, colors.selection.?)
	testing.expect_value(t, p.preedit_background, colors.preedit_background.?)
	testing.expect_value(t, p.focus_border, colors.focus_border.?)

	p = editing_field_palette({}, fg, bg, {background = white})
	// Low-contrast committed text retains the app's color; the caret is
	// opaque black on this light field.
	testing.expect_value(t, p.text, fg)
	testing.expect_value(t, p.caret, sdl.Color{0, 0, 0, 255})
	p = editing_field_palette(colors, {}, {}, {text = white})
	testing.expect_value(t, p.text, white)
	testing.expect_value(t, p.background, bg)
}
