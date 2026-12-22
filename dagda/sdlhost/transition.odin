package sdlhost

import "core:math"
import "core:os"
import "core:strings"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Host-side ID-keyed element transitions, opacity, reduced motion, and
// deterministic virtual-clock stepping (GH #161).
//
// Reduced motion coordinates with #170 (system appearance):
//   1. Explicit runtime/CLI override (Run_Options.reduced_motion or control-stdin)
//   2. App.reduced_motion (.On / .Off; .Auto falls through)
//   3. DAGDA_REDUCED_MOTION environment variable ("1"/"true" or "0"/"false")
//   4. Host system_reduced_motion (populated from system appearance by #170)

Reduced_Motion_Override :: enum {
	Auto,
	Off,
	On,
}

@(private = "package")
Transition_Track :: struct {
	seen:  bool,
	curve: dagda.Transition_Curve,
	props: dagda.Transition_Properties,

	// Enter/exit presence specs and state (#438).
	enter:             dagda.Transition_Presence,
	exit:              dagda.Transition_Presence,
	presence_curve:    dagda.Transition_Curve,
	in_enter:          bool,
	exiting:           bool,
	exit_reduced_fade: bool,

	// Paint-only snapshot kept for elements with exit.enabled so exiting
	// elements continue painting after leaving h.frame/h.driver_frame.
	// Every variable-length slice (text, gradient stops, path points) is owned
	// by this track and freed in track_clear_snapshot; borrowed role strings
	// are cleared so exiting elements never read freed app memory.
	snap_el:               dagda.Resolved_Element,
	snap_text:             string,
	snap_graphic:          Graphic,
	has_snap_graphic:      bool,
	snap_label_style:      dagda.Label_Style,
	has_snap_label_style:  bool,
	snap_button_style:     dagda.Button_Style,
	has_snap_button_style: bool,
	snap_z_order:          int,
	snap_rotation:         f32,
	snap_shadow:           dagda.Shadow,
	has_snap_shadow:       bool,
	snap_dec_role:         Decoration_Color_Role,
	snap_frame_stroke:     bool,
	snap_owned_stops:      [dynamic][]dagda.Gradient_Stop,
	snap_stops_owned:      bool,
	snap_path_points:      []dagda.Point,

	geom_active:     bool,
	geom_elapsed_ms: f32,
	geom_from:       dagda.Rect,
	geom_cur:        dagda.Rect,
	geom_target:     dagda.Rect,
	geom_vel:        [4]f32,

	opacity_active:     bool,
	opacity_elapsed_ms: f32,
	opacity_from:       f32,
	opacity_cur:        f32,
	opacity_target:     f32,
	opacity_vel:        f32,

	fill_active:     bool,
	fill_elapsed_ms: f32,
	fill_from:       dagda.Color,
	fill_pos:        [4]f32,
	fill_cur:        dagda.Color,
	fill_target:     dagda.Color,
	fill_vel:        [4]f32,

	stroke_active:     bool,
	stroke_elapsed_ms: f32,
	stroke_from:       dagda.Color,
	stroke_pos:        [4]f32,
	stroke_cur:        dagda.Color,
	stroke_target:     dagda.Color,
	stroke_vel:        [4]f32,

	label_color_active:     bool,
	label_color_elapsed_ms: f32,
	label_color_from:       dagda.Color,
	label_color_pos:        [4]f32,
	label_color_cur:        dagda.Color,
	label_color_target:     dagda.Color,
	label_color_vel:        [4]f32,
}

@(private = "package")
Transition_State :: struct {
	tracks:        map[dagda.Object_Id]Transition_Track,
	exiting_order: [dynamic]dagda.Object_Id,
	active_count:  int,
	initialized:   bool,
}

@(private = "file")
track_clear_snapshot :: proc(tr: ^Transition_Track) {
	if len(tr.snap_text) > 0 {
		delete(tr.snap_text)
		tr.snap_text = ""
	}
	for s in tr.snap_owned_stops {
		delete(s)
	}
	clear(&tr.snap_owned_stops)
	tr.snap_stops_owned = false
	if len(tr.snap_path_points) > 0 {
		delete(tr.snap_path_points)
		tr.snap_path_points = nil
	}
}

@(private = "file")
track_destroy :: proc(tr: ^Transition_Track) {
	track_clear_snapshot(tr)
	delete(tr.snap_owned_stops)
}

@(private = "package")
transition_state_destroy :: proc(ts: ^Transition_State) {
	if ts == nil {
		return
	}
	for _, &tr in ts.tracks {
		track_destroy(&tr)
	}
	delete(ts.tracks)
	delete(ts.exiting_order)
	ts^ = {}
}

@(private = "package")
transition_has_active :: proc(ts: ^Transition_State) -> bool {
	return ts != nil && ts.active_count > 0
}

@(private = "file")
env_reduced_motion :: proc() -> (val: bool, set: bool) {
	buf: [32]u8
	raw, err := os.lookup_env_buf(buf[:], "DAGDA_REDUCED_MOTION")
	if err != nil || len(raw) == 0 {
		return false, false
	}
	trimmed := strings.trim_space(raw)
	if strings.equal_fold(trimmed, "1") || strings.equal_fold(trimmed, "true") || strings.equal_fold(trimmed, "yes") || strings.equal_fold(trimmed, "on") {
		return true, true
	}
	if strings.equal_fold(trimmed, "0") || strings.equal_fold(trimmed, "false") || strings.equal_fold(trimmed, "no") || strings.equal_fold(trimmed, "off") {
		return false, true
	}
	return false, false
}

// host_reduced_motion reports whether reduced motion is currently active for h.
@(private = "package")
host_reduced_motion :: proc(h: ^Host) -> bool {
	if h == nil {
		if v, set := env_reduced_motion(); set {
			return v
		}
		return false
	}
	switch h.reduced_motion_override {
	case .On:  return true
	case .Off: return false
	case .Auto:
	}
	switch h.app.reduced_motion {
	case .On:  return true
	case .Off: return false
	case .Auto:
	}
	if h.appearance.initialized && .Reduced_Motion in h.appearance.override_mask {
		return h.appearance.current.reduced_motion
	}
	if v, set := env_reduced_motion(); set {
		return v
	}
	return h.system_reduced_motion
}

