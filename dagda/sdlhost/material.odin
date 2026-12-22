package sdlhost

import "core:c"
import "core:fmt"
import "core:math"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// Native window materials and transparent windows (#439).
//
// Coordinates OS-level window backdrops (Windows 11 Mica/Mica Alt/Acrylic,
// macOS NSVisualEffectView vibrancy, Linux Wayland/X11 compositor and KDE
// blur), live reduce_transparency fallback, per-region material tracking,
// and the `window-info` driver operation.
//
// Headless runs (--snap, --tree), dummy/offscreen video drivers, unsupported
// OS versions, and System_Appearance.reduce_transparency == true always fall
// back to .None (opaque) so captures remain deterministic and accessible.

@(private = "package")
Material_Resolved_Region :: struct {
	bounds:        dagda.Rect, // logical window coordinates
	material:      dagda.Window_Material,
	corner_radius: f32,
}

@(private = "package")
Material_State :: struct {
	initialized:        bool,
	requested:          dagda.Window_Material,
	has_override:       bool,
	active:             dagda.Window_Material,
	transparent:        bool,
	window_transparent: bool,
	applied:            bool,
	last_requested:     dagda.Window_Material,
	last_dark:          bool,
	last_reduce:        bool,
	last_viewport:      dagda.Size,
	resolved_regions:   [dynamic]Material_Resolved_Region,
	last_regions:       [dynamic]Material_Resolved_Region,
	platform:           Material_Platform_State,
}

// set_window_material changes the current window's requested native material
// on the host thread (for example from App.handle or App.on_appearance).
// Takes effect immediately; rebuild the frame (return true from the handler or
// call request_rebuild) so translucent skin tokens update with it.
set_window_material :: proc(material: dagda.Window_Material) {
	h := dispatch_host != nil ? dispatch_host : callback_host
	if h == nil {
		return
	}
	h.material.requested = material
	h.material.has_override = true
	material_invalidate(h)
	material_sync(h)
	damage_invalidate_all(&h.damage)
	h.needs_redraw = true
}

// set_window_material_for changes window id's requested native material in a
// multi-window session on the host thread.
set_window_material_for :: proc(session: ^Window_Session, id: Window_Id, material: dagda.Window_Material) -> bool {
	if session == nil {
		return false
	}
	for w in session.windows {
		if !w.closing && w.id == id {
			h := &w.host
			h.material.requested = material
			h.material.has_override = true
			material_invalidate(h)
			material_sync(h)
			damage_invalidate_all(&h.damage)
			h.needs_redraw = true
			return true
		}
	}
	return false
}

// window_material_requested returns the material currently requested by the
// active host window, or .None outside a live host.
window_material_requested :: proc() -> dagda.Window_Material {
	h := dispatch_host != nil ? dispatch_host : callback_host
	return material_requested_of(h)
}

// window_material_active returns the native window material currently active
// on the host window. Always returns .None outside a live host, on headless /
// --snap / dummy / offscreen runs, when reduce_transparency is true, or when
// the OS declined the backdrop.
window_material_active :: proc() -> dagda.Window_Material {
	h := dispatch_host != nil ? dispatch_host : callback_host
	return material_active_of(h)
}

// window_is_transparent reports whether the active host window is currently
// compositing with a transparent backdrop (false when headless, opaque, or
// reduce_transparency is enabled).
window_is_transparent :: proc() -> bool {
	h := dispatch_host != nil ? dispatch_host : callback_host
	return material_transparent_of(h)
}

@(private = "package")
material_requested_of :: proc(h: ^Host) -> dagda.Window_Material {
	if h == nil {
		return .None
	}
	if h.material.has_override {
		return h.material.requested
	}
	return h.app.window_material
}

@(private = "package")
material_active_of :: proc(h: ^Host) -> dagda.Window_Material {
	if h == nil {
		return .None
	}
	return h.material.active
}

@(private = "package")
material_transparent_of :: proc(h: ^Host) -> bool {
	if h == nil {
		return false
	}
	return h.material.transparent
}

@(private = "package")
host_material_clears_transparent :: proc(h: ^Host) -> bool {
	return h != nil && h.material.transparent
}

// material_wants_transparent_window reports whether a new SDL window should
// request SDL_WINDOW_TRANSPARENT. Headless and dummy/offscreen runs never do,
// keeping snapshots deterministic and opaque.
@(private = "package")
material_wants_transparent_window :: proc(app: App, deterministic: bool) -> bool {
	if deterministic {
		return false
	}
	if app.transparent_window || app.window_material != .None {
		return true
	}
	for r in app.material_regions {
		if r.material != .None {
			return true
		}
	}
	return false
}

