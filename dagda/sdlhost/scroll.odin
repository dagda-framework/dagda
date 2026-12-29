package sdlhost

import "core:c"
import "core:encoding/json"
import "core:math"
import "core:os"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// Scroll containers and virtualized lists in sdlhost (issue #154).
//
// The host owns each container's scroll offset across rebuilds, clamps it to
// [0, max_offset], shifts declared child elements from content coordinates into
// canvas/window coordinates, clips painting and hit-testing to the container
// viewport, draws scrollbars, handles wheel/trackpad/keyboard/scrollbar input,
// scrolls focused elements into view, and exposes driver ops:
//   - {"op":"scroll"} / {"op":"scroll","id":<cid>}           (.Read / .Inspect)
//   - {"op":"scroll-set","id":<cid>,"x":<f>,"y":<f>}         (.Mutate / .Invoke)
//   - {"op":"scroll-into-view","id":<el_id>}                 (.Mutate / .Invoke)
//   - {"op":"scroll-into-view","container":<cid>,"row":<i>}  (.Mutate / .Invoke)

SCROLL_WHEEL_STEP            :: f32(48)
SCROLL_LINE_STEP             :: f32(32)
SCROLLBAR_THICKNESS          :: f32(10)
SCROLLBAR_MARGIN             :: f32(2)
SCROLLBAR_MIN_THUMB          :: f32(24)
SCROLLBAR_CLASSIC_PAINT      :: f32(6) // painted width of a classic thumb
SCROLLBAR_OVERLAY_THIN       :: f32(6)
SCROLLBAR_OVERLAY_WIDE       :: f32(9)
SCROLLBAR_OVERLAY_MARGIN     :: f32(3)
SCROLLBAR_OVERLAY_HOVER_ZONE :: f32(18)
SCROLLBAR_OVERLAY_HIT_ZONE   :: f32(14)

@(private = "package")
Scroll_Offset_Entry :: struct {
	id:                      dagda.Object_Id,
	offset:                  dagda.Point,
	offset_y_f64:            f64,
	has_explicit_offset:     bool,

	// Variable-height, bottom-pinning, and prepend-anchoring state (#340).
	// Untouched (zero allocations) for plain fixed-height containers.
	heights:                 dagda.Virtual_Heights,
	vlist_initialized:       bool,
	vlist_variable:          bool,
	vlist_synced_in_builder: bool,
	pinned:                  bool,
	user_scrolled:           bool,
	scroll_delta_y:          f64,
	pending_jump:            bool,
	last_row_count:          int,
	last_estimated:          f32,
	has_first_row_id:        bool,
	first_row_id_prev:       dagda.Object_Id,
	has_last_row_id:         bool,
	last_row_id_prev:        dagda.Object_Id,
	has_anchor:              bool,
	anchor_id:               dagda.Object_Id,
	anchor_row_idx:          int,
	anchor_screen_y:         f64,

	// Momentum scrolling, macOS overscroll, and overlay bar state (#440).
	physics:                 dagda.Scroll_Physics_State,
	last_wheel_ms:           u64,
	has_last_wheel_ms:       bool,
	last_wheel_ts_ns:        u64,
	has_last_wheel_ts:       bool,
	overlay:                 dagda.Scroll_Overlay_State,
	resolved_gen:            u64,
	// The builder read this container's offset in build read_gen
	// (scroll_offset_of and friends), so its content depends on the offset
	// and a scroll must rebuild rather than move the frame.
	read_gen:                u64,
	// The overscroll the frame's children were placed with.
	applied_over:            dagda.Point,
}

// Scroll_Child_Place is where a scroll container's child sits in content
// coordinates, as the builder made it. scroll_move_frame places the child
// again from it, with the same arithmetic as a rebuild.
@(private = "package")
Scroll_Child_Place :: struct {
	index:   int, // in h.frame.elements
	id:      dagda.Object_Id,
	content: dagda.Rect,
}

@(private = "package")
Scroll_State :: struct {
	entries:              [dynamic]Scroll_Offset_Entry,
	resolved:             [dynamic]dagda.Resolved_Scroll_Container, // backs frame.scroll_containers
	child_id_set:         map[dagda.Object_Id]struct{},           // O(1) membership when len(child_ids) > 32
	dragging:             bool,
	drag_id:              dagda.Object_Id,
	drag_horizontal:      bool,
	drag_grab_pos:        f32, // pointer offset from thumb leading edge in logical window coords
	last_focus_id:        dagda.Object_Id,
	has_last_focus:       bool,
	// Scroll physics & platform policy (#440).
	physics_enabled:      bool,
	overscroll_override:  Maybe(bool),
	os_momentum_override: Maybe(bool),
	resolve_gen:          u64,
	// A wheel event moved this container and its rebuild waits until the
	// event loop runs out of wheel events (scroll_flush_deferred_rebuild).
	rebuild_pending:      bool,
	rebuild_pending_id:   dagda.Object_Id,
	// The current build, for Scroll_Offset_Entry.read_gen.
	build_gen:            u64,
	// Children of every resolved container, in content coordinates;
	// child_ranges[i] is resolved[i]'s run in child_places.
	child_places:         [dynamic]Scroll_Child_Place,
	child_ranges:         [dynamic][2]int,
	// The frame was moved without a rebuild since the last one (counted for
	// tests and the check mode).
	moves:                u64,
	// Where each container's bars sit in paint order (#517), parallel to
	// frame.scroll_containers: the index of the last element that belongs to
	// the container (its own element, its children, and nested containers'
	// children). Bars paint right after that element, so anything painted
	// later, such as a modal scrim, covers them. bar_order lists container
	// indices by slot. Cached for one (elements, resolve_gen) pair.
	bar_slots:            [dynamic]int,
	bar_order:            [dynamic]int,
	bar_own:              [dynamic]int, // index of each container's own element, or -1
	bar_slots_elems:      rawptr,
	bar_slots_len:        int,
	bar_slots_gen:        u64,
	bar_slots_ok:         bool,
}

@(private = "package")
scroll_destroy :: proc(s: ^Scroll_State) {
	for &e in s.entries {
		dagda.virtual_heights_destroy(&e.heights)
	}
	delete(s.entries)
	delete(s.resolved)
	delete(s.child_id_set)
	delete(s.child_places)
	delete(s.child_ranges)
	delete(s.bar_slots)
	delete(s.bar_order)
	delete(s.bar_own)
	s^ = {}
}

@(private = "package")
scroll_find_entry :: proc(s: ^Scroll_State, id: dagda.Object_Id) -> ^Scroll_Offset_Entry {
	for &e in s.entries {
		if e.id == id {
			return &e
		}
	}
	return nil
}

@(private = "package")
scroll_ensure_entry :: proc(s: ^Scroll_State, id: dagda.Object_Id) -> ^Scroll_Offset_Entry {
	if e := scroll_find_entry(s, id); e != nil {
		return e
	}
	append(&s.entries, Scroll_Offset_Entry{id = id})
	return &s.entries[len(s.entries) - 1]
}

@(private = "package")
scroll_set_raw_offset :: proc(s: ^Scroll_State, id: dagda.Object_Id, offset: dagda.Point) {
	if e := scroll_find_entry(s, id); e != nil {
		e.offset = offset
		e.offset_y_f64 = f64(offset.y)
		if offset.x != 0 || offset.y != 0 {
			e.has_explicit_offset = true
		}
		return
	}
	append(&s.entries, Scroll_Offset_Entry{
		id                  = id,
		offset              = offset,
		offset_y_f64        = f64(offset.y),
		has_explicit_offset = offset.x != 0 || offset.y != 0,
	})
}

@(private = "package")
scroll_get_raw_offset :: proc(s: ^Scroll_State, id: dagda.Object_Id) -> (dagda.Point, bool) {
	if e := scroll_find_entry(s, id); e != nil {
		return e.offset, true
	}
	return {}, false
}

// scroll_offset_of returns the current host-owned scroll offset (in content /
// canvas coordinates) for container id. Safe to call from App.canvas / App.view
// builders and host callbacks. Returns ({0, 0}, false) when outside a host or
// before the container has been scrolled.
scroll_offset_of :: proc(id: dagda.Object_Id) -> (dagda.Point, bool) {
	h := dispatch_host
	if h == nil {
		return {}, false
	}
	scroll_note_builder_read(h, id)
	return scroll_get_raw_offset(&h.scroll, id)
}

// scroll_note_builder_read records that the builder running now read
// container id's offset, so its content depends on it.
@(private = "package")
scroll_note_builder_read :: proc(h: ^Host, id: dagda.Object_Id) {
	if !dispatch_in_builder {
		return
	}
	e := scroll_ensure_entry(&h.scroll, id)
	e.read_gen = h.scroll.build_gen
}

// scroll_overscroll_of returns the current visual rubber-band overscroll
// displacement (in content / canvas coordinates) for container id, or {0, 0}
// when at rest or on platforms without overscroll. Safe to call from
// App.canvas / App.view builders so synced chrome (such as table headers)
// stays aligned with overscrolled content.
scroll_overscroll_of :: proc(id: dagda.Object_Id) -> dagda.Point {
	h := dispatch_host
	if h == nil {
		return {}
	}
	scroll_note_builder_read(h, id)
	if e := scroll_find_entry(&h.scroll, id); e != nil {
		return {f32(e.physics.x.overscroll), f32(e.physics.y.overscroll)}
	}
	return {}
}

// scroll_visible_rows computes the visible row range for a virtualized list
// using the host's current scroll offset for container_id. Safe to call from
// App.canvas / App.view builders so only visible rows are built.
scroll_visible_rows :: proc(
	container_id: dagda.Object_Id,
	viewport_height: f32,
	row_count: int,
	row_height: f32,
	overscan: int = 1,
) -> dagda.Virtual_Row_Range {
	off, _ := scroll_offset_of(container_id)
	return dagda.virtual_row_range(off.y, viewport_height, row_count, row_height, overscan)
}

// scroll_prepare_offset updates the host-owned scroll offset for container_id
// from inside an App.canvas / App.view builder before scroll_visible_rows and
// before the frame's scroll containers are resolved (for example, aligning a
// newly opened virtualized Select or Combobox popup to its highlighted row on
// its first visible frame). Returns false outside a host builder.
scroll_prepare_offset :: proc(container_id: dagda.Object_Id, offset: dagda.Point) -> bool {
	h := dispatch_host
	if h == nil || !dispatch_in_builder {
		return false
	}
	scroll_set_raw_offset(&h.scroll, container_id, offset)
	scroll_note_builder_read(h, container_id)
	if e := scroll_find_entry(&h.scroll, container_id); e != nil {
		dagda.scroll_physics_cancel(&e.physics)
	}
	return true
}

// scroll_set_offset updates the host-owned scroll offset for container_id from
// a host callback (not permitted inside App.view/canvas builders). Returns true
// if the clamped offset changed.
scroll_set_offset :: proc(container_id: dagda.Object_Id, offset: dagda.Point) -> bool {
	h := dispatch_host
	if h == nil || dispatch_in_builder {
		return false
	}
	return host_scroll_set_offset(h, container_id, offset)
}

// scroll_into_view minimally scrolls container_id so content_rect (in content
// coordinates) is visible inside its viewport. Permitted from host callbacks
// (not inside App.view/canvas builders). Returns true if the offset changed.
scroll_into_view :: proc(container_id: dagda.Object_Id, content_rect: dagda.Rect) -> bool {
	h := dispatch_host
	if h == nil || dispatch_in_builder {
		return false
	}
	return host_scroll_into_view_rect(h, container_id, content_rect)
}

