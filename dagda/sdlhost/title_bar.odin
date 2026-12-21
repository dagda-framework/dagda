package sdlhost

import "core:math"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// Title_Bar_Mode selects whether the window uses the OS system title bar
// (.System, the default) or lets the app draw its own top strip while Dagda
// supplies window dragging, resizing, window buttons, snap layouts, and
// platform insets (.Custom, #448).
Title_Bar_Mode :: enum u8 {
	System,
	Custom,
}

// Window_Chrome_Insets reports logical-point insets reserved by native window
// chrome inside the custom title bar strip (for example, macOS traffic lights
// on the left when visible).
Window_Chrome_Insets :: struct {
	left:   f32,
	top:    f32,
	right:  f32,
	bottom: f32,
}

// Window_State is the live window chrome state readable by an app during its
// view/canvas builder or host-thread callbacks via current_window_state().
Window_State :: struct {
	active:                bool,
	maximized:             bool,
	minimized:             bool,
	fullscreen:            bool,
	// True when custom title bar mode is active on this window (Windows,
	// macOS, and headless/dummy drivers). False when App.title_bar is .System
	// or on a platform/driver that keeps the system title bar (Linux X11/Wayland).
	custom_title_bar:      bool,
	// True when the OS displays its own window buttons (macOS traffic lights
	// when not hidden, or Linux X11/Wayland system title bar). Apps can use
	// this to avoid drawing duplicate minimize/maximize/close buttons.
	system_window_buttons: bool,
	// Logical-point insets the app should leave clear in its custom title bar
	// strip (e.g. macOS traffic lights on the left).
	title_bar_insets:      Window_Chrome_Insets,
}

// Title_Bar_Hit classifies a logical window point for custom title bar
// hit-testing (shared by Windows WM_NCHITTEST, macOS SDL_SetWindowHitTest,
// and unit tests on every OS).
Title_Bar_Hit :: enum u8 {
	Client,
	Drag,
	Maximize_Button,
	Resize_Top,
	Resize_Bottom,
	Resize_Left,
	Resize_Right,
	Resize_Top_Left,
	Resize_Top_Right,
	Resize_Bottom_Left,
	Resize_Bottom_Right,
}

// Default resize edge thickness in logical points for custom title bar windows.
TITLE_BAR_RESIZE_BORDER :: f32(5)

// Title_Bar_State is per-window host state embedded in Host.
Title_Bar_State :: struct {
	active:                bool, // true when custom title bar mode is active on this window
	system_window_buttons: bool, // true when the OS shows its own window buttons
	insets:                Window_Chrome_Insets,
	// Platform-specific handles (Windows HWND / subclass flag, macOS NSWindow / hit test).
	platform_installed:    bool,
	win_hwnd:              rawptr,
	win_max_pressed:       bool,
	win_nc_tracking:       bool,
	// Queued local activation from a non-client message (e.g. Windows HTMAXBUTTON
	// WM_NCLBUTTONUP), drained on the host event loop through action_dispatch_trampoline.
	has_pending_activate:  bool,
	pending_activate_id:   dagda.Object_Id,
	// Rebuilt per-frame resolved table backing h.frame.title_bar_elements.
	elements:              [dynamic]dagda.Title_Bar_Element,
}

// current_window_state returns the window chrome state (active, maximized,
// minimized, fullscreen, custom title bar status, and chrome insets) for the
// window currently executing a builder or host-thread callback. Outside a host
// callback it returns the zero value.
current_window_state :: proc() -> Window_State {
	h := callback_host
	if h == nil {
		h = dispatch_host
	}
	if h == nil {
		return {}
	}
	return host_window_state(h)
}

@(private = "package")
host_window_state :: proc(h: ^Host) -> Window_State {
	if h == nil {
		return {}
	}
	insets := h.title_bar.insets
	sys_buttons := h.title_bar.system_window_buttons
	if h.fullscreen {
		// In fullscreen, macOS slides the traffic lights out of the strip.
		insets = {}
		if h.title_bar.active {
			sys_buttons = false
		}
	}
	return Window_State{
		active                = h.window_active,
		maximized             = h.window_maximized,
		minimized             = h.window_minimized,
		fullscreen            = h.fullscreen,
		custom_title_bar      = h.title_bar.active,
		system_window_buttons = sys_buttons,
		title_bar_insets      = insets,
	}
}

