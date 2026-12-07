#+test
package sdlhost

import "core:fmt"
import "core:math"
import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

// #239: unfocused editable text fields use Field_Editing_Colors.border,
// then Editing_Colors.border, then App.palette.label_border, then the host
// default ({56, 65, 84, 255}). Alpha 0 skips the outline completely (including
// at fractional coordinates), translucent borders composite cleanly while
// restoring draw blend mode, and focused border/caret/IME behavior is preserved.
@(test)
test_unfocused_field_border_colors_and_suppression :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO})) { return }
	defer sdl.Quit()

	BG := sdl.Color{240, 220, 180, 255}
	BG_DAGDA := dagda.Color{240, 220, 180, 255}
	DEFAULT_BORDER := sdl.Color{56, 65, 84, 255}

	State :: struct {
		rect:     dagda.Rect,
		elements: [3]dagda.Canvas_Element,
		text:     string,
		commits:  int,
	}
	canvas :: proc(data: rawptr) -> dagda.Canvas {
		s := (^State)(data)
		s.elements = {
			{info = {id = 10, role = "bg"}, kind = .Rectangle, bounds = {0, 0, 300, 160}},
			{info = {id = 1, role = "field"}, kind = .Label, text = s.text, bounds = s.rect},
			{info = {id = 2, role = "other"}, kind = .Label, text = "x", bounds = {20, 120, 100, 28}},
		}
		return {size = {300, 160}, elements = s.elements[:]}
	}
	commit :: proc(data: rawptr, id: dagda.Object_Id, text: string) -> bool {
		s := (^State)(data)
		if id != 1 { return false }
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
	near :: proc(a, b: sdl.Color, tol: int) -> bool {
		d :: proc(x, y: u8) -> int { return abs(int(x) - int(y)) }
		return d(a.r, b.r) <= tol && d(a.g, b.g) <= tol && d(a.b, b.b) <= tol
	}
	over :: proc(src, dst: sdl.Color) -> sdl.Color {
		ch :: proc(s, d, a: u8) -> u8 { return u8((int(s)*int(a) + int(d)*(255 - int(a)) + 127) / 255) }
		return {ch(src.r, dst.r, src.a), ch(src.g, dst.g, src.a), ch(src.b, dst.b, src.a), 255}
	}
	// Check whether any pixel in [x0..=x1] x [y0..=y1] matches want within tol.
	band_has :: proc(s: ^sdl.Surface, x0, y0, x1, y1: i32, want: sdl.Color, tol: int) -> bool {
		for y in y0 ..= y1 {
			for x in x0 ..= x1 {
				if near(pixel(s, x, y), want, tol) { return true }
			}
		}
		return false
	}
	// Check that every pixel in [x0..=x1] x [y0..=y1] equals want within tol.
	band_all :: proc(s: ^sdl.Surface, x0, y0, x1, y1: i32, want: sdl.Color, tol: int) -> bool {
		for y in y0 ..= y1 {
			for x in x0 ..= x1 {
				if !near(pixel(s, x, y), want, tol) { return false }
			}
		}
		return true
	}

	graphics := [?]Graphic{{id = 10, fill = BG_DAGDA}}
	targets := [?]dagda.Object_Id{1, 2}
	spans := [?]dagda.Text_Style_Span{{start = 0, end = 1, style = {bold = true}}}
	styled := [?]dagda.Styled_Text_Entry{{id = 1, spans = spans[:]}}

	Case :: struct {
		name:         string,
		pal_border:   Maybe(dagda.Color),
		edit_border:  Maybe(sdl.Color),
		field_border: Maybe(sdl.Color),
		want:         sdl.Color, // alpha 0 means fully suppressed
	}
	cases := [?]Case{
		{
			name = "default",
			want = DEFAULT_BORDER,
		},
		{
			name       = "palette opaque",
			pal_border = dagda.Color{200, 60, 40, 255},
			want       = {200, 60, 40, 255},
		},
		{
			name       = "palette transparent",
			pal_border = dagda.Color{0, 0, 0, 0},
			want       = {0, 0, 0, 0},
		},
		{
			name        = "editing_colors overrides palette",
			pal_border  = dagda.Color{200, 60, 40, 255},
			edit_border = sdl.Color{30, 180, 70, 255},
			want        = {30, 180, 70, 255},
		},
		{
			name        = "editing_colors transparent overrides palette",
			pal_border  = dagda.Color{200, 60, 40, 255},
			edit_border = sdl.Color{0, 0, 0, 0},
			want        = {0, 0, 0, 0},
		},
		{
			name         = "field opaque overrides editing_colors and palette",
			pal_border   = dagda.Color{200, 60, 40, 255},
			edit_border  = sdl.Color{30, 180, 70, 255},
			field_border = sdl.Color{40, 90, 230, 255},
			want         = {40, 90, 230, 255},
		},
		{
			name         = "field translucent",
			pal_border   = dagda.Color{200, 60, 40, 255},
			field_border = sdl.Color{0, 255, 0, 128},
			want         = {0, 255, 0, 128},
		},
		{
			name         = "field transparent overrides editing_colors and palette",
			pal_border   = dagda.Color{200, 60, 40, 255},
			edit_border  = sdl.Color{30, 180, 70, 255},
			field_border = sdl.Color{0, 0, 0, 0},
			want         = {0, 0, 0, 0},
		},
	}

	Rect_Case :: struct {
		name: string,
		rect: dagda.Rect,
	}
	rects := [?]Rect_Case{
		{name = "integer", rect = {20, 20, 220, 60}},
		{name = "fractional", rect = {20.4, 20.6, 220.5, 60.5}},
	}

	Path :: enum {Single, Multi, Styled}
	for path in Path {
		for rc in rects {
			for cs in cases {
				label := fmt.tprintf("%v %s %s", path, rc.name, cs.name)
				s := State{rect = rc.rect, text = strings.clone("")}
				defer delete(s.text)

				surface := sdl.CreateSurface(300, 160, .RGBA32)
				if !testing.expect(t, surface != nil, label) { return }
				defer sdl.DestroySurface(surface)
				renderer := sdl.CreateSoftwareRenderer(surface)
				if !testing.expect(t, renderer != nil, label) { return }
				defer sdl.DestroyRenderer(renderer)

				pal := dagda.Palette{label_border = cs.pal_border}
				// Transparent field background so any border pixel stands out
				// directly against BG on every edge, even at fractional coords.
				colors := [1]Field_Editing_Colors{{
					id         = 1,
					background = sdl.Color{0, 0, 0, 0},
					border     = cs.field_border,
				}}
				h := Host{
					renderer = renderer, viewport = {300, 160},
					app = {
						user_data             = &s,
						canvas                = canvas,
						text_edit             = {enabled = true, on_commit = commit},
						editable_text_targets = targets[:],
						field_editing_colors  = colors[:],
						editing_colors        = {border = cs.edit_border},
						graphics              = graphics[:],
					},
				}
				if cs.pal_border != nil { h.app.palette = &pal }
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
				if !testing.expect(t, font_init(&h.font) && host_rebuild_frame(&h), label) { return }

				// Edge coordinates (+/- 2 px around each edge to cover SDL's
				// fractional-coordinate rounding).
				x_left := i32(math.floor(rc.rect.x))
				x_right := i32(math.ceil(rc.rect.x + rc.rect.width)) - 1
				y_top := i32(math.floor(rc.rect.y))
				y_bot := i32(math.ceil(rc.rect.y + rc.rect.height)) - 1
				mid_x := (x_left + x_right) / 2
				mid_y := (y_top + y_bot) / 2

				for mode in ([?]sdl.BlendMode{{}, sdl.BLENDMODE_BLEND}) {
					pass := fmt.tprintf("%s blend=%v", label, mode)
					testing.expect(t, sdl.FillSurfaceRect(surface, nil, sdl.MapSurfaceRGBA(surface, 1, 2, 3, 255)))
					testing.expect(t, sdl.SetRenderDrawBlendMode(renderer, mode))
					host_draw(&h)
					testing.expect(t, sdl.FlushRenderer(renderer))

					got_mode: sdl.BlendMode
					testing.expect(t, sdl.GetRenderDrawBlendMode(renderer, &got_mode))
					testing.expectf(t, got_mode == mode, "%s: draw blend mode %v after host_draw", pass, got_mode)

					if cs.want.a == 0 {
						// Suppressed: every pixel along all four edges (and +/-2 px
						// straddling fractional edges) must be pure BG.
						testing.expectf(t, band_all(surface, x_left - 2, y_top - 2, x_right + 2, y_top + 2, BG, 0), "%s: top edge leaked outline pixels", pass)
						testing.expectf(t, band_all(surface, x_left - 2, y_bot - 2, x_right + 2, y_bot + 2, BG, 0), "%s: bottom edge leaked outline pixels", pass)
						testing.expectf(t, band_all(surface, x_left - 2, y_top - 2, x_left + 2, y_bot + 2, BG, 0), "%s: left edge leaked outline pixels", pass)
						testing.expectf(t, band_all(surface, x_right - 2, y_top - 2, x_right + 2, y_bot + 2, BG, 0), "%s: right edge leaked outline pixels", pass)
					} else {
						want_px := over(cs.want, BG)
						testing.expectf(t, band_has(surface, mid_x, y_top - 2, mid_x, y_top + 2, want_px, 2), "%s: top border missing want=%v", pass, want_px)
						testing.expectf(t, band_has(surface, mid_x, y_bot - 2, mid_x, y_bot + 2, want_px, 2), "%s: bottom border missing want=%v", pass, want_px)
						testing.expectf(t, band_has(surface, x_left - 2, mid_y, x_left + 2, mid_y, want_px, 2), "%s: left border missing want=%v", pass, want_px)
						testing.expectf(t, band_has(surface, x_right - 2, mid_y, x_right + 2, mid_y, want_px, 2), "%s: right border missing want=%v", pass, want_px)
					}
				}
			}
		}
	}
}