@(private = "package")
scroll_init_env_overrides :: proc(s: ^Scroll_State) {
	if s == nil {
		return
	}
	if v, ok := os.lookup_env("DAGDA_SCROLL_OVERSCROLL", context.allocator); ok {
		defer delete(v)
		if b, bok := appearance_parse_bool(v); bok {
			s.overscroll_override = b
		}
	}
}

@(private = "package")
scroll_physics_config :: proc(h: ^Host) -> dagda.Scroll_Physics_Config {
	overscroll := ODIN_OS == .Darwin
	if ov, ok := h.scroll.overscroll_override.?; ok {
		overscroll = ov
	}
	os_mom := ODIN_OS == .Darwin
	if om, ok := h.scroll.os_momentum_override.?; ok {
		os_mom = om
	}
	return {
		overscroll_enabled   = overscroll,
		os_supplies_momentum = os_mom,
		reduced_motion       = host_reduced_motion(h),
	}
}

@(private = "package")
scroll_clear_overlay_state :: proc(h: ^Host) {
	if h == nil {
		return
	}
	for &e in h.scroll.entries {
		e.overlay = {}
	}
}

@(private = "file")
scroll_cancel_active_motion :: proc(p: ^dagda.Scroll_Physics_State) {
	cancel_axis :: proc(a: ^dagda.Scroll_Axis_Physics) {
		a.wheel_anim_active = false
		a.tracking_active = false
		a.tracking_idle_ms = 0
		a.tracking_samples = 0
		a.tracked_vel = 0
		a.last_sample_delta = 0
		a.pending_same_ms_delta = 0
		a.momentum_active = false
		a.momentum_vel = 0
		if math.abs(a.overscroll) > 1e-4 && !a.spring_active {
			a.spring_active = true
		}
	}
	cancel_axis(&p.x)
	cancel_axis(&p.y)
}

@(private = "package")
scroll_has_active_motion :: proc(h: ^Host) -> bool {
	if h == nil || len(h.frame.scroll_containers) == 0 || len(h.scroll.entries) == 0 {
		return false
	}
	overlay_mode := h.appearance.current.scrollbar_style == .Overlay
	for sc in h.frame.scroll_containers {
		e := scroll_find_entry(&h.scroll, sc.id)
		if e == nil {
			continue
		}
		if h.scroll.physics_enabled && dagda.scroll_physics_has_active(e.physics) {
			return true
		}
		if overlay_mode && dagda.scroll_overlay_has_active(e.overlay) {
			return true
		}
	}
	return false
}

// scroll_has_active_frame_animation reports whether any active scroll container
// currently requires per-frame (16 ms) stepping: active scroll physics, overlay
// fade-in/fade-out, or overlay hover expansion. Static overlay hold returns
// false so waking during a hold does not feed stale sleep dt into newly started
// wheel eases or transitions (#440).
@(private = "package")
scroll_has_active_frame_animation :: proc(h: ^Host) -> bool {
	if h == nil || len(h.frame.scroll_containers) == 0 || len(h.scroll.entries) == 0 {
		return false
	}
	overlay_mode := h.appearance.current.scrollbar_style == .Overlay
	for sc in h.frame.scroll_containers {
		e := scroll_find_entry(&h.scroll, sc.id)
		if e == nil {
			continue
		}
		if h.scroll.physics_enabled && dagda.scroll_physics_has_active(e.physics) {
			return true
		}
		if overlay_mode && dagda.scroll_overlay_has_active(e.overlay) {
			target_exp: f32 = (e.overlay.hovered || e.overlay.dragging) ? 1 : 0
			if e.overlay.fading_in ||
			   math.abs(e.overlay.hover_expand - target_exp) > 0.001 ||
			   (!e.overlay.hovered && !e.overlay.dragging && e.overlay.hold_ms <= 0 && e.overlay.alpha > 0) {
				return true
			}
		}
	}
	return false
}

// scroll_wait_ms bounds the event-loop WaitEventTimeout duration for active
// scroll physics and overlay scroll bars. Active physics and overlay fade/hover
// transitions pace at 16 ms; static overlay hold waits only until hold expiry.
@(private = "package")
scroll_wait_ms :: proc(h: ^Host, wait_ms: c.int) -> c.int {
	if h == nil || h.clock.driven || len(h.frame.scroll_containers) == 0 || len(h.scroll.entries) == 0 {
		return wait_ms
	}
	if scroll_has_active_frame_animation(h) {
		return min(wait_ms, 16)
	}
	out := wait_ms
	if h.appearance.current.scrollbar_style == .Overlay {
		for sc in h.frame.scroll_containers {
			e := scroll_find_entry(&h.scroll, sc.id)
			if e == nil {
				continue
			}
			if !e.overlay.hovered && !e.overlay.dragging && e.overlay.hold_ms > 0 {
				rem := c.int(math.ceil(e.overlay.hold_ms))
				if rem < 1 { rem = 1 }
				if rem < out { out = rem }
			}
		}
	}
	return out
}

@(private = "package")
scroll_apply_reduced_motion :: proc(h: ^Host) {
	if h == nil || len(h.scroll.entries) == 0 {
		return
	}
	cfg := scroll_physics_config(h)
	cfg.reduced_motion = true
	need_rebuild := false
	for sc in h.frame.scroll_containers {
		e := scroll_find_entry(&h.scroll, sc.id)
		if e == nil {
			continue
		}
		vp_w := f64(sc.viewport_canvas.width)
		vp_h := f64(sc.viewport_canvas.height)
		max_y := f64(sc.max_offset.y)
		cur_y := e.vlist_initialized ? e.offset_y_f64 : f64(e.offset.y)
		if e.vlist_variable && e.vlist_initialized {
			max_y = max(dagda.virtual_heights_total(&e.heights) - vp_h, 0)
		}
		nx, cx, ox := dagda.scroll_axis_step(&e.physics.x, f64(e.offset.x), f64(sc.max_offset.x), vp_w, 0, cfg)
		ny, cy, oy := dagda.scroll_axis_step(&e.physics.y, cur_y, max_y, vp_h, 0, cfg)
		if cx || cy {
			_ = host_scroll_set_offset_f64(h, sc.id, f32(nx), ny, keep_physics = true)
			need_rebuild = true
		} else if ox || oy {
			need_rebuild = true
		}
		if e.overlay.fading_in {
			e.overlay.alpha = 1
			e.overlay.fading_in = false
			h.needs_redraw = true
		} else if !e.overlay.hovered && !e.overlay.dragging && e.overlay.hold_ms == 0 && e.overlay.alpha > 0 {
			e.overlay.alpha = 0
			h.needs_redraw = true
		}
		e.overlay.hover_expand = (e.overlay.hovered || e.overlay.dragging) ? 1 : 0
	}
	if need_rebuild {
		_ = host_rebuild_frame(h)
		h.needs_redraw = true
	}
}

@(private = "package")
scroll_tick :: proc(h: ^Host, dt_ms: f32) -> (changed: bool, rebuild_ok: bool) {
	if h == nil || dt_ms <= 0 || len(h.scroll.entries) == 0 {
		return false, true
	}
	cfg := scroll_physics_config(h)
	overlay_mode := h.appearance.current.scrollbar_style == .Overlay
	need_rebuild := false
	need_redraw := false

	for sc in h.frame.scroll_containers {
		e := scroll_find_entry(&h.scroll, sc.id)
		if e == nil {
			continue
		}
		if h.scroll.physics_enabled && dagda.scroll_physics_has_active(e.physics) {
			vp_w := f64(sc.viewport_canvas.width)
			vp_h := f64(sc.viewport_canvas.height)
			max_y := f64(sc.max_offset.y)
			cur_y := e.vlist_initialized ? e.offset_y_f64 : f64(e.offset.y)
			if e.vlist_variable && e.vlist_initialized {
				max_y = max(dagda.virtual_heights_total(&e.heights) - vp_h, 0)
			}
			nx, cx, ox := dagda.scroll_axis_step(&e.physics.x, f64(e.offset.x), f64(sc.max_offset.x), vp_w, dt_ms, cfg)
			ny, cy, oy := dagda.scroll_axis_step(&e.physics.y, cur_y, max_y, vp_h, dt_ms, cfg)
			if cx || cy {
				_ = host_scroll_set_offset_f64(h, sc.id, f32(nx), ny, keep_physics = true)
				need_rebuild = true
			} else if ox || oy {
				need_rebuild = true
				if overlay_mode {
					dagda.scroll_overlay_wake(&e.overlay, cfg.reduced_motion)
				}
			}
		}
		if overlay_mode && dagda.scroll_overlay_has_active(e.overlay) {
			if dagda.scroll_overlay_step(&e.overlay, dt_ms, cfg.reduced_motion) {
				need_redraw = true
			}
		}
	}

	if need_rebuild {
		if !host_scroll_refresh(h) {
			return false, false
		}
		h.needs_redraw = true
		return true, true
	}
	if need_redraw {
		h.needs_redraw = true
		return true, true
	}
	return false, true
}

@(private = "package")
host_scroll_set_offset :: proc(h: ^Host, container_id: dagda.Object_Id, offset: dagda.Point) -> bool {
	return host_scroll_set_offset_f64(h, container_id, offset.x, f64(offset.y))
}

@(private = "package")
host_scroll_set_offset_f64 :: proc(h: ^Host, container_id: dagda.Object_Id, x: f32, y_f64: f64, keep_physics := false) -> bool {
	sc, ok := dagda.scroll_container_of(h.frame, container_id)
	if !ok {
		return false
	}
	e := scroll_ensure_entry(&h.scroll, container_id)
	had_overscroll := false
	if !keep_physics {
		had_overscroll = e.physics.x.overscroll != 0 || e.physics.y.overscroll != 0
		dagda.scroll_physics_cancel(&e.physics)
	}
	prev_x := e.offset.x
	prev_y := e.vlist_initialized ? e.offset_y_f64 : f64(e.offset.y)

	vp_size := dagda.Size{sc.viewport_canvas.width, sc.viewport_canvas.height}
	mx := dagda.scroll_max_offset(sc.content_size, vp_size)
	cx := dagda.scroll_finite(x) ? clamp(x, 0, mx.x) : 0

	max_y_f64 := f64(mx.y)
	if e.vlist_variable && e.vlist_initialized {
		max_y_f64 = max(dagda.virtual_heights_total(&e.heights) - f64(sc.viewport_canvas.height), 0)
	}
	cy := dagda.scroll_finite_f64(y_f64) ? clamp(y_f64, 0, max_y_f64) : 0

	e.offset = {cx, f32(cy)}
	e.offset_y_f64 = cy
	e.has_explicit_offset = true

	if sc.virtual_list.pin_to_bottom {
		e.pinned = cy >= max_y_f64 - SCROLL_PIN_EPSILON
	} else {
		e.pinned = false
	}
	if cy != prev_y {
		e.user_scrolled = true
		e.scroll_delta_y = cy - prev_y
		e.pending_jump = false
	}
	moved := cx != prev_x || cy != prev_y || had_overscroll
	if moved && h.appearance.current.scrollbar_style == .Overlay {
		dagda.scroll_overlay_wake(&e.overlay, host_reduced_motion(h))
	}
	return moved
}