// title_bar_create_flags returns extra flags for creating app's window. On
// Windows a custom title bar window is created BORDERLESS: SDL then keeps the
// caption and resize-frame styles (snap, shadow, animations) but removes the
// non-client area in WM_NCCALCSIZE itself, maximizes to the monitor's work
// area, and never adds a frame when it sizes or moves the window (DPI
// changes, SetWindowSize, min/max limits, leaving fullscreen).
@(private = "package")
title_bar_create_flags :: proc(app: App) -> sdl.WindowFlags {
	when ODIN_OS == .Windows {
		if app.title_bar == .Custom && string(sdl.GetCurrentVideoDriver()) == "windows" {
			return {.BORDERLESS}
		}
	}
	return {}
}

@(private = "package")
title_bar_init :: proc(h: ^Host, video_driver: string) {
	if h == nil {
		return
	}
	headless := appearance_is_headless_driver(video_driver)
	if h.window != nil {
		flags := sdl.GetWindowFlags(h.window)
		h.window_maximized = .MAXIMIZED in flags
		h.window_minimized = .MINIMIZED in flags
		h.window_active = (.INPUT_FOCUS in flags) || headless
	} else {
		h.window_active = true
	}
	if h.app.title_bar != .Custom {
		h.title_bar.active = false
		h.title_bar.system_window_buttons = true
		h.title_bar.insets = {}
		return
	}
	if headless {
		h.title_bar.active = true
		h.title_bar.system_window_buttons = false
		h.title_bar.insets = {}
		return
	}
	title_bar_platform_init(h, video_driver)
}

@(private = "package")
title_bar_destroy :: proc(h: ^Host) {
	if h == nil {
		return
	}
	title_bar_platform_destroy(h)
	delete(h.title_bar.elements)
	h.title_bar = {}
}

// host_resolve_title_bar_elements copies valid App.title_bar_elements entries
// (those whose ID exists in h.frame and whose role != .None) into
// h.title_bar.elements and attaches them to h.frame.title_bar_elements.
@(private = "package")
host_resolve_title_bar_elements :: proc(h: ^Host) {
	clear(&h.title_bar.elements)
	if len(h.app.title_bar_elements) == 0 {
		h.frame.title_bar_elements = nil
		return
	}
	for entry in h.app.title_bar_elements {
		if entry.role == .None {
			continue
		}
		if _, found := dagda.find(h.frame, entry.id); !found {
			continue
		}
		// First entry wins for duplicate IDs.
		dup := false
		for existing in h.title_bar.elements {
			if existing.id == entry.id {
				dup = true
				break
			}
		}
		if !dup {
			append(&h.title_bar.elements, entry)
		}
	}
	h.frame.title_bar_elements = h.title_bar.elements[:]
}

// title_bar_menu_bar_rect returns the resolved bounds of the element marked
// .Menu_Bar in the current frame, if any. When present, menu.odin renders the
// drawn menu bar titles inside this rect instead of drawing a full-width bar.
@(private = "package")
title_bar_menu_bar_rect :: proc(h: ^Host) -> (rect: dagda.Rect, ok: bool) {
	if h == nil || len(h.frame.title_bar_elements) == 0 {
		return {}, false
	}
	for entry in h.frame.title_bar_elements {
		if entry.role == .Menu_Bar {
			if el, found := dagda.find(h.frame, entry.id); found && el.bounds.width > 0 && el.bounds.height > 0 {
				return el.bounds, true
			}
		}
	}
	return {}, false
}

// title_bar_maximize_button_id returns the Object_Id of the first enabled
// .Window_Maximize element in the current frame, if any.
@(private = "package")
title_bar_maximize_button_id :: proc(h: ^Host) -> (id: dagda.Object_Id, ok: bool) {
	if h == nil {
		return 0, false
	}
	for entry in h.frame.title_bar_elements {
		if entry.role == .Window_Maximize {
			if el, found := dagda.find(h.frame, entry.id); found && !el.disabled {
				return entry.id, true
			}
		}
	}
	return 0, false
}

