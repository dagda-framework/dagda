#+build linux
package sdlhost

import "core:c"
import "core:dynlib"
import "core:math"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Linux native window materials backend (#439).
//
// On live Wayland and X11 sessions with an SDL_WINDOW_TRANSPARENT window:
//   - Transparent alpha pixels (a < 255) let compositors such as Hyprland,
//     SwayFX, Niri, Picom, and KWin blur behind the window automatically.
//   - On X11, dynamically loads libX11.so.6 and sets the KDE/Picom blur hint
//     property `_KDE_NET_WM_BLUR_BEHIND_REGION` (whole-window or per-region)
//     and deletes it on clear/reduce_transparency.
//   - On Wayland, dynamically loads libwayland-client.so.0 using an isolated
//     event queue (wl_display_create_queue + wl_proxy_create_wrapper) so SDL's
//     event loop is never disturbed, and binds `org_kde_kwin_blur_manager` when
//     the compositor advertises it (KWin / KDE Plasma).
//   - On headless drivers (`dummy`, `offscreen`) or when optional libraries are
//     absent, degrades cleanly without build-time library dependencies.

@(private = "file")
WL_MARSHAL_FLAG_DESTROY :: u32(1)

@(private = "file")
WL_Blur_Arg :: struct #raw_union {
	signed_int: i32,
	number:     u32,
	str:        cstring,
	proxy:      rawptr,
}

@(private = "file")
WL_Message :: struct {
	name:      cstring,
	signature: cstring,
	types:     [^]rawptr,
}

@(private = "file")
WL_Interface :: struct {
	name:         cstring,
	version:      c.int,
	method_count: c.int,
	methods:      [^]WL_Message,
	event_count:  c.int,
	events:       [^]WL_Message,
}

@(private = "file")
WL_Blur_API :: struct {
	__handle:                  dynlib.Library,
	display_create_queue:      proc "c" (rawptr) -> rawptr,
	display_roundtrip_queue:   proc "c" (rawptr, rawptr) -> c.int,
	display_flush:             proc "c" (rawptr) -> c.int,
	event_queue_destroy:       proc "c" (rawptr),
	proxy_create_wrapper:      proc "c" (rawptr) -> rawptr,
	proxy_wrapper_destroy:     proc "c" (rawptr),
	proxy_set_queue:           proc "c" (rawptr, rawptr),
	proxy_add_listener:        proc "c" (rawptr, rawptr, rawptr) -> c.int,
	proxy_destroy:             proc "c" (rawptr),
	proxy_marshal_array_flags: proc "c" (rawptr, u32, rawptr, u32, u32, [^]WL_Blur_Arg) -> rawptr,
	registry_interface:        rawptr,
	compositor_interface:      rawptr,
	region_interface:          rawptr,
	surface_interface:         rawptr,
}

@(private = "file")
WL_Blur_Bind_State :: struct {
	manager_name:    u32,
	manager_version: u32,
	has_manager:     bool,
	comp_name:       u32,
	comp_version:    u32,
	has_comp:        bool,
}

@(private = "file")
wl_blur_registry_global :: proc "c" (data: rawptr, registry: rawptr, name: u32, iface: cstring, version: u32) {
	_ = registry
	st := (^WL_Blur_Bind_State)(data)
	if st == nil || iface == nil {
		return
	}
	s := string(iface)
	if s == "org_kde_kwin_blur_manager" {
		st.manager_name = name
		st.manager_version = version
		st.has_manager = true
	} else if s == "wl_compositor" {
		st.comp_name = name
		st.comp_version = version
		st.has_comp = true
	}
}

@(private = "file")
wl_blur_registry_removed :: proc "c" (data: rawptr, registry: rawptr, name: u32) {
	_ = data
	_ = registry
	_ = name
}

@(private = "file")
X11_Blur_API :: struct {
	__handle: dynlib.Library,
	intern:   proc "c" (rawptr, cstring, c.int) -> c.ulong,
	change:   proc "c" (rawptr, c.ulong, c.ulong, c.ulong, c.int, c.int, rawptr, c.int) -> c.int,
	del:      proc "c" (rawptr, c.ulong, c.ulong) -> c.int,
	flush:    proc "c" (rawptr) -> c.int,
}