@(private = "package")
host_scroll_into_view_rect :: proc(h: ^Host, container_id: dagda.Object_Id, content_rect: dagda.Rect, align: dagda.Scroll_Align = .Nearest) -> bool {
	sc, ok := dagda.scroll_container_of(h.frame, container_id)
	if !ok {
		return false
	}
	e := scroll_ensure_entry(&h.scroll, container_id)
	prev_x := e.offset.x
	prev_y := e.vlist_initialized ? e.offset_y_f64 : f64(e.offset.y)
	vp_size := dagda.Size{sc.viewport_canvas.width, sc.viewport_canvas.height}
	if align == .Nearest {
		next := dagda.scroll_offset_for_rect({prev_x, f32(prev_y)}, content_rect, vp_size, sc.content_size)
		return host_scroll_set_offset_f64(h, container_id, next.x, f64(next.y))
	}
	next_x := dagda.scroll_offset_for_rect({prev_x, f32(prev_y)}, content_rect, vp_size, sc.content_size).x
	next_y := dagda.scroll_offset_for_span(
		prev_y,
		f64(content_rect.y),
		f64(content_rect.height),
		f64(vp_size.height),
		f64(sc.content_size.height),
		align,
	)
	return host_scroll_set_offset_f64(h, container_id, next_x, next_y)
}

@(private = "file")
rect_intersect_f32 :: proc(a, b: dagda.Rect) -> dagda.Rect {
	x0 := max(a.x, b.x)
	y0 := max(a.y, b.y)
	x1 := min(a.x + a.width, b.x + b.width)
	y1 := min(a.y + a.height, b.y + b.height)
	return {x = x0, y = y0, width = max(x1 - x0, 0), height = max(y1 - y0, 0)}
}

// host_resolve_scroll_containers resolves App.scroll_containers against
// h.frame: clamps host-owned offsets, transforms child elements from content
// coordinates into canvas/window coordinates, and attaches clip rectangles so
// painting, hit-testing, capture/tree, and accessibility all agree.
@(private = "package")
host_resolve_scroll_containers :: proc(h: ^Host) -> bool {
	clear(&h.scroll.resolved)
	clear(&h.scroll.child_places)
	clear(&h.scroll.child_ranges)
	h.frame.scroll_containers = nil
	h.scroll.resolve_gen += 1
	if len(h.app.scroll_containers) == 0 {
		for &e in h.scroll.entries {
			dagda.scroll_physics_cancel(&e.physics)
			e.overlay = {}
			e.has_last_wheel_ms = false
			e.has_last_wheel_ts = false
		}
		return true
	}

	fitted_win := dagda.Rect{0, 0, h.viewport.width, h.viewport.height}
	if h.frame.has_canvas {
		t := h.frame.transform
		fitted_win = {
			x      = t.offset.x,
			y      = t.offset.y,
			width  = t.canvas.width * t.scale,
			height = t.canvas.height * t.scale,
		}
	}

	rsx, rsy := host_render_scale(h)
	render_scale := [2]f32{rsx, rsy}
	outer: for sc in h.app.scroll_containers {
		for seen in h.scroll.resolved {
			if seen.id == sc.id {
				continue outer
			}
		}

		vp_canvas := sc.viewport
		if (vp_canvas.width <= 0 || vp_canvas.height <= 0) {
			if el, found := dagda.find(h.frame, sc.id); found {
				vp_canvas = el.canvas_bounds
			}
		}
		if vp_canvas.width <= 0 || vp_canvas.height <= 0 {
			continue
		}

		vp_size := dagda.Size{vp_canvas.width, vp_canvas.height}
		use_vlist_ext := vlist_uses_extended_state(sc.virtual_list)

		content := sc.content_size
		clamped: dagda.Point
		mx: dagda.Point
		vis_rows: dagda.Virtual_Row_Range
		strict_vis: dagda.Virtual_Row_Range
		is_pinned := false
		has_vis_ids := false
		first_vis_id: dagda.Object_Id
		last_vis_id: dagda.Object_Id

		if use_vlist_ext {
			e := scroll_ensure_entry(&h.scroll, sc.id)
			e.resolved_gen = h.scroll.resolve_gen
			if !e.vlist_synced_in_builder {
				_ = vlist_sync_and_measure(e, sc.virtual_list, f64(vp_canvas.height), 1)
			}
			e.vlist_synced_in_builder = false

			total_f64 := vlist_total_height_f64(e, sc.virtual_list)
			if total_f64 > 0 && (content.height <= 0 || e.vlist_variable) {
				content.height = f32(total_f64)
			}
			if content.width < vp_canvas.width {
				content.width = vp_canvas.width
			}
			if content.height < vp_canvas.height {
				content.height = vp_canvas.height
			}
			max_y_f64 := max(max(total_f64, f64(content.height)) - f64(vp_canvas.height), 0)
			if e.pinned && sc.virtual_list.pin_to_bottom {
				e.offset_y_f64 = max_y_f64
			} else {
				e.offset_y_f64 = clamp(e.offset_y_f64, 0, max_y_f64)
			}
			mx = dagda.scroll_max_offset(content, vp_size)
			clamped_x := dagda.scroll_finite(e.offset.x) ? clamp(e.offset.x, 0, mx.x) : 0
			clamped = {clamped_x, f32(e.offset_y_f64)}
			e.offset = clamped
			is_pinned = e.pinned && sc.virtual_list.pin_to_bottom

			if sc.virtual_list.row_count > 0 {
				vis_rows = vlist_visible_range_entry(e, sc.virtual_list, e.offset_y_f64, f64(vp_canvas.height), 1)
				strict_vis = vlist_visible_range_entry(e, sc.virtual_list, e.offset_y_f64, f64(vp_canvas.height), 0)
				if strict_vis.count > 0 {
					fid, fok := dagda.virtual_row_id_for_index(sc.virtual_list, strict_vis.first)
					lid, lok := dagda.virtual_row_id_for_index(sc.virtual_list, strict_vis.first + strict_vis.count - 1)
					if fok && lok {
						first_vis_id = fid
						last_vis_id = lid
						has_vis_ids = true
					}
				}
			}
		} else {
			if sc.virtual_list.row_count > 0 && sc.virtual_list.row_height > 0 && content.height <= 0 {
				content.height = f32(sc.virtual_list.row_count) * sc.virtual_list.row_height
			}
			if content.width < vp_canvas.width {
				content.width = vp_canvas.width
			}
			if content.height < vp_canvas.height {
				content.height = vp_canvas.height
			}

			raw_off, _ := scroll_get_raw_offset(&h.scroll, sc.id)
			clamped = dagda.scroll_clamp_offset(raw_off, content, vp_size)
			scroll_set_raw_offset(&h.scroll, sc.id, clamped)
			if e_mark := scroll_find_entry(&h.scroll, sc.id); e_mark != nil {
				e_mark.resolved_gen = h.scroll.resolve_gen
			}
			mx = dagda.scroll_max_offset(content, vp_size)

			if sc.virtual_list.row_count > 0 && sc.virtual_list.row_height > 0 {
				vis_rows = dagda.virtual_row_range(clamped.y, vp_canvas.height, sc.virtual_list.row_count, sc.virtual_list.row_height, 1)
				strict_vis = dagda.virtual_row_range(clamped.y, vp_canvas.height, sc.virtual_list.row_count, sc.virtual_list.row_height, 0)
				if strict_vis.count > 0 {
					fid, fok := dagda.virtual_row_id_for_index(sc.virtual_list, strict_vis.first)
					lid, lok := dagda.virtual_row_id_for_index(sc.virtual_list, strict_vis.first + strict_vis.count - 1)
					if fok && lok {
						first_vis_id = fid
						last_vis_id = lid
						has_vis_ids = true
					}
				}
			}
		}

		vp_win_base := vp_canvas
		if h.frame.has_canvas {
			vp_win_base = dagda.canvas_rect_to_window(h.frame.transform, vp_canvas)
		}
		vp_win_base = rect_intersect_f32(vp_win_base, fitted_win)

		vp_win_zoom := vp_win_base
		container_zoomed := false
		if h.frame.has_canvas && h.frame.has_zoom {
			vp_win_zoom = rect_intersect_f32(
				dagda.canvas_rect_to_window(h.frame.zoom_transform, vp_canvas),
				h.frame.zoom_clip_window,
			)
			if el_sc, found_sc := dagda.find(h.frame, sc.id); found_sc && el_sc.zoomed {
				container_zoomed = true
			} else if len(sc.child_ids) > 0 {
				for cid in sc.child_ids {
					if el_c, found_c := dagda.find(h.frame, cid); found_c && el_c.zoomed {
						container_zoomed = true
						break
					}
				}
			}
		}
		vp_win := container_zoomed ? vp_win_zoom : vp_win_base

		role := len(sc.role) > 0 ? sc.role : "scroll"
		prev_len := len(h.scroll.resolved)
		_, aerr := append(&h.scroll.resolved, dagda.Resolved_Scroll_Container{
			id                   = sc.id,
			role                 = role,
			viewport_canvas      = vp_canvas,
			viewport_window      = vp_win,
			content_size         = content,
			offset               = clamped,
			max_offset           = mx,
			virtual_list         = sc.virtual_list,
			visible_rows         = vis_rows,
			pinned               = is_pinned,
			first_visible_row_id = first_vis_id,
			last_visible_row_id  = last_vis_id,
			has_visible_row_ids  = has_vis_ids,
			wheel_target         = sc.wheel_target,
		})
		if aerr != nil || len(h.scroll.resolved) != prev_len + 1 {
			clear(&h.scroll.resolved)
			h.frame.scroll_containers = nil
			return false
		}
		places_start := len(h.scroll.child_places)
		over: dagda.Point
		if e_sc := scroll_find_entry(&h.scroll, sc.id); e_sc != nil {
			over = {f32(e_sc.physics.x.overscroll), f32(e_sc.physics.y.overscroll)}
			e_sc.applied_over = over
		}
		clip_base := (vp_win_base)

		// Transform every child element from content coordinates to canvas &
		// window coordinates and attach the container's clip rectangle.
		min_vis_y: f32 = 0
		max_vis_y: f32 = 0
		found_vis_child := false
		vis_child_first: dagda.Object_Id
		vis_child_last: dagda.Object_Id
		if len(sc.child_ids) > 0 {
			use_child_set := len(sc.child_ids) > HOST_TABLE_LINEAR_THRESHOLD
			if use_child_set {
				clear(&h.scroll.child_id_set)
				reserve(&h.scroll.child_id_set, len(sc.child_ids))
				for cid in sc.child_ids {
					h.scroll.child_id_set[cid] = {}
				}
			}
			for &el, el_index in h.frame.elements {
				if el.window_overlay {
					continue
				}
				is_child := false
				if use_child_set {
					_, is_child = h.scroll.child_id_set[el.info.id]
				} else {
					for cid in sc.child_ids {
						if el.info.id == cid {
							is_child = true
							break
						}
					}
				}
				if !is_child {
					continue
				}
				cb := el.canvas_bounds
				append(&h.scroll.child_places, Scroll_Child_Place{index = el_index, id = el.info.id, content = cb})
				scroll_place_child(h, &el, cb, vp_canvas, clamped, over, render_scale)
				el.has_clip = true
				el.clip_window = (el.zoomed && h.frame.has_zoom) ? vp_win_zoom : clip_base
				el.scroll_container_id = sc.id
				shifted := el.canvas_bounds

				// Fallback visible row IDs for virtual lists that omit row_id_of/has_row_ids.
				if !has_vis_ids && sc.virtual_list.row_count > 0 {
					if shifted.y + shifted.height > vp_canvas.y && shifted.y < vp_canvas.y + vp_canvas.height {
						if !found_vis_child {
							found_vis_child = true
							min_vis_y = shifted.y
							max_vis_y = shifted.y
							vis_child_first = el.info.id
							vis_child_last = el.info.id
						} else {
							if shifted.y < min_vis_y {
								min_vis_y = shifted.y
								vis_child_first = el.info.id
							}
							if shifted.y >= max_vis_y {
								max_vis_y = shifted.y
								vis_child_last = el.info.id
							}
						}
					}
				}
			}
		}
		append(&h.scroll.child_ranges, [2]int{places_start, len(h.scroll.child_places)})
		if !has_vis_ids && found_vis_child {
			res := &h.scroll.resolved[len(h.scroll.resolved) - 1]
			res.first_visible_row_id = vis_child_first
			res.last_visible_row_id = vis_child_last
			res.has_visible_row_ids = true
		}
	}

	h.frame.scroll_containers = h.scroll.resolved[:]
	// Stop motion and overlay animations for any container no longer present
	// in this frame (e.g. closed popup or switched tab), while preserving its
	// stored scroll offset in case it returns.
	for &e in h.scroll.entries {
		if e.resolved_gen != h.scroll.resolve_gen {
			dagda.scroll_physics_cancel(&e.physics)
			e.overlay = {}
			e.has_last_wheel_ms = false
			e.has_last_wheel_ts = false
		}
	}
	return true
}