// title_bar_element_contains checks whether logical point p lies inside el's
// visible bounds (respecting any scroll container clip).
@(private = "file")
title_bar_element_contains :: proc(el: dagda.Resolved_Element, p: dagda.Point) -> bool {
	if !dagda.contains(el.bounds, p) {
		return false
	}
	if el.has_clip && !dagda.contains(el.clip_window, p) {
		return false
	}
	return true
}

// title_bar_element_is_interactive reports whether an element should receive
// normal client pointer input instead of passing through to an underlying
// .Drag region.
@(private = "package")
title_bar_element_is_interactive :: proc(h: ^Host, el: dagda.Resolved_Element) -> bool {
	#partial switch el.kind {
	case .Button, .Custom:
		return true
	case .Label:
		if text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, el.info.id) {
			return true
		}
		if dagda.text_selectable(h.frame, el.info.id) {
			return true
		}
		if len(h.frame.text_links) > 0 {
			for link in h.frame.text_links {
				if link.id == el.info.id {
					return true
				}
			}
		}
	}
	if _, ok := dagda.dropdown_of(h.frame, el.info.id); ok {
		return true
	}
	if _, ok := dagda.color_picker_of(h.frame, el.info.id); ok {
		return true
	}
	role := dagda.title_bar_role_of(h.frame, el.info.id)
	if role == .Window_Minimize || role == .Window_Maximize || role == .Window_Close {
		return true
	}
	return false
}

// title_bar_hit_test_resize classifies a point against the window resize border.
// Returns .Client when resizing is disabled (fixed_size, maximized, fullscreen,
// or border <= 0) or when the point is inside the interior.
@(private = "package")
title_bar_hit_test_resize :: proc(
	p: dagda.Point,
	viewport: dagda.Size,
	border: f32,
	resizable: bool,
) -> Title_Bar_Hit {
	if !resizable || border <= 0 || viewport.width <= 0 || viewport.height <= 0 {
		return .Client
	}
	on_left := p.x >= 0 && p.x < border
	on_right := p.x >= viewport.width - border && p.x <= viewport.width
	on_top := p.y >= 0 && p.y < border
	on_bottom := p.y >= viewport.height - border && p.y <= viewport.height

	if on_top && on_left {
		return .Resize_Top_Left
	}
	if on_top && on_right {
		return .Resize_Top_Right
	}
	if on_bottom && on_left {
		return .Resize_Bottom_Left
	}
	if on_bottom && on_right {
		return .Resize_Bottom_Right
	}
	if on_top {
		return .Resize_Top
	}
	if on_bottom {
		return .Resize_Bottom
	}
	if on_left {
		return .Resize_Left
	}
	if on_right {
		return .Resize_Right
	}
	return .Client
}

// title_bar_hit_test classifies a logical window point p for custom title bar
// behaviour: resize edges, maximize button (for Windows 11 snap layouts),
// interactive controls / menus (stay clickable), and drag regions.
// Pure host-state logic: safe to call from unit tests on every OS.
@(private = "package")
title_bar_hit_test :: proc(h: ^Host, p: dagda.Point, check_resize := true) -> Title_Bar_Hit {
	if h == nil || !h.title_bar.active || h.fullscreen {
		return .Client
	}
	// 1. Resize edges (only when restored and resizable).
	if check_resize {
		resizable := !h.app.fixed_size && !h.window_maximized && !h.fullscreen
		if rhit := title_bar_hit_test_resize(p, h.viewport, TITLE_BAR_RESIZE_BORDER, resizable); rhit != .Client {
			return rhit
		}
	}
	// 2. Active overlays take all pointer input as client area.
	if menu_is_open(&h.menu) || control_popup_is_open(h) || h.popover.shown || palette_is_open(h) {
		return .Client
	}
	// 3. Menu bar titles in the strip (or top bar) stay clickable.
	if menu_bar_visible(h) && menu_hit_bar_title(h, p) >= 0 {
		return .Client
	}
	// 4. Walk elements topmost-first for interactive controls and window buttons.
	for i := len(h.frame.elements) - 1; i >= 0; i -= 1 {
		el := h.frame.elements[i]
		if !title_bar_element_contains(el, p) {
			continue
		}
		role := dagda.title_bar_role_of(h.frame, el.info.id)
		if role == .Window_Maximize && !el.disabled {
			return .Maximize_Button
		}
		if title_bar_element_is_interactive(h, el) {
			return .Client
		}
	}
	// 5. Drag regions (non-interactive labels/shapes on top pass through to drag).
	for i := len(h.frame.elements) - 1; i >= 0; i -= 1 {
		el := h.frame.elements[i]
		if dagda.title_bar_role_of(h.frame, el.info.id) == .Drag && title_bar_element_contains(el, p) {
			return .Drag
		}
	}
	return .Client
}