@(private = "package")
Material_Platform_State :: struct {
	x11_inited:       bool,
	x11_blur_set:     bool,
	x11_api:          X11_Blur_API,
	wayland_inited:   bool,
	wayland_has_kde:  bool,
	wl_api:           WL_Blur_API,
	wl_display:       rawptr,
	wl_queue:         rawptr,
	wl_wrapper:       rawptr,
	wl_manager:       rawptr,
	wl_compositor:    rawptr,
	wl_blur:          rawptr,
	// Static protocol descriptors whose addresses remain valid for proxy lifetimes.
	mgr_types_create: [2]rawptr,
	mgr_types_unset:  [1]rawptr,
	mgr_methods:      [2]WL_Message,
	mgr_iface:        WL_Interface,
	blur_types_reg:   [1]rawptr,
	blur_methods:     [3]WL_Message,
	blur_iface:       WL_Interface,
}

// --- X11 _KDE_NET_WM_BLUR_BEHIND_REGION ---

@(private = "file")
linux_x11_ensure_api :: proc(p: ^Material_Platform_State) -> bool {
	if p.x11_inited {
		return p.x11_api.__handle != nil
	}
	p.x11_inited = true
	lib, ok := dynlib.load_library("libX11.so.6")
	if !ok {
		return false
	}
	api := X11_Blur_API{
		__handle = lib,
		intern   = cast(proc "c" (rawptr, cstring, c.int) -> c.ulong)dynlib.symbol_address(lib, "XInternAtom"),
		change   = cast(proc "c" (rawptr, c.ulong, c.ulong, c.ulong, c.int, c.int, rawptr, c.int) -> c.int)dynlib.symbol_address(lib, "XChangeProperty"),
		del      = cast(proc "c" (rawptr, c.ulong, c.ulong) -> c.int)dynlib.symbol_address(lib, "XDeleteProperty"),
		flush    = cast(proc "c" (rawptr) -> c.int)dynlib.symbol_address(lib, "XFlush"),
	}
	if api.intern == nil || api.change == nil || api.del == nil || api.flush == nil {
		dynlib.unload_library(lib)
		return false
	}
	p.x11_api = api
	return true
}

@(private = "file")
linux_x11_apply_blur :: proc(h: ^Host, requested: dagda.Window_Material, regions: []Material_Resolved_Region) {
	props := sdl.GetWindowProperties(h.window)
	if props == 0 {
		return
	}
	display := sdl.GetPointerProperty(props, sdl.PROP_WINDOW_X11_DISPLAY_POINTER, nil)
	xid := sdl.GetNumberProperty(props, sdl.PROP_WINDOW_X11_WINDOW_NUMBER, 0)
	if display == nil || xid == 0 {
		return
	}
	p := &h.material.platform
	if !linux_x11_ensure_api(p) {
		return
	}
	api := &p.x11_api
	atom := api.intern(display, "_KDE_NET_WM_BLUR_BEHIND_REGION", 0)
	if atom == 0 {
		return
	}
	XA_CARDINAL :: c.ulong(6)
	PROP_MODE_REPLACE :: c.int(0)

	if requested != .None || len(regions) == 0 {
		// Whole-window blur: empty CARDINAL property (standard KWin / Picom convention).
		_ = api.change(display, c.ulong(xid), atom, XA_CARDINAL, 32, PROP_MODE_REPLACE, nil, 0)
	} else {
		// Per-region blur: 4 c.long values (x, y, w, h) per rectangle in pixels.
		sx, sy := host_render_scale(h)
		coords := make([dynamic]c.long, 0, len(regions) * 4, context.temp_allocator)
		for reg in regions {
			append(&coords,
				c.long(math.floor(reg.bounds.x * sx)),
				c.long(math.floor(reg.bounds.y * sy)),
				c.long(math.ceil(reg.bounds.width * sx)),
				c.long(math.ceil(reg.bounds.height * sy)),
			)
		}
		_ = api.change(display, c.ulong(xid), atom, XA_CARDINAL, 32, PROP_MODE_REPLACE, raw_data(coords), c.int(len(coords)))
	}
	_ = api.flush(display)
	p.x11_blur_set = true
}

@(private = "file")
linux_x11_clear_blur :: proc(h: ^Host) {
	p := &h.material.platform
	if !p.x11_blur_set || h.window == nil {
		p.x11_blur_set = false
		return
	}
	p.x11_blur_set = false
	props := sdl.GetWindowProperties(h.window)
	if props == 0 {
		return
	}
	display := sdl.GetPointerProperty(props, sdl.PROP_WINDOW_X11_DISPLAY_POINTER, nil)
	xid := sdl.GetNumberProperty(props, sdl.PROP_WINDOW_X11_WINDOW_NUMBER, 0)
	if display == nil || xid == 0 {
		return
	}
	if !linux_x11_ensure_api(p) {
		return
	}
	api := &p.x11_api
	atom := api.intern(display, "_KDE_NET_WM_BLUR_BEHIND_REGION", 1) // only_if_exists = True
	if atom != 0 {
		_ = api.del(display, c.ulong(xid), atom)
		_ = api.flush(display)
	}
}