// scroll_place_child places a scroll container's child from its content
// rect: inside viewport vp_canvas, scrolled by offset plus overscroll over.
// A rebuild and scroll_move_frame both place children with it, so a moved
// frame matches a rebuilt one exactly.
//
// The scroll is rounded to whole output pixels (render_scale is output
// pixels per window point): content moves by whole pixels, so its edges and
// text stay where the pixel grid puts them, and the shape, shadow and
// gradient rasters cached for a child's sub-pixel position are reused
// instead of drawn again on every frame of a trackpad scroll (#506).
@(private = "package")
scroll_place_child :: proc(h: ^Host, el: ^dagda.Resolved_Element, content: dagda.Rect, vp_canvas: dagda.Rect, offset, over: dagda.Point, render_scale: [2]f32) {
	shift := scroll_snap_shift(h, el.zoomed, {offset.x + over.x, offset.y + over.y}, render_scale)
	shifted := dagda.Rect{
		x      = vp_canvas.x + content.x - shift.x,
		y      = vp_canvas.y + content.y - shift.y,
		width  = content.width,
		height = content.height,
	}
	el.canvas_bounds = shifted
	if h.frame.has_canvas {
		t := el.zoomed && h.frame.has_zoom ? h.frame.zoom_transform : h.frame.transform
		el.bounds = dagda.canvas_rect_to_window(t, shifted)
	} else {
		el.bounds = shifted
	}
}

// scroll_snap_shift rounds a scroll shift in canvas units to whole output
// pixels: render_scale times the canvas transform's scale. Zoomed elements
// keep the exact shift.
@(private = "package")
scroll_snap_shift :: proc(h: ^Host, zoomed: bool, shift: dagda.Point, render_scale: [2]f32) -> dagda.Point {
	if zoomed && h.frame.has_zoom {
		return shift
	}
	k := h.frame.has_canvas ? h.frame.transform.scale : 1
	kx, ky := k * render_scale.x, k * render_scale.y
	if !(kx > 0) || !(ky > 0) || math.is_inf(kx) || math.is_inf(ky) {
		return shift
	}
	return {math.round(shift.x * kx) / kx, math.round(shift.y * ky) / ky}
}

// scroll_vbar_rects computes the vertical scrollbar track and thumb rectangles
// in logical window coordinates. Returns ok=false when no vertical scrolling is
// needed.
@(private = "package")
scroll_vbar_rects :: proc(sc: dagda.Resolved_Scroll_Container) -> (track: dagda.Rect, thumb: dagda.Rect, ok: bool) {
	if sc.max_offset.y <= 0 || sc.viewport_window.width <= SCROLLBAR_THICKNESS + 2 || sc.viewport_window.height <= 4 {
		return {}, {}, false
	}
	vp := sc.viewport_window
	has_hbar := sc.max_offset.x > 0
	bottom_pad := has_hbar ? (SCROLLBAR_THICKNESS + SCROLLBAR_MARGIN * 2) : SCROLLBAR_MARGIN
	track = {
		x      = vp.x + vp.width - SCROLLBAR_THICKNESS - SCROLLBAR_MARGIN,
		y      = vp.y + SCROLLBAR_MARGIN,
		width  = SCROLLBAR_THICKNESS,
		height = max(vp.height - SCROLLBAR_MARGIN - bottom_pad, 1),
	}
	ratio := clamp(sc.viewport_canvas.height / max(sc.content_size.height, 1), 0, 1)
	thumb_h := clamp(track.height * ratio, min(SCROLLBAR_MIN_THUMB, track.height), track.height)
	travel := max(track.height - thumb_h, 0)
	t := sc.max_offset.y > 0 ? clamp(sc.offset.y / sc.max_offset.y, 0, 1) : 0
	thumb = {
		x      = track.x + 1,
		y      = track.y + travel * t,
		width  = max(track.width - 2, 1),
		height = thumb_h,
	}
	return track, thumb, true
}

// scroll_hbar_rects computes the horizontal scrollbar track and thumb rectangles
// in logical window coordinates.
@(private = "package")
scroll_hbar_rects :: proc(sc: dagda.Resolved_Scroll_Container) -> (track: dagda.Rect, thumb: dagda.Rect, ok: bool) {
	if sc.max_offset.x <= 0 || sc.viewport_window.height <= SCROLLBAR_THICKNESS + 2 || sc.viewport_window.width <= 4 {
		return {}, {}, false
	}
	vp := sc.viewport_window
	has_vbar := sc.max_offset.y > 0
	right_pad := has_vbar ? (SCROLLBAR_THICKNESS + SCROLLBAR_MARGIN * 2) : SCROLLBAR_MARGIN
	track = {
		x      = vp.x + SCROLLBAR_MARGIN,
		y      = vp.y + vp.height - SCROLLBAR_THICKNESS - SCROLLBAR_MARGIN,
		width  = max(vp.width - SCROLLBAR_MARGIN - right_pad, 1),
		height = SCROLLBAR_THICKNESS,
	}
	ratio := clamp(sc.viewport_canvas.width / max(sc.content_size.width, 1), 0, 1)
	thumb_w := clamp(track.width * ratio, min(SCROLLBAR_MIN_THUMB, track.width), track.width)
	travel := max(track.width - thumb_w, 0)
	t := sc.max_offset.x > 0 ? clamp(sc.offset.x / sc.max_offset.x, 0, 1) : 0
	thumb = {
		x      = track.x + travel * t,
		y      = track.y + 1,
		width  = thumb_w,
		height = max(track.height - 2, 1),
	}
	return track, thumb, true
}

@(private = "file")
scroll_scale_alpha :: proc(c: sdl.Color, factor: f32) -> dagda.Color {
	a := clamp(int(math.round(f32(c.a) * clamp(factor, 0, 1))), 0, 255)
	return {c.r, c.g, c.b, u8(a)}
}

@(private = "package")
scroll_overlay_vbar_rects :: proc(sc: dagda.Resolved_Scroll_Container, expand: f32, overscroll: f32) -> (track: dagda.Rect, thumb: dagda.Rect, ok: bool) {
	if sc.max_offset.y <= 0 || sc.viewport_window.width <= SCROLLBAR_OVERLAY_WIDE + 4 || sc.viewport_window.height <= 8 {
		return {}, {}, false
	}
	vp := sc.viewport_window
	has_hbar := sc.max_offset.x > 0
	thick := SCROLLBAR_OVERLAY_THIN + (SCROLLBAR_OVERLAY_WIDE - SCROLLBAR_OVERLAY_THIN) * clamp(expand, 0, 1)
	margin := SCROLLBAR_OVERLAY_MARGIN
	bottom_pad := has_hbar ? (SCROLLBAR_OVERLAY_WIDE + margin * 2) : margin
	track = {
		x      = vp.x + vp.width - thick - margin,
		y      = vp.y + margin,
		width  = thick,
		height = max(vp.height - margin - bottom_pad, 1),
	}
	ratio := clamp(sc.viewport_canvas.height / max(sc.content_size.height, 1), 0, 1)
	thumb_h := clamp(track.height * ratio, min(SCROLLBAR_MIN_THUMB, track.height), track.height)
	if overscroll != 0 && sc.viewport_canvas.height > 0 {
		squeeze := 1.0 + math.abs(overscroll) / sc.viewport_canvas.height * 2.0
		thumb_h = max(thumb_h / squeeze, min(f32(16), track.height))
	}
	travel := max(track.height - thumb_h, 0)
	t := sc.max_offset.y > 0 ? clamp(sc.offset.y / sc.max_offset.y, 0, 1) : 0
	if overscroll < 0 {
		t = 0
	} else if overscroll > 0 {
		t = 1
	}
	thumb = {
		x      = track.x,
		y      = track.y + travel * t,
		width  = thick,
		height = thumb_h,
	}
	return track, thumb, true
}

@(private = "package")
scroll_overlay_hbar_rects :: proc(sc: dagda.Resolved_Scroll_Container, expand: f32, overscroll: f32) -> (track: dagda.Rect, thumb: dagda.Rect, ok: bool) {
	if sc.max_offset.x <= 0 || sc.viewport_window.height <= SCROLLBAR_OVERLAY_WIDE + 4 || sc.viewport_window.width <= 8 {
		return {}, {}, false
	}
	vp := sc.viewport_window
	has_vbar := sc.max_offset.y > 0
	thick := SCROLLBAR_OVERLAY_THIN + (SCROLLBAR_OVERLAY_WIDE - SCROLLBAR_OVERLAY_THIN) * clamp(expand, 0, 1)
	margin := SCROLLBAR_OVERLAY_MARGIN
	right_pad := has_vbar ? (SCROLLBAR_OVERLAY_WIDE + margin * 2) : margin
	track = {
		x      = vp.x + margin,
		y      = vp.y + vp.height - thick - margin,
		width  = max(vp.width - margin - right_pad, 1),
		height = thick,
	}
	ratio := clamp(sc.viewport_canvas.width / max(sc.content_size.width, 1), 0, 1)
	thumb_w := clamp(track.width * ratio, min(SCROLLBAR_MIN_THUMB, track.width), track.width)
	if overscroll != 0 && sc.viewport_canvas.width > 0 {
		squeeze := 1.0 + math.abs(overscroll) / sc.viewport_canvas.width * 2.0
		thumb_w = max(thumb_w / squeeze, min(f32(16), track.width))
	}
	travel := max(track.width - thumb_w, 0)
	t := sc.max_offset.x > 0 ? clamp(sc.offset.x / sc.max_offset.x, 0, 1) : 0
	if overscroll < 0 {
		t = 0
	} else if overscroll > 0 {
		t = 1
	}
	thumb = {
		x      = track.x + travel * t,
		y      = track.y,
		width  = thumb_w,
		height = thick,
	}
	return track, thumb, true
}

// scroll_classic_thumb_paint is the painted part of a classic thumb: the
// gutter-wide hit rectangle narrowed to SCROLLBAR_CLASSIC_PAINT, centred.
@(private = "package")
scroll_classic_thumb_paint :: proc(thumb: dagda.Rect, vertical: bool) -> dagda.Rect {
	if vertical {
		w := min(thumb.width, SCROLLBAR_CLASSIC_PAINT)
		return {thumb.x + (thumb.width - w) * 0.5, thumb.y, w, thumb.height}
	}
	hgt := min(thumb.height, SCROLLBAR_CLASSIC_PAINT)
	return {thumb.x, thumb.y + (thumb.height - hgt) * 0.5, thumb.width, hgt}
}

