#+test
package sdlhost

import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Scroll bars paint in their container's place in paint order (#517): a modal
// scrim and dialog panel declared after a scrolled list cover the list's bars,
// and a scroll container inside the dialog keeps its own.

@(private = "file")
Modal_Scroll_App :: struct {
	modal:      bool,
	elements:   [9]dagda.Canvas_Element,
	outer_ids:  [3]dagda.Object_Id,
	inner_ids:  [2]dagda.Object_Id,
	containers: [2]dagda.Scroll_Container,
}

@(private = "file")
OUTER_ID :: dagda.Object_Id(50)
@(private = "file")
INNER_ID :: dagda.Object_Id(80)

@(private = "file")
SCRIM_FILL :: dagda.Color{120, 20, 20, 255}
@(private = "file")
PANEL_FILL :: dagda.Color{250, 250, 250, 255}
@(private = "file")
THUMB_FILL :: dagda.Color{40, 110, 230, 255}

// Outer list viewport {20,20,220,140}: its classic vertical thumb paints at
// x 230..236 from y 22. The dialog's inner list viewport {30,50,100,80}: its
// thumb paints at x 120..126 from y 52.
@(private = "file")
modal_scroll_build :: proc(d: rawptr) -> dagda.Canvas {
	a := (^Modal_Scroll_App)(d)
	n := 0
	add :: proc(a: ^Modal_Scroll_App, n: ^int, el: dagda.Canvas_Element) {
		a.elements[n^] = el
		n^ += 1
	}
	add(a, &n, {info = {1, "bg"}, kind = .Rectangle, bounds = {0, 0, 260, 180}})
	add(a, &n, {info = {10, "row.0"}, kind = .Rectangle, bounds = {0, 0, 180, 40}})
	add(a, &n, {info = {11, "row.1"}, kind = .Rectangle, bounds = {0, 48, 180, 40}})
	add(a, &n, {info = {12, "row.2"}, kind = .Rectangle, bounds = {0, 96, 180, 40}})
	a.outer_ids = {10, 11, 12}
	a.containers[0] = {
		id           = OUTER_ID,
		role         = "list.scroll",
		viewport     = {20, 20, 220, 140},
		content_size = {220, 1200},
		child_ids    = a.outer_ids[:],
	}
	if !a.modal {
		return {size = {260, 180}, elements = a.elements[:n]}
	}
	add(a, &n, {info = {60, "dialog.scrim"}, kind = .Rectangle, bounds = {0, 0, 260, 180}})
	add(a, &n, {info = {70, "dialog.panel"}, kind = .Rectangle, bounds = {20, 40, 120, 100}})
	add(a, &n, {info = {81, "dialog.row.0"}, kind = .Rectangle, bounds = {0, 0, 80, 30}})
	add(a, &n, {info = {82, "dialog.row.1"}, kind = .Rectangle, bounds = {0, 40, 80, 30}})
	a.inner_ids = {81, 82}
	a.containers[1] = {
		id           = INNER_ID,
		role         = "dialog.scroll",
		viewport     = {30, 50, 100, 80},
		content_size = {100, 600},
		child_ids    = a.inner_ids[:],
	}
	return {size = {260, 180}, elements = a.elements[:n]}
}

@(private = "file")
modal_scroll_sync :: proc(h: ^Host, a: ^Modal_Scroll_App) -> bool {
	h.app.scroll_containers = a.modal ? a.containers[:] : a.containers[:1]
	return host_rebuild_frame(h)
}

@(private = "file")
modal_scroll_pixel :: proc(s: ^sdl.Surface, x, y: i32) -> dagda.Color {
	r, g, b, al: u8
	_ = sdl.ReadSurfacePixel(s, x, y, &r, &g, &b, &al)
	return {r, g, b, al}
}

@(private = "file")
modal_scroll_press :: proc(h: ^Host, x, y: f32) -> bool {
	down: sdl.Event
	down.type = .MOUSE_BUTTON_DOWN
	down.button.button = sdl.BUTTON_LEFT
	down.button.x = x
	down.button.y = y
	consumed, _ := scroll_handle_mouse(h, &down)
	up: sdl.Event
	up.type = .MOUSE_BUTTON_UP
	up.button.button = sdl.BUTTON_LEFT
	up.button.x = x
	up.button.y = y
	_, _ = scroll_handle_mouse(h, &up)
	return consumed
}