@(private = "file")
linux_x11_destroy :: proc(h: ^Host) {
	linux_x11_clear_blur(h)
	p := &h.material.platform
	if p.x11_api.__handle != nil {
		dynlib.unload_library(p.x11_api.__handle)
		p.x11_api = {}
	}
	p.x11_inited = false
}

// --- Wayland org_kde_kwin_blur_manager ---

@(private = "file")
linux_wl_load_api :: proc(api: ^WL_Blur_API) -> bool {
	lib, ok := dynlib.load_library("libwayland-client.so.0")
	if !ok {
		return false
	}
	api.__handle = lib
	api.display_create_queue = cast(proc "c" (rawptr) -> rawptr)dynlib.symbol_address(lib, "wl_display_create_queue")
	api.display_roundtrip_queue = cast(proc "c" (rawptr, rawptr) -> c.int)dynlib.symbol_address(lib, "wl_display_roundtrip_queue")
	api.display_flush = cast(proc "c" (rawptr) -> c.int)dynlib.symbol_address(lib, "wl_display_flush")
	api.event_queue_destroy = cast(proc "c" (rawptr))dynlib.symbol_address(lib, "wl_event_queue_destroy")
	api.proxy_create_wrapper = cast(proc "c" (rawptr) -> rawptr)dynlib.symbol_address(lib, "wl_proxy_create_wrapper")
	api.proxy_wrapper_destroy = cast(proc "c" (rawptr))dynlib.symbol_address(lib, "wl_proxy_wrapper_destroy")
	api.proxy_set_queue = cast(proc "c" (rawptr, rawptr))dynlib.symbol_address(lib, "wl_proxy_set_queue")
	api.proxy_add_listener = cast(proc "c" (rawptr, rawptr, rawptr) -> c.int)dynlib.symbol_address(lib, "wl_proxy_add_listener")
	api.proxy_destroy = cast(proc "c" (rawptr))dynlib.symbol_address(lib, "wl_proxy_destroy")
	api.proxy_marshal_array_flags = cast(proc "c" (rawptr, u32, rawptr, u32, u32, [^]WL_Blur_Arg) -> rawptr)dynlib.symbol_address(lib, "wl_proxy_marshal_array_flags")
	api.registry_interface = dynlib.symbol_address(lib, "wl_registry_interface")
	api.compositor_interface = dynlib.symbol_address(lib, "wl_compositor_interface")
	api.region_interface = dynlib.symbol_address(lib, "wl_region_interface")
	api.surface_interface = dynlib.symbol_address(lib, "wl_surface_interface")
	if api.display_create_queue == nil || api.display_roundtrip_queue == nil || api.display_flush == nil ||
	   api.event_queue_destroy == nil || api.proxy_create_wrapper == nil || api.proxy_wrapper_destroy == nil ||
	   api.proxy_set_queue == nil || api.proxy_add_listener == nil || api.proxy_destroy == nil ||
	   api.proxy_marshal_array_flags == nil || api.registry_interface == nil || api.compositor_interface == nil ||
	   api.region_interface == nil || api.surface_interface == nil {
		dynlib.unload_library(lib)
		api^ = {}
		return false
	}
	return true
}