// scroll_bar_slots returns, for each entry of frame.scroll_containers, the
// index of the element its bars paint after (#517). See Scroll_State.bar_slots.
@(private = "package")
scroll_bar_slots :: proc(h: ^Host) -> []int {
	s := &h.scroll
	scs := h.frame.scroll_containers
	elems := h.frame.elements
	if s.bar_slots_ok && s.bar_slots_elems == raw_data(elems) && s.bar_slots_len == len(elems) &&
	   s.bar_slots_gen == s.resolve_gen && len(s.bar_slots) == len(scs) {
		return s.bar_slots[:]
	}
	resize(&s.bar_slots, len(scs))
	resize(&s.bar_order, len(scs))
	resize(&s.bar_own, len(scs))
	if len(s.bar_slots) != len(scs) || len(s.bar_order) != len(scs) || len(s.bar_own) != len(scs) {
		// Out of memory: paint every bar last, as before #517.
		s.bar_slots_ok = false
		clear(&s.bar_slots)
		clear(&s.bar_order)
		return nil
	}
	own := s.bar_own[:]
	for i in 0 ..< len(scs) {
		s.bar_slots[i] = -1
		own[i] = -1
	}
	index_of :: proc(scs: []dagda.Resolved_Scroll_Container, id: dagda.Object_Id, last: ^int) -> int {
		if last^ >= 0 && last^ < len(scs) && scs[last^].id == id {
			return last^
		}
		for sc, i in scs {
			if sc.id == id {
				last^ = i
				return i
			}
		}
		return -1
	}
	last_hit := -1
	own_hit := -1
	for el, idx in elems {
		if el.has_clip && el.scroll_container_id != 0 {
			if ci := index_of(scs, el.scroll_container_id, &last_hit); ci >= 0 {
				s.bar_slots[ci] = idx
			}
		}
		if ci := index_of(scs, el.info.id, &own_hit); ci >= 0 {
			if own[ci] < 0 {
				own[ci] = idx
			}
			s.bar_slots[ci] = max(s.bar_slots[ci], idx)
		}
	}
	// Nested containers follow their outer container, so a reverse pass
	// carries each inner container's slot out to every enclosing one.
	for i := len(scs) - 1; i >= 0; i -= 1 {
		if own[i] < 0 {
			continue
		}
		el := elems[own[i]]
		if !el.has_clip || el.scroll_container_id == 0 {
			continue
		}
		dummy := -1
		if outer := index_of(scs, el.scroll_container_id, &dummy); outer >= 0 && outer != i {
			s.bar_slots[outer] = max(s.bar_slots[outer], s.bar_slots[i])
		}
	}
	// A container with no element in the frame keeps its bars on top.
	for i in 0 ..< len(scs) {
		if s.bar_slots[i] < 0 {
			s.bar_slots[i] = len(elems) - 1
		}
		s.bar_order[i] = i
	}
	// Stable insertion sort by slot: same-slot bars keep container order.
	for i in 1 ..< len(scs) {
		v := s.bar_order[i]
		j := i - 1
		for j >= 0 && s.bar_slots[s.bar_order[j]] > s.bar_slots[v] {
			s.bar_order[j + 1] = s.bar_order[j]
			j -= 1
		}
		s.bar_order[j + 1] = v
	}
	s.bar_slots_elems = raw_data(elems)
	s.bar_slots_len = len(elems)
	s.bar_slots_gen = s.resolve_gen
	s.bar_slots_ok = true
	return s.bar_slots[:]
}

// scroll_bar_covered reports whether window point p over container index ci's
// bars lands on an element painted after them (#517), such as a modal scrim
// or a dialog panel: there the bars are hidden, so they take no hover or press.
// It uses the frame's hit-test rules (decorations pass through).
@(private = "package")
scroll_bar_covered :: proc(h: ^Host, ci: int, p: dagda.Point) -> bool {
	slots := scroll_bar_slots(h)
	if ci < 0 || ci >= len(slots) {
		return false
	}
	elems := h.frame.elements
	for i := len(elems) - 1; i > slots[ci]; i -= 1 {
		el := elems[i]
		if el.window_overlay {
			if dagda.contains(el.bounds, p) {
				return true
			}
			continue
		}
		if !dagda.is_decoration(el.kind) && dagda.element_hits(h.frame, el, p) {
			return true
		}
	}
	return false
}

// scroll_draw_bars_upto paints, in paint order, the bars of every container
// whose slot is before element index upto and that *cursor (an index into
// bar_order) has not reached yet (#517). Pass max(int) to paint the rest.
@(private = "package")
scroll_draw_bars_upto :: proc(h: ^Host, cursor: ^int, upto: int, scale_x, scale_y: f32, canvas_clip_px: sdl.Rect) {
	n := len(h.frame.scroll_containers)
	if n == 0 || cursor^ >= n {
		return
	}
	slots := scroll_bar_slots(h)
	if len(slots) != n {
		// No slot table: paint every bar after all elements.
		if upto != max(int) {
			return
		}
		scroll_draw_bars_set_clip(h, canvas_clip_px)
		for ci in cursor^ ..< n {
			scroll_draw_container_bars(h, ci, scale_x, scale_y)
		}
		cursor^ = n
		return
	}
	set_clip := false
	for cursor^ < n {
		ci := h.scroll.bar_order[cursor^]
		if slots[ci] >= upto {
			break
		}
		if !set_clip {
			scroll_draw_bars_set_clip(h, canvas_clip_px)
			set_clip = true
		}
		scroll_draw_container_bars(h, ci, scale_x, scale_y)
		cursor^ += 1
	}
}

@(private = "file")
scroll_draw_bars_set_clip :: proc(h: ^Host, canvas_clip_px: sdl.Rect) {
	if h.frame.has_canvas {
		host_set_clip(h, canvas_clip_px)
	} else {
		host_reset_clip(h)
	}
}

@(private = "package")
scroll_draw_container_bars :: proc(h: ^Host, ci: int, scale_x, scale_y: f32) {
	if ci < 0 || ci >= len(h.frame.scroll_containers) {
		return
	}
	chrome := host_chrome(h)
	r := h.renderer
	overlay_mode := h.appearance.current.scrollbar_style == .Overlay
	sc := h.frame.scroll_containers[ci]
	{
		if overlay_mode {
			ov: dagda.Scroll_Overlay_State
			over_x, over_y: f32 = 0, 0
			if e := scroll_find_entry(&h.scroll, sc.id); e != nil {
				ov = e.overlay
				over_x = f32(e.physics.x.overscroll)
				over_y = f32(e.physics.y.overscroll)
			}
			if ov.alpha <= 0.005 {
				return
			}
			if track, thumb, ok := scroll_overlay_vbar_rects(sc, ov.hover_expand, over_y); ok {
				if ov.hover_expand > 0.01 && chrome.scrollbar_track.a != 0 {
					t_px := scale_frect({track.x - 1, track.y, track.width + 2, track.height}, scale_x, scale_y)
					rad := min(t_px.w, t_px.h) * 0.5
					t_col := scroll_scale_alpha(chrome.scrollbar_track, ov.alpha * ov.hover_expand * 0.70)
					field_fill_rounded_rect_clipped(r, t_px, rad, rad, t_col, {inner = t_px})
				}
				is_drag := h.scroll.dragging && h.scroll.drag_id == sc.id && !h.scroll.drag_horizontal
				base_col := is_drag ? chrome.scrollbar_thumb_active : chrome.scrollbar_thumb
				if base_col.a != 0 {
					th_px := scale_frect({thumb.x, thumb.y, thumb.width, thumb.height}, scale_x, scale_y)
					rad := min(th_px.w, th_px.h) * 0.5
					th_col := scroll_scale_alpha(base_col, ov.alpha)
					field_fill_rounded_rect_clipped(r, th_px, rad, rad, th_col, {inner = th_px})
				}
			}
			if track, thumb, ok := scroll_overlay_hbar_rects(sc, ov.hover_expand, over_x); ok {
				if ov.hover_expand > 0.01 && chrome.scrollbar_track.a != 0 {
					t_px := scale_frect({track.x, track.y - 1, track.width, track.height + 2}, scale_x, scale_y)
					rad := min(t_px.w, t_px.h) * 0.5
					t_col := scroll_scale_alpha(chrome.scrollbar_track, ov.alpha * ov.hover_expand * 0.70)
					field_fill_rounded_rect_clipped(r, t_px, rad, rad, t_col, {inner = t_px})
				}
				is_drag := h.scroll.dragging && h.scroll.drag_id == sc.id && h.scroll.drag_horizontal
				base_col := is_drag ? chrome.scrollbar_thumb_active : chrome.scrollbar_thumb
				if base_col.a != 0 {
					th_px := scale_frect({thumb.x, thumb.y, thumb.width, thumb.height}, scale_x, scale_y)
					rad := min(th_px.w, th_px.h) * 0.5
					th_col := scroll_scale_alpha(base_col, ov.alpha)
					field_fill_rounded_rect_clipped(r, th_px, rad, rad, th_col, {inner = th_px})
				}
			}
			return
		}

		if track, thumb, ok := scroll_vbar_rects(sc); ok {
			if chrome.scrollbar_track.a != 0 {
				t_px := scale_frect({track.x, track.y, track.width, track.height}, scale_x, scale_y)
				sdl.SetRenderDrawColor(r, chrome.scrollbar_track.r, chrome.scrollbar_track.g, chrome.scrollbar_track.b, chrome.scrollbar_track.a)
				fill_rect_snapped(r, t_px)
			}
			is_drag := h.scroll.dragging && h.scroll.drag_id == sc.id && !h.scroll.drag_horizontal
			th_col := is_drag ? chrome.scrollbar_thumb_active : chrome.scrollbar_thumb
			if th_col.a != 0 {
				// The thumb's hit area spans the gutter; it paints as a
				// rounded pill inset within it.
				pt := scroll_classic_thumb_paint(thumb, true)
				th_px := scale_frect({pt.x, pt.y, pt.width, pt.height}, scale_x, scale_y)
				rad := min(th_px.w, th_px.h) * 0.5
				field_fill_rounded_rect_clipped(r, th_px, rad, rad, scroll_scale_alpha(th_col, 1), {inner = th_px})
			}
		}
		if track, thumb, ok := scroll_hbar_rects(sc); ok {
			if chrome.scrollbar_track.a != 0 {
				t_px := scale_frect({track.x, track.y, track.width, track.height}, scale_x, scale_y)
				sdl.SetRenderDrawColor(r, chrome.scrollbar_track.r, chrome.scrollbar_track.g, chrome.scrollbar_track.b, chrome.scrollbar_track.a)
				fill_rect_snapped(r, t_px)
			}
			is_drag := h.scroll.dragging && h.scroll.drag_id == sc.id && h.scroll.drag_horizontal
			th_col := is_drag ? chrome.scrollbar_thumb_active : chrome.scrollbar_thumb
			if th_col.a != 0 {
				// The thumb's hit area spans the gutter; it paints as a
				// rounded pill inset within it.
				pt := scroll_classic_thumb_paint(thumb, false)
				th_px := scale_frect({pt.x, pt.y, pt.width, pt.height}, scale_x, scale_y)
				rad := min(th_px.w, th_px.h) * 0.5
				field_fill_rounded_rect_clipped(r, th_px, rad, rad, scroll_scale_alpha(th_col, 1), {inner = th_px})
			}
		}
	}
}