// title_bar_minimize_window minimizes h's window and updates tracked state.
@(private = "package")
title_bar_minimize_window :: proc(h: ^Host) -> bool {
	if h == nil {
		return false
	}
	if h.window != nil {
		_ = sdl.MinimizeWindow(h.window)
	}
	h.window_minimized = true
	return true
}

// title_bar_toggle_maximize toggles h's window between maximized and restored
// and updates tracked state (including on headless/dummy drivers where SDL
// does not emit maximize/restore events).
@(private = "package")
title_bar_toggle_maximize :: proc(h: ^Host) -> bool {
	if h == nil || h.fullscreen || h.app.fixed_size {
		return false
	}
	if h.window_maximized {
		if h.window != nil {
			_ = sdl.RestoreWindow(h.window)
		}
		h.window_maximized = false
		h.window_minimized = false
	} else {
		if h.window != nil {
			_ = sdl.MaximizeWindow(h.window)
		}
		h.window_maximized = true
		h.window_minimized = false
	}
	return true
}

// title_bar_request_close queues a WINDOW_CLOSE_REQUESTED event for h's window
// so it routes through App.on_close_request, tray close-to-tray, and
// run / run_multi close policy identically to clicking the system close button.
@(private = "package")
title_bar_request_close :: proc(h: ^Host) -> bool {
	if h == nil {
		return false
	}
	ev: sdl.Event
	ev.type = .WINDOW_CLOSE_REQUESTED
	ev.window.windowID = h.window != nil ? sdl.GetWindowID(h.window) : 0
	if !sdl.PushEvent(&ev) {
		h.quit_requested = true
	}
	return true
}

// title_bar_activate handles activation of a .Window_Minimize, .Window_Maximize,
// or .Window_Close element from action_dispatch_trampoline (shared by local
// clicks, Windows HTMAXBUTTON non-client clicks, keyboard Enter/Space,
// accessibility press, and driver invoke).
@(private = "package")
title_bar_activate :: proc(h: ^Host, id: dagda.Object_Id) -> (handled: bool, rebuild: bool) {
	if h == nil {
		return false, false
	}
	role := dagda.title_bar_role_of(h.frame, id)
	#partial switch role {
	case .Window_Minimize:
		return true, title_bar_minimize_window(h)
	case .Window_Maximize:
		return true, title_bar_toggle_maximize(h)
	case .Window_Close:
		return true, title_bar_request_close(h)
	}
	return false, false
}

// title_bar_handle_double_click toggles maximize/restore when a left
// double-click lands on a .Drag region (for platforms/drivers such as dummy or
// macOS where the OS did not already consume the non-client double-click).
@(private = "package")
title_bar_handle_double_click :: proc(h: ^Host, p: dagda.Point) -> (consumed: bool, rebuild: bool) {
	if h == nil || !h.title_bar.active || h.fullscreen {
		return false, false
	}
	if title_bar_hit_test(h, p, check_resize = false) == .Drag {
		return true, title_bar_toggle_maximize(h)
	}
	return false, false
}

// title_bar_drain_pending runs any queued non-client window button activation
// (Windows WM_NCLBUTTONUP on HTMAXBUTTON) on the host event loop through the
// standard action_dispatch_trampoline path.
@(private = "package")
title_bar_drain_pending :: proc(h: ^Host) -> bool {
	if h == nil || !h.title_bar.has_pending_activate {
		return true
	}
	id := h.title_bar.pending_activate_id
	h.title_bar.has_pending_activate = false
	h.title_bar.pending_activate_id = 0
	dispatch := Action_Dispatch{
		handler   = h.app.handle,
		user_data = h.app.user_data,
		origin    = .Local,
		host      = h,
	}
	if action_dispatch_trampoline(&dispatch, id, .Activate) {
		if !host_rebuild_frame(h) {
			return false
		}
		h.needs_redraw = true
	}
	return true
}

