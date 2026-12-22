package sdlhost

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:os"
import "core:strings"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// Window capture and headless runs (issue #146, docs/capture.md).
//
// The driver's tree and capture requests reach the host through
// driver.View_Source. Capture paints the current frame with the real
// renderer, reads the requested output pixels back, and PNG-encodes them in
// memory, so a capture shows what a person would see in the window.

run_is_headless :: proc(opts: Run_Options) -> bool {
	return len(opts.snap_path) > 0 || len(opts.tree_path) > 0 || (len(opts.final_frame_dir) > 0 && len(opts.script_path) == 0)
}

// HEADLESS_SETTLE_EVENTS bounds the events a headless run handles after
// on_ready before it writes its files.
HEADLESS_SETTLE_EVENTS :: 256

host_view_info :: proc(ctx: rawptr) -> (driver.View_Info, bool) {
	h := (^Host)(ctx)
	if h == nil || h.renderer == nil || h.tray.window_hidden {
		return {}, false
	}
	out_w, out_h: c.int
	if !sdl.GetCurrentRenderOutputSize(h.renderer, &out_w, &out_h) || out_w <= 0 || out_h <= 0 {
		return {}, false
	}
	return {
		window       = h.viewport,
		pixel_width  = int(out_w),
		pixel_height = int(out_h),
		frame_serial = h.frame_serial,
	}, true
}

// host_capture_png paints the current frame, reads rect (output pixels) back
// and returns it as PNG bytes owned by allocator. The painted frame is then
// presented, so the window shows exactly what was captured.
host_capture_png :: proc(ctx: rawptr, rect: driver.Pixel_Rect, allocator := context.allocator) -> (png: []u8, ok: bool) {
	h := (^Host)(ctx)
	if h == nil || h.renderer == nil || h.tray.window_hidden || rect.width <= 0 || rect.height <= 0 {
		return nil, false
	}
	live_order := h.font.lcd_order
	if live_order != .Gray {
		h.font.lcd_order = .Gray
		damage_invalidate_all(&h.damage)
	}
	// On a live real-clock driver socket (not --driven-clock), prepare and
	// settle any in-flight default overlay fades or button colour eases so an
	// immediate capture after invoke never reads a half-faded state (#438).
	if !h.clock.driven {
		overlay_motion_prepare_buttons(h)
		if overlay_motion_has_active(&h.overlay_motion) {
			overlay_motion_settle_all(h)
		}
	}
	saved_last := h.damage.last
	saved_was_partial := h.damage.last_was_partial
	host_draw(h)

	area := sdl.Rect{x = c.int(rect.x), y = c.int(rect.y), w = c.int(rect.width), h = c.int(rect.height)}
	surface := sdl.RenderReadPixels(h.renderer, &area)
	if live_order != .Gray {
		h.font.lcd_order = live_order
		damage_invalidate_all(&h.damage)
		host_draw(h)
	}
	h.damage.last = saved_last
	h.damage.last_was_partial = saved_was_partial
	_ = sdl.RenderPresent(h.renderer)
	h.needs_redraw = false
	if surface == nil {
		fmt.eprintf("SDL_RenderReadPixels failed: %s\n", sdl.GetError())
		return nil, false
	}
	defer sdl.DestroySurface(surface)
	return surface_png(surface, allocator)
}

// surface_png encodes surface as PNG into memory owned by allocator.
surface_png :: proc(surface: ^sdl.Surface, allocator := context.allocator) -> (png: []u8, ok: bool) {
	io := sdl.IOFromDynamicMem()
	if io == nil {
		return nil, false
	}
	defer _ = sdl.CloseIO(io)
	if !sdl.SavePNG_IO(surface, io, false) {
		fmt.eprintf("SDL_SavePNG_IO failed: %s\n", sdl.GetError())
		return nil, false
	}
	size := sdl.GetIOSize(io)
	base := sdl.GetPointerProperty(sdl.GetIOProperties(io), sdl.PROP_IOSTREAM_DYNAMIC_MEMORY_POINTER, nil)
	if size <= 0 || base == nil {
		return nil, false
	}
	out, err := make([]u8, int(size), allocator)
	if err != nil {
		return nil, false
	}
	runtime.mem_copy_non_overlapping(raw_data(out), base, int(size))
	return out, true
}