@(private = "file")
linux_wl_init_kde_blur :: proc(h: ^Host, display: rawptr) {
	p := &h.material.platform
	if p.wayland_inited {
		return
	}
	p.wayland_inited = true
	if !linux_wl_load_api(&p.wl_api) {
		return
	}
	api := &p.wl_api
	p.wl_display = display

	// Populate protocol interface tables (pointers remain valid inside Host).
	p.blur_types_reg = {api.region_interface}
	p.blur_methods = {
		{name = "commit", signature = "", types = nil},
		{name = "set_region", signature = "?o", types = raw_data(p.blur_types_reg[:])},
		{name = "release", signature = "", types = nil},
	}
	p.blur_iface = {
		name         = "org_kde_kwin_blur",
		version      = 1,
		method_count = 3,
		methods      = raw_data(p.blur_methods[:]),
		event_count  = 0,
		events       = nil,
	}

	p.mgr_types_create = {&p.blur_iface, api.surface_interface}
	p.mgr_types_unset = {api.surface_interface}
	p.mgr_methods = {
		{name = "create", signature = "no", types = raw_data(p.mgr_types_create[:])},
		{name = "unset", signature = "o", types = raw_data(p.mgr_types_unset[:])},
	}
	p.mgr_iface = {
		name         = "org_kde_kwin_blur_manager",
		version      = 1,
		method_count = 2,
		methods      = raw_data(p.mgr_methods[:]),
		event_count  = 0,
		events       = nil,
	}

	// Use an isolated event queue + display wrapper so SDL's Wayland queue is untouched.
	p.wl_queue = api.display_create_queue(display)
	if p.wl_queue == nil {
		linux_wl_destroy(h)
		return
	}
	p.wl_wrapper = api.proxy_create_wrapper(display)
	if p.wl_wrapper == nil {
		linux_wl_destroy(h)
		return
	}
	api.proxy_set_queue(p.wl_wrapper, p.wl_queue)

	args: [4]WL_Blur_Arg
	// wl_display.get_registry (opcode 1)
	wl_registry := api.proxy_marshal_array_flags(p.wl_wrapper, 1, api.registry_interface, 1, 0, &args[0])
	if wl_registry == nil {
		linux_wl_destroy(h)
		return
	}
	bind_st: WL_Blur_Bind_State
	listeners := [2]rawptr{rawptr(wl_blur_registry_global), rawptr(wl_blur_registry_removed)}
	if api.proxy_add_listener(wl_registry, &listeners[0], &bind_st) != 0 ||
	   api.display_roundtrip_queue(display, p.wl_queue) < 0 {
		api.proxy_destroy(wl_registry)
		linux_wl_destroy(h)
		return
	}
	if !bind_st.has_manager {
		// Compositor (e.g. Hyprland, Sway, Weston, GNOME) does not expose KDE blur protocol.
		api.proxy_destroy(wl_registry)
		linux_wl_destroy(h)
		p.wayland_inited = true // remember we already probed
		return
	}

	// wl_registry.bind (opcode 0): name, interface, version, new_id
	args[0] = {number = bind_st.manager_name}
	args[1] = {str = "org_kde_kwin_blur_manager"}
	args[2] = {number = 1}
	args[3] = {}
	p.wl_manager = api.proxy_marshal_array_flags(wl_registry, 0, &p.mgr_iface, 1, 0, &args[0])
	if p.wl_manager != nil && bind_st.has_comp {
		args[0] = {number = bind_st.comp_name}
		args[1] = {str = "wl_compositor"}
		args[2] = {number = min(bind_st.comp_version, 4)}
		args[3] = {}
		p.wl_compositor = api.proxy_marshal_array_flags(wl_registry, 0, api.compositor_interface, min(bind_st.comp_version, 4), 0, &args[0])
	}
	// Destroy the temporary registry immediately after binding so its stack-local
	// listener and bind_st pointers never outlive this call and future hotplug
	// events are never queued on p.wl_queue.
	api.proxy_destroy(wl_registry)

	if p.wl_manager == nil {
		linux_wl_destroy(h)
		p.wayland_inited = true
		return
	}
	p.wayland_has_kde = true
}

@(private = "file")
linux_wl_apply_blur :: proc(h: ^Host, requested: dagda.Window_Material, regions: []Material_Resolved_Region) {
	props := sdl.GetWindowProperties(h.window)
	if props == 0 {
		return
	}
	display := sdl.GetPointerProperty(props, sdl.PROP_WINDOW_WAYLAND_DISPLAY_POINTER, nil)
	surface := sdl.GetPointerProperty(props, sdl.PROP_WINDOW_WAYLAND_SURFACE_POINTER, nil)
	if display == nil || surface == nil {
		return
	}
	linux_wl_init_kde_blur(h, display)
	p := &h.material.platform
	if !p.wayland_has_kde || p.wl_manager == nil {
		return
	}
	api := &p.wl_api

	if p.wl_blur == nil {
		// org_kde_kwin_blur_manager.create(id: new_id, surface: wl_surface) [opcode 0]
		args := [2]WL_Blur_Arg{{}, {proxy = surface}}
		p.wl_blur = api.proxy_marshal_array_flags(p.wl_manager, 0, &p.blur_iface, 1, 0, &args[0])
		if p.wl_blur == nil {
			return
		}
	}

	region_proxy: rawptr = nil
	if requested == .None && len(regions) > 0 && p.wl_compositor != nil {
		// wl_compositor.create_region(id: new_id) [opcode 1]
		cargs: [1]WL_Blur_Arg
		region_proxy = api.proxy_marshal_array_flags(p.wl_compositor, 1, api.region_interface, 1, 0, &cargs[0])
		if region_proxy != nil {
			for reg in regions {
				// wl_region.add(x, y, width, height) [opcode 1] (logical surface coords)
				add_args := [4]WL_Blur_Arg{
					{signed_int = i32(math.floor(reg.bounds.x))},
					{signed_int = i32(math.floor(reg.bounds.y))},
					{signed_int = i32(math.ceil(reg.bounds.width))},
					{signed_int = i32(math.ceil(reg.bounds.height))},
				}
				_ = api.proxy_marshal_array_flags(region_proxy, 1, nil, 1, 0, &add_args[0])
			}
		}
	}

	// org_kde_kwin_blur.set_region(region: ?wl_region) [opcode 1]
	sr_args := [1]WL_Blur_Arg{{proxy = region_proxy}}
	_ = api.proxy_marshal_array_flags(p.wl_blur, 1, nil, 1, 0, &sr_args[0])

	if region_proxy != nil {
		// wl_region.destroy() [opcode 0]
		dargs: [1]WL_Blur_Arg
		_ = api.proxy_marshal_array_flags(region_proxy, 0, nil, 1, WL_MARSHAL_FLAG_DESTROY, &dargs[0])
	}

	// org_kde_kwin_blur.commit() [opcode 0]
	cm_args: [1]WL_Blur_Arg
	_ = api.proxy_marshal_array_flags(p.wl_blur, 0, nil, 1, 0, &cm_args[0])
	_ = api.display_flush(display)
}

