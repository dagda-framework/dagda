#+test
package sdlhost

import "core:fmt"
import "core:mem"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

@(private = "file")
INDEX_ROWS :: 120

@(private = "file")
Index_App :: struct {
	elements:   [4 + 4 * INDEX_ROWS]dagda.Canvas_Element,
	child_ids:  [4 * INDEX_ROWS]dagda.Object_Id,
	containers: [1]dagda.Scroll_Container,
	graphics:   [2 + INDEX_ROWS]Graphic,
	texts:      [INDEX_ROWS]string,
}

@(private = "file")
index_canvas :: proc(d: rawptr) -> dagda.Canvas {
	a := (^Index_App)(d)
	n := 0
	a.elements[n] = {info = {id = 1, role = "title"}, kind = .Label, text = "Orders", bounds = {20, 4, 200, 14}}
	n += 1
	a.elements[n] = {info = {id = 100, role = "list"}, kind = .Rectangle, bounds = {20, 24, 300, 200}}
	n += 1
	for i in 0 ..< INDEX_ROWS {
		y := f32(i) * 34 + 2
		base := dagda.Object_Id(1000 + 10 * i)
		a.elements[n + 0] = {info = {id = base, role = "row"}, kind = .Rectangle, bounds = {24, 24 + y, 292, 30}}
		a.elements[n + 1] = {info = {id = base + 1, role = "row.name"}, kind = .Label, text = a.texts[i], bounds = {32, 24 + y + 6, 150, 18}}
		a.elements[n + 2] = {info = {id = base + 2, role = "row.badge"}, kind = .Ellipse, bounds = {190, 24 + y + 9, 12, 12}}
		a.elements[n + 3] = {info = {id = base + 3, role = "row.open"}, kind = .Button, text = "Open", bounds = {220, 24 + y + 3, 90, 24}}
		for k in 0 ..< 4 {
			a.child_ids[4 * i + k] = base + dagda.Object_Id(k)
		}
		n += 4
	}
	// After the list: a footer and a card that paint over the bottom.
	a.elements[n] = {info = {id = 2, role = "footer"}, kind = .Label, text = "120 orders", bounds = {20, 228, 200, 14}}
	n += 1
	a.elements[n] = {info = {id = 3, role = "card"}, kind = .Rectangle, bounds = {240, 190, 90, 50}}
	n += 1
	a.containers[0] = {id = 100, role = "list", viewport = {20, 24, 300, 200}, content_size = {300, f32(INDEX_ROWS) * 34 + 4}, child_ids = a.child_ids[:]}
	return {size = {340, 250}, elements = a.elements[:n]}
}

@(private = "file")
slice_equal :: proc(a, b: $T/[]$E) -> bool {
	if len(a) != len(b) { return false }
	for v, i in a { if v != b[i] { return false } }
	return true
}

@(private = "file")
index_pixels :: proc(h: ^Host, surf: ^sdl.Surface) -> []u8 {
	host_draw(h)
	_ = sdl.RenderPresent(h.renderer)
	n := int(surf.pitch) * int(surf.h)
	out := make([]u8, n, context.temp_allocator)
	mem.copy(raw_data(out), surf.pixels, n)
	return out
}

// A full repaint that visits only the elements the paint index picks paints
// exactly what visiting every element paints, through scroll moves (which
// keep the index) and rebuilds (which redo it), with shadows that reach
// well past their rows.
@(test)
test_paint_index_matches_full_visit :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	surf := sdl.CreateSurface(340, 250, .RGBA32)
	if !testing.expect(t, surf != nil) { return }
	defer sdl.DestroySurface(surf)
	ren := sdl.CreateSoftwareRenderer(surf)
	if !testing.expect(t, ren != nil) { return }
	defer sdl.DestroyRenderer(ren)

	a: Index_App
	for i in 0 ..< INDEX_ROWS {
		a.texts[i] = fmt.aprintf("Order %d", 4100 + i)
	}
	defer for s in a.texts { delete(s) }
	gn := 0
	a.graphics[gn] = {id = 100, fill = {245, 246, 248, 255}, corner_radius = 8}
	gn += 1
	a.graphics[gn] = {id = 3, fill = {255, 255, 255, 255}, corner_radius = 10, shadow = {offset = {0, -30}, blur = 24, spread = 4, color = {0, 0, 0, 140}}}
	gn += 1
	for i in 0 ..< INDEX_ROWS {
		g := Graphic{id = dagda.Object_Id(1000 + 10 * i), fill = {255, 255, 255, 255}, stroke = {220, 222, 228, 255}, stroke_width = 1, corner_radius = 6}
		if i % 7 == 0 {
			// Every seventh row casts a long shadow down onto later rows.
			g.shadow = {offset = {0, 40}, blur = 30, spread = 6, color = {0, 0, 0, 120}}
		}
		a.graphics[gn] = g
		gn += 1
	}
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
		shadow_cache_destroy(&h.shadow_cache)
		paint_index_destroy(&h.paint_index)
		damage_destroy(&h.damage)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
		delete(h.frame_el_index)
		delete(h.shadows)
		delete(h.shadow_index)
		delete(h.graphics_index)
	}
	h.app = {
		user_data         = &a,
		canvas            = index_canvas,
		scroll_containers = a.containers[:],
		graphics          = a.graphics[:gn],
	}
	if !testing.expect(t, host_rebuild_frame(&h)) { return }
	defer paint_index_disabled = false

	compare :: proc(t: ^testing.T, h: ^Host, surf: ^sdl.Surface, label: string, off: f32) {
		paint_index_disabled = true
		full := index_pixels(h, surf)
		paint_index_disabled = false
		uses := h.paint_index.uses
		indexed := index_pixels(h, surf)
		testing.expectf(t, h.paint_index.uses == uses + 1, "%s offset %v: the index was not used", label, off)
		testing.expectf(t, len(h.paint_index.visit) < len(h.frame.elements) / 2,
			"%s offset %v: visited %d of %d elements", label, off, len(h.paint_index.visit), len(h.frame.elements))
		testing.expectf(t, mem.compare(full, indexed) == 0, "%s offset %v: indexed repaint paints other pixels than a full visit", label, off)

		// The damage pass's tile hashes and the elements a partial repaint
		// of a span would visit are the same with and without the index.
		out := sdl.Rect{0, 0, 340, 250}
		paint_index_disabled = true
		damage_compute_hashes(h, 340, 250, 1, 1, out, out)
		full_hashes := make([]u64, len(h.damage.cur_hashes), context.temp_allocator)
		copy(full_hashes, h.damage.cur_hashes[:])
		spans := [?]sdl.Rect{{0, 30, 340, 40}, {0, 180, 340, 70}}
		full_cands: [len(spans)][]int
		for sp, i in spans {
			c := damage_collect_candidates(h, sp, 1, 1)
			full_cands[i] = make([]int, len(c), context.temp_allocator)
			copy(full_cands[i], c)
		}
		paint_index_disabled = false
		damage_compute_hashes(h, 340, 250, 1, 1, out, out)
		testing.expectf(t, slice_equal(full_hashes, h.damage.cur_hashes[:]), "%s offset %v: tile hashes differ with the index", label, off)
		for sp, i in spans {
			c := damage_collect_candidates(h, sp, 1, 1)
			testing.expectf(t, slice_equal(full_cands[i], c), "%s offset %v: span %v candidates %v, without the index %v", label, off, sp, c, full_cands[i])
		}
	}
	offsets := [?]f32{0, 34, 51.5, 400, 1999, 3000, 5000, 120, 0}
	for off in offsets {
		_ = host_scroll_set_offset(&h, 100, {0, off})
		moves := h.scroll.moves
		if !testing.expect(t, host_scroll_refresh(&h)) { return }
		compare(t, &h, surf, "moved", off)
		testing.expectf(t, h.scroll.moves == moves + 1 || off == 0, "offset %v moved the frame", off)
		if !testing.expect(t, host_rebuild_frame(&h)) { return }
		compare(t, &h, surf, "rebuilt", off)
	}
}