// scroll_handle_wheel handles mouse-wheel and trackpad scrolling over scroll
// containers. Returns true if the event was consumed (and rebuilds if offset
// changed).
@(private = "package")
scroll_handle_wheel :: proc(h: ^Host, ev: ^sdl.Event, defer_rebuild := false) -> (consumed: bool, ok: bool) {
	if len(h.frame.scroll_containers) == 0 || menu_is_open(&h.menu) || control_popup_is_open(h) {
		return false, true
	}
	// Preserve Ctrl/Cmd+wheel for canvas zoom; read event-order and scoped
	// injected modifiers consistently with pointer/wheel dispatch (#259, #283).
	mods := host_pointer_modifiers(h, ev.wheel.which)
	when ODIN_OS == .Darwin {
		if .GUI in mods || .Ctrl in mods { return false, true }
	} else {
		if .Ctrl in mods { return false, true }
	}

	p := dagda.Point{x = ev.wheel.mouse_x, y = ev.wheel.mouse_y}
	target_idx := -1
	for i := len(h.frame.scroll_containers) - 1; i >= 0; i -= 1 {
		cand := h.frame.scroll_containers[i]
		if !dagda.contains(cand.viewport_window, p) {
			continue
		}
		if cand.wheel_target == nil && cand.max_offset.x <= 0 && cand.max_offset.y <= 0 {
			continue
		}
		target_idx = i
		break
	}
	if target_idx < 0 {
		return false, true
	}

	sc := h.frame.scroll_containers[target_idx]
	if wt, has_wt := sc.wheel_target.?; has_wt {
		if redirected, ok_r := dagda.scroll_container_of(h.frame, wt); ok_r {
			sc = redirected
		}
	}
	// A deferred rebuild for another container: build it first, so this
	// event is hit-tested and clamped against the frame that scroll made.
	if h.scroll.rebuild_pending && h.scroll.rebuild_pending_id != sc.id {
		if !scroll_flush_deferred_rebuild(h) {
			return true, false
		}
		return scroll_handle_wheel(h, ev, defer_rebuild)
	}
	dx := ev.wheel.x
	dy := ev.wheel.y
	if ev.wheel.direction == .FLIPPED {
		dx = -dx
		dy = -dy
	}
	if (.Shift in mods) && dx == 0 && dy != 0 {
		dx = -dy
		dy = 0
	}

	// Positive SDL wheel.y scrolls UP (decreasing offset.y); negative scrolls DOWN.
	cur_x := sc.offset.x
	cur_y := f64(sc.offset.y)
	e := scroll_ensure_entry(&h.scroll, sc.id)
	if e.vlist_initialized {
		cur_y = e.offset_y_f64
	}
	if h.scroll.rebuild_pending {
		// The frame still shows the offset before the deferred wheel events;
		// the entry holds where they left it.
		cur_x = e.offset.x
		cur_y = e.vlist_initialized ? e.offset_y_f64 : f64(e.offset.y)
	}
	exact := is_exact_wheel_event(ev.wheel.which) || !h.scroll.physics_enabled || host_reduced_motion(h)
	if exact {
		next_x := cur_x + dx * SCROLL_WHEEL_STEP
		next_y := cur_y - f64(dy) * f64(SCROLL_WHEEL_STEP)
		if host_scroll_set_offset_f64(h, sc.id, next_x, next_y) {
			if !scroll_wheel_rebuild(h, sc.id, defer_rebuild) {
				return true, false
			}
		}
		return true, true
	}

	cfg := scroll_physics_config(h)
	kind := dagda.scroll_classify_wheel(dx, dy, ev.wheel.integer_x, ev.wheel.integer_y)
	dt_since_prev: f32 = 16
	if !h.clock.driven && ev.wheel.timestamp != 0 {
		if e.has_last_wheel_ts && ev.wheel.timestamp >= e.last_wheel_ts_ns {
			diff_ns := min(ev.wheel.timestamp - e.last_wheel_ts_ns, u64(500_000_000))
			dt_since_prev = f32(diff_ns) / 1_000_000.0
		} else if !e.has_last_wheel_ts {
			dt_since_prev = 0
		}
		e.last_wheel_ts_ns = ev.wheel.timestamp
		e.has_last_wheel_ts = true
	} else {
		now_ms := host_clock_now(h)
		if e.has_last_wheel_ms && now_ms >= e.last_wheel_ms {
			dt_since_prev = f32(min(now_ms - e.last_wheel_ms, 500))
		} else if !e.has_last_wheel_ms {
			dt_since_prev = 0
		}
		e.last_wheel_ms = now_ms
		e.has_last_wheel_ms = true
	}

	delta_x := f64(dx) * f64(SCROLL_WHEEL_STEP)
	delta_y := -f64(dy) * f64(SCROLL_WHEEL_STEP)
	max_y := f64(sc.max_offset.y)
	if e.vlist_variable && e.vlist_initialized {
		max_y = max(dagda.virtual_heights_total(&e.heights) - f64(sc.viewport_canvas.height), 0)
	}
	prev_ox, prev_oy := e.physics.x.overscroll, e.physics.y.overscroll
	next_x := f64(cur_x)
	next_y := cur_y
	if delta_x != 0 && (sc.max_offset.x > 0 || prev_ox != 0) {
		next_x = dagda.scroll_axis_apply_delta(&e.physics.x, next_x, f64(sc.max_offset.x), f64(sc.viewport_canvas.width), delta_x, kind, dt_since_prev, cfg)
	}
	if delta_y != 0 && (max_y > 0 || prev_oy != 0) {
		next_y = dagda.scroll_axis_apply_delta(&e.physics.y, next_y, max_y, f64(sc.viewport_canvas.height), delta_y, kind, dt_since_prev, cfg)
	}
	if h.appearance.current.scrollbar_style == .Overlay {
		dagda.scroll_overlay_wake(&e.overlay, cfg.reduced_motion)
	}

	moved := host_scroll_set_offset_f64(h, sc.id, f32(next_x), next_y, keep_physics = true)
	over_changed := math.abs(e.physics.x.overscroll - prev_ox) > 1e-4 || math.abs(e.physics.y.overscroll - prev_oy) > 1e-4
	if moved || over_changed {
		if !scroll_wheel_rebuild(h, sc.id, defer_rebuild) {
			return true, false
		}
		h.needs_redraw = true
	} else {
		h.needs_redraw = true
	}
	return true, true
}

// scroll_wheel_rebuild rebuilds the frame after a wheel event moved
// container id, or, when defer_rebuild is set, leaves the rebuild to
// scroll_flush_deferred_rebuild. A trackpad sends hundreds of small events a
// second; one rebuild per event costs more than the events' interval on a
// large page, and the loop never got to present (#455).
@(private = "file")
scroll_wheel_rebuild :: proc(h: ^Host, id: dagda.Object_Id, defer_rebuild: bool) -> bool {
	if defer_rebuild {
		h.scroll.rebuild_pending = true
		h.scroll.rebuild_pending_id = id
		h.needs_redraw = true
		return true
	}
	return host_scroll_refresh(h)
}

// scroll_flush_deferred_rebuild runs the rebuild that deferred wheel events
// left (scroll_wheel_rebuild). The host calls it before it dispatches any
// other event and when the event loop runs out of events. Returns false only
// if the rebuild failed.
@(private = "package")
scroll_flush_deferred_rebuild :: proc(h: ^Host) -> bool {
	if !h.scroll.rebuild_pending {
		return true
	}
	h.scroll.rebuild_pending = false
	return host_scroll_refresh(h)
}

@(private = "file")
scroll_point_near_overlay_edge :: proc(sc: dagda.Resolved_Scroll_Container, p: dagda.Point, zone: f32) -> (near_v, near_h: bool) {
	vp := sc.viewport_window
	if !dagda.contains(vp, p) {
		return false, false
	}
	if sc.max_offset.y > 0 && p.x >= vp.x + vp.width - zone {
		near_v = true
	}
	if sc.max_offset.x > 0 && p.y >= vp.y + vp.height - zone {
		near_h = true
	}
	return
}

