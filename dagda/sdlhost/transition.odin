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
	tracks:       map[dagda.Object_Id]Transition_Track,
	active_count: int,
}

@(private = "package")
transition_state_destroy :: proc(ts: ^Transition_State) {
	if ts == nil {
		return
	}
	delete(ts.tracks)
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
	style := dagda.label_style_of(h.frame, id)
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
color_to_f32x4 :: proc(c: dagda.Color) -> [4]f32 {
	return {f32(c.r), f32(c.g), f32(c.b), f32(c.a)}
}

@(private = "file")
track_snap_all :: proc(tr: ^Transition_Track) {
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
	tr.fill_pos = color_to_f32x4(tr.fill_target)
	tr.fill_vel = {}
	tr.fill_active = false
	tr.fill_elapsed_ms = 0

	tr.stroke_cur = tr.stroke_target
	tr.stroke_from = tr.stroke_target
	tr.stroke_pos = color_to_f32x4(tr.stroke_target)
	tr.stroke_vel = {}
	tr.stroke_active = false
	tr.stroke_elapsed_ms = 0

	tr.label_color_cur = tr.label_color_target
	tr.label_color_from = tr.label_color_target
	tr.label_color_pos = color_to_f32x4(tr.label_color_target)
	tr.label_color_vel = {}
	tr.label_color_active = false
	tr.label_color_elapsed_ms = 0
}

// transition_sync reconciles per-element transition targets after a frame
// rebuild. Newly appearing IDs start at their target; existing IDs smoothly
// retarget from their current animated state unless reduced motion is active.
@(private = "package")
transition_sync :: proc(h: ^Host) {
	if h == nil {
		return
	}
	if len(h.app.transitions) == 0 && len(h.transitions.tracks) == 0 {
		h.transitions.active_count = 0
		return
	}

	for id in h.transitions.tracks {
		tr := &h.transitions.tracks[id]
		tr.seen = false
	}

	reduced := host_reduced_motion(h)

	for el in h.frame.elements {
		spec, has_spec := transition_spec_of(h.app.transitions, el.info.id)
		if !has_spec {
			continue
		}
		props := dagda.transition_effective_properties(spec.properties)
		target_bounds := el.bounds
		target_opacity := opacity_target_of(h.app.opacities, el.info.id)
		target_fill, target_stroke := graphic_colors_target_of(h.app.graphics, el.info.id)
		target_label_col := label_color_target_of(h, el.info.id)

		if existing, found := &h.transitions.tracks[el.info.id]; found {
			existing.seen = true
			existing.curve = spec.curve
			existing.props = props

			instant := reduced || (spec.curve.kind != .Spring && spec.curve.duration_ms <= 0)

			// Geometry
			if .Geometry in props && !instant {
				if rect_differs(existing.geom_target, target_bounds) {
					existing.geom_from = existing.geom_cur
					existing.geom_target = target_bounds
					existing.geom_elapsed_ms = 0
					existing.geom_active = rect_differs(existing.geom_cur, target_bounds)
					if !existing.geom_active {
						existing.geom_cur = target_bounds
						existing.geom_vel = {}
					}
				}
			} else {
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
					existing.opacity_from = existing.opacity_cur
					existing.opacity_target = target_opacity
					existing.opacity_elapsed_ms = 0
					existing.opacity_active = math.abs(existing.opacity_cur - target_opacity) > 0.001
					if !existing.opacity_active {
						existing.opacity_cur = target_opacity
						existing.opacity_vel = 0
					}
				}
			} else {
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
						existing.fill_pos = color_to_f32x4(existing.fill_cur)
					}
					existing.fill_target = target_fill
					existing.fill_elapsed_ms = 0
					existing.fill_active = existing.fill_cur != target_fill
					if !existing.fill_active {
						existing.fill_pos = color_to_f32x4(target_fill)
						existing.fill_vel = {}
					}
				}
				if existing.stroke_target != target_stroke {
					existing.stroke_from = existing.stroke_cur
					if !existing.stroke_active {
						existing.stroke_pos = color_to_f32x4(existing.stroke_cur)
					}
					existing.stroke_target = target_stroke
					existing.stroke_elapsed_ms = 0
					existing.stroke_active = existing.stroke_cur != target_stroke
					if !existing.stroke_active {
						existing.stroke_pos = color_to_f32x4(target_stroke)
						existing.stroke_vel = {}
					}
				}
				if existing.label_color_target != target_label_col {
					existing.label_color_from = existing.label_color_cur
					if !existing.label_color_active {
						existing.label_color_pos = color_to_f32x4(existing.label_color_cur)
					}
					existing.label_color_target = target_label_col
					existing.label_color_elapsed_ms = 0
					existing.label_color_active = existing.label_color_cur != target_label_col
					if !existing.label_color_active {
						existing.label_color_pos = color_to_f32x4(target_label_col)
						existing.label_color_vel = {}
					}
				}
			} else {
				existing.fill_from = target_fill
				existing.fill_pos = color_to_f32x4(target_fill)
				existing.fill_cur = target_fill
				existing.fill_target = target_fill
				existing.fill_vel = {}
				existing.fill_active = false
				existing.fill_elapsed_ms = 0

				existing.stroke_from = target_stroke
				existing.stroke_pos = color_to_f32x4(target_stroke)
				existing.stroke_cur = target_stroke
				existing.stroke_target = target_stroke
				existing.stroke_vel = {}
				existing.stroke_active = false
				existing.stroke_elapsed_ms = 0

				existing.label_color_from = target_label_col
				existing.label_color_pos = color_to_f32x4(target_label_col)
				existing.label_color_cur = target_label_col
				existing.label_color_target = target_label_col
				existing.label_color_vel = {}
				existing.label_color_active = false
				existing.label_color_elapsed_ms = 0
			}
		} else {
			h.transitions.tracks[el.info.id] = {
				seen               = true,
				curve              = spec.curve,
				props              = props,
				geom_from          = target_bounds,
				geom_cur           = target_bounds,
				geom_target        = target_bounds,
				opacity_from       = target_opacity,
				opacity_cur        = target_opacity,
				opacity_target     = target_opacity,
				fill_from          = target_fill,
				fill_pos           = color_to_f32x4(target_fill),
				fill_cur           = target_fill,
				fill_target        = target_fill,
				stroke_from        = target_stroke,
				stroke_pos         = color_to_f32x4(target_stroke),
				stroke_cur         = target_stroke,
				stroke_target      = target_stroke,
				label_color_from   = target_label_col,
				label_color_pos    = color_to_f32x4(target_label_col),
				label_color_cur    = target_label_col,
				label_color_target = target_label_col,
			}
		}
	}

	// Prune tracks whose elements are no longer present or opted out.
	stale: [dynamic]dagda.Object_Id
	defer delete(stale)
	active := 0
	for id, tr in h.transitions.tracks {
		if !tr.seen {
			append(&stale, id)
		} else if track_is_active(tr) {
			active += 1
		}
	}
	for id in stale {
		delete_key(&h.transitions.tracks, id)
	}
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
	r, vr, sr := dagda.transition_step_spring(pos[0], vel[0], f32(target.r), curve, dt_sec, 0.25, 0.5)
	g, vg, sg := dagda.transition_step_spring(pos[1], vel[1], f32(target.g), curve, dt_sec, 0.25, 0.5)
	b, vb, sb := dagda.transition_step_spring(pos[2], vel[2], f32(target.b), curve, dt_sec, 0.25, 0.5)
	a, va, sa := dagda.transition_step_spring(pos[3], vel[3], f32(target.a), curve, dt_sec, 0.25, 0.5)
	pos^ = {r, g, b, a}
	vel^ = {vr, vg, vb, va}
	if sr && sg && sb && sa {
		pos^ = color_to_f32x4(target)
		cur^ = target
		vel^ = {}
		return true
	}
	cur^ = {
		r = u8(clamp(math.round(r), 0, 255)),
		g = u8(clamp(math.round(g), 0, 255)),
		b = u8(clamp(math.round(b), 0, 255)),
		a = u8(clamp(math.round(a), 0, 255)),
	}
	return false
}