// overlay_motion_prepare_buttons skips the pass when nothing a button's
// colours depend on changed, and when only hover or press moved it
// reconciles just those buttons: a full pass afterwards finds nothing left.
@(test)
test_button_prepare_reconciles_only_what_changed :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: Index_App
	for i in 0 ..< INDEX_ROWS {
		a.texts[i] = fmt.aprintf("Order %d", 4100 + i)
	}
	defer for s in a.texts { delete(s) }
	h: Host
	h.viewport = {340, 250}
	h.menu.highlighted = -1
	h.overlay_motion.enabled = true
	defer {
		overlay_motion_destroy(&h.overlay_motion)
		transition_state_destroy(&h.transitions)
		scroll_destroy(&h.scroll)
		paint_index_destroy(&h.paint_index)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
		delete(h.frame_el_index)
	}
	h.app = {user_data = &a, canvas = index_canvas, scroll_containers = a.containers[:]}
	if !testing.expect(t, host_rebuild_frame(&h)) { return }

	snapshot :: proc(h: ^Host) -> map[dagda.Object_Id]Button_Color_Motion {
		m := make(map[dagda.Object_Id]Button_Color_Motion, len(h.overlay_motion.button_colors), context.temp_allocator)
		for id, b in h.overlay_motion.button_colors { m[id] = b }
		return m
	}
	same :: proc(a, b: map[dagda.Object_Id]Button_Color_Motion) -> bool {
		if len(a) != len(b) { return false }
		for id, v in a {
			w, ok := b[id]
			if !ok || v.fill_target != w.fill_target || v.border_target != w.border_target || v.text_target != w.text_target || v.active != w.active {
				return false
			}
		}
		return true
	}

	overlay_motion_prepare_buttons(&h)
	testing.expect_value(t, len(h.overlay_motion.button_colors), INDEX_ROWS)
	full := h.overlay_motion.prep_full

	// Nothing changed: no pass.
	overlay_motion_prepare_buttons(&h)
	testing.expect_value(t, h.overlay_motion.prep_full, full)

	// Hover one button, then press another while hovering a third.
	steps := [?]Button_Prepare_State{
		{has_hovered = true, hovered = 1003},
		{has_hovered = true, hovered = 1203, has_pressed = true, pressed = 1203},
		{has_hovered = true, hovered = 1013},
		{},
	}
	for st, i in steps {
		h.has_hovered, h.hovered_id = st.has_hovered, st.hovered
		h.has_pressed, h.pressed_id = st.has_pressed, st.pressed
		overlay_motion_prepare_buttons(&h)
		testing.expectf(t, h.overlay_motion.prep_full == full, "step %d took a full pass", i)
		after := snapshot(&h)
		h.overlay_motion.prep_valid = false
		overlay_motion_prepare_buttons(&h)
		full = h.overlay_motion.prep_full
		testing.expectf(t, same(after, h.overlay_motion.button_colors), "step %d: a full pass changed what the hover-only pass left", i)
	}

	// A rebuild takes a full pass.
	if !testing.expect(t, host_rebuild_frame(&h)) { return }
	overlay_motion_prepare_buttons(&h)
	testing.expect_value(t, h.overlay_motion.prep_full, full + 1)
}