// scroll_handle_mouse handles scrollbar track clicks, thumb dragging, and
// overlay scroll bar edge-hover wake/expand (#440).
@(private = "package")
scroll_handle_mouse :: proc(h: ^Host, ev: ^sdl.Event) -> (consumed: bool, needs_rebuild: bool) {
	if len(h.frame.scroll_containers) == 0 {
		h.scroll.dragging = false
		return false, false
	}
	overlay_mode := h.appearance.current.scrollbar_style == .Overlay
	rm := host_reduced_motion(h)

	#partial switch ev.type {
	case .WINDOW_MOUSE_LEAVE:
		if overlay_mode {
			for sc in h.frame.scroll_containers {
				if e := scroll_find_entry(&h.scroll, sc.id); e != nil {
					is_drag := h.scroll.dragging && h.scroll.drag_id == sc.id
					if dagda.scroll_overlay_set_hover(&e.overlay, false, is_drag, rm) {
						h.needs_redraw = true
					}
				}
			}
		}
		return false, false
	case .MOUSE_BUTTON_DOWN:
		if ev.button.button != sdl.BUTTON_LEFT {
			return false, false
		}
		p := dagda.Point{x = ev.button.x, y = ev.button.y}
		for i := len(h.frame.scroll_containers) - 1; i >= 0; i -= 1 {
			sc := h.frame.scroll_containers[i]
			// Something painted over this container here (a modal scrim,
			// a dialog) hides its bars, so they take no press (#517).
			if dagda.contains(sc.viewport_window, p) && scroll_bar_covered(h, i, p) {
				continue
			}
			if overlay_mode {
				e := scroll_find_entry(&h.scroll, sc.id)
				near_v, near_h := scroll_point_near_overlay_edge(sc, p, SCROLLBAR_OVERLAY_HIT_ZONE)
				if e != nil && e.overlay.alpha > 0.05 {
					if near_v {
						had_over := e.physics.x.overscroll != 0 || e.physics.y.overscroll != 0
						dagda.scroll_physics_cancel(&e.physics)
						if track, thumb, ok := scroll_overlay_vbar_rects(sc, e.overlay.hover_expand, 0); ok {
							hit_thumb := p.y >= thumb.y && p.y <= thumb.y + thumb.height
							_ = dagda.scroll_overlay_set_hover(&e.overlay, true, true, rm)
							h.scroll.dragging = true
							h.scroll.drag_id = sc.id
							h.scroll.drag_horizontal = false
							if hit_thumb {
								h.scroll.drag_grab_pos = p.y - thumb.y
								h.needs_redraw = true
								return true, had_over
							}
							travel := max(track.height - thumb.height, 1)
							t := clamp((p.y - track.y - thumb.height * 0.5) / travel, 0, 1)
							h.scroll.drag_grab_pos = thumb.height * 0.5
							changed := host_scroll_set_offset(h, sc.id, {sc.offset.x, t * sc.max_offset.y})
							h.needs_redraw = true
							return true, changed || had_over
						}
					}
					if near_h {
						had_over := e.physics.x.overscroll != 0 || e.physics.y.overscroll != 0
						dagda.scroll_physics_cancel(&e.physics)
						if track, thumb, ok := scroll_overlay_hbar_rects(sc, e.overlay.hover_expand, 0); ok {
							hit_thumb := p.x >= thumb.x && p.x <= thumb.x + thumb.width
							_ = dagda.scroll_overlay_set_hover(&e.overlay, true, true, rm)
							h.scroll.dragging = true
							h.scroll.drag_id = sc.id
							h.scroll.drag_horizontal = true
							if hit_thumb {
								h.scroll.drag_grab_pos = p.x - thumb.x
								h.needs_redraw = true
								return true, had_over
							}
							travel := max(track.width - thumb.width, 1)
							t := clamp((p.x - track.x - thumb.width * 0.5) / travel, 0, 1)
							h.scroll.drag_grab_pos = thumb.width * 0.5
							changed := host_scroll_set_offset(h, sc.id, {t * sc.max_offset.x, sc.offset.y})
							h.needs_redraw = true
							return true, changed || had_over
						}
					}
				}
				// Inner containers follow outer ones in App.scroll_containers
				// (matching scroll_handle_wheel), so stop at the topmost match.
				if e != nil && dagda.contains(sc.viewport_window, p) {
					scroll_cancel_active_motion(&e.physics)
					break
				}
				continue
			}

			if track, thumb, ok := scroll_vbar_rects(sc); ok && dagda.contains(track, p) {
				had_over := false
				if e := scroll_find_entry(&h.scroll, sc.id); e != nil {
					had_over = e.physics.x.overscroll != 0 || e.physics.y.overscroll != 0
					dagda.scroll_physics_cancel(&e.physics)
				}
				if dagda.contains(thumb, p) {
					h.scroll.dragging = true
					h.scroll.drag_id = sc.id
					h.scroll.drag_horizontal = false
					h.scroll.drag_grab_pos = p.y - thumb.y
					return true, had_over
				}
				// Track click: jump thumb centre to p.y.
				travel := max(track.height - thumb.height, 1)
				t := clamp((p.y - track.y - thumb.height * 0.5) / travel, 0, 1)
				h.scroll.dragging = true
				h.scroll.drag_id = sc.id
				h.scroll.drag_horizontal = false
				h.scroll.drag_grab_pos = thumb.height * 0.5
				changed := host_scroll_set_offset(h, sc.id, {sc.offset.x, t * sc.max_offset.y})
				return true, changed || had_over
			}
			if track, thumb, ok := scroll_hbar_rects(sc); ok && dagda.contains(track, p) {
				had_over := false
				if e := scroll_find_entry(&h.scroll, sc.id); e != nil {
					had_over = e.physics.x.overscroll != 0 || e.physics.y.overscroll != 0
					dagda.scroll_physics_cancel(&e.physics)
				}
				if dagda.contains(thumb, p) {
					h.scroll.dragging = true
					h.scroll.drag_id = sc.id
					h.scroll.drag_horizontal = true
					h.scroll.drag_grab_pos = p.x - thumb.x
					return true, had_over
				}
				travel := max(track.width - thumb.width, 1)
				t := clamp((p.x - track.x - thumb.width * 0.5) / travel, 0, 1)
				h.scroll.dragging = true
				h.scroll.drag_id = sc.id
				h.scroll.drag_horizontal = true
				h.scroll.drag_grab_pos = thumb.width * 0.5
				changed := host_scroll_set_offset(h, sc.id, {t * sc.max_offset.x, sc.offset.y})
				return true, changed || had_over
			}
			if dagda.contains(sc.viewport_window, p) {
				if e := scroll_find_entry(&h.scroll, sc.id); e != nil {
					scroll_cancel_active_motion(&e.physics)
				}
				break
			}
		}
	case .MOUSE_MOTION:
		p := dagda.Point{x = ev.motion.x, y = ev.motion.y}
		if overlay_mode {
			for sc, i in h.frame.scroll_containers {
				near_v, near_h := scroll_point_near_overlay_edge(sc, p, SCROLLBAR_OVERLAY_HOVER_ZONE)
				if (near_v || near_h) && scroll_bar_covered(h, i, p) {
					near_v, near_h = false, false
				}
				is_drag := h.scroll.dragging && h.scroll.drag_id == sc.id
				if near_v || near_h || is_drag {
					e := scroll_ensure_entry(&h.scroll, sc.id)
					if dagda.scroll_overlay_set_hover(&e.overlay, near_v || near_h, is_drag, rm) {
						h.needs_redraw = true
					}
				} else if e := scroll_find_entry(&h.scroll, sc.id); e != nil {
					if dagda.scroll_overlay_set_hover(&e.overlay, false, false, rm) {
						h.needs_redraw = true
					}
				}
			}
		}
		if !h.scroll.dragging {
			return false, false
		}
		sc, ok := dagda.scroll_container_of(h.frame, h.scroll.drag_id)
		if !ok {
			h.scroll.dragging = false
			return true, false
		}
		if !h.scroll.drag_horizontal {
			track, thumb: dagda.Rect
			vok: bool
			if overlay_mode {
				track, thumb, vok = scroll_overlay_vbar_rects(sc, 1, 0)
			} else {
				track, thumb, vok = scroll_vbar_rects(sc)
			}
			if vok {
				travel := max(track.height - thumb.height, 1)
				t := clamp((ev.motion.y - h.scroll.drag_grab_pos - track.y) / travel, 0, 1)
				changed := host_scroll_set_offset(h, sc.id, {sc.offset.x, t * sc.max_offset.y})
				return true, changed
			}
		} else {
			track, thumb: dagda.Rect
			hok: bool
			if overlay_mode {
				track, thumb, hok = scroll_overlay_hbar_rects(sc, 1, 0)
			} else {
				track, thumb, hok = scroll_hbar_rects(sc)
			}
			if hok {
				travel := max(track.width - thumb.width, 1)
				t := clamp((ev.motion.x - h.scroll.drag_grab_pos - track.x) / travel, 0, 1)
				changed := host_scroll_set_offset(h, sc.id, {t * sc.max_offset.x, sc.offset.y})
				return true, changed
			}
		}
		return true, false
	case .MOUSE_BUTTON_UP:
		if h.scroll.dragging && ev.button.button == sdl.BUTTON_LEFT {
			drag_id := h.scroll.drag_id
			h.scroll.dragging = false
			if overlay_mode {
				if e := scroll_find_entry(&h.scroll, drag_id); e != nil {
					near := false
					if sc, ok := dagda.scroll_container_of(h.frame, drag_id); ok {
						nv, nh := scroll_point_near_overlay_edge(sc, {ev.button.x, ev.button.y}, SCROLLBAR_OVERLAY_HOVER_ZONE)
						near = nv || nh
					}
					_ = dagda.scroll_overlay_set_hover(&e.overlay, near, false, rm)
					h.needs_redraw = true
				}
			}
			return true, false
		}
	}
	return false, false
}

// scroll_handle_key provides default keyboard scrolling (Up, Down, PageUp,
// PageDown, Home, End) when no text field, menu, or App.on_key consumed the key.
@(private = "package")
scroll_handle_key :: proc(h: ^Host, key: Key, mods: Key_Mods) -> bool {
	if len(h.frame.scroll_containers) == 0 || .Ctrl in mods || .Alt in mods || .GUI in mods {
		return false
	}
	// Pick container owning the focused element, or fall back to the first container.
	target_id := h.frame.scroll_containers[0].id
	if h.text_edit.focused {
		if el, ok := dagda.find(h.frame, h.text_edit.active_id); ok && el.has_clip {
			target_id = el.scroll_container_id
		}
	} else if h.focus.has_focus {
		if el, ok := dagda.find(h.frame, h.focus.focused_id); ok && el.has_clip {
			target_id = el.scroll_container_id
		}
	}
	sc, ok := dagda.scroll_container_of(h.frame, target_id)
	if !ok {
		return false
	}
	page := f64(max(sc.viewport_canvas.height - SCROLL_LINE_STEP, SCROLL_LINE_STEP))
	cur_y := f64(sc.offset.y)
	max_y := f64(sc.max_offset.y)
	if e := scroll_find_entry(&h.scroll, sc.id); e != nil && e.vlist_initialized {
		cur_y = e.offset_y_f64
		if e.vlist_variable {
			max_y = max(dagda.virtual_heights_total(&e.heights) - f64(sc.viewport_canvas.height), 0)
		}
	}
	next_y := cur_y
	#partial switch key {
	case .Down:
		next_y += f64(SCROLL_LINE_STEP)
	case .Up:
		next_y -= f64(SCROLL_LINE_STEP)
	case .PageDown:
		next_y += page
	case .PageUp:
		next_y -= page
	case .Home:
		next_y = 0
	case .End:
		next_y = max_y
	case:
		return false
	}
	return host_scroll_set_offset_f64(h, sc.id, sc.offset.x, next_y)
}

// scroll_ensure_focused_visible checks whether keyboard or text-edit focus
// moved onto a scrolled child element and minimally scrolls its owning
// container so the focused element is visible. Returns true if a rebuild is
// needed.
@(private = "package")
scroll_ensure_focused_visible :: proc(h: ^Host) -> bool {
	if len(h.frame.scroll_containers) == 0 {
		h.scroll.has_last_focus = false
		return false
	}
	has_f := h.text_edit.focused || h.focus.has_focus
	fid := h.text_edit.focused ? h.text_edit.active_id : h.focus.focused_id
	if !has_f {
		h.scroll.has_last_focus = false
		return false
	}
	if h.scroll.has_last_focus && h.scroll.last_focus_id == fid {
		return false
	}
	h.scroll.has_last_focus = true
	h.scroll.last_focus_id = fid

	el, found := dagda.find(h.frame, fid)
	if !found || !el.has_clip {
		return false
	}
	sc, ok := dagda.scroll_container_of(h.frame, el.scroll_container_id)
	if !ok {
		return false
	}
	// Recover content coordinates from shifted canvas_bounds.
	content_rect := dagda.Rect{
		x      = el.canvas_bounds.x - sc.viewport_canvas.x + sc.offset.x,
		y      = el.canvas_bounds.y - sc.viewport_canvas.y + sc.offset.y,
		width  = el.canvas_bounds.width,
		height = el.canvas_bounds.height,
	}
	return host_scroll_into_view_rect(h, sc.id, content_rect)
}

// --- Driver host operations (canonical named-op registry) ---

@(private = "file")
json_number_f32 :: proc(v: json.Value) -> (f32, bool) {
	switch n in v {
	case json.Float:
		return f32(n), true
	case json.Integer:
		return f32(n), true
	case json.Null, json.Boolean, json.String, json.Array, json.Object:
		return 0, false
	}
	return 0, false
}

@(private = "file")
json_number_f64 :: proc(v: json.Value) -> (f64, bool) {
	switch n in v {
	case json.Float:
		return f64(n), true
	case json.Integer:
		return f64(n), true
	case json.Null, json.Boolean, json.String, json.Array, json.Object:
		return 0, false
	}
	return 0, false
}

@(private = "file")
parse_scroll_align :: proc(obj: json.Object) -> (align: dagda.Scroll_Align, ok: bool) {
	v, has := obj["align"]
	if !has {
		return .Nearest, true
	}
	s, is_str := v.(json.String)
	if !is_str {
		return .Nearest, false
	}
	switch s {
	case "nearest":
		return .Nearest, true
	case "top":
		return .Top, true
	case "center", "centre":
		return .Center, true
	case "bottom":
		return .Bottom, true
	}
	return .Nearest, false
}