host_view_source :: proc(h: ^Host) -> driver.View_Source {
	return {ctx = h, info = host_view_info, capture = host_capture_png}
}

// A headless run uses SDL's dummy video driver and the software renderer, so
// it needs no display server or GPU and the same content paints the same
// pixels. Dummy, not offscreen: SDL's offscreen driver needs EGL/GLES to
// create a window, which macOS lacks, and its selection succeeds before the
// window fails, so a driver list cannot fall back. run sets both through
// hint_guard_set with fill_only: a hint the caller programmed, or
// SDL_VIDEO_DRIVER / SDL_VIDEODRIVER / SDL_RENDER_DRIVER in the environment,
// is kept (SDL_VIDEODRIVER=offscreen still selects offscreen), and every hint
// is given back as the caller had it.
HEADLESS_VIDEO_DRIVER :: "dummy"
HEADLESS_RENDER_DRIVER :: "software"

// host_headless settles the first frame and writes the requested files. The
// clock stays at launch: the caret is drawn steadily, nothing blinks and no
// tooltip delay elapses. Events queued by startup and on_ready (rebuild
// wakes, window size changes) are handled; input is ignored.
host_headless :: proc(h: ^Host, opts: Run_Options) -> int {
	h.caret_blink = {}
	for _ in 0 ..< HEADLESS_SETTLE_EVENTS {
		ev: sdl.Event
		if !sdl.PollEvent(&ev) {
			break
		}
		if u32(ev.type) == h.rebuild.event_type && ev.user.data1 == rawptr(uintptr(h.rebuild.id)) {
			wake := rebuild_consume_wake(h.rebuild)
			if wake.close {
				break
			}
			tasks_rebuilt := wake.tasks ? host_tasks_pump(h) : false
			if (wake.rebuild || tasks_rebuilt) && !host_rebuild_frame(h) {
				return 1
			}
			continue
		}
		#partial switch ev.type {
		case .WINDOW_RESIZED, .WINDOW_PIXEL_SIZE_CHANGED:
			if !host_handle_window_event(h, &ev) {
				return 1
			}
		}
	}
	// #343: decode the first frame's asynchronous images before writing.
	if !image_async_settle(h) {
		return 1
	}
	if !host_sync_text_selection(h) {
		return 1
	}
	if opts.virtual_time_ms > 0 {
		_ = transition_advance(h, opts.virtual_time_ms)
		image_anim_advance_virtual(h, opts.virtual_time_ms)
	}
	code := 0
	if len(opts.tree_path) > 0 {
		info, ok := host_view_info(h)
		b: strings.Builder
		strings.builder_init(&b)
		defer strings.builder_destroy(&b)
		if ok {
			driver.write_tree(&b, host_driver_frame(h)^, info)
			strings.write_byte(&b, '\n')
		}
		if !ok || os.write_entire_file(opts.tree_path, b.buf[:]) != nil {
			fmt.eprintf("could not write tree %s\n", opts.tree_path)
			code = 1
		}
	}
	if len(opts.snap_path) > 0 {
		info, ok := host_view_info(h)
		png: []u8
		if ok {
			png, ok = host_capture_png(h, {width = info.pixel_width, height = info.pixel_height})
		}
		defer delete(png)
		if !ok || os.write_entire_file(opts.snap_path, png) != nil {
			fmt.eprintf("could not write snapshot %s\n", opts.snap_path)
			code = 1
		}
	}
	if len(opts.final_frame_dir) > 0 && !host_write_final_frame(h, opts.final_frame_dir) {
		code = 1
	}
	return code
}