// title_bar_a11y_default_name returns the standard accessible name for a
// window button element ("Minimize", "Maximize" or "Restore", "Close"), or ""
// for non-window-button elements.
@(private = "package")
title_bar_a11y_default_name :: proc(h: ^Host, id: dagda.Object_Id) -> string {
	if h == nil {
		return ""
	}
	#partial switch dagda.title_bar_role_of(h.frame, id) {
	case .Window_Minimize:
		return "Minimize"
	case .Window_Maximize:
		return h.window_maximized ? "Restore" : "Maximize"
	case .Window_Close:
		return "Close"
	}
	return ""
}

// title_bar_is_window_button reports whether role is one of the three window
// caption button roles.
@(private = "package")
title_bar_is_window_button :: proc(role: dagda.Title_Bar_Role) -> bool {
	return role == .Window_Minimize || role == .Window_Maximize || role == .Window_Close
}

// title_bar_default_button_colors returns clean flat chrome colours for an
// unstyled window button (transparent idle fill, subtle hover/pressed tint,
// red hover/pressed for Close). Any field set in App.button_styles overrides it.
@(private = "package")
title_bar_default_button_colors :: proc(
	h: ^Host,
	role: dagda.Title_Bar_Role,
	is_hovered: bool,
	is_pressed: bool,
) -> (fill: sdl.Color, border: sdl.Color, text_col: sdl.Color) {
	ch := host_chrome(h)
	border = {0, 0, 0, 0}
	text_col = ch.title_text
	if !h.window_active {
		text_col.a = u8(clamp(int(text_col.a) * 65 / 100, 0, 255))
	}
	if role == .Window_Close && (is_hovered || is_pressed) {
		fill = is_pressed ? sdl.Color{180, 32, 42, 255} : sdl.Color{216, 44, 54, 255}
		text_col = {255, 255, 255, 255}
		return
	}
	if is_pressed {
		fill = chrome_mix(ch.bar, ch.title_text, 0.22)
		fill.a = 255
	} else if is_hovered {
		fill = chrome_mix(ch.bar, ch.title_text, 0.12)
		fill.a = 255
	} else {
		fill = {0, 0, 0, 0}
	}
	return
}

// title_bar_draw_button_icon draws a crisp geometric glyph for a window button
// when its label text is empty (minimize horizontal line, maximize square or
// restore overlapping squares, close X).
@(private = "package")
title_bar_draw_button_icon :: proc(
	h: ^Host,
	role: dagda.Title_Bar_Role,
	rect: sdl.FRect,
	color: sdl.Color,
	scale_x, scale_y: f32,
) {
	r := h.renderer
	cx := rect.x + rect.w * 0.5
	cy := rect.y + rect.h * 0.5
	sz := min(f32(10), min(rect.w, rect.h) * 0.36)
	if sz < 4 {
		return
	}
	half := sz * 0.5
	thick := max(f32(1), math.round(scale_y))
	old_blend: sdl.BlendMode
	sdl.GetRenderDrawBlendMode(r, &old_blend)
	sdl.SetRenderDrawBlendMode(r, sdl.BLENDMODE_BLEND)
	defer sdl.SetRenderDrawBlendMode(r, old_blend)
	sdl.SetRenderDrawColor(r, color.r, color.g, color.b, color.a)

	#partial switch role {
	case .Window_Minimize:
		line := sdl.FRect{
			x = math.round((cx - half) * scale_x),
			y = math.round(cy * scale_y),
			w = math.round(sz * scale_x),
			h = thick,
		}
		sdl.RenderFillRect(r, &line)

	case .Window_Maximize:
		if h.window_maximized {
			// Restore icon: front square + back square offset up-right by 2pt.
			off := f32(2)
			bsz := sz - off
			front := scale_frect({x = cx - half, y = cy - half + off, w = bsz, h = bsz}, scale_x, scale_y)
			stroke_rect_snapped(r, front)
			// Back top & right edges.
			bx0 := math.round((cx - half + off) * scale_x)
			by0 := math.round((cy - half) * scale_y)
			bx1 := math.round((cx - half + sz) * scale_x)
			by1 := math.round((cy - half + bsz) * scale_y)
			top_bar := sdl.FRect{x = bx0, y = by0, w = max(bx1 - bx0, 1), h = thick}
			right_bar := sdl.FRect{x = bx1 - thick, y = by0, w = thick, h = max(by1 - by0, 1)}
			sdl.RenderFillRect(r, &top_bar)
			sdl.RenderFillRect(r, &right_bar)
		} else {
			box := scale_frect({x = cx - half, y = cy - half, w = sz, h = sz}, scale_x, scale_y)
			stroke_rect_snapped(r, box)
		}

	case .Window_Close:
		x0 := (cx - half) * scale_x
		y0 := (cy - half) * scale_y
		x1 := (cx + half) * scale_x
		y1 := (cy + half) * scale_y
		n := max(int(thick), 1)
		for k in 0 ..< n {
			dk := f32(k)
			_ = host_render_line(h, x0, y0 + dk, x1, y1 + dk)
			_ = host_render_line(h, x1, y0 + dk, x0, y1 + dk)
		}
	}
}