// Setting only Field_Editing_Colors.border (with text/background nil) must
// suppress or color the unfocused border without triggering field_override
// accent re-derivation, and must preserve focused border, caret, and IME.
@(test)
test_unfocused_field_border_preserves_focused_caret_and_ime :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO})) { return }
	defer sdl.Quit()

	BG_DAGDA := dagda.Color{240, 220, 180, 255}
	FOCUS_BORDER := sdl.Color{255, 64, 160, 255}
	CARET_COLOR := sdl.Color{20, 230, 255, 255}
	PREEDIT_BG := sdl.Color{90, 40, 180, 255}
	RECT :: dagda.Rect{20.5, 20.5, 220.5, 60.5}

	// Verify border-only Field_Editing_Colors does not set field_override.
	default_pal := editing_field_palette({}, LABEL_TEXT_COLOR, {34, 41, 56, 255}, {})
	border_only_pal := editing_field_palette({}, LABEL_TEXT_COLOR, {34, 41, 56, 255}, {id = 1, border = sdl.Color{0, 0, 0, 0}})
	testing.expect(t, !border_only_pal.field_override, "border-only override must not flip field_override")
	testing.expect_value(t, border_only_pal.caret, default_pal.caret)
	testing.expect_value(t, border_only_pal.selection, default_pal.selection)
	testing.expect_value(t, border_only_pal.preedit_background, default_pal.preedit_background)
	testing.expect_value(t, border_only_pal.preedit_text, default_pal.preedit_text)
	testing.expect_value(t, border_only_pal.preedit_underline, default_pal.preedit_underline)
	testing.expect_value(t, border_only_pal.focus_border, default_pal.focus_border)
	testing.expect_value(t, border_only_pal.border, sdl.Color{0, 0, 0, 0})

	State :: struct {
		elements: [2]dagda.Canvas_Element,
		text:     string,
		commits:  int,
	}
	canvas :: proc(data: rawptr) -> dagda.Canvas {
		s := (^State)(data)
		s.elements = {
			{info = {id = 10, role = "bg"}, kind = .Rectangle, bounds = {0, 0, 300, 160}},
			{info = {id = 1, role = "field"}, kind = .Label, text = s.text, bounds = RECT},
		}
		return {size = {300, 160}, elements = s.elements[:]}
	}
	commit :: proc(data: rawptr, id: dagda.Object_Id, text: string) -> bool {
		s := (^State)(data)
		if id != 1 { return false }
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
	has_color :: proc(s: ^sdl.Surface, x0, y0, x1, y1: i32, want: sdl.Color) -> bool {
		for y in y0 ..= y1 {
			for x in x0 ..= x1 {
				if pixel(s, x, y) == want { return true }
			}
		}
		return false
	}

	graphics := [?]Graphic{{id = 10, fill = BG_DAGDA}}
	targets := [?]dagda.Object_Id{1}

	for multiline in ([?]bool{false, true}) {
		s := State{text = strings.clone("Hi")}
		defer delete(s.text)

		surface := sdl.CreateSurface(300, 160, .RGBA32)
		if !testing.expect(t, surface != nil) { return }
		defer sdl.DestroySurface(surface)
		renderer := sdl.CreateSoftwareRenderer(surface)
		if !testing.expect(t, renderer != nil) { return }
		defer sdl.DestroyRenderer(renderer)

		// Border-only entry hides the unfocused border while leaving text/bg default.
		colors := [1]Field_Editing_Colors{{id = 1, border = sdl.Color{0, 0, 0, 0}}}
		h := Host{
			renderer = renderer, viewport = {300, 160},
			app = {
				user_data             = &s,
				canvas                = canvas,
				text_edit             = {enabled = true, on_commit = commit},
				editable_text_targets = targets[:],
				field_editing_colors  = colors[:],
				editing_colors        = {
					focus_border       = FOCUS_BORDER,
					caret              = CARET_COLOR,
					preedit_background = PREEDIT_BG,
				},
				graphics = graphics[:],
			},
		}
		if multiline { h.app.multiline_text_targets = targets[:] }
		defer {
			font_destroy(&h.font)
			text_edit_destroy(&h.text_edit)
			dagda.frame_destroy(&h.frame)
			dagda.frame_destroy(&h.driver_frame)
		}
		if !testing.expect(t, font_init(&h.font) && host_rebuild_frame(&h)) { return }

		// Unfocused: default dark border {56,65,84,255} is absent on the top edge.
		host_draw(&h)
		testing.expect(t, sdl.FlushRenderer(renderer))
		testing.expect(t, !has_color(surface, 100, 18, 140, 23, {56, 65, 84, 255}), "unfocused border must be suppressed")

		// Focused: focus_border and steady caret are both drawn.
		testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, 1, targets[:], h.app.multiline_text_targets))
		host_draw(&h)
		testing.expect(t, sdl.FlushRenderer(renderer))
		testing.expect(t, has_color(surface, 100, 18, 140, 24, FOCUS_BORDER), "focused border must still draw")
		testing.expect(t, has_color(surface, 22, 22, 160, 78, CARET_COLOR), "focused caret must still draw")

		// IME preedit: marked text background renders and commit updates the model.
		pre: sdl.Event
		pre.type, pre.edit.text = .TEXT_EDITING, "WW"
		testing.expect(t, host_dispatch_text_event(&h, &pre))
		host_draw(&h)
		testing.expect(t, sdl.FlushRenderer(renderer))
		testing.expect(t, has_color(surface, 22, 22, 180, 78, PREEDIT_BG), "IME preedit background must still draw")

		fin: sdl.Event
		fin.type, fin.text.text = .TEXT_INPUT, "Z"
		testing.expect(t, host_dispatch_text_event(&h, &fin))
		testing.expect_value(t, s.commits, 1)
		testing.expect_value(t, s.text, "HiZ")
		testing.expect(t, !dagda.is_composing(&h.text_edit.session))
	}
}