@(test)
test_scroll_bars_paint_under_later_modal :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: Modal_Scroll_App
	surf := sdl.CreateSurface(260, 180, .RGBA32)
	if !testing.expect(t, surf != nil) { return }
	defer sdl.DestroySurface(surf)
	ren := sdl.CreateSoftwareRenderer(surf)
	if !testing.expect(t, ren != nil) { return }
	defer sdl.DestroyRenderer(ren)

	gfx := [3]Graphic{
		{id = 1, fill = {248, 250, 252, 255}},
		{id = 60, fill = SCRIM_FILL},
		{id = 70, fill = PANEL_FILL},
	}
	pal := dagda.Palette{
		scrollbar_track        = dagda.Color{0, 0, 0, 0},
		scrollbar_thumb        = THUMB_FILL,
		scrollbar_thumb_active = THUMB_FILL,
	}
	h: Host
	h.renderer = ren
	h.viewport = {260, 180}
	h.appearance.current.scrollbar_style = .Always
	h.app = {
		user_data = &a,
		canvas    = modal_scroll_build,
		graphics  = gfx[:],
		palette   = &pal,
	}
	defer {
		scroll_destroy(&h.scroll)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}

	// No dialog: the list's thumb paints and takes a press.
	testing.expect(t, modal_scroll_sync(&h, &a))
	testing.expect(t, host_render(&h))
	testing.expect_value(t, modal_scroll_pixel(surf, 233, 30), THUMB_FILL)
	testing.expect(t, modal_scroll_press(&h, 233, 30), "the uncovered thumb takes a press")

	// Dialog open: the scrim covers the list's thumb, the dialog's own list
	// keeps its thumb.
	a.modal = true
	testing.expect(t, modal_scroll_sync(&h, &a))
	testing.expect(t, host_render(&h))
	testing.expect_value(t, modal_scroll_pixel(surf, 233, 30), SCRIM_FILL)
	testing.expect_value(t, modal_scroll_pixel(surf, 123, 60), THUMB_FILL)

	testing.expect(t, !modal_scroll_press(&h, 233, 30), "a thumb under the scrim takes no press")
	testing.expect(t, !h.scroll.dragging)
	testing.expect(t, modal_scroll_press(&h, 123, 60), "the dialog's own thumb takes a press")
}

@(test)
test_scroll_overlay_bars_do_not_hover_through_modal :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: Modal_Scroll_App
	a.modal = true
	surf := sdl.CreateSurface(260, 180, .RGBA32)
	if !testing.expect(t, surf != nil) { return }
	defer sdl.DestroySurface(surf)
	ren := sdl.CreateSoftwareRenderer(surf)
	if !testing.expect(t, ren != nil) { return }
	defer sdl.DestroyRenderer(ren)

	gfx := [3]Graphic{
		{id = 1, fill = {248, 250, 252, 255}},
		{id = 60, fill = SCRIM_FILL},
		{id = 70, fill = PANEL_FILL},
	}
	pal := dagda.Palette{
		scrollbar_track        = dagda.Color{0, 0, 0, 0},
		scrollbar_thumb        = THUMB_FILL,
		scrollbar_thumb_active = THUMB_FILL,
	}
	h: Host
	h.renderer = ren
	h.viewport = {260, 180}
	h.appearance.current.scrollbar_style = .Overlay
	h.scroll.physics_enabled = true
	h.clock.driven = true
	h.app = {
		user_data = &a,
		canvas    = modal_scroll_build,
		graphics  = gfx[:],
		palette   = &pal,
	}
	defer {
		scroll_destroy(&h.scroll)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}
	testing.expect(t, modal_scroll_sync(&h, &a))

	// Both overlay bars fully shown.
	outer := scroll_ensure_entry(&h.scroll, OUTER_ID)
	outer.overlay.alpha = 1
	outer.overlay.hold_ms = 10000
	inner := scroll_ensure_entry(&h.scroll, INNER_ID)
	inner.overlay.alpha = 1
	inner.overlay.hold_ms = 10000
	testing.expect(t, host_render(&h))
	testing.expect_value(t, modal_scroll_pixel(surf, 234, 30), SCRIM_FILL)
	testing.expect_value(t, modal_scroll_pixel(surf, 124, 60), THUMB_FILL)

	// Hovering the covered edge does not wake or expand the list's bar.
	mev: sdl.Event
	mev.type = .MOUSE_MOTION
	mev.motion.x = 234
	mev.motion.y = 80
	_, _ = scroll_handle_mouse(&h, &mev)
	outer = scroll_find_entry(&h.scroll, OUTER_ID)
	testing.expect(t, outer != nil && !outer.overlay.hovered, "a bar under the scrim is not hovered")

	// Hovering the dialog's list edge does.
	mev.motion.x = 125
	mev.motion.y = 80
	_, _ = scroll_handle_mouse(&h, &mev)
	inner = scroll_find_entry(&h.scroll, INNER_ID)
	testing.expect(t, inner != nil && inner.overlay.hovered, "the dialog's own bar is hovered")

	testing.expect(t, !modal_scroll_press(&h, 234, 80), "a bar under the scrim takes no press")
	testing.expect(t, modal_scroll_press(&h, 125, 80), "the dialog's own bar takes a press")
}
