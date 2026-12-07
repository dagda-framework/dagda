#+test
package sdlhost

import "core:fmt"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

// #206: an editable field whose background is transparent or translucent
// shows the picture behind it, focused and unfocused, on every text path.
// The interior away from text, caret and border is sampled over a magenta
// rectangle (left) and a decoded JPEG (right). An unset background keeps the
// opaque default fill, an opaque one paints exactly, and the renderer's draw
// blend mode is left as the caller set it.
@(test)
test_transparent_field_background_shows_picture :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO})) { return }
	defer sdl.Quit()

	FIELD :: dagda.Rect{20, 20, 260, 60}
	State :: struct {
		elements: [4]dagda.Canvas_Element,
	}
	canvas :: proc(data: rawptr) -> dagda.Canvas {
		s := (^State)(data)
		s.elements = {
			{info = {id = 10, role = "pic.left"}, kind = .Rectangle, bounds = {0, 0, 150, 100}},
			{info = {id = 11, role = "pic.right"}, kind = .Image, bounds = {150, 0, 150, 100}},
			{info = {id = 1, role = "caption"}, kind = .Label, text = "Hi", bounds = FIELD},
			{info = {id = 2, role = "other"}, kind = .Label, text = "x", bounds = {20, 110, 100, 30}},
		}
		return {size = {300, 150}, elements = s.elements[:]}
	}
	commit :: proc(data: rawptr, id: dagda.Object_Id, text: string) -> bool { return false }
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

	magenta := sdl.Color{255, 0, 255, 255}
	graphics := [?]Graphic{{id = 10, fill = {255, 0, 255, 255}}, {id = 11, image_id = 2}}
	sources := [?]Image_Source{{id = 2, format = .JPEG, bytes = #load("../../examples/shapes/tests/solid.jpg", []u8)}}
	targets := [?]dagda.Object_Id{1, 2}
	spans := [?]dagda.Text_Style_Span{{start = 0, end = 1, style = {bold = true}}}
	styled := [?]dagda.Styled_Text_Entry{{id = 1, spans = spans[:]}}
	// Interior samples well right of the text and caret, inside the border.
	left_x, right_x, sample_y := i32(120), i32(250), i32(60)

	Case :: struct {
		name:   string,
		field:  Maybe(sdl.Color), // Field_Editing_Colors.background
		global: Maybe(sdl.Color), // Editing_Colors.background
	}
	cases := [?]Case{
		{name = "unset"},
		{name = "field transparent", field = sdl.Color{0, 0, 0, 0}},
		{name = "global transparent", global = sdl.Color{0, 0, 0, 0}},
		{name = "field partial", field = sdl.Color{0, 255, 0, 128}},
		{name = "field opaque", field = sdl.Color{0, 128, 0, 255}},
	}
	Path :: enum {Single, Multi, Styled}
	for path in Path {
		for cs in cases {
			for focused in ([?]bool{false, true}) {
				label := fmt.tprintf("%v %s focused=%v", path, cs.name, focused)
				s: State
				surface := sdl.CreateSurface(300, 150, .RGBA32)
				if !testing.expect(t, surface != nil) { return }
				defer sdl.DestroySurface(surface)
				renderer := sdl.CreateSoftwareRenderer(surface)
				if !testing.expect(t, renderer != nil) { return }
				defer sdl.DestroyRenderer(renderer)
				colors := [1]Field_Editing_Colors{{id = 1, background = cs.field}}
				h := Host{
					renderer = renderer, viewport = {300, 150},
					app = {
						user_data = &s, canvas = canvas, text_edit = {enabled = true, on_commit = commit},
						editable_text_targets = targets[:], field_editing_colors = colors[:],
						editing_colors = {background = cs.global},
						graphics = graphics[:], images = sources[:],
					},
				}
				if path != .Single { h.app.multiline_text_targets = targets[:1] }
				if path == .Styled { h.app.styled_texts = styled[:] }
				defer {
					destroy_image_cache(&h)
					font_destroy(&h.font)
					text_edit_destroy(&h.text_edit)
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
				default_bg := focused ? sdl.Color{34, 41, 56, 255} : sdl.Color{31, 36, 47, 255}
				// Draw once with the caller's draw blend mode NONE (SDL's
				// default) and once with BLEND. Each pass is sampled on its own,
				// and the host must hand back the mode it was given.
				for mode in ([?]sdl.BlendMode{{}, sdl.BLENDMODE_BLEND}) {
					pass := fmt.tprintf("%s blend=%v", label, mode)
					// Sentinel, so nothing from an earlier pass survives.
					testing.expect(t, sdl.FillSurfaceRect(surface, nil, sdl.MapSurfaceRGBA(surface, 1, 2, 3, 255)))
					testing.expect(t, sdl.SetRenderDrawBlendMode(renderer, mode))
					host_draw(&h)
					testing.expect(t, sdl.FlushRenderer(renderer))
					got_mode: sdl.BlendMode
					testing.expect(t, sdl.GetRenderDrawBlendMode(renderer, &got_mode))
					testing.expectf(t, got_mode == mode, "%s: draw blend mode %v after host_draw", pass, got_mode)

					// The picture's colors, just below the field (only the
					// picture is painted there).
					picture := [2]sdl.Color{pixel(surface, left_x, 95), pixel(surface, right_x, 95)}
					testing.expectf(t, picture[0] == magenta, "%s: picture left %v", pass, picture[0])
					testing.expectf(t, near(picture[1], {200, 40, 20, 255}, 4), "%s: picture right %v", pass, picture[1])
					for side in 0 ..< 2 {
						x := side == 0 ? left_x : right_x
						got := pixel(surface, x, sample_y)
						want := default_bg
						bg, has := cs.field.?
						if !has { bg, has = cs.global.? }
						if has { want = over(bg, picture[side]) }
						testing.expectf(t, near(got, want, 2), "%s side %d: interior %v, want %v", pass, side, got, want)
					}
				}
			}
		}
	}
}
