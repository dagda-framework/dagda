#+test
package sdlhost

import "core:fmt"
import "core:math"
import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

// #397: rounded editable text fields paint anti-aliased rounded fills, resting
// borders, and focus borders across single-line, multiline, and styled paths,
// preserving the caller's draw blend mode.
@(test)
test_field_corner_radius_fill_and_borders :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO})) { return }
	defer sdl.Quit()

	SHEET := sdl.Color{240, 220, 180, 255}
	SHEET_DAGDA := dagda.Color{240, 220, 180, 255}
	UNFOCUSED_BG := sdl.Color{31, 36, 47, 255}
	FOCUSED_BG := sdl.Color{34, 41, 56, 255}
	REST_BORDER := sdl.Color{56, 65, 84, 255}
	FOCUS_BORDER := sdl.Color{64, 180, 255, 255}
	CARET_COL := sdl.Color{255, 80, 160, 255}

	State :: struct {
		elements:     [2]dagda.Canvas_Element,
		field_styles: [1]dagda.Field_Style,
	}
	canvas :: proc(data: rawptr) -> dagda.Canvas {
		s := (^State)(data)
		s.elements = {
			{info = {id = 10, role = "sheet"}, kind = .Rectangle, bounds = {0, 0, 300, 140}},
			{info = {id = 1, role = "field"}, kind = .Label, text = "Hi", bounds = {40, 40, 220, 44}},
		}
		return {size = {300, 140}, elements = s.elements[:]}
	}
	commit :: proc(_: rawptr, _: dagda.Object_Id, _: string) -> bool { return false }
	pixel :: proc(s: ^sdl.Surface, x, y: i32) -> (c: sdl.Color) {
		assert(sdl.ReadSurfacePixel(s, x, y, &c.r, &c.g, &c.b, &c.a))
		return
	}
	has_color :: proc(s: ^sdl.Surface, x0, y0, x1, y1: i32, want: sdl.Color) -> bool {
		for y in y0 ..= y1 {
			for x in x0 ..= x1 {
				if pixel(s, x, y) == want { return true }
			}
		}
		return false
	}

	graphics := [?]Graphic{{id = 10, fill = SHEET_DAGDA}}
	targets := [?]dagda.Object_Id{1}
	spans := [?]dagda.Text_Style_Span{{start = 0, end = 1, style = {bold = true}}}
	styled := [?]dagda.Styled_Text_Entry{{id = 1, spans = spans[:]}}

	Path :: enum {Single, Multi, Styled}
	for path in Path {
		for focused in ([?]bool{false, true}) {
			label := fmt.tprintf("%v focused=%v", path, focused)
			s := State{
				field_styles = {{id = 1, font_size = 14, corner_radius = 14}},
			}
			surface := sdl.CreateSurface(300, 140, .RGBA32)
			if !testing.expect(t, surface != nil, label) { return }
			defer sdl.DestroySurface(surface)
			renderer := sdl.CreateSoftwareRenderer(surface)
			if !testing.expect(t, renderer != nil, label) { return }
			defer sdl.DestroyRenderer(renderer)

			h := Host{
				renderer = renderer, viewport = {300, 140},
				app = {
					user_data             = &s,
					canvas                = canvas,
					text_edit             = {enabled = true, on_commit = commit},
					editable_text_targets = targets[:],
					field_styles          = s.field_styles[:],
					editing_colors        = {focus_border = FOCUS_BORDER, caret = CARET_COL},
					graphics              = graphics[:],
				},
			}
			if path != .Single { h.app.multiline_text_targets = targets[:] }
			if path == .Styled { h.app.styled_texts = styled[:] }
			defer {
				font_destroy(&h.font)
				text_edit_destroy(&h.text_edit)
				delete(h.field_styles)
				delete(h.styled_texts)
				delete(h.styled_text_spans)
				delete(h.styled_text_aligns)
				dagda.frame_destroy(&h.frame)
				dagda.frame_destroy(&h.driver_frame)
			}
			if !testing.expect(t, font_init(&h.font) && host_rebuild_frame(&h), label) { return }
			if focused {
				testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, 1, targets[:], h.app.multiline_text_targets), label)
			}

			for mode in ([?]sdl.BlendMode{{}, sdl.BLENDMODE_BLEND}) {
				testing.expect(t, sdl.SetRenderDrawBlendMode(renderer, mode))
				host_draw(&h)
				testing.expect(t, sdl.FlushRenderer(renderer))
				got_mode: sdl.BlendMode
				testing.expect(t, sdl.GetRenderDrawBlendMode(renderer, &got_mode))
				testing.expectf(t, got_mode == mode, "%s: blend mode changed", label)

				// All 4 sharp corner pixels sit outside the radius-14 arc and
				// must remain pure sheet background.
				for pt in ([?][2]i32{{40, 40}, {259, 40}, {40, 83}, {259, 83}}) {
					testing.expectf(t, pixel(surface, pt[0], pt[1]) == SHEET, "%s corner %v leaked %v", label, pt, pixel(surface, pt[0], pt[1]))
				}

				// Interior away from text is exact field fill.
				want_bg := focused ? FOCUSED_BG : UNFOCUSED_BG
				testing.expectf(t, pixel(surface, 220, 62) == want_bg, "%s interior got %v want %v", label, pixel(surface, 220, 62), want_bg)

				// Straight top/bottom/left/right midpoints show the border
				// (1 pt resting or 2 pt focus).
				want_border := focused ? FOCUS_BORDER : REST_BORDER
				testing.expectf(t, pixel(surface, 150, 40) == want_border, "%s top border", label)
				testing.expectf(t, pixel(surface, 150, 83) == want_border, "%s bottom border", label)
				testing.expectf(t, pixel(surface, 40, 62) == want_border, "%s left border", label)
				testing.expectf(t, pixel(surface, 259, 62) == want_border, "%s right border", label)
				if focused {
					// 2-pt focus border covers row 41 too; unfocused has fill there.
					testing.expectf(t, pixel(surface, 150, 41) == FOCUS_BORDER, "%s 2-pt focus top inner row", label)
					testing.expectf(t, has_color(surface, 42, 42, 120, 81, CARET_COL), "%s caret missing", label)
				} else {
					testing.expectf(t, pixel(surface, 150, 41) == UNFOCUSED_BG, "%s 1-pt resting border inner row", label)
				}

				// Anti-aliased pixels appear on the top-left corner arc
				// (neither pure sheet nor pure border/fill).
				has_aa := false
				for y in i32(40) ..= 54 {
					for x in i32(40) ..= 54 {
						p := pixel(surface, x, y)
						if p != SHEET && p != want_border && p != want_bg {
							has_aa = true
							break
						}
					}
				}
				testing.expectf(t, has_aa, "%s top-left corner arc must be anti-aliased", label)
			}
		}
	}
}