// transition_advance steps all active transitions by dt_ms milliseconds.
// Returns true when any transition updated (and marks h.needs_redraw).
@(private = "package")
transition_advance :: proc(h: ^Host, dt_ms: f32) -> bool {
	if h == nil || h.transitions.active_count == 0 {
		return false
	}
	if host_reduced_motion(h) {
		for id in h.transitions.tracks {
			tr := &h.transitions.tracks[id]
			track_snap_all(tr)
		}
		h.transitions.active_count = 0
		transition_apply_to_frame(h)
		if len(h.app.graphics) > 0 {
			_ = host_resolve_line_extents(h)
		}
		h.needs_redraw = true
		return true
	}
	if math.is_nan(dt_ms) || math.is_inf(dt_ms) || dt_ms <= 0 {
		return false
	}
	dt_sec := dt_ms / 1000.0
	moved := false
	active := 0

	for id in h.transitions.tracks {
		tr := &h.transitions.tracks[id]
		if tr.geom_active {
			moved = true
			if tr.curve.kind == .Spring {
				nx, vx, sx := dagda.transition_step_spring(tr.geom_cur.x, tr.geom_vel[0], tr.geom_target.x, tr.curve, dt_sec)
				ny, vy, sy := dagda.transition_step_spring(tr.geom_cur.y, tr.geom_vel[1], tr.geom_target.y, tr.curve, dt_sec)
				nw, vw, sw := dagda.transition_step_spring(tr.geom_cur.width, tr.geom_vel[2], tr.geom_target.width, tr.curve, dt_sec)
				nh, vh, sh := dagda.transition_step_spring(tr.geom_cur.height, tr.geom_vel[3], tr.geom_target.height, tr.curve, dt_sec)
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
				t, done := dagda.transition_eval_duration(tr.curve, tr.geom_elapsed_ms)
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
			if tr.curve.kind == .Spring {
				no, vo, so := dagda.transition_step_spring(tr.opacity_cur, tr.opacity_vel, tr.opacity_target, tr.curve, dt_sec, 0.002, 0.01)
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
				t, done := dagda.transition_eval_duration(tr.curve, tr.opacity_elapsed_ms)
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
					tr.fill_pos = color_to_f32x4(tr.fill_target)
					tr.fill_active = false
				} else {
					tr.fill_cur = dagda.transition_lerp_color(tr.fill_from, tr.fill_target, t)
					tr.fill_pos = color_to_f32x4(tr.fill_cur)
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
					tr.stroke_pos = color_to_f32x4(tr.stroke_target)
					tr.stroke_active = false
				} else {
					tr.stroke_cur = dagda.transition_lerp_color(tr.stroke_from, tr.stroke_target, t)
					tr.stroke_pos = color_to_f32x4(tr.stroke_cur)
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
					tr.label_color_pos = color_to_f32x4(tr.label_color_target)
					tr.label_color_active = false
				} else {
					tr.label_color_cur = dagda.transition_lerp_color(tr.label_color_from, tr.label_color_target, t)
					tr.label_color_pos = color_to_f32x4(tr.label_color_cur)
				}
			}
		}

		if track_is_active(tr^) {
			active += 1
		}
	}

	h.transitions.active_count = active
	if moved {
		transition_apply_to_frame(h)
		if len(h.app.graphics) > 0 {
			_ = host_resolve_line_extents(h)
		}
		h.needs_redraw = true
	}
	return moved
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