@(private = "file")
linux_wl_clear_blur :: proc(h: ^Host) {
	p := &h.material.platform
	if !p.wayland_has_kde || p.wl_api.__handle == nil {
		return
	}
	api := &p.wl_api
	if p.wl_blur != nil {
		// org_kde_kwin_blur.release() [opcode 2]
		rargs: [1]WL_Blur_Arg
		_ = api.proxy_marshal_array_flags(p.wl_blur, 2, nil, 1, WL_MARSHAL_FLAG_DESTROY, &rargs[0])
		p.wl_blur = nil
	}
	if p.wl_manager != nil && h.window != nil {
		if props := sdl.GetWindowProperties(h.window); props != 0 {
			if surface := sdl.GetPointerProperty(props, sdl.PROP_WINDOW_WAYLAND_SURFACE_POINTER, nil); surface != nil {
				// org_kde_kwin_blur_manager.unset(surface) [opcode 1]
				uargs := [1]WL_Blur_Arg{{proxy = surface}}
				_ = api.proxy_marshal_array_flags(p.wl_manager, 1, nil, 1, 0, &uargs[0])
			}
		}
	}
	if p.wl_display != nil {
		_ = api.display_flush(p.wl_display)
	}
}

@(private = "file")
linux_wl_destroy :: proc(h: ^Host) {
	p := &h.material.platform
	if p.wl_api.__handle == nil {
		p.wayland_has_kde = false
		return
	}
	api := &p.wl_api
	linux_wl_clear_blur(h)
	if p.wl_compositor != nil {
		api.proxy_destroy(p.wl_compositor)
		p.wl_compositor = nil
	}
	if p.wl_manager != nil {
		api.proxy_destroy(p.wl_manager)
		p.wl_manager = nil
	}
	if p.wl_wrapper != nil {
		api.proxy_wrapper_destroy(p.wl_wrapper)
		p.wl_wrapper = nil
	}
	if p.wl_queue != nil {
		api.event_queue_destroy(p.wl_queue)
		p.wl_queue = nil
	}
	dynlib.unload_library(p.wl_api.__handle)
	p.wl_api = {}
	p.wl_display = nil
	p.wayland_has_kde = false
	p.wayland_inited = false
}

// --- Platform entrypoints ---

@(private = "package")
material_platform_apply :: proc(
	h: ^Host,
	requested: dagda.Window_Material,
	dark: bool,
	regions: []Material_Resolved_Region,
) -> (active: dagda.Window_Material, regions_active: bool) {
	_ = dark
	if h == nil || h.window == nil || !h.material.window_transparent {
		return .None, false
	}
	if requested == .None && len(regions) == 0 {
		material_platform_clear(h)
		return .None, false
	}
	drv := string(sdl.GetCurrentVideoDriver())
	switch drv {
	case "wayland":
		linux_wl_apply_blur(h, requested, regions)
		return requested, len(regions) > 0
	case "x11":
		linux_x11_apply_blur(h, requested, regions)
		return requested, len(regions) > 0
	}
	return .None, false
}

@(private = "package")
material_platform_clear :: proc(h: ^Host) {
	if h == nil {
		return
	}
	linux_x11_clear_blur(h)
	linux_wl_clear_blur(h)
}

@(private = "package")
material_platform_destroy :: proc(h: ^Host) {
	if h == nil {
		return
	}
	linux_x11_destroy(h)
	linux_wl_destroy(h)
}