// #397: box = .None paints no background fill, no gradient, no resting border,
// and no focus border (including no sharp focus rectangle), while focus remains
// visible via the caret, active selection highlight, and IME preedit.
@(test)
test_field_borderless_box_none :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO})) { return }
	defer sdl.Quit()

	CARD := sdl.Color{235, 225, 200, 255}
	CARD_DAGDA := dagda.Color{235, 225, 200, 255}
	TEXT_COL := sdl.Color{20, 24, 32, 255}
	CARET_COL := sdl.Color{220, 30, 120, 255}
	SEL_COL := sdl.Color{80, 170, 250, 255}
	PREEDIT_BG := sdl.Color{255, 210, 90, 255}

	State :: struct {
		elements:     [2]dagda.Canvas_Element,
		field_styles: [1]dagda.Field_Style,
		text:         string,
	}
	canvas :: proc(data: rawptr) -> dagda.Canvas {
		s := (^State)(data)
		s.elements = {
			{info = {id = 10, role = "card"}, kind = .Rectangle, bounds = {0, 0, 300, 140}},
			{info = {id = 1, role = "field"}, kind = .Label, text = s.text, bounds = {30, 30, 240, 60}},
		}
		return {size = {300, 140}, elements = s.elements[:]}
	}
	commit :: proc(data: rawptr, id: dagda.Object_Id, text: string) -> bool {
		s := (^State)(data)
		if id != 1 { return false }
		rep := strings.clone(text)
		delete(s.text)
		s.text = rep
		return true
	}
	pixel :: proc(s: ^sdl.Surface, x, y: i32) -> (c: sdl.Color) {
		assert(sdl.ReadSurfacePixel(s, x, y, &c.r, &c.g, &c.b, &c.a))
		return
	}
	has_color :: proc(s: ^sdl.Surface, x0, y0, x1, y1: i32, want: sdl.Color) -> bool {
		for y in y0 ..= y1 {
			for x in x0 ..= x1 {
				if pixel(s, x, y) == want { return true }
			}
		}
		return false
	}

	graphics := [?]Graphic{{id = 10, fill = CARD_DAGDA}}
	targets := [?]dagda.Object_Id{1}
	spans := [?]dagda.Text_Style_Span{{start = 0, end = 1, style = {bold = true}}}
	styled := [?]dagda.Styled_Text_Entry{{id = 1, spans = spans[:]}}
	stops := [?]dagda.Gradient_Stop{{0, {255, 0, 0, 255}}, {1, {0, 0, 255, 255}}}
	grads := [?]dagda.Element_Gradient{{id = 1, gradient = {kind = .Linear, stops = stops[:]}}}

	Path :: enum {Single, Multi, Styled}
	for path in Path {
		s := State{
			field_styles = {{id = 1, font_size = 14, box = .None}},
			text         = strings.clone("Hi"),
		}
		defer delete(s.text)

		surface := sdl.CreateSurface(300, 140, .RGBA32)
		if !testing.expect(t, surface != nil) { return }
		defer sdl.DestroySurface(surface)
		renderer := sdl.CreateSoftwareRenderer(surface)
		if !testing.expect(t, renderer != nil) { return }
		defer sdl.DestroyRenderer(renderer)

		h := Host{
			renderer = renderer, viewport = {300, 140},
			app = {
				user_data             = &s,
				canvas                = canvas,
				text_edit             = {enabled = true, on_commit = commit},
				editable_text_targets = targets[:],
				field_styles          = s.field_styles[:],
				gradients             = grads[:],
				editing_colors        = {
					text               = TEXT_COL,
					background         = sdl.Color{10, 20, 30, 255},
					border             = sdl.Color{255, 0, 0, 255},
					focus_border       = sdl.Color{0, 255, 0, 255},
					caret              = CARET_COL,
					selection          = SEL_COL,
					preedit_background = PREEDIT_BG,
				},
				graphics = graphics[:],
			},
		}
		if path != .Single { h.app.multiline_text_targets = targets[:] }
		if path == .Styled { h.app.styled_texts = styled[:] }
		defer {
			font_destroy(&h.font)
			text_edit_destroy(&h.text_edit)
			delete(h.field_styles)
			delete(h.gradients)
			delete(h.gradient_stops)
			delete(h.styled_texts)
			delete(h.styled_text_spans)
			delete(h.styled_text_aligns)
			dagda.frame_destroy(&h.frame)
			dagda.frame_destroy(&h.driver_frame)
		}
		if !testing.expect(t, font_init(&h.font) && host_rebuild_frame(&h)) { return }

		// Unfocused: entire border perimeter and interior away from text are pure CARD.
		host_draw(&h)
		testing.expect(t, sdl.FlushRenderer(renderer))
		testing.expect_value(t, pixel(surface, 150, 30), CARD)
		testing.expect_value(t, pixel(surface, 150, 89), CARD)
		testing.expect_value(t, pixel(surface, 30, 60), CARD)
		testing.expect_value(t, pixel(surface, 269, 60), CARD)
		testing.expect_value(t, pixel(surface, 220, 60), CARD)

		// Focused: still NO fill and NO focus border on any edge, while caret is visible.
		testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, 1, targets[:], h.app.multiline_text_targets))
		host_draw(&h)
		testing.expect(t, sdl.FlushRenderer(renderer))
		testing.expect_value(t, pixel(surface, 150, 30), CARD)
		testing.expect_value(t, pixel(surface, 150, 31), CARD)
		testing.expect_value(t, pixel(surface, 150, 89), CARD)
		testing.expect_value(t, pixel(surface, 30, 60), CARD)
		testing.expect_value(t, pixel(surface, 269, 60), CARD)
		testing.expect_value(t, pixel(surface, 220, 60), CARD)
		testing.expect(t, has_color(surface, 32, 32, 140, 88, CARET_COL), "focused borderless field must show caret")

		// Selection highlight is still drawn in borderless mode.
		dagda.set_caret(&h.text_edit.session, s.text, 0, false)
		dagda.set_caret(&h.text_edit.session, s.text, len(s.text), true)
		host_draw(&h)
		testing.expect(t, sdl.FlushRenderer(renderer))
		testing.expect(t, has_color(surface, 32, 32, 140, 88, SEL_COL), "focused borderless field must show selection")
		testing.expect_value(t, pixel(surface, 150, 30), CARD)

		// IME preedit is still drawn in borderless mode.
		pre: sdl.Event
		pre.type, pre.edit.text = .TEXT_EDITING, "WW"
		testing.expect(t, host_dispatch_text_event(&h, &pre))
		host_draw(&h)
		testing.expect(t, sdl.FlushRenderer(renderer))
		testing.expect(t, has_color(surface, 32, 32, 180, 88, PREEDIT_BG), "focused borderless field must show IME preedit")
		testing.expect_value(t, pixel(surface, 150, 30), CARD)
	}
}

