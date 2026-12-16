#+private
package sdlhost

import "core:c"
import "core:dynlib"
import "core:reflect"
import "core:sys/linux"
import p "core:sys/posix"
import sdl "vendor:sdl3"

// wl_output.geometry carries the stripe order and transform. SDL owns its
// wl_output listener. Query a second connection to the same compositor so a
// probe never dispatches SDL events or changes listeners on borrowed proxies.
WL_Argument :: struct #raw_union { number: u32, str: cstring, proxy: rawptr }

WL_LCD_API :: struct {
	__handle: dynlib.Library,
	display_get_fd: proc "c" (rawptr) -> c.int,
	display_connect_to_fd: proc "c" (c.int) -> rawptr,
	display_disconnect: proc "c" (rawptr),
	display_roundtrip: proc "c" (rawptr) -> c.int,
	proxy_marshal_array_flags: proc "c" (rawptr, u32, rawptr, u32, u32, [^]WL_Argument) -> rawptr,
	proxy_add_listener: proc "c" (rawptr, rawptr, rawptr) -> c.int,
	proxy_destroy: proc "c" (rawptr),
	registry_interface, output_interface: ^u8,
}

WL_LCD_Output :: struct {
	name: u32,
	proxy: rawptr,
	wanted: string,
	matches: bool,
	order: LCD_Order,
}

WL_LCD_Registry :: struct {
	outputs: []WL_LCD_Output,
	count: int,
	incomplete: bool,
}

wl_lcd_global :: proc "c" (r: ^WL_LCD_Registry, registry: rawptr, name: u32, interface: cstring, version: u32) {
	if string(interface) != "wl_output" { return }
	if r.count == len(r.outputs) || version < 4 {
		r.incomplete = true
		return
	}
	r.outputs[r.count].name = name
	r.count += 1
}

wl_lcd_removed :: proc "c" (r: ^WL_LCD_Registry, registry: rawptr, name: u32) {
	for o in r.outputs[:r.count] { if o.name == name { r.incomplete = true } }
}

wl_lcd_geometry :: proc "c" (o: ^WL_LCD_Output, proxy: rawptr, x,y,w,h, subpixel: i32, make_,model: cstring, transform: i32) {
	o.order = .Gray
	if transform == 0 { // WL_OUTPUT_TRANSFORM_NORMAL
		switch subpixel {
		case 2: o.order = .RGB // WL_OUTPUT_SUBPIXEL_HORIZONTAL_RGB
		case 3: o.order = .BGR // WL_OUTPUT_SUBPIXEL_HORIZONTAL_BGR
		}
	}
}
wl_lcd_mode :: proc "c" (o, proxy: rawptr, flags: u32, w,h,refresh: i32) {}
wl_lcd_done :: proc "c" (o, proxy: rawptr) {}
wl_lcd_scale :: proc "c" (o, proxy: rawptr, scale: i32) {}
wl_lcd_name :: proc "c" (o, proxy: rawptr, name: cstring) {}
wl_lcd_description :: proc "c" (o: ^WL_LCD_Output, proxy: rawptr, description: cstring) {
	o.matches = o.wanted == string(description)
}

lcd_wayland_order :: proc(window: ^sdl.Window, display: sdl.DisplayID) -> LCD_Order {
	count: c.int
	displays := sdl.GetDisplays(&count)
	if displays == nil { return .Gray }
	defer sdl.free(displays)
	wanted := string(sdl.GetDisplayName(display))
	if wanted == "" { return .Gray }
	for id in displays[:count] {
		if id != display && string(sdl.GetDisplayName(id)) == wanted { return .Gray }
	}

	api: WL_LCD_API
	n, ok := dynlib.initialize_symbols(&api, "libwayland-client.so.0", symbol_prefix = "wl_")
	defer if api.__handle != nil { dynlib.unload_library(api.__handle) }
	if !ok || n != len(reflect.struct_field_names(WL_LCD_API))-1 { return .Gray }
	conn := sdl.GetPointerProperty(sdl.GetWindowProperties(window), sdl.PROP_WINDOW_WAYLAND_DISPLAY_POINTER, nil)
	if conn == nil { return .Gray }
	addr: p.sockaddr_un
	addr_len := p.socklen_t(size_of(addr))
	if p.getpeername(p.FD(api.display_get_fd(conn)), (^p.sockaddr)(&addr), &addr_len) != .OK ||
	   addr.sun_family != .UNIX || addr_len <= size_of(addr.sun_family) || int(addr_len) > size_of(addr) { return .Gray }
	socket, err := linux.socket(.UNIX, .STREAM, {.CLOEXEC}, {})
	if err != .NONE { return .Gray }
	fd := p.FD(socket)
	if p.connect(fd, (^p.sockaddr)(&addr), addr_len) != .OK { _ = p.close(fd); return .Gray }
	probe := api.display_connect_to_fd(c.int(fd)) // takes ownership, including on failure
	if probe == nil { return .Gray }
	defer api.display_disconnect(probe)

	// wl_display.get_registry(new_id); wl_registry.bind(name, interface,
	// version, new_id). wl_argument slots are pointer-sized on Linux amd64.
	args: [4]WL_Argument
	marshal := api.proxy_marshal_array_flags
	registry := marshal(probe, 1, api.registry_interface, 1, 0, &args[0])
	if registry == nil { return .Gray }
	defer api.proxy_destroy(registry)
	outputs, alloc_err := make([]WL_LCD_Output, count)
	if alloc_err != nil { return .Gray }
	r := WL_LCD_Registry{outputs = outputs}
	defer delete(outputs)
	registry_events := [2]rawptr{rawptr(wl_lcd_global), rawptr(wl_lcd_removed)}
	if api.proxy_add_listener(registry, &registry_events, &r) != 0 || api.display_roundtrip(probe) < 0 ||
	   r.incomplete || r.count != int(count) { return .Gray }

	output_events := [6]rawptr{rawptr(wl_lcd_geometry), rawptr(wl_lcd_mode), rawptr(wl_lcd_done), rawptr(wl_lcd_scale), rawptr(wl_lcd_name), rawptr(wl_lcd_description)}
	defer for o in r.outputs { if o.proxy != nil { api.proxy_destroy(o.proxy) } }
	for &o in r.outputs {
		o.wanted = wanted
		args[0].number, args[1].str, args[2].number = o.name, "wl_output", 4
		o.proxy = marshal(registry, 0, api.output_interface, 4, 0, &args[0])
		if o.proxy == nil || api.proxy_add_listener(o.proxy, &output_events, &o) != 0 { return .Gray }
	}
	if api.display_roundtrip(probe) < 0 || r.incomplete { return .Gray }
	// SDL uses wl_output.description as the display name on protocol v4.
	matches := 0
	order: LCD_Order
	for o in r.outputs {
		if o.matches { matches += 1; order = o.order }
	}
	return matches == 1 ? order : .Gray
}