// title_bar_register_ops registers the read-only "title-bar" driver op on srv.
@(private = "package")
title_bar_register_ops :: proc(srv: ^driver.Server, h: ^Host) -> driver.Host_Op_Error {
	return driver.server_register_op(srv, {
		name   = "title-bar",
		access = .Read,
		ctx    = h,
		handle = proc(ctx: rawptr, frame: dagda.Frame, req: driver.Request) -> (string, bool) {
			host := (^Host)(ctx)
			if host == nil {
				return driver.reply_error("Host_Unavailable"), false
			}
			return title_bar_format_driver_reply(host, frame), false
		},
	})
}

@(private = "package")
title_bar_format_driver_reply :: proc(h: ^Host, frame: dagda.Frame) -> string {
	ws := host_window_state(h)
	b: strings.Builder
	strings.builder_init(&b)
	mode_str := h.app.title_bar == .Custom ? "custom" : "system"
	strings.write_string(&b, `{"ok":true,"mode":`)
	driver.write_json_string(&b, mode_str)
	strings.write_string(&b, `,"active":`)
	strings.write_string(&b, ws.custom_title_bar ? "true" : "false")
	strings.write_string(&b, `,"window_active":`)
	strings.write_string(&b, ws.active ? "true" : "false")
	strings.write_string(&b, `,"maximized":`)
	strings.write_string(&b, ws.maximized ? "true" : "false")
	strings.write_string(&b, `,"minimized":`)
	strings.write_string(&b, ws.minimized ? "true" : "false")
	strings.write_string(&b, `,"fullscreen":`)
	strings.write_string(&b, ws.fullscreen ? "true" : "false")
	strings.write_string(&b, `,"system_window_buttons":`)
	strings.write_string(&b, ws.system_window_buttons ? "true" : "false")
	strings.write_string(&b, `,"insets":{"left":`)
	driver.write_f32_exact(&b, ws.title_bar_insets.left)
	strings.write_string(&b, `,"top":`)
	driver.write_f32_exact(&b, ws.title_bar_insets.top)
	strings.write_string(&b, `,"right":`)
	driver.write_f32_exact(&b, ws.title_bar_insets.right)
	strings.write_string(&b, `,"bottom":`)
	driver.write_f32_exact(&b, ws.title_bar_insets.bottom)
	strings.write_string(&b, `},"regions":[`)
	first := true
	for entry in frame.title_bar_elements {
		if entry.role == .None {
			continue
		}
		el, found := dagda.find(frame, entry.id)
		if !found {
			continue
		}
		if !first {
			strings.write_byte(&b, ',')
		}
		first = false
		strings.write_string(&b, `{"id":`)
		strings.write_u64(&b, u64(entry.id))
		strings.write_string(&b, `,"role":`)
		driver.write_json_string(&b, dagda.title_bar_role_name(entry.role))
		strings.write_string(&b, `,"bounds":{"x":`)
		driver.write_f32_exact(&b, el.bounds.x)
		strings.write_string(&b, `,"y":`)
		driver.write_f32_exact(&b, el.bounds.y)
		strings.write_string(&b, `,"width":`)
		driver.write_f32_exact(&b, el.bounds.width)
		strings.write_string(&b, `,"height":`)
		driver.write_f32_exact(&b, el.bounds.height)
		strings.write_string(&b, `}}`)
	}
	strings.write_string(&b, `]}`)
	return strings.to_string(b)
}