// #397: selection, caret, and scrolled/multiline text never leak outside the
// rounded outer contour (including a full pill input and a borderless rounded
// box) across single-line, multiline, and styled paths.
@(test)
test_field_rounded_clip_selection_caret_and_text :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO})) { return }
	defer sdl.Quit()

	MAGENTA := sdl.Color{255, 0, 255, 255}
	MAGENTA_DAGDA := dagda.Color{255, 0, 255, 255}
	SEL_COL := sdl.Color{0, 200, 255, 255}
	TEXT_COL := sdl.Color{255, 255, 0, 255}
	CARET_COL := sdl.Color{0, 255, 0, 255}

	State :: struct {
		rect:         dagda.Rect,
		text:         string,
		elements:     [2]dagda.Canvas_Element,
		field_styles: [1]dagda.Field_Style,
	}
	canvas :: proc(data: rawptr) -> dagda.Canvas {
		s := (^State)(data)
		s.elements = {
			{info = {id = 10, role = "bg"}, kind = .Rectangle, bounds = {0, 0, 240, 120}},
			{info = {id = 1, role = "field"}, kind = .Label, text = s.text, bounds = s.rect},
		}
		return {size = {240, 120}, elements = s.elements[:]}
	}
	commit :: proc(_: rawptr, _: dagda.Object_Id, _: string) -> bool { return false }
	pixel :: proc(s: ^sdl.Surface, x, y: i32) -> (c: sdl.Color) {
		assert(sdl.ReadSurfacePixel(s, x, y, &c.r, &c.g, &c.b, &c.a))
		return
	}
	has_color :: proc(s: ^sdl.Surface, x0, y0, x1, y1: i32, want: sdl.Color) -> bool {
		for y in y0 ..= y1 {
			for x in x0 ..= x1 {
				if pixel(s, x, y) == want { return true }
			}
		}
		return false
	}

	graphics := [?]Graphic{{id = 10, fill = MAGENTA_DAGDA}}
	targets := [?]dagda.Object_Id{1}
	spans := [?]dagda.Text_Style_Span{{start = 0, end = 6, style = {bold = true}}}
	styled := [?]dagda.Styled_Text_Entry{{id = 1, spans = spans[:]}}

	Case :: struct {
		name:     string,
		rect:     dagda.Rect,
		radius:   f32,
		box:      dagda.Field_Box,
		multi:    bool,
		rich:     bool,
		text:     string,
	}
	cases := [?]Case{
		{
			name   = "pill single-line box",
			rect   = {20, 20, 180, 36},
			radius = 18,
			box    = .Box,
			text   = "WWWWWWWWWWWWWWWWWWWWWWWWWWWWWW",
		},
		{
			name   = "pill single-line borderless",
			rect   = {20, 20, 180, 36},
			radius = 18,
			box    = .None,
			text   = "WWWWWWWWWWWWWWWWWWWWWWWWWWWWWW",
		},
		{
			name   = "rounded multiline",
			rect   = {20, 20, 180, 72},
			radius = 16,
			box    = .Box,
			multi  = true,
			text   = "WWWWWWWWWWWWWW\nWWWWWWWWWWWWWW\nWWWWWWWWWWWWWW\nWWWWWWWWWWWWWW",
		},
		{
			name   = "rounded styled",
			rect   = {20, 20, 180, 72},
			radius = 16,
			box    = .Box,
			multi  = true,
			rich   = true,
			text   = "WWWWWWWWWWWWWW\nWWWWWWWWWWWWWW\nWWWWWWWWWWWWWW",
		},
	}

	for cs in cases {
		s := State{
			rect         = cs.rect,
			text         = cs.text,
			field_styles = {{id = 1, font_size = 24, corner_radius = cs.radius, box = cs.box}},
		}
		surface := sdl.CreateSurface(240, 120, .RGBA32)
		if !testing.expect(t, surface != nil, cs.name) { return }
		defer sdl.DestroySurface(surface)
		renderer := sdl.CreateSoftwareRenderer(surface)
		if !testing.expect(t, renderer != nil, cs.name) { return }
		defer sdl.DestroyRenderer(renderer)

		h := Host{
			renderer = renderer, viewport = {240, 120},
			app = {
				user_data             = &s,
				canvas                = canvas,
				text_edit             = {enabled = true, on_commit = commit},
				editable_text_targets = targets[:],
				field_styles          = s.field_styles[:],
				editing_colors        = {
					text      = TEXT_COL,
					selection = SEL_COL,
					caret     = CARET_COL,
				},
				graphics = graphics[:],
			},
		}
		if cs.multi { h.app.multiline_text_targets = targets[:] }
		if cs.rich { h.app.styled_texts = styled[:] }
		defer {
			font_destroy(&h.font)
			text_edit_destroy(&h.text_edit)
			delete(h.field_styles)
			delete(h.gradients)
			delete(h.gradient_stops)
			delete(h.styled_texts)
			delete(h.styled_text_spans)
			delete(h.styled_text_aligns)
			dagda.frame_destroy(&h.frame)
			dagda.frame_destroy(&h.driver_frame)
		}
		if !testing.expect(t, font_init(&h.font) && host_rebuild_frame(&h), cs.name) { return }
		testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, 1, targets[:], h.app.multiline_text_targets), cs.name)
		// Select all text (which also scrolls the single-line pill to its right end).
		dagda.set_caret(&h.text_edit.session, cs.text, 0, false)
		dagda.set_caret(&h.text_edit.session, cs.text, len(cs.text), true)

		host_draw(&h)
		testing.expect(t, sdl.FlushRenderer(renderer))

		// Verify every pixel whose [ix, ix+1] x [iy, iy+1] square lies wholly
		// outside the outer rounded contour (cs.rect, rx, ry) is pure MAGENTA.
		rx := min(cs.radius, cs.rect.width * 0.5)
		ry := min(cs.radius, cs.rect.height * 0.5)
		leaks := 0
		mid_y := cs.rect.y + cs.rect.height * 0.5
		for iy in i32(cs.rect.y) ..< i32(cs.rect.y + cs.rect.height) {
			// Closest vertical edge of pixel [iy, iy+1] to the vertical center
			// gives the widest horizontal extent the rounded box reaches in row iy.
			closest_y := f32(iy) + 1 <= mid_y ? f32(iy) + 1 : (f32(iy) >= mid_y ? f32(iy) : mid_y)
			left, right, ok := contour_extent(closest_y - cs.rect.y, cs.rect.x, cs.rect.width, cs.rect.height, rx, ry)
			for ix in i32(cs.rect.x) ..< i32(cs.rect.x + cs.rect.width) {
				if !ok || f32(ix + 1) <= left || f32(ix) >= right {
					if pixel(surface, ix, iy) != MAGENTA {
						leaks += 1
					}
				}
			}
		}
		testing.expectf(t, leaks == 0, "%s: %d pixels leaked outside the rounded contour", cs.name, leaks)

		// Verify selection and glyphs ARE painted in the interior.
		testing.expectf(t, has_color(surface, i32(cs.rect.x + rx), i32(cs.rect.y + 4), i32(cs.rect.x + cs.rect.width - rx), i32(cs.rect.y + cs.rect.height - 4), SEL_COL), "%s: selection missing in interior", cs.name)
	}
}