@(private = "file")
material_regions_equal :: proc(a, b: []Material_Resolved_Region) -> bool {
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
material_resolve_regions :: proc(h: ^Host) {
	clear(&h.material.resolved_regions)
	if h == nil || len(h.app.material_regions) == 0 {
		return
	}
	for reg in h.app.material_regions {
		if reg.material == .None {
			continue
		}
		rect: dagda.Rect
		if reg.bounds.width > 0 && reg.bounds.height > 0 {
			if h.frame.has_canvas {
				t := h.frame.transform
				rect = {
					x      = t.offset.x + reg.bounds.x * t.scale,
					y      = t.offset.y + reg.bounds.y * t.scale,
					width  = reg.bounds.width * t.scale,
					height = reg.bounds.height * t.scale,
				}
			} else {
				rect = reg.bounds
			}
		} else if el, found := dagda.find(h.frame, reg.id); found {
			rect = el.bounds
		} else {
			continue
		}
		if rect.width <= 0 || rect.height <= 0 {
			continue
		}
		cr := reg.corner_radius > 0 ? reg.corner_radius : 0
		if h.frame.has_canvas && reg.bounds.width > 0 && reg.bounds.height > 0 && cr > 0 {
			cr *= h.frame.transform.scale
		}
		append(&h.material.resolved_regions, Material_Resolved_Region{
			bounds        = rect,
			material      = reg.material,
			corner_radius = cr,
		})
	}
}

@(private = "package")
material_init :: proc(h: ^Host, deterministic: bool) {
	if h == nil {
		return
	}
	h.material.initialized = true
	if !h.material.has_override {
		h.material.requested = h.app.window_material
	}
	drv := sdl.GetCurrentVideoDriver()
	drv_str := drv != nil ? string(drv) : ""
	headless := deterministic || h.appearance.headless || appearance_is_headless_driver(drv_str)
	h.material.window_transparent = !headless && h.window != nil && (.TRANSPARENT in sdl.GetWindowFlags(h.window))
	h.material.applied = false
	material_sync(h)
}

@(private = "package")
material_invalidate :: proc(h: ^Host) {
	if h != nil {
		h.material.applied = false
	}
}

// material_sync reconciles the OS window's native material with the requested
// material, resolved material_regions, color scheme, viewport size, and
// reduce_transparency preference. O(1) no-op when nothing changed.
@(private = "package")
material_sync :: proc(h: ^Host) {
	if h == nil {
		return
	}
	requested := material_requested_of(h)
	reduce := h.appearance.initialized && h.appearance.current.reduce_transparency
	dark := !h.appearance.initialized || h.appearance.current.color_scheme != .Light
	drv := sdl.GetCurrentVideoDriver()
	drv_str := drv != nil ? string(drv) : ""
	headless := h.appearance.headless || h.window == nil || appearance_is_headless_driver(drv_str)

	material_resolve_regions(h)

	if h.material.applied &&
	   h.material.last_requested == requested &&
	   h.material.last_dark == dark &&
	   h.material.last_reduce == reduce &&
	   h.material.last_viewport == h.viewport &&
	   material_regions_equal(h.material.resolved_regions[:], h.material.last_regions[:]) {
		return
	}

	prev_active := h.material.active
	prev_transparent := h.material.transparent

	if headless || reduce {
		material_platform_clear(h)
		h.material.active = .None
		h.material.transparent = false
	} else {
		applied_mat := material_platform_apply(h, requested, dark, h.material.resolved_regions[:])
		h.material.active = applied_mat
		has_active_regions := len(h.material.resolved_regions) > 0 && applied_mat != .None
		h.material.transparent = h.material.window_transparent &&
			(h.app.transparent_window || applied_mat != .None || has_active_regions)
	}

	h.material.last_requested = requested
	h.material.last_dark = dark
	h.material.last_reduce = reduce
	h.material.last_viewport = h.viewport
	clear(&h.material.last_regions)
	for reg in h.material.resolved_regions {
		append(&h.material.last_regions, reg)
	}
	h.material.applied = true

	if h.material.active != prev_active || h.material.transparent != prev_transparent {
		damage_invalidate_all(&h.damage)
		h.needs_redraw = true
	}
}

@(private = "package")
material_destroy :: proc(h: ^Host) {
	if h == nil {
		return
	}
	material_platform_destroy(h)
	delete(h.material.resolved_regions)
	delete(h.material.last_regions)
	h.material.resolved_regions = nil
	h.material.last_regions = nil
	h.material.active = .None
	h.material.transparent = false
	h.material.applied = false
}

// host_material_clear_regions punches transparent alpha (0,0,0,0) into active
// material_regions before elements paint on top of them, so per-region native
// materials (e.g. a translucent sidebar on an otherwise opaque window) show
// through cleanly in both full and partial dirty-region repaints.
@(private = "package")
host_material_clear_regions :: proc(
	h: ^Host,
	region_clip: sdl.Rect,
	scale_x, scale_y: f32,
	canvas_clip_px: sdl.Rect,
) {
	if !host_material_clears_transparent(h) || len(h.material.resolved_regions) == 0 {
		return
	}
	r := h.renderer
	old_blend: sdl.BlendMode
	_ = sdl.GetRenderDrawBlendMode(r, &old_blend)
	_ = sdl.SetRenderDrawBlendMode(r, sdl.BLENDMODE_NONE)
	sdl.SetRenderDrawColor(r, 0, 0, 0, 0)
	for reg in h.material.resolved_regions {
		px := sdl.Rect{
			x = c.int(math.floor(reg.bounds.x * scale_x)),
			y = c.int(math.floor(reg.bounds.y * scale_y)),
			w = c.int(math.ceil(reg.bounds.width * scale_x)),
			h = c.int(math.ceil(reg.bounds.height * scale_y)),
		}
		clipped := intersect_sdl_rect(px, region_clip)
		if h.frame.has_canvas {
			clipped = intersect_sdl_rect(clipped, canvas_clip_px)
		}
		if clipped.w <= 0 || clipped.h <= 0 {
			continue
		}
		fill_rect_snapped(r, {f32(clipped.x), f32(clipped.y), f32(clipped.w), f32(clipped.h)})
	}
	_ = sdl.SetRenderDrawBlendMode(r, old_blend)
}

// --- Driver op: {"op":"window-info"} (.Read) ---

@(private = "package")
material_register_ops :: proc(srv: ^driver.Server, h: ^Host) -> driver.Host_Op_Error {
	if srv == nil || h == nil {
		return .Invalid
	}
	return driver.server_register_op(srv, {
		name   = "window-info",
		access = .Read,
		ctx    = h,
		handle = host_driver_window_info_op,
	})
}

@(private = "package")
host_driver_window_info_op :: proc(ctx: rawptr, frame: dagda.Frame, req: driver.Request) -> (reply: string, applied: bool) {
	_ = frame
	_ = req
	h := (^Host)(ctx)
	if h == nil {
		return driver.reply_error("Host_Unavailable"), false
	}

	drv := sdl.GetCurrentVideoDriver()
	drv_str := drv != nil ? string(drv) : "unknown"
	ww, wh: i32
	pw, ph: i32
	density: f32 = 1.0
	display_scale: f32 = 1.0
	content_scale: f32 = 1.0
	focused := false
	fullscreen := false
	if h.window != nil {
		if lw, lh, ok := window_logical_size(h.window); ok {
			ww, wh = i32(math.round(lw)), i32(math.round(lh))
		}
		_ = sdl.GetWindowSizeInPixels(h.window, &pw, &ph)
		density = sdl.GetWindowPixelDensity(h.window)
		display_scale = sdl.GetWindowDisplayScale(h.window)
		content_scale = window_content_scale(h.window)
		flags := sdl.GetWindowFlags(h.window)
		focused = .INPUT_FOCUS in flags
		fullscreen = .FULLSCREEN in flags
	}

	req_mat := material_requested_of(h)
	act_mat := material_active_of(h)
	trans := material_transparent_of(h)
	reduce := h.appearance.initialized && h.appearance.current.reduce_transparency

	b: strings.Builder
	strings.builder_init(&b)
	strings.write_string(&b, `{"ok":true,"driver":`)
	driver.write_json_string(&b, drv_str)
	fmt.sbprintf(&b, `,"width":%d,"height":%d,"pixel_width":%d,"pixel_height":%d,"density":`, ww, wh, pw, ph)
	driver.write_f32_exact(&b, density)
	strings.write_string(&b, `,"display_scale":`)
	driver.write_f32_exact(&b, display_scale)
	strings.write_string(&b, `,"content_scale":`)
	driver.write_f32_exact(&b, content_scale)
	strings.write_string(&b, focused ? `,"focused":true` : `,"focused":false`)
	strings.write_string(&b, fullscreen ? `,"fullscreen":true` : `,"fullscreen":false`)
	strings.write_string(&b, trans ? `,"transparent":true` : `,"transparent":false`)
	strings.write_string(&b, reduce ? `,"reduce_transparency":true` : `,"reduce_transparency":false`)
	strings.write_string(&b, `,"material_requested":`)
	driver.write_json_string(&b, dagda.window_material_name(req_mat))
	strings.write_string(&b, `,"material_active":`)
	driver.write_json_string(&b, dagda.window_material_name(act_mat))
	strings.write_string(&b, `,"material_regions":[`)
	for reg, i in h.material.resolved_regions {
		if i > 0 {
			strings.write_byte(&b, ',')
		}
		strings.write_string(&b, `{"material":`)
		driver.write_json_string(&b, dagda.window_material_name(reg.material))
		strings.write_string(&b, `,"x":`)
		driver.write_f32_exact(&b, reg.bounds.x)
		strings.write_string(&b, `,"y":`)
		driver.write_f32_exact(&b, reg.bounds.y)
		strings.write_string(&b, `,"width":`)
		driver.write_f32_exact(&b, reg.bounds.width)
		strings.write_string(&b, `,"height":`)
		driver.write_f32_exact(&b, reg.bounds.height)
		strings.write_byte(&b, '}')
	}
	strings.write_string(&b, "]}")
	return strings.to_string(b), false
}
