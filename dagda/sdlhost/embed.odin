package sdlhost

import "dagda:dagda"
import sdl "vendor:sdl3"

// A persistent software canvas on a caller-owned SDL surface. All methods
// run on the embedding UI thread. Keep the surface and tables alive until
// embed_destroy. The embedding app owns presentation and event dispatch.
Embedded_Canvas :: struct {
	host: Host,
	surface: ^sdl.Surface,
}

embed_surface :: proc(surface: ^sdl.Surface, size: dagda.Size, canvas: proc(rawptr) -> dagda.Canvas,
	user_data: rawptr, tables: Render_Png_Tables = {}, handle: dagda.Action_Handler = nil) -> ^Embedded_Canvas {
	if surface == nil || canvas == nil || !(size.width > 0 && size.height > 0 &&
		size.width <= RENDER_PNG_MAX_PIXELS && size.height <= RENDER_PNG_MAX_PIXELS) { return nil }
	e, err := new(Embedded_Canvas)
	if err != nil { return nil }
	e.surface = surface
	h := &e.host
	h.viewport = size
	h.app = App{
		title = "dagda-render", width = i32(size.width), height = i32(size.height),
		user_data = user_data, canvas = canvas,
		graphics = tables.graphics,
		custom_drawings = tables.custom_drawings,
		paths = tables.paths,
		gradients = tables.gradients,
		text_paths = tables.text_paths,
		images = tables.images,
		label_styles = tables.label_styles,
		button_styles = tables.button_styles,
		toggle_buttons = tables.toggle_buttons,
		styled_texts = tables.styled_texts,
		paragraph_indents = tables.paragraph_indents,
		paragraph_tab_stops = tables.paragraph_tab_stops,
		paragraph_spacings = tables.paragraph_spacings,
		font_families = tables.font_families,
		palette = tables.palette,
		text_families = tables.text_families,
		rotations = tables.rotations,
		scroll_containers = tables.scroll_containers,
		wrap_text_targets = tables.wrap_text_targets,
		disable_dirty_regions = true,
		disable_smooth_text = tables.disable_smooth_text,
	}
	h.app.handle = handle
	deterministic := appearance_is_headless_driver(string(sdl.GetCurrentVideoDriver()))
	if !font_init_ex(&h.font, appearance_use_system_fonts(deterministic), lazy = true) {
		free(e)
		return nil
	}
	if h.app.disable_smooth_text { h.font.legacy_text = true }
	h.renderer = sdl.CreateSoftwareRenderer(surface)
	if h.renderer == nil {
		font_destroy(&h.font)
		free(e)
		return nil
	}
	host_init_window_resources(h, false)
	appearance_init(h, deterministic)
	return e
}

embed_step :: proc(e: ^Embedded_Canvas) -> bool {
	if e == nil { return false }
	h := &e.host
	prev := callback_host
	callback_host = h
	defer callback_host = prev
	if !host_rebuild_frame(h) { return false }
	host_draw(h)
	return sdl.RenderPresent(h.renderer)
}

// Call from the embedding app's activation handler, in top-left logical points.
// Step again after Applied to paint the resulting model.
embed_click :: proc(e: ^Embedded_Canvas, point: dagda.Point) -> dagda.Invoke_Result {
	if e == nil { return .Unknown_Object }
	h := &e.host
	prev, dispatch := callback_host, dispatch_host
	callback_host, dispatch_host = h, h
	defer { callback_host, dispatch_host = prev, dispatch }
	return dagda.click(h.frame, point, h.app.handle, h.app.user_data)
}

embed_destroy :: proc(e: ^Embedded_Canvas) {
	if e == nil { return }
	host_destroy_window_resources(&e.host)
	font_destroy(&e.host.font)
	free(e)
}