// #397: corner_radius = 0 with box = .Box paints byte-identically to an
// unstyled field (both focused and unfocused).
@(test)
test_field_corner_radius_zero_matches_unset :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO})) { return }
	defer sdl.Quit()

	State :: struct {
		elements:     [1]dagda.Canvas_Element,
		field_styles: [1]dagda.Field_Style,
	}
	canvas :: proc(data: rawptr) -> dagda.Canvas {
		s := (^State)(data)
		s.elements = {{info = {id = 1, role = "field"}, kind = .Label, text = "Hello", bounds = {20, 20, 200, 40}}}
		return {size = {240, 80}, elements = s.elements[:]}
	}
	commit :: proc(_: rawptr, _: dagda.Object_Id, _: string) -> bool { return false }

	render_case :: proc(t: ^testing.T, with_zero_style, focused: bool) -> ([]u8, bool) {
		targets := [?]dagda.Object_Id{1}
		s := State{field_styles = {{id = 1, corner_radius = 0, box = .Box}}}
		surface := sdl.CreateSurface(240, 80, .RGBA32)
		if !testing.expect(t, surface != nil) { return nil, false }
		defer sdl.DestroySurface(surface)
		renderer := sdl.CreateSoftwareRenderer(surface)
		if !testing.expect(t, renderer != nil) { return nil, false }
		defer sdl.DestroyRenderer(renderer)

		h := Host{
			renderer = renderer, viewport = {240, 80},
			app = {
				user_data             = &s,
				canvas                = canvas,
				text_edit             = {enabled = true, on_commit = commit},
				editable_text_targets = targets[:],
				field_styles          = with_zero_style ? s.field_styles[:] : nil,
			},
		}
		defer {
			font_destroy(&h.font)
			text_edit_destroy(&h.text_edit)
			delete(h.field_styles)
			dagda.frame_destroy(&h.frame)
			dagda.frame_destroy(&h.driver_frame)
		}
		if !testing.expect(t, font_init(&h.font) && host_rebuild_frame(&h)) { return nil, false }
		if focused {
			testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, 1, targets[:], nil))
		}
		host_draw(&h)
		testing.expect(t, sdl.FlushRenderer(renderer))
		out := make([]u8, int(surface.h) * int(surface.pitch))
		copy(out, ([^]u8)(surface.pixels)[:len(out)])
		return out, true
	}

	for focused in ([?]bool{false, true}) {
		a, ok_a := render_case(t, false, focused)
		defer delete(a)
		b, ok_b := render_case(t, true, focused)
		defer delete(b)
		if !testing.expect(t, ok_a && ok_b && len(a) == len(b)) { return }
		diff := 0
		for i in 0 ..< len(a) {
			if a[i] != b[i] { diff += 1 }
		}
		testing.expectf(t, diff == 0, "focused=%v: corner_radius=0 differed by %d bytes from unset", focused, diff)
	}
}

