#+test
package sdlhost

import "core:fmt"
import "core:mem"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

@(private = "file")
MOVE_ROWS :: 40

@(private = "file")
Move_App :: struct {
	elements:   [3 + 3 * MOVE_ROWS]dagda.Canvas_Element,
	child_ids:  [3 * MOVE_ROWS]dagda.Object_Id,
	containers: [1]dagda.Scroll_Container,
	texts:      [MOVE_ROWS]string,
	builds:     int,
	read:       bool, // the builder reads the offset
}

@(private = "file")
move_canvas :: proc(d: rawptr) -> dagda.Canvas {
	a := (^Move_App)(d)
	a.builds += 1
	if a.read {
		_, _ = scroll_offset_of(100)
	}
	n := 0
	a.elements[n] = {info = {id = 1, role = "title"}, kind = .Label, text = "Orders", bounds = {20, 4, 200, 14}}
	n += 1
	a.elements[n] = {info = {id = 100, role = "list"}, kind = .Rectangle, bounds = {20, 24, 300, 200}}
	n += 1
	for i in 0 ..< MOVE_ROWS {
		y := f32(i) * 30 + 2
		base := dagda.Object_Id(1000 + 10 * i)
		a.elements[n] = {info = {id = base, role = "row"}, kind = .Rectangle, bounds = {20, 24 + y, 300, 28}}
		a.elements[n + 1] = {info = {id = base + 1, role = "row.name"}, kind = .Label, text = a.texts[i], bounds = {28, 24 + y + 4, 180, 20}}
		a.elements[n + 2] = {info = {id = base + 2, role = "row.open"}, kind = .Button, text = "Open", bounds = {220, 24 + y + 2, 90, 24}}
		for k in 0 ..< 3 {
			a.child_ids[3 * i + k] = base + dagda.Object_Id(k)
		}
		n += 3
	}
	a.elements[n] = {info = {id = 2, role = "footer"}, kind = .Label, text = "40 orders", bounds = {20, 228, 200, 14}}
	n += 1
	a.containers[0] = {id = 100, role = "list", viewport = {20, 24, 300, 200}, content_size = {300, f32(MOVE_ROWS) * 30 + 4}, child_ids = a.child_ids[:]}
	return {size = {340, 250}, elements = a.elements[:n]}
}

@(private = "file")
Move_Place :: struct {
	id:            dagda.Object_Id,
	bounds:        dagda.Rect,
	canvas_bounds: dagda.Rect,
	clip:          dagda.Rect,
	has_clip:      bool,
	container:     dagda.Object_Id,
}

@(private = "file")
move_places :: proc(h: ^Host) -> []Move_Place {
	out := make([]Move_Place, len(h.frame.elements), context.temp_allocator)
	for el, i in h.frame.elements {
		out[i] = {el.info.id, el.bounds, el.canvas_bounds, el.clip_window, el.has_clip, el.scroll_container_id}
	}
	return out
}

@(private = "file")
move_pixels :: proc(h: ^Host, surf: ^sdl.Surface) -> []u8 {
	host_draw(h)
	_ = sdl.RenderPresent(h.renderer)
	n := int(surf.pitch) * int(surf.h)
	out := make([]u8, n, context.temp_allocator)
	mem.copy(raw_data(out), surf.pixels, n)
	return out
}

// A scroll the host moves the frame for leaves the frame, and the pixels,
// exactly as a rebuild at the same offset makes them (#506).
@(test)
test_scroll_move_matches_rebuild :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	surf := sdl.CreateSurface(340, 250, .RGBA32)
	if !testing.expect(t, surf != nil) { return }
	defer sdl.DestroySurface(surf)
	ren := sdl.CreateSoftwareRenderer(surf)
	if !testing.expect(t, ren != nil) { return }
	defer sdl.DestroyRenderer(ren)

	a: Move_App
	for i in 0 ..< MOVE_ROWS {
		a.texts[i] = fmt.aprintf("Order %d", 4100 + i)
	}
	defer for s in a.texts { delete(s) }
	styles := [?]dagda.Label_Style_Entry{{id = 1001, style = {align = .Right}}}
	opacities := [?]dagda.Element_Opacity{{id = 1012, opacity = 0.5}}
	h: Host
	h.renderer = ren
	h.viewport = {340, 250}
	h.menu.highlighted = -1
	if !testing.expect(t, font_init(&h.font)) { return }
	defer {
		font_destroy_textures(&h.font)
		font_destroy(&h.font)
		transition_state_destroy(&h.transitions)
		scroll_destroy(&h.scroll)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
		delete(h.label_styles)
		delete(h.frame_el_index)
	}
	h.app = {
		user_data         = &a,
		canvas            = move_canvas,
		scroll_containers = a.containers[:],
		label_styles      = styles[:],
		opacities         = opacities[:],
	}
	if !testing.expect(t, host_rebuild_frame(&h)) { return }
	builds := a.builds

	// Whole steps, a fractional offset, past the end (clamped), and back.
	offsets := [?]f32{48, 96, 13.375, 700, 5000, 0}
	for off, step in offsets {
		_ = host_scroll_set_offset(&h, 100, {0, off})
		moves := h.scroll.moves
		if !testing.expect(t, host_scroll_refresh(&h)) { return }
		testing.expectf(t, h.scroll.moves == moves + 1, "step %d (offset %v) moved the frame", step, off)
		testing.expectf(t, a.builds == builds, "step %d (offset %v) did not rebuild", step, off)
		moved := move_places(&h)
		moved_px := move_pixels(&h, surf)

		if !testing.expect(t, host_rebuild_frame(&h)) { return }
		builds = a.builds
		rebuilt := move_places(&h)
		rebuilt_px := move_pixels(&h, surf)
		if !testing.expectf(t, len(moved) == len(rebuilt), "step %d: element count", step) { return }
		for m, i in moved {
			testing.expectf(t, m == rebuilt[i], "step %d (offset %v): element %d moved to %v, rebuild put it at %v", step, off, m.id, m, rebuilt[i])
		}
		testing.expectf(t, mem.compare(moved_px, rebuilt_px) == 0, "step %d (offset %v): moved frame paints other pixels than the rebuild", step, off)
	}

	// The builder reads the offset: the content may depend on it, so the
	// host rebuilds instead of moving.
	a.read = true
	if !testing.expect(t, host_rebuild_frame(&h)) { return }
	builds = a.builds
	moves := h.scroll.moves
	_ = host_scroll_set_offset(&h, 100, {0, 60})
	if !testing.expect(t, host_scroll_refresh(&h)) { return }
	testing.expect_value(t, h.scroll.moves, moves)
	testing.expect_value(t, a.builds, builds + 1)
	sc, found := dagda.scroll_container_of(h.frame, 100)
	testing.expect(t, found)
	testing.expect_value(t, sc.offset.y, f32(60))
}