// current_reduced_motion reports whether reduced motion is active for the host
// window currently executing a host-thread callback on this thread.
current_reduced_motion :: proc() -> bool {
	return host_reduced_motion(dispatch_host)
}

// set_reduced_motion updates the runtime reduced-motion override for the active
// host window on this thread (.On disables transitions and snaps active ones
// immediately, .Off forces transitions enabled, .Auto follows App/env/system).
// Returns false outside host-thread callbacks.
set_reduced_motion :: proc(mode: Reduced_Motion_Override) -> bool {
	if dispatch_host == nil {
		return false
	}
	dispatch_host.reduced_motion_override = mode
	if host_reduced_motion(dispatch_host) {
		_ = transition_advance(dispatch_host, 0)
		image_anim_apply_reduced_motion(dispatch_host)
	}
	return true
}

@(private = "file")
transition_spec_of :: proc(specs: []dagda.Element_Transition, id: dagda.Object_Id) -> (dagda.Element_Transition, bool) {
	for s in specs {
		if s.id == id {
			return s, true
		}
	}
	return {}, false
}

@(private = "file")
opacity_target_of :: proc(opacities: []dagda.Element_Opacity, id: dagda.Object_Id) -> f32 {
	for entry in opacities {
		if entry.id == id {
			return dagda.transition_clamp_opacity(entry.opacity)
		}
	}
	return 1
}

@(private = "file")
graphic_colors_target_of :: proc(graphics: []Graphic, id: dagda.Object_Id) -> (fill: dagda.Color, stroke: dagda.Color) {
	for g in graphics {
		if g.id == id {
			return g.fill, g.stroke
		}
	}
	return {}, {}
}

@(private = "file")
label_color_target_of :: proc(h: ^Host, id: dagda.Object_Id) -> dagda.Color {
	style := host_label_style_of(h, id)
	if c, ok := style.color.?; ok {
		return c
	}
	return host_palette(h).label_text.? or_else dagda.Color{240, 244, 250, 255}
}

@(private = "file")
rect_differs :: proc(a, b: dagda.Rect) -> bool {
	return math.abs(a.x - b.x) > 0.01 ||
		math.abs(a.y - b.y) > 0.01 ||
		math.abs(a.width - b.width) > 0.01 ||
		math.abs(a.height - b.height) > 0.01
}

@(private = "file")
track_is_active :: proc(tr: Transition_Track) -> bool {
	return tr.geom_active || tr.opacity_active || tr.fill_active || tr.stroke_active || tr.label_color_active
}

@(private = "file")
color_to_oklab_pos :: proc(c: dagda.Color) -> [4]f32 {
	return dagda.color_to_oklab_premul(c)
}

@(private = "file")
REDUCED_MOTION_FADE_MS :: f32(100)

@(private = "file")
reduced_fade_curve :: proc(c: dagda.Transition_Curve) -> dagda.Transition_Curve {
	ms := (c.kind != .Spring && c.duration_ms > 0) ? min(c.duration_ms, REDUCED_MOTION_FADE_MS) : REDUCED_MOTION_FADE_MS
	return dagda.transition_ease_out(ms)
}