// #397: changing Field_Style.corner_radius or Field_Style.box invalidates the
// field's dirty-region tiles and passes DAGDA_DAMAGE_CHECK with zero mismatches.
@(test)
test_field_style_radius_and_box_damage_invalidation :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO})) { return }
	defer sdl.Quit()

	State :: struct {
		elements:     [2]dagda.Canvas_Element,
		field_styles: [1]dagda.Field_Style,
		use_style:    bool,
	}
	canvas :: proc(data: rawptr) -> dagda.Canvas {
		s := (^State)(data)
		s.elements = {
			{info = {id = 1, role = "field"}, kind = .Label, text = "Hello", bounds = {20, 20, 180, 40}},
			{info = {id = 2, role = "static"}, kind = .Label, text = "Static", bounds = {400, 300, 180, 40}},
		}
		return {size = {640, 400}, elements = s.elements[:]}
	}

	s: State
	targets := [?]dagda.Object_Id{1}
	surf := sdl.CreateSurface(640, 400, .RGBA32)
	if !testing.expect(t, surf != nil) { return }
	defer sdl.DestroySurface(surf)
	r := sdl.CreateSoftwareRenderer(surf)
	if !testing.expect(t, r != nil) { return }

	h := Host{
		renderer = r,
		viewport = {640, 400},
		app = {
			title                 = "field-damage",
			width                 = 640,
			height                = 400,
			user_data             = &s,
			canvas                = canvas,
			text_edit             = {enabled = true, target_id = 1},
			editable_text_targets = targets[:],
		},
	}
	if !testing.expect(t, font_init_ex(&h.font, false)) {
		sdl.DestroyRenderer(r)
		return
	}
	host_init_window_resources(&h, true, driven_clock = true, video_driver = "dummy")
	defer {
		host_destroy_window_resources(&h)
		font_destroy(&h.font)
	}
	h.damage.check_enabled = true
	h.damage.check_record_only = true
	appearance_init(&h, true)
	if !testing.expect(t, host_rebuild_frame(&h)) { return }

	// Frame 1: initial sharp field (full repaint).
	testing.expect(t, host_render(&h))
	testing.expect_value(t, h.damage.last_failure.failed, false)

	// Frame 2: set corner_radius = 12 -> partial repaint, check passes.
	s.field_styles[0] = {id = 1, corner_radius = 12}
	h.app.field_styles = s.field_styles[:]
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, host_render(&h))
	testing.expect(t, h.damage.last.dirty_tiles > 0 && h.damage.last.dirty_tiles < h.damage.last.total_tiles)
	testing.expect_value(t, h.damage.last_failure.failed, false)

	// Frame 3: change corner_radius to 18 -> partial repaint, check passes.
	s.field_styles[0] = {id = 1, corner_radius = 18}
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, host_render(&h))
	testing.expect(t, h.damage.last.dirty_tiles > 0 && h.damage.last.dirty_tiles < h.damage.last.total_tiles)
	testing.expect_value(t, h.damage.last_failure.failed, false)

	// Frame 4: switch to box = .None -> partial repaint, check passes.
	s.field_styles[0] = {id = 1, box = .None}
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, host_render(&h))
	testing.expect(t, h.damage.last.dirty_tiles > 0 && h.damage.last.dirty_tiles < h.damage.last.total_tiles)
	testing.expect_value(t, h.damage.last_failure.failed, false)

	// Frame 5: clear field_styles back to nil -> partial repaint, check passes.
	h.app.field_styles = nil
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, host_render(&h))
	testing.expect(t, h.damage.last.dirty_tiles > 0 && h.damage.last.dirty_tiles < h.damage.last.total_tiles)
	testing.expect_value(t, h.damage.last_failure.failed, false)
}