@(private = "file")
write_scroll_container_json :: proc(b: ^strings.Builder, sc: dagda.Resolved_Scroll_Container) {
	strings.write_string(b, "{\"id\":")
	strings.write_u64(b, u64(sc.id))
	strings.write_string(b, ",\"role\":")
	driver.write_json_string(b, sc.role)
	strings.write_string(b, ",\"offset\":{\"x\":")
	driver.write_f32_exact(b, sc.offset.x)
	strings.write_string(b, ",\"y\":")
	driver.write_f32_exact(b, sc.offset.y)
	strings.write_string(b, "},\"max_offset\":{\"x\":")
	driver.write_f32_exact(b, sc.max_offset.x)
	strings.write_string(b, ",\"y\":")
	driver.write_f32_exact(b, sc.max_offset.y)
	strings.write_string(b, "},\"viewport\":{\"x\":")
	driver.write_f32_exact(b, sc.viewport_canvas.x)
	strings.write_string(b, ",\"y\":")
	driver.write_f32_exact(b, sc.viewport_canvas.y)
	strings.write_string(b, ",\"width\":")
	driver.write_f32_exact(b, sc.viewport_canvas.width)
	strings.write_string(b, ",\"height\":")
	driver.write_f32_exact(b, sc.viewport_canvas.height)
	strings.write_string(b, "},\"content_size\":{\"width\":")
	driver.write_f32_exact(b, sc.content_size.width)
	strings.write_string(b, ",\"height\":")
	driver.write_f32_exact(b, sc.content_size.height)
	strings.write_string(b, "},\"pinned\":")
	strings.write_string(b, sc.pinned ? "true" : "false")
	if sc.has_visible_row_ids {
		strings.write_string(b, ",\"first_visible_row_id\":")
		strings.write_u64(b, u64(sc.first_visible_row_id))
		strings.write_string(b, ",\"last_visible_row_id\":")
		strings.write_u64(b, u64(sc.last_visible_row_id))
	}
	is_var := dagda.virtual_list_is_variable(sc.virtual_list)
	if sc.virtual_list.row_count > 0 && (sc.virtual_list.row_height > 0 || is_var) {
		strings.write_string(b, ",\"virtual_list\":{\"row_count\":")
		strings.write_int(b, sc.virtual_list.row_count)
		strings.write_string(b, ",\"row_height\":")
		driver.write_f32_exact(b, sc.virtual_list.row_height)
		strings.write_string(b, ",\"visible_first\":")
		strings.write_int(b, sc.visible_rows.first)
		strings.write_string(b, ",\"visible_count\":")
		strings.write_int(b, sc.visible_rows.count)
		if is_var || sc.virtual_list.pin_to_bottom || sc.virtual_list.anchor_on_prepend {
			strings.write_string(b, ",\"estimated_row_height\":")
			driver.write_f32_exact(b, dagda.virtual_list_estimated_height(sc.virtual_list))
			strings.write_string(b, ",\"variable_heights\":")
			strings.write_string(b, is_var ? "true" : "false")
			strings.write_string(b, ",\"pin_to_bottom\":")
			strings.write_string(b, sc.virtual_list.pin_to_bottom ? "true" : "false")
			strings.write_string(b, ",\"anchor_on_prepend\":")
			strings.write_string(b, sc.virtual_list.anchor_on_prepend ? "true" : "false")
		}
		strings.write_byte(b, '}')
	}
	strings.write_byte(b, '}')
}

@(private = "package")
scroll_register_ops :: proc(srv: ^driver.Server, h: ^Host) -> driver.Host_Op_Error {
	if srv == nil || h == nil {
		return .Invalid
	}
	if err := driver.server_register_op(srv, {
		name   = "scroll",
		access = .Read,
		ctx    = h,
		handle = host_driver_scroll_op,
	}); err != .None {
		return err
	}
	if err := driver.server_register_op(srv, {
		name   = "scroll-set",
		access = .Mutate,
		ctx    = h,
		handle = host_driver_scroll_op,
	}); err != .None {
		return err
	}
	return driver.server_register_op(srv, {
		name   = "scroll-into-view",
		access = .Mutate,
		ctx    = h,
		handle = host_driver_scroll_op,
	})
}

@(private = "package")
host_driver_scroll_op :: proc(ctx: rawptr, frame: dagda.Frame, req: driver.Request) -> (reply: string, applied: bool) {
	_ = frame
	h := (^Host)(ctx)
	if h == nil {
		return driver.reply_error("Host_Unavailable"), false
	}

	if req.op == "scroll" {
		if cid, has_id, ok_id := driver.extract_top_level_u64(req.line, "id"); has_id {
			if !ok_id {
				return driver.reply_error("Invalid_Id"), false
			}
			sc, found := dagda.scroll_container_of(h.frame, dagda.Object_Id(cid))
			if !found {
				return driver.reply_error("Unknown_Scroll_Container"), false
			}
			b: strings.Builder
			strings.builder_init(&b)
			strings.write_string(&b, "{\"ok\":true,\"container\":")
			write_scroll_container_json(&b, sc)
			strings.write_byte(&b, '}')
			return strings.to_string(b), false
		}
		b: strings.Builder
		strings.builder_init(&b)
		strings.write_string(&b, "{\"ok\":true,\"containers\":[")
		for sc, i in h.frame.scroll_containers {
			if i > 0 { strings.write_byte(&b, ',') }
			write_scroll_container_json(&b, sc)
		}
		strings.write_string(&b, "]}")
		return strings.to_string(b), false
	}

	if req.op == "scroll-set" {
		cid, has_id, ok_id := driver.extract_top_level_u64(req.line, "id")
		if !has_id || !ok_id {
			return driver.reply_error("Invalid_Id"), false
		}
		sc, found := dagda.scroll_container_of(h.frame, dagda.Object_Id(cid))
		if !found {
			return driver.reply_error("Unknown_Scroll_Container"), false
		}
		next_x := sc.offset.x
		next_y := f64(sc.offset.y)
		if e := scroll_find_entry(&h.scroll, sc.id); e != nil && e.vlist_initialized {
			next_y = e.offset_y_f64
		}
		has_coord := false
		if xv, has_x := req.obj["x"]; has_x {
			xf, ok_x := json_number_f32(xv)
			if !ok_x || !dagda.scroll_finite(xf) { return driver.reply_error("Invalid_Offset"), false }
			next_x = xf
			has_coord = true
		}
		if yv, has_y := req.obj["y"]; has_y {
			yf, ok_y := json_number_f64(yv)
			if !ok_y || !dagda.scroll_finite_f64(yf) { return driver.reply_error("Invalid_Offset"), false }
			next_y = yf
			has_coord = true
		}
		if !has_coord {
			return driver.reply_error("Missing_Offset"), false
		}
		changed := host_scroll_set_offset_f64(h, sc.id, next_x, next_y)
		off, _ := scroll_get_raw_offset(&h.scroll, sc.id)
		b: strings.Builder
		strings.builder_init(&b)
		strings.write_string(&b, "{\"ok\":true,\"id\":")
		strings.write_u64(&b, u64(sc.id))
		strings.write_string(&b, ",\"offset\":{\"x\":")
		driver.write_f32_exact(&b, off.x)
		strings.write_string(&b, ",\"y\":")
		driver.write_f32_exact(&b, off.y)
		strings.write_string(&b, "}}")
		return strings.to_string(b), changed
	}

	if req.op == "scroll-into-view" {
		align, ok_align := parse_scroll_align(req.obj)
		if !ok_align {
			return driver.reply_error("Invalid_Align"), false
		}

		// Form 1: {"op":"scroll-into-view","container":<cid>,"row":<index>[,"align":...]}
		cid, has_c, ok_c := driver.extract_top_level_u64(req.line, "container")
		if has_c && !ok_c {
			return driver.reply_error("Invalid_Scroll_Target"), false
		}
		if row_u, has_r, ok_r := driver.extract_top_level_u64(req.line, "row"); has_r {
			if !has_c || !ok_r {
				return driver.reply_error("Invalid_Scroll_Target"), false
			}
			sc, found := dagda.scroll_container_of(h.frame, dagda.Object_Id(cid))
			if !found {
				return driver.reply_error("Unknown_Scroll_Container"), false
			}
			if sc.virtual_list.row_count <= 0 ||
			   (sc.virtual_list.row_height <= 0 && !dagda.virtual_list_is_variable(sc.virtual_list)) ||
			   row_u >= u64(sc.virtual_list.row_count) {
				return driver.reply_error("Row_Out_Of_Range"), false
			}
			changed := host_scroll_to_virtual_row(h, sc.id, int(row_u), align)
			off, _ := scroll_get_raw_offset(&h.scroll, sc.id)
			b: strings.Builder
			strings.builder_init(&b)
			strings.write_string(&b, "{\"ok\":true,\"container\":")
			strings.write_u64(&b, u64(sc.id))
			strings.write_string(&b, ",\"row\":")
			strings.write_u64(&b, row_u)
			strings.write_string(&b, ",\"offset\":{\"x\":")
			driver.write_f32_exact(&b, off.x)
			strings.write_string(&b, ",\"y\":")
			driver.write_f32_exact(&b, off.y)
			strings.write_string(&b, "}}")
			return strings.to_string(b), changed
		}

		// Form 2: {"op":"scroll-into-view","id":<element_id>[,"container":<cid>][,"align":...]}
		// Works for both materialized children AND unbuilt virtualized rows
		// whose stable ID falls within a container's Virtual_List_Spec range.
		raw_id, has_id, ok_id := driver.extract_top_level_u64(req.line, "id")
		if !has_id || !ok_id {
			if has_c {
				return driver.reply_error("Invalid_Scroll_Target"), false
			}
			return driver.reply_error("Invalid_Id"), false
		}
		target_id := dagda.Object_Id(raw_id)

		// First check virtual lists (covers both materialized and unbuilt virtual
		// rows with lazy height measurement and exact Top/Center/Bottom alignment).
		for sc in h.frame.scroll_containers {
			if has_c && sc.id != dagda.Object_Id(cid) {
				continue
			}
			if row_idx, ok_row := dagda.virtual_row_index_for_id(sc.virtual_list, target_id); ok_row {
				changed := host_scroll_to_virtual_row(h, sc.id, row_idx, align)
				off, _ := scroll_get_raw_offset(&h.scroll, sc.id)
				b: strings.Builder
				strings.builder_init(&b)
				strings.write_string(&b, "{\"ok\":true,\"container\":")
				strings.write_u64(&b, u64(sc.id))
				strings.write_string(&b, ",\"id\":")
				strings.write_u64(&b, raw_id)
				strings.write_string(&b, ",\"row\":")
				strings.write_int(&b, row_idx)
				strings.write_string(&b, ",\"offset\":{\"x\":")
				driver.write_f32_exact(&b, off.x)
				strings.write_string(&b, ",\"y\":")
				driver.write_f32_exact(&b, off.y)
				strings.write_string(&b, "}}")
				return strings.to_string(b), changed
			}
		}

		if el, found := dagda.find(h.frame, target_id); found && el.has_clip {
			if has_c && el.scroll_container_id != dagda.Object_Id(cid) {
				return driver.reply_error("Unknown_Object"), false
			}
			sc, ok_sc := dagda.scroll_container_of(h.frame, el.scroll_container_id)
			if !ok_sc {
				return driver.reply_error("Unknown_Scroll_Container"), false
			}
			content_rect := dagda.Rect{
				x      = el.canvas_bounds.x - sc.viewport_canvas.x + sc.offset.x,
				y      = el.canvas_bounds.y - sc.viewport_canvas.y + sc.offset.y,
				width  = el.canvas_bounds.width,
				height = el.canvas_bounds.height,
			}
			changed := host_scroll_into_view_rect(h, sc.id, content_rect, align)
			off, _ := scroll_get_raw_offset(&h.scroll, sc.id)
			b: strings.Builder
			strings.builder_init(&b)
			strings.write_string(&b, "{\"ok\":true,\"container\":")
			strings.write_u64(&b, u64(sc.id))
			strings.write_string(&b, ",\"id\":")
			strings.write_u64(&b, raw_id)
			strings.write_string(&b, ",\"offset\":{\"x\":")
			driver.write_f32_exact(&b, off.x)
			strings.write_string(&b, ",\"y\":")
			driver.write_f32_exact(&b, off.y)
			strings.write_string(&b, "}}")
			return strings.to_string(b), changed
		}

		return driver.reply_error("Unknown_Object"), false
	}

	return driver.reply_error("Unknown_Operation"), false
}