@(private = "file")
stops_slice_equal :: proc(a, b: []dagda.Gradient_Stop) -> bool {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

@(private = "file")
points_slice_equal :: proc(a, b: []dagda.Point) -> bool {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

@(private = "file")
clone_stops_into :: proc(tr: ^Transition_Track, stops: []dagda.Gradient_Stop) -> []dagda.Gradient_Stop {
	if len(stops) == 0 {
		return nil
	}
	cp := make([]dagda.Gradient_Stop, len(stops))
	copy(cp, stops)
	append(&tr.snap_owned_stops, cp)
	return cp
}

@(private = "file")
surface_stops_match :: proc(old_ms, new_ms: Maybe(dagda.Surface)) -> bool {
	os, has_o := old_ms.?
	ns, has_n := new_ms.?
	if has_o != has_n {
		return false
	}
	if !has_o {
		return true
	}
	og, has_og := os.gradient.?
	ng, has_ng := ns.gradient.?
	if has_og != has_ng {
		return false
	}
	if !has_og {
		return true
	}
	return stops_slice_equal(og.stops, ng.stops)
}

@(private = "file")
reuse_surface_stops :: proc(old_ms: Maybe(dagda.Surface), new_ms: ^Maybe(dagda.Surface)) {
	os, has_o := old_ms.?
	ns, has_n := new_ms^.?
	if !has_o || !has_n {
		return
	}
	og, has_og := os.gradient.?
	ng, has_ng := ns.gradient.?
	if has_og && has_ng {
		ng.stops = og.stops
		ns.gradient = ng
		new_ms^ = ns
	}
}

@(private = "file")
clone_surface_stops :: proc(tr: ^Transition_Track, ms: ^Maybe(dagda.Surface)) {
	s, ok := ms.?
	if !ok {
		return
	}
	if g, has_g := s.gradient.?; has_g && len(g.stops) > 0 {
		g.stops = clone_stops_into(tr, g.stops)
		s.gradient = g
		ms^ = s
	}
}

@(private = "file")
track_capture_snapshot :: proc(h: ^Host, tr: ^Transition_Track, el: dagda.Resolved_Element, z_order: int, keep_exit_data: bool) {
	tr.snap_el = el
	tr.snap_el.info.role = "" // never retain borrowed role strings across rebuilds
	tr.snap_el.text = ""
	tr.snap_z_order = z_order
	tr.snap_rotation = dagda.rotation_of(h.frame, el.info.id)
	tr.snap_shadow, tr.has_snap_shadow = dagda.shadow_of(h.frame, el.info.id)
	tr.snap_dec_role = .Default
	tr.snap_frame_stroke = false
	if el.kind == .Frame || el.kind == .Handle {
		tr.snap_frame_stroke = el.kind == .Frame && graphic_stroke_for(h, el.info.id)
		for tint in h.app.decoration_colors {
			if tint.id == el.info.id {
				tr.snap_dec_role = tint.role
				break
			}
		}
	}

	// Only re-clone text/path/stops when they actually changed to avoid
	// per-rebuild allocation churn on steady frames (#438).
	if keep_exit_data {
		if tr.snap_text != el.text {
			if len(tr.snap_text) > 0 {
				delete(tr.snap_text)
				tr.snap_text = ""
			}
			if len(el.text) > 0 {
				tr.snap_text = strings.clone(el.text)
			}
		}
		if el.kind == .Path {
			if pts, has_pts := path_points_for(h, el.info.id); has_pts && len(pts) >= 3 {
				if !points_slice_equal(tr.snap_path_points, pts) {
					if len(tr.snap_path_points) > 0 {
						delete(tr.snap_path_points)
					}
					cp := make([]dagda.Point, len(pts))
					copy(cp, pts)
					tr.snap_path_points = cp
				}
			} else if len(tr.snap_path_points) > 0 {
				delete(tr.snap_path_points)
				tr.snap_path_points = nil
			}
		} else if len(tr.snap_path_points) > 0 {
			delete(tr.snap_path_points)
			tr.snap_path_points = nil
		}
	} else {
		track_clear_snapshot(tr)
	}

	g, has_g := host_graphic_of_live(h, el.info.id)
	bs, has_bs := host_button_style_of_live(h, el.info.id)
	tr.snap_label_style = host_label_style_of_live(h, el.info.id)
	tr.has_snap_label_style = el.kind == .Label

	if keep_exit_data {
		stops_same := tr.snap_stops_owned &&
			has_g == tr.has_snap_graphic &&
			has_bs == tr.has_snap_button_style &&
			(!has_g || surface_stops_match(tr.snap_graphic.surface, g.surface)) &&
			(!has_bs || (surface_stops_match(tr.snap_button_style.surface, bs.surface) &&
				surface_stops_match(tr.snap_button_style.hover_surface, bs.hover_surface) &&
				surface_stops_match(tr.snap_button_style.pressed_surface, bs.pressed_surface) &&
				surface_stops_match(tr.snap_button_style.disabled_surface, bs.disabled_surface)))
		if stops_same {
			if has_g {
				reuse_surface_stops(tr.snap_graphic.surface, &g.surface)
			}
			if has_bs {
				reuse_surface_stops(tr.snap_button_style.surface, &bs.surface)
				reuse_surface_stops(tr.snap_button_style.hover_surface, &bs.hover_surface)
				reuse_surface_stops(tr.snap_button_style.pressed_surface, &bs.pressed_surface)
				reuse_surface_stops(tr.snap_button_style.disabled_surface, &bs.disabled_surface)
			}
		} else {
			for s in tr.snap_owned_stops {
				delete(s)
			}
			clear(&tr.snap_owned_stops)
			if has_g {
				clone_surface_stops(tr, &g.surface)
			}
			if has_bs {
				clone_surface_stops(tr, &bs.surface)
				clone_surface_stops(tr, &bs.hover_surface)
				clone_surface_stops(tr, &bs.pressed_surface)
				clone_surface_stops(tr, &bs.disabled_surface)
			}
			tr.snap_stops_owned = true
		}
		tr.snap_graphic = has_g ? g : {}
		tr.has_snap_graphic = has_g
		tr.snap_button_style = has_bs ? bs : {}
		tr.has_snap_button_style = has_bs
	} else {
		tr.snap_stops_owned = false
		tr.snap_graphic = {}
		tr.has_snap_graphic = false
		tr.snap_button_style = {}
		tr.has_snap_button_style = false
	}
}

@(private = "file")
rebuild_exiting_order :: proc(ts: ^Transition_State) {
	clear(&ts.exiting_order)
	for id, tr in ts.tracks {
		if tr.exiting {
			append(&ts.exiting_order, id)
		}
	}
	// Stable insertion sort by snap_z_order ascending (tie-break by id).
	for i := 1; i < len(ts.exiting_order); i += 1 {
		key := ts.exiting_order[i]
		key_z := ts.tracks[key].snap_z_order
		j := i - 1
		for j >= 0 {
			prev := ts.exiting_order[j]
			prev_z := ts.tracks[prev].snap_z_order
			if prev_z < key_z || (prev_z == key_z && prev < key) {
				break
			}
			ts.exiting_order[j + 1] = prev
			j -= 1
		}
		ts.exiting_order[j + 1] = key
	}
}

@(private = "file")
track_snap_all :: proc(tr: ^Transition_Track) {
	tr.in_enter = false
	tr.exit_reduced_fade = false

	tr.geom_cur = tr.geom_target
	tr.geom_from = tr.geom_target
	tr.geom_vel = {}
	tr.geom_active = false
	tr.geom_elapsed_ms = 0

	tr.opacity_cur = tr.opacity_target
	tr.opacity_from = tr.opacity_target
	tr.opacity_vel = 0
	tr.opacity_active = false
	tr.opacity_elapsed_ms = 0

	tr.fill_cur = tr.fill_target
	tr.fill_from = tr.fill_target
	tr.fill_pos = color_to_oklab_pos(tr.fill_target)
	tr.fill_vel = {}
	tr.fill_active = false
	tr.fill_elapsed_ms = 0

	tr.stroke_cur = tr.stroke_target
	tr.stroke_from = tr.stroke_target
	tr.stroke_pos = color_to_oklab_pos(tr.stroke_target)
	tr.stroke_vel = {}
	tr.stroke_active = false
	tr.stroke_elapsed_ms = 0

	tr.label_color_cur = tr.label_color_target
	tr.label_color_from = tr.label_color_target
	tr.label_color_pos = color_to_oklab_pos(tr.label_color_target)
	tr.label_color_vel = {}
	tr.label_color_active = false
	tr.label_color_elapsed_ms = 0
}

// transition_sync reconciles per-element transition targets after a frame
// rebuild. Newly appearing IDs on the first frame start settled (so --snap
// captures final states); newly added IDs on subsequent frames play their
// enter spec if enabled; removed IDs with an exit spec keep painting until
// their exit settles, and returning mid-exit retargets smoothly (#161, #438).
@(private = "package")
transition_sync :: proc(h: ^Host) {
	if h == nil {
		return
	}
	first_frame := !h.transitions.initialized
	h.transitions.initialized = true

	if len(h.app.transitions) == 0 && len(h.transitions.tracks) == 0 {
		h.transitions.active_count = 0
		return
	}

	for id in h.transitions.tracks {
		tr := &h.transitions.tracks[id]
		tr.seen = false
	}

	reduced := host_reduced_motion(h)

	for el, el_idx in h.frame.elements {
		spec, has_spec := transition_spec_of(h.app.transitions, el.info.id)
		if !has_spec {
			// Element is live in h.frame without a transition spec: drop any
			// prior or mid-exit track for this ID immediately so dropping a
			// spec never starts an exit on a live element and reusing an ID
			// never inherits an old fade (#438).
			if old_tr, had_old := &h.transitions.tracks[el.info.id]; had_old {
				track_destroy(old_tr)
				delete_key(&h.transitions.tracks, el.info.id)
			}
			continue
		}
		props := dagda.transition_effective_properties(spec.properties)
		target_bounds := el.bounds
		target_opacity := opacity_target_of(h.app.opacities, el.info.id)
		target_fill, target_stroke := graphic_colors_target_of(h.app.graphics, el.info.id)
		target_label_col := label_color_target_of(h, el.info.id)

		if existing, found := &h.transitions.tracks[el.info.id]; found {
			was_exiting := existing.exiting
			existing.seen = true
			existing.exiting = false
			existing.curve = spec.curve
			existing.props = props
			existing.enter = spec.enter
			existing.exit = spec.exit
			track_capture_snapshot(h, existing, el, el_idx, spec.exit.enabled)

			if was_exiting {
				// Element returned mid-exit: retarget smoothly from current
				// mid-exit geometry/opacity rather than restarting from enter (#438).
				ret_curve := dagda.transition_presence_curve(spec.enter, spec.curve)
				existing.in_enter = true
				existing.presence_curve = ret_curve
				existing.exit_reduced_fade = false

				if reduced {
					existing.geom_from = target_bounds
					existing.geom_cur = target_bounds
					existing.geom_target = target_bounds
					existing.geom_vel = {}
					existing.geom_active = false
					existing.geom_elapsed_ms = 0

					if math.abs(existing.opacity_cur - target_opacity) > 0.001 {
						existing.opacity_from = existing.opacity_cur
						existing.opacity_target = target_opacity
						existing.opacity_elapsed_ms = 0
						existing.opacity_active = true
						existing.presence_curve = reduced_fade_curve(ret_curve)
						existing.exit_reduced_fade = true
					} else {
						existing.opacity_from = target_opacity
						existing.opacity_cur = target_opacity
						existing.opacity_target = target_opacity
						existing.opacity_vel = 0
						existing.opacity_active = false
						existing.opacity_elapsed_ms = 0
						existing.in_enter = false
					}
				} else {
					instant := ret_curve.kind != .Spring && ret_curve.duration_ms <= 0
					if !instant && rect_differs(existing.geom_cur, target_bounds) {
						existing.geom_from = existing.geom_cur
						existing.geom_target = target_bounds
						existing.geom_elapsed_ms = 0
						existing.geom_active = true
					} else {
						existing.geom_from = target_bounds
						existing.geom_cur = target_bounds
						existing.geom_target = target_bounds
						existing.geom_vel = {}
						existing.geom_active = false
						existing.geom_elapsed_ms = 0
					}
					if !instant && math.abs(existing.opacity_cur - target_opacity) > 0.001 {
						existing.opacity_from = existing.opacity_cur
						existing.opacity_target = target_opacity
						existing.opacity_elapsed_ms = 0
						existing.opacity_active = true
					} else {
						existing.opacity_from = target_opacity
						existing.opacity_cur = target_opacity
						existing.opacity_target = target_opacity
						existing.opacity_vel = 0
						existing.opacity_active = false
						existing.opacity_elapsed_ms = 0
					}
					if !existing.geom_active && !existing.opacity_active {
						existing.in_enter = false
					}
				}

				existing.fill_from = target_fill
				existing.fill_pos = color_to_oklab_pos(target_fill)
				existing.fill_cur = target_fill
				existing.fill_target = target_fill
				existing.fill_vel = {}
				existing.fill_active = false
				existing.fill_elapsed_ms = 0

				existing.stroke_from = target_stroke
				existing.stroke_pos = color_to_oklab_pos(target_stroke)
				existing.stroke_cur = target_stroke
				existing.stroke_target = target_stroke
				existing.stroke_vel = {}
				existing.stroke_active = false
				existing.stroke_elapsed_ms = 0

				existing.label_color_from = target_label_col
				existing.label_color_pos = color_to_oklab_pos(target_label_col)
				existing.label_color_cur = target_label_col
				existing.label_color_target = target_label_col
				existing.label_color_vel = {}
				existing.label_color_active = false
				existing.label_color_elapsed_ms = 0
				continue
			}

			instant := reduced || (spec.curve.kind != .Spring && spec.curve.duration_ms <= 0)

			// Geometry
			if .Geometry in props && !instant {
				if rect_differs(existing.geom_target, target_bounds) {
					existing.in_enter = false
					existing.exit_reduced_fade = false
					existing.geom_from = existing.geom_cur
					existing.geom_target = target_bounds
					existing.geom_elapsed_ms = 0
					existing.geom_active = rect_differs(existing.geom_cur, target_bounds)
					if !existing.geom_active {
						existing.geom_cur = target_bounds
						existing.geom_vel = {}
					}
				}
			} else if !existing.exit_reduced_fade {
				existing.geom_from = target_bounds
				existing.geom_cur = target_bounds
				existing.geom_target = target_bounds
				existing.geom_vel = {}
				existing.geom_active = false
				existing.geom_elapsed_ms = 0
			}

			// Opacity
			if .Opacity in props && !instant {
				if math.abs(existing.opacity_target - target_opacity) > 0.001 {
					existing.in_enter = false
					existing.exit_reduced_fade = false
					existing.opacity_from = existing.opacity_cur
					existing.opacity_target = target_opacity
					existing.opacity_elapsed_ms = 0
					existing.opacity_active = math.abs(existing.opacity_cur - target_opacity) > 0.001
					if !existing.opacity_active {
						existing.opacity_cur = target_opacity
						existing.opacity_vel = 0
					}
				}
			} else if !existing.exit_reduced_fade {
				existing.opacity_from = target_opacity
				existing.opacity_cur = target_opacity
				existing.opacity_target = target_opacity
				existing.opacity_vel = 0
				existing.opacity_active = false
				existing.opacity_elapsed_ms = 0
			}

			// Color (fill, stroke, label text color)
			if .Color in props && !instant {
				if existing.fill_target != target_fill {
					existing.fill_from = existing.fill_cur
					if !existing.fill_active {
						existing.fill_pos = color_to_oklab_pos(existing.fill_cur)
					}
					existing.fill_target = target_fill
					existing.fill_elapsed_ms = 0
					existing.fill_active = existing.fill_cur != target_fill
					if !existing.fill_active {
						existing.fill_pos = color_to_oklab_pos(target_fill)
						existing.fill_vel = {}
					}
				}
				if existing.stroke_target != target_stroke {
					existing.stroke_from = existing.stroke_cur
					if !existing.stroke_active {
						existing.stroke_pos = color_to_oklab_pos(existing.stroke_cur)
					}
					existing.stroke_target = target_stroke
					existing.stroke_elapsed_ms = 0
					existing.stroke_active = existing.stroke_cur != target_stroke
					if !existing.stroke_active {
						existing.stroke_pos = color_to_oklab_pos(target_stroke)
						existing.stroke_vel = {}
					}
				}
				if existing.label_color_target != target_label_col {
					existing.label_color_from = existing.label_color_cur
					if !existing.label_color_active {
						existing.label_color_pos = color_to_oklab_pos(existing.label_color_cur)
					}
					existing.label_color_target = target_label_col
					existing.label_color_elapsed_ms = 0
					existing.label_color_active = existing.label_color_cur != target_label_col
					if !existing.label_color_active {
						existing.label_color_pos = color_to_oklab_pos(target_label_col)
						existing.label_color_vel = {}
					}
				}
			} else {
				existing.fill_from = target_fill
				existing.fill_pos = color_to_oklab_pos(target_fill)
				existing.fill_cur = target_fill
				existing.fill_target = target_fill
				existing.fill_vel = {}
				existing.fill_active = false
				existing.fill_elapsed_ms = 0

				existing.stroke_from = target_stroke
				existing.stroke_pos = color_to_oklab_pos(target_stroke)
				existing.stroke_cur = target_stroke
				existing.stroke_target = target_stroke
				existing.stroke_vel = {}
				existing.stroke_active = false
				existing.stroke_elapsed_ms = 0

				existing.label_color_from = target_label_col
				existing.label_color_pos = color_to_oklab_pos(target_label_col)
				existing.label_color_cur = target_label_col
				existing.label_color_target = target_label_col
				existing.label_color_vel = {}
				existing.label_color_active = false
				existing.label_color_elapsed_ms = 0
			}
		} else {
			tr := Transition_Track{
				seen               = true,
				curve              = spec.curve,
				props              = props,
				enter              = spec.enter,
				exit               = spec.exit,
				geom_from          = target_bounds,
				geom_cur           = target_bounds,
				geom_target        = target_bounds,
				opacity_from       = target_opacity,
				opacity_cur        = target_opacity,
				opacity_target     = target_opacity,
				fill_from          = target_fill,
				fill_pos           = color_to_oklab_pos(target_fill),
				fill_cur           = target_fill,
				fill_target        = target_fill,
				stroke_from        = target_stroke,
				stroke_pos         = color_to_oklab_pos(target_stroke),
				stroke_cur         = target_stroke,
				stroke_target      = target_stroke,
				label_color_from   = target_label_col,
				label_color_pos    = color_to_oklab_pos(target_label_col),
				label_color_cur    = target_label_col,
				label_color_target = target_label_col,
			}
			track_capture_snapshot(h, &tr, el, el_idx, spec.exit.enabled)

			// Play enter transition once for elements added after the first frame (#438).
			if !first_frame && spec.enter.enabled {
				enter_curve := dagda.transition_presence_curve(spec.enter, spec.curve)
				start_opacity := target_opacity * dagda.transition_clamp_opacity(spec.enter.opacity)
				if reduced {
					// Reduced motion suppresses movement/scale and replaces with a short fade.
					if math.abs(start_opacity - target_opacity) > 0.001 {
						tr.opacity_from = start_opacity
						tr.opacity_cur = start_opacity
						tr.opacity_target = target_opacity
						tr.opacity_active = true
						tr.in_enter = true
						tr.exit_reduced_fade = true
						tr.presence_curve = reduced_fade_curve(enter_curve)
					}
				} else {
					instant := enter_curve.kind != .Spring && enter_curve.duration_ms <= 0
					if !instant {
						start_bounds := dagda.transition_presence_rect(target_bounds, spec.enter, false)
						if rect_differs(start_bounds, target_bounds) {
							tr.geom_from = start_bounds
							tr.geom_cur = start_bounds
							tr.geom_target = target_bounds
							tr.geom_active = true
						}
						if math.abs(start_opacity - target_opacity) > 0.001 {
							tr.opacity_from = start_opacity
							tr.opacity_cur = start_opacity
							tr.opacity_target = target_opacity
							tr.opacity_active = true
						}
						if tr.geom_active || tr.opacity_active {
							tr.in_enter = true
							tr.presence_curve = enter_curve
						}
					}
				}
			}
			h.transitions.tracks[el.info.id] = tr
		}
	}

	// Start exit animations for departing elements with exit.enabled; prune others.
	stale: [dynamic]dagda.Object_Id
	defer delete(stale)
	active := 0
	for id in h.transitions.tracks {
		tr := &h.transitions.tracks[id]
		if !tr.seen {
			if tr.exiting {
				if track_is_active(tr^) {
					active += 1
				} else {
					append(&stale, id)
				}
				continue
			}
			if !first_frame && tr.exit.enabled {
				exit_curve := dagda.transition_presence_curve(tr.exit, tr.curve)
				end_opacity := tr.opacity_target * dagda.transition_clamp_opacity(tr.exit.opacity)
				// Freeze colour animations while leaving.
				tr.fill_active = false
				tr.stroke_active = false
				tr.label_color_active = false
				tr.in_enter = false
				tr.exit_reduced_fade = false

				if reduced {
					tr.geom_active = false
					tr.geom_target = tr.geom_cur
					tr.geom_vel = {}
					if math.abs(tr.opacity_cur - end_opacity) > 0.001 {
						tr.opacity_from = tr.opacity_cur
						tr.opacity_target = end_opacity
						tr.opacity_elapsed_ms = 0
						tr.opacity_active = true
						tr.exiting = true
						tr.exit_reduced_fade = true
						tr.presence_curve = reduced_fade_curve(exit_curve)
						active += 1
					} else {
						append(&stale, id)
					}
				} else {
					instant := exit_curve.kind != .Spring && exit_curve.duration_ms <= 0
					if !instant {
						end_bounds := dagda.transition_presence_rect(tr.geom_target, tr.exit, false)
						if rect_differs(tr.geom_cur, end_bounds) {
							tr.geom_from = tr.geom_cur
							tr.geom_target = end_bounds
							tr.geom_elapsed_ms = 0
							tr.geom_active = true
						} else {
							tr.geom_active = false
						}
						if math.abs(tr.opacity_cur - end_opacity) > 0.001 {
							tr.opacity_from = tr.opacity_cur
							tr.opacity_target = end_opacity
							tr.opacity_elapsed_ms = 0
							tr.opacity_active = true
						} else {
							tr.opacity_active = false
						}
						if tr.geom_active || tr.opacity_active {
							tr.exiting = true
							tr.presence_curve = exit_curve
							active += 1
						} else {
							append(&stale, id)
						}
					} else {
						append(&stale, id)
					}
				}
			} else {
				append(&stale, id)
			}
		} else if track_is_active(tr^) {
			active += 1
		}
	}
	for id in stale {
		if tr, ok := &h.transitions.tracks[id]; ok {
			track_destroy(tr)
		}
		delete_key(&h.transitions.tracks, id)
	}
	rebuild_exiting_order(&h.transitions)
	h.transitions.active_count = active
	transition_apply_to_frame(h)
}

// transition_apply_to_frame writes active animated geometry onto h.frame (and
// h.driver_frame when separate) so painting, pointer/editable hit-testing,
// driver inspect/tree, and element capture all agree mid-transition.
@(private = "package")
transition_apply_to_frame :: proc(h: ^Host) {
	if h == nil || len(h.transitions.tracks) == 0 {
		return
	}
	apply_slice :: proc(frame: ^dagda.Frame, tracks: map[dagda.Object_Id]Transition_Track) {
		for &el in frame.elements {
			if tr, ok := tracks[el.info.id]; ok {
				el.bounds = tr.geom_cur
				if frame.has_canvas {
					t := (frame.has_zoom && el.zoomed) ? frame.zoom_transform : frame.transform
					if t.scale > 0 {
						el.canvas_bounds = {
							x      = (tr.geom_cur.x - t.offset.x) / t.scale,
							y      = (tr.geom_cur.y - t.offset.y) / t.scale,
							width  = tr.geom_cur.width / t.scale,
							height = tr.geom_cur.height / t.scale,
						}
					}
				} else {
					el.canvas_bounds = tr.geom_cur
				}
			}
		}
	}
	apply_slice(&h.frame, h.transitions.tracks)
	if len(h.driver_frame.elements) > 0 {
		apply_slice(&h.driver_frame, h.transitions.tracks)
	}
}

@(private = "file")
step_color_spring :: proc(pos: ^[4]f32, vel: ^[4]f32, cur: ^dagda.Color, target: dagda.Color, curve: dagda.Transition_Curve, dt_sec: f32) -> bool {
	tgt := color_to_oklab_pos(target)
	p0, v0, s0 := dagda.transition_step_spring(pos[0], vel[0], tgt[0], curve, dt_sec, 0.0005, 0.005)
	p1, v1, s1 := dagda.transition_step_spring(pos[1], vel[1], tgt[1], curve, dt_sec, 0.0005, 0.005)
	p2, v2, s2 := dagda.transition_step_spring(pos[2], vel[2], tgt[2], curve, dt_sec, 0.0005, 0.005)
	p3, v3, s3 := dagda.transition_step_spring(pos[3], vel[3], tgt[3], curve, dt_sec, 0.0005, 0.005)
	pos^ = {p0, p1, p2, p3}
	vel^ = {v0, v1, v2, v3}
	if s0 && s1 && s2 && s3 {
		pos^ = tgt
		cur^ = target
		vel^ = {}
		return true
	}
	cur^ = dagda.oklab_premul_to_color(pos^)
	return false
}

// transition_advance steps all active transitions by dt_ms milliseconds.
// Returns true when any transition updated (and marks h.needs_redraw).
@(private = "package")
transition_advance :: proc(h: ^Host, dt_ms: f32) -> bool {
	if h == nil {
		return false
	}
	overlay_moved := overlay_motion_advance(h, dt_ms)
	if h.transitions.active_count == 0 {
		return overlay_moved
	}
	reduced := host_reduced_motion(h)
	valid_dt := !math.is_nan(dt_ms) && !math.is_inf(dt_ms) && dt_ms > 0
	dt_sec := valid_dt ? dt_ms / 1000.0 : f32(0)
	moved := false
	active := 0
	finished_exits: [dynamic]dagda.Object_Id
	defer delete(finished_exits)

	for id in h.transitions.tracks {
		tr := &h.transitions.tracks[id]
		if !track_is_active(tr^) {
			if tr.exiting {
				append(&finished_exits, id)
			}
			continue
		}

		if reduced && !tr.exit_reduced_fade {
			track_snap_all(tr)
			moved = true
			if tr.exiting {
				append(&finished_exits, id)
			}
			continue
		}
		if !valid_dt {
			active += 1
			continue
		}

		active_curve := (tr.in_enter || tr.exiting) ? tr.presence_curve : tr.curve

		if tr.geom_active {
			moved = true
			if active_curve.kind == .Spring {
				nx, vx, sx := dagda.transition_step_spring(tr.geom_cur.x, tr.geom_vel[0], tr.geom_target.x, active_curve, dt_sec)
				ny, vy, sy := dagda.transition_step_spring(tr.geom_cur.y, tr.geom_vel[1], tr.geom_target.y, active_curve, dt_sec)
				nw, vw, sw := dagda.transition_step_spring(tr.geom_cur.width, tr.geom_vel[2], tr.geom_target.width, active_curve, dt_sec)
				nh, vh, sh := dagda.transition_step_spring(tr.geom_cur.height, tr.geom_vel[3], tr.geom_target.height, active_curve, dt_sec)
				tr.geom_vel = {vx, vy, vw, vh}
				if sx && sy && sw && sh {
					tr.geom_cur = tr.geom_target
					tr.geom_vel = {}
					tr.geom_active = false
				} else {
					tr.geom_cur = {x = nx, y = ny, width = max(nw, 0), height = max(nh, 0)}
				}
			} else {
				tr.geom_elapsed_ms += dt_ms
				t, done := dagda.transition_eval_duration(active_curve, tr.geom_elapsed_ms)
				if done {
					tr.geom_cur = tr.geom_target
					tr.geom_active = false
				} else {
					tr.geom_cur = dagda.transition_lerp_rect(tr.geom_from, tr.geom_target, t)
				}
			}
		}

		if tr.opacity_active {
			moved = true
			if active_curve.kind == .Spring {
				no, vo, so := dagda.transition_step_spring(tr.opacity_cur, tr.opacity_vel, tr.opacity_target, active_curve, dt_sec, 0.002, 0.01)
				tr.opacity_vel = vo
				if so {
					tr.opacity_cur = tr.opacity_target
					tr.opacity_vel = 0
					tr.opacity_active = false
				} else {
					tr.opacity_cur = clamp(no, 0, 1)
				}
			} else {
				tr.opacity_elapsed_ms += dt_ms
				t, done := dagda.transition_eval_duration(active_curve, tr.opacity_elapsed_ms)
				if done {
					tr.opacity_cur = tr.opacity_target
					tr.opacity_active = false
				} else {
					tr.opacity_cur = clamp(dagda.transition_lerp_f32(tr.opacity_from, tr.opacity_target, t), 0, 1)
				}
			}
		}

		if tr.fill_active {
			moved = true
			if tr.curve.kind == .Spring {
				if step_color_spring(&tr.fill_pos, &tr.fill_vel, &tr.fill_cur, tr.fill_target, tr.curve, dt_sec) {
					tr.fill_active = false
				}
			} else {
				tr.fill_elapsed_ms += dt_ms
				t, done := dagda.transition_eval_duration(tr.curve, tr.fill_elapsed_ms)
				if done {
					tr.fill_cur = tr.fill_target
					tr.fill_pos = color_to_oklab_pos(tr.fill_target)
					tr.fill_active = false
				} else {
					tr.fill_cur = dagda.transition_lerp_color(tr.fill_from, tr.fill_target, t)
					tr.fill_pos = color_to_oklab_pos(tr.fill_cur)
				}
			}
		}

		if tr.stroke_active {
			moved = true
			if tr.curve.kind == .Spring {
				if step_color_spring(&tr.stroke_pos, &tr.stroke_vel, &tr.stroke_cur, tr.stroke_target, tr.curve, dt_sec) {
					tr.stroke_active = false
				}
			} else {
				tr.stroke_elapsed_ms += dt_ms
				t, done := dagda.transition_eval_duration(tr.curve, tr.stroke_elapsed_ms)
				if done {
					tr.stroke_cur = tr.stroke_target
					tr.stroke_pos = color_to_oklab_pos(tr.stroke_target)
					tr.stroke_active = false
				} else {
					tr.stroke_cur = dagda.transition_lerp_color(tr.stroke_from, tr.stroke_target, t)
					tr.stroke_pos = color_to_oklab_pos(tr.stroke_cur)
				}
			}
		}

		if tr.label_color_active {
			moved = true
			if tr.curve.kind == .Spring {
				if step_color_spring(&tr.label_color_pos, &tr.label_color_vel, &tr.label_color_cur, tr.label_color_target, tr.curve, dt_sec) {
					tr.label_color_active = false
				}
			} else {
				tr.label_color_elapsed_ms += dt_ms
				t, done := dagda.transition_eval_duration(tr.curve, tr.label_color_elapsed_ms)
				if done {
					tr.label_color_cur = tr.label_color_target
					tr.label_color_pos = color_to_oklab_pos(tr.label_color_target)
					tr.label_color_active = false
				} else {
					tr.label_color_cur = dagda.transition_lerp_color(tr.label_color_from, tr.label_color_target, t)
					tr.label_color_pos = color_to_oklab_pos(tr.label_color_cur)
				}
			}
		}

		if track_is_active(tr^) {
			active += 1
		} else {
			tr.in_enter = false
			tr.exit_reduced_fade = false
			if tr.exiting {
				append(&finished_exits, id)
			}
		}
	}

	if len(finished_exits) > 0 {
		moved = true
		for id in finished_exits {
			if tr, ok := &h.transitions.tracks[id]; ok {
				track_destroy(tr)
			}
			delete_key(&h.transitions.tracks, id)
		}
		rebuild_exiting_order(&h.transitions)
	}

	h.transitions.active_count = active
	if moved {
		transition_apply_to_frame(h)
		if len(h.app.graphics) > 0 {
			_ = host_resolve_line_extents(h)
		}
		h.needs_redraw = true
	}
	return moved || overlay_moved
}

// transition_draw_exiting_one paints one exiting element by ID. Exiting
// elements are absent from h.frame and h.driver_frame so they take no input,
// are not hit-testable, and have no accessibility or inspect node (#438).
@(private = "package")
transition_draw_exiting_one :: proc(
	h: ^Host,
	id: dagda.Object_Id,
	output_clip: sdl.Rect,
	scale_x, scale_y: f32,
	canvas_clip_px, zoom_clip_px: sdl.Rect,
) {
	if h == nil {
		return
	}
	r := h.renderer
	tr, ok := h.transitions.tracks[id]
	if !ok || !tr.exiting || tr.opacity_cur <= 0 {
		return
	}
	el := tr.snap_el
	el.text = tr.snap_text
	el.bounds = tr.geom_cur
	el_opacity := tr.opacity_cur
	if !(el.bounds.width > 0 && el.bounds.height > 0) && el.kind != .Line {
		return
	}
	// Match host clip setup for canvas / scroll container clips.
	clip := output_clip
	if h.frame.has_canvas {
		clip = intersect_sdl_rect(clip, h.frame.has_zoom && el.zoomed ? zoom_clip_px : canvas_clip_px)
	}
	if el.has_clip {
		cr := el.clip_window
		clip = intersect_sdl_rect(clip, canvas_clip_rect(scale_frect({cr.x, cr.y, cr.width, cr.height}, scale_x, scale_y)))
	}
	if clip.w <= 0 || clip.h <= 0 {
		return
	}
	host_set_clip(h, clip)

	rect := sdl.FRect{x = el.bounds.x, y = el.bounds.y, w = el.bounds.width, h = el.bounds.height}
	rect_px := scale_frect(rect, scale_x, scale_y)
	el_text_scale := frame_text_scale(h.frame, el.zoomed)
	switch el.kind {
	case .Custom:
		custom_paint(h, el, rect_px, scale_x, scale_y, el_opacity)
	case .Rectangle, .Ellipse, .Line, .Image, .Path:
		graphic_draw(h, el, rect_px, scale_x, scale_y, el_opacity)
	case .Frame, .Handle:
		if el.kind == .Frame && tr.snap_frame_stroke {
			graphic_draw(h, el, rect_px, scale_x, scale_y, el_opacity)
			break
		}
		col: sdl.Color
		switch tr.snap_dec_role {
		case .Default:   col = {200, 207, 219, 255}
		case .Selection: col = {118, 176, 255, 255}
		case .Muted:     col = {126, 136, 154, 255}
		}
		col = transition_scale_sdl_alpha(col, el_opacity)
		old_blend: sdl.BlendMode
		sdl.GetRenderDrawBlendMode(r, &old_blend)
		sdl.SetRenderDrawBlendMode(r, sdl.BLENDMODE_BLEND)
		sdl.SetRenderDrawColor(r, col.r, col.g, col.b, col.a)
		if el.kind == .Frame {
			stroke_rect_snapped(r, rect_px)
		} else {
			side := min(rect.w, rect.h)
			sq := scale_frect({rect.x + (rect.w - side) / 2, rect.y + (rect.h - side) / 2, side, side}, scale_x, scale_y)
			fill_rect_snapped(r, sq)
		}
		sdl.SetRenderDrawBlendMode(r, old_blend)
	case .Label:
		if tr.snap_rotation != 0 && draw_rotated_label(h, el, rect_px, tr.snap_rotation, false, scale_x, scale_y, el_opacity) {
			// Painted rotated with snapshotted angle.
		} else {
			label_draw(h, el.bounds, el.text, tr.snap_label_style, scale_x, scale_y, el.info.id, true, el_opacity)
		}
	case .Button:
		button_draw(h, el, rect, rect_px, el_text_scale, scale_x, scale_y, el_opacity)
	}
}

@(private = "package")
transition_rotation_of :: proc(h: ^Host, id: dagda.Object_Id) -> f32 {
	if h == nil {
		return 0
	}
	if a := dagda.rotation_of(h.frame, id); a != 0 {
		return a
	}
	if tr, ok := h.transitions.tracks[id]; ok && tr.exiting {
		return tr.snap_rotation
	}
	return 0
}

@(private = "package")
transition_bounds_of :: proc(h: ^Host, id: dagda.Object_Id, fallback: dagda.Rect) -> dagda.Rect {
	if h == nil || len(h.transitions.tracks) == 0 {
		return fallback
	}
	if tr, ok := h.transitions.tracks[id]; ok && tr.geom_active {
		return tr.geom_cur
	}
	return fallback
}

@(private = "package")
transition_opacity_of :: proc(h: ^Host, id: dagda.Object_Id) -> f32 {
	if h == nil {
		return 1
	}
	if len(h.transitions.tracks) > 0 {
		if tr, ok := h.transitions.tracks[id]; ok && tr.opacity_active {
			return tr.opacity_cur
		}
	}
	if len(h.app.opacities) == 0 {
		return 1
	}
	return opacity_target_of(h.app.opacities, id)
}

@(private = "package")
transition_scale_color_alpha :: proc(c: dagda.Color, opacity: f32) -> dagda.Color {
	if opacity >= 1 {
		return c
	}
	if opacity <= 0 {
		return {c.r, c.g, c.b, 0}
	}
	return {c.r, c.g, c.b, u8(clamp(math.round(f32(c.a) * opacity), 0, 255))}
}

@(private = "package")
transition_scale_sdl_alpha :: proc(c: sdl.Color, opacity: f32) -> sdl.Color {
	if opacity >= 1 {
		return c
	}
	if opacity <= 0 {
		return {c.r, c.g, c.b, 0}
	}
	return {c.r, c.g, c.b, u8(clamp(math.round(f32(c.a) * opacity), 0, 255))}
}

@(private = "package")
transition_graphic_of :: proc(h: ^Host, id: dagda.Object_Id, g: Graphic, opacity: f32) -> Graphic {
	out := g
	if h != nil && len(h.transitions.tracks) > 0 {
		if tr, ok := h.transitions.tracks[id]; ok {
			if tr.fill_active {
				out.fill = tr.fill_cur
			}
			if tr.stroke_active {
				out.stroke = tr.stroke_cur
			}
		}
	}
	if opacity < 1 {
		out.fill = transition_scale_color_alpha(out.fill, opacity)
		out.stroke = transition_scale_color_alpha(out.stroke, opacity)
	}
	return out
}

@(private = "package")
transition_label_style_of :: proc(h: ^Host, id: dagda.Object_Id, style: dagda.Label_Style, opacity: f32) -> dagda.Label_Style {
	out := style
	if h != nil && len(h.transitions.tracks) > 0 {
		if tr, ok := h.transitions.tracks[id]; ok && tr.label_color_active {
			out.color = tr.label_color_cur
		}
	}
	if opacity < 1 {
		base := out.color.? or_else (host_palette(h).label_text.? or_else dagda.Color{240, 244, 250, 255})
		out.color = transition_scale_color_alpha(base, opacity)
	}
	return out
}
